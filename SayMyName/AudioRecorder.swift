import AVFAudio
import Combine
import Foundation

@MainActor
final class AudioRecorder: ObservableObject {
  @Published private(set) var level: Float = 0
  private let engine = AVAudioEngine()
  private let requestPermission: @MainActor () async -> Bool
  private(set) var owner: UInt64?
  private var pipeline: AudioPipeline?
  private var levelTask: Task<Void, Never>?
  private var routeObserver: AnyCancellable?
  var onFailure: ((UInt64, AudioRecorderError) -> Void)?

  init(requestPermission: @escaping @MainActor () async -> Bool = {
    await PermissionService.requestMicrophone()
  }) {
    self.requestPermission = requestPermission
  }

  func startRecording(session: UInt64, maximumDuration: TimeInterval = 60) async throws {
    try Task.checkCancellation()
    guard owner == nil else { throw AudioRecorderError.busy }
    owner = session
    do {
      let granted = await requestPermission()
      try Task.checkCancellation()
      guard owner == session else { throw CancellationError() }
      guard granted else { throw AudioRecorderError.microphoneDenied }

      let input = engine.inputNode
      let format = input.outputFormat(forBus: 0)
      let stream = try AudioPipeline(format: format, limit: Int(maximumDuration * 16_000))
      pipeline = stream
      input.installTap(onBus: 0, bufferSize: 1024, format: format, block: stream.tap())
      routeObserver = NotificationCenter.default.publisher(
        for: .AVAudioEngineConfigurationChange, object: engine
      ).sink { [weak self] _ in
        Task { @MainActor in self?.fail(session, .routeChanged) }
      }
      engine.prepare()
      try engine.start()
      levelTask = Task { [weak self] in
        while !Task.isCancelled, self?.owner == session {
          let (level, error) = stream.status()
          if let error {
            self?.fail(session, error)
            return
          }
          self?.level = level
          try? await Task.sleep(for: .milliseconds(50))
        }
      }
    } catch {
      cancel(session: session)
      throw error
    }
  }

  private func fail(_ session: UInt64, _ error: AudioRecorderError) {
    guard owner == session else { return }
    cancel(session: session)
    onFailure?(session, error)
  }

  private func detach(_ session: UInt64) -> AudioPipeline? {
    guard owner == session else { return nil }
    owner = nil
    routeObserver = nil
    levelTask?.cancel()
    levelTask = nil
    level = 0
    guard let stream = pipeline else { return nil }
    pipeline = nil
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    return stream
  }

  func stopRecording(session: UInt64) async throws -> AudioClip {
    guard let stream = detach(session) else { throw AudioRecorderError.notRecording }
    return try await stream.finish()
  }

  func cancel(session: UInt64) {
    detach(session)?.discard()
  }
}

// One tap producer and one serial consumer. Each slot belongs exclusively to
// the producer until ready.signal(), then to the consumer until free.signal().
final class AudioPipeline: @unchecked Sendable {
  private let slots: [AVAudioPCMBuffer]
  private let free: DispatchSemaphore
  private let ready = DispatchSemaphore(value: 0)
  private let gate = NSLock()
  private var closed = false
  private var writeIndex = 0
  private let queue = DispatchQueue(label: "SayMyName.audio", qos: .userInitiated)
  private let wake: DispatchSourceUserDataAdd
  private let converter: AVAudioConverter
  private let output: AVAudioPCMBuffer
  private var readIndex = 0
  private var samples: [Float] = []
  private let statusLock = NSLock()
  private var level: Float = 0
  private var error: AudioRecorderError?
  private let limit: Int

  init(format: AVAudioFormat, capacity: Int = 32, limit: Int = 60 * 16_000) throws {
    guard format.sampleRate > 0, format.channelCount > 0,
      format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
      let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
      let converter = AVAudioConverter(from: format, to: target),
      let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096)
    else { throw AudioRecorderError.invalidInputFormat }
    converter.downmix = true
    self.converter = converter
    self.output = output
    self.limit = limit
    slots = (0..<capacity).compactMap { _ in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) }
    guard slots.count == capacity, capacity > 0 else { throw AudioRecorderError.invalidInputFormat }
    free = DispatchSemaphore(value: capacity)
    wake = DispatchSource.makeUserDataAddSource(queue: queue)
    wake.setEventHandler { [weak self] in self?.drain() }
    wake.activate()
  }

  func tap() -> AVAudioNodeTapBlock {
    { [weak self] buffer, _ in self?.submit(buffer) }
  }

  func submit(_ buffer: AVAudioPCMBuffer) {
    guard buffer.frameLength > 0 else { return }
    guard gate.try() else {
      overflow.signal()
      wake.add(data: 1)
      return
    }
    defer { gate.unlock() }
    guard !closed else { return }
    let slot = slots[writeIndex]
    guard buffer.format == slot.format, buffer.frameLength <= slot.frameCapacity,
      let src = buffer.floatChannelData, let dst = slot.floatChannelData,
      free.wait(timeout: .now()) == .success
    else {
      closed = true
      overflow.signal()
      wake.add(data: 1)
      return
    }
    slot.frameLength = buffer.frameLength
    for ch in 0..<Int(buffer.format.channelCount) {
      dst[ch].update(from: src[ch], count: Int(buffer.frameLength))
    }
    writeIndex = (writeIndex + 1) % slots.count
    ready.signal()
    wake.add(data: 1)
  }

  private let overflow = DispatchSemaphore(value: 0)

  func status() -> (Float, AudioRecorderError?) {
    statusLock.withLock { (level, error) }
  }

  func discard() {
    close()
    // Keep the stream alive until outstanding ring slots have been returned.
    queue.async { [self] in
      while ready.wait(timeout: .now()) == .success { free.signal() }
    }
  }

  private func close() {
    gate.withLock { closed = true }
  }

  private func drain() {
    if overflow.wait(timeout: .now()) == .success { statusLock.withLock { error = .overflow } }
    while ready.wait(timeout: .now()) == .success {
      defer {
        readIndex = (readIndex + 1) % slots.count
        free.signal()
      }
      guard status().1 == nil else { continue }
      do { try convert(slots[readIndex]) }
      catch { statusLock.withLock { self.error = .conversion } }
    }
  }

  // A nil input flushes the sample-rate converter after the last queued block.
  private var pendingInput: AVAudioPCMBuffer?

  private func convert(_ input: AVAudioPCMBuffer?) throws {
    pendingInput = input
    let flushing = input == nil
    while true {
      output.frameLength = 0
      let result = converter.convert(to: output, error: nil) { [self] _, state in
        if flushing {
          state.pointee = .endOfStream
          return nil
        }
        guard let buffer = pendingInput else {
          state.pointee = .noDataNow
          return nil
        }
        pendingInput = nil
        state.pointee = .haveData
        return buffer
      }
      guard result != .error, let data = output.floatChannelData else {
        throw AudioRecorderError.conversion
      }
      let count = Int(output.frameLength)
      if count > 0 {
        let block = UnsafeBufferPointer(start: data[0], count: count)
        samples.append(contentsOf: block.prefix(limit - samples.count))
        let rms = sqrt(block.reduce(Float.zero) { $0 + $1 * $1 } / Float(count))
        statusLock.withLock { level = min(1, rms * 6) }
      }
      if result == .endOfStream || result == .inputRanDry { break }
      guard count > 0 else { throw AudioRecorderError.conversion }
    }
  }

  func finish() async throws -> AudioClip {
    close()
    return try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        drain()
        do {
          if let error = status().1 { throw error }
          try convert(nil)
          guard !samples.isEmpty else { throw AudioRecorderError.noAudio }
          continuation.resume(returning: AudioClip(samples: samples, sampleRate: 16_000))
        } catch { continuation.resume(throwing: error) }
      }
    }
  }
}

enum AudioRecorderError: LocalizedError {
  case microphoneDenied, invalidInputFormat, notRecording, noAudio, busy
  case routeChanged, overflow, conversion

  var errorDescription: String? {
    switch self {
    case .microphoneDenied: "Microphone access is required."
    case .invalidInputFormat: "Unsupported microphone format."
    case .notRecording: "Recording has not started."
    case .noAudio: "No audio was captured."
    case .busy: "Recorder is busy."
    case .routeChanged: "Audio device changed. Recording cancelled."
    case .overflow: "Audio buffer overflow. Please record again."
    case .conversion: "Audio conversion failed."
    }
  }
}
