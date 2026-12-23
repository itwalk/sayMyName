import Foundation

#if canImport(SherpaOnnx)
  import SherpaOnnx

  @MainActor
  final class SenseVoiceASREngine: SpeechRecognizing {
    /// Short audio decodes in one pass; anything longer goes through Silero VAD.
    static let singleDecodeLimit: TimeInterval = 25
    /// Force-split chunks never exceed this, so SenseVoice stays within context.
    static let maxChunkDuration: TimeInterval = 25
    /// Context carried into the next chunk after a forced split.
    static let forcedSplitOverlap: TimeInterval = 0.3

    private var recognizerBox: SenseVoiceRecognizerBox?

    func prepare(modelName: String) async throws {
      guard recognizerBox == nil else { return }
      let paths = SenseVoiceModelLocator.paths
      guard FileManager.default.fileExists(atPath: paths.model.path),
        FileManager.default.fileExists(atPath: paths.tokens.path)
      else {
        throw SenseVoiceError.modelNotInstalled(paths.directory.path)
      }
      recognizerBox = await Task.detached(priority: .userInitiated) {
        SenseVoiceRecognizerBox(
          modelPath: paths.model.path,
          tokensPath: paths.tokens.path
        )
      }.value
    }

    func transcribe(
      _ clip: AudioClip, modelName: String, onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> String {
      try await prepare(modelName: modelName)
      guard let recognizerBox else { throw ASRError.modelUnavailable }
      let sampleRate = Int(clip.sampleRate)

      if clip.duration <= Self.singleDecodeLimit {
        let text = await Task.detached(priority: .userInitiated) {
          recognizerBox.decode(samples: clip.samples, sampleRate: sampleRate)
        }.value
        onProgress?(1)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ASRError.emptyTranscript }
        return trimmed
      }

      // Long audio: segment with Silero VAD and decode chunk by chunk.
      let hasVAD = SenseVoiceModelLocator.isVADInstalled
      let vadModel = SenseVoiceModelLocator.vadModel.path
      let totalSamples = clip.samples.count
      let maxChunkSamples = Int(Self.maxChunkDuration * clip.sampleRate)
      let overlapSamples = Int(Self.forcedSplitOverlap * clip.sampleRate)
      let chunks = await Task.detached(priority: .userInitiated) {
        let ranges = hasVAD ? SileroVAD.speechRanges(
          samples: clip.samples,
          modelPath: vadModel
        ) : []
        return SpeechSegmenter.fullCoverageChunks(
          totalSamples: totalSamples,
          speechRanges: ranges,
          maxChunkSamples: maxChunkSamples,
          overlapSamples: overlapSamples
        )
      }.value

      guard !chunks.isEmpty else { throw ASRError.emptyTranscript }
      var parts: [(text: String, dedup: Bool)] = []
      for (index, chunk) in chunks.enumerated() {
        try Task.checkCancellation()
        let samples = Array(clip.samples[chunk.startSample..<chunk.endSample])
        let text = await Task.detached(priority: .userInitiated) {
          recognizerBox.decode(samples: samples, sampleRate: sampleRate)
        }.value
        parts.append((text, chunk.followsForcedSplit))
        onProgress?(Double(index + 1) / Double(chunks.count))
      }
      let joined = TranscriptJoiner.join(parts)
      let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw ASRError.emptyTranscript }
      return trimmed
    }

    func unload() {
      recognizerBox = nil
    }
  }

  /// Thin wrapper around the sherpa-onnx Silero VAD. Runs off the main actor.
  private final class SileroVAD: @unchecked Sendable {
    private init() {}

    static func speechRanges(
      samples: [Float], modelPath: String
    ) -> [(start: Int, length: Int)] {
      var config = sherpaOnnxVadModelConfig(
        sileroVad: sherpaOnnxSileroVadModelConfig(
          model: modelPath,
          threshold: 0.5,
          minSilenceDuration: 0.5,
          minSpeechDuration: 0.25,
          windowSize: SpeechSegmenter.windowSize,
          // sherpa-onnx force-splits speech at this ceiling (low-energy points).
          maxSpeechDuration: 28
        ),
        sampleRate: 16_000,
        numThreads: 1,
        provider: "cpu"
      )
      let vad = SherpaOnnxVoiceActivityDetectorWrapper(
        config: &config, buffer_size_in_seconds: 310
      )
      SpeechSegmenter.feedWindows(samples) { vad.acceptWaveform(samples: $0) }
      vad.flush()
      var ranges: [(start: Int, length: Int)] = []
      while !vad.isEmpty() {
        let segment = vad.front()
        if segment.n > 0 { ranges.append((segment.start, segment.n)) }
        vad.pop()
      }
      return ranges
    }
  }

  private final class SenseVoiceRecognizerBox: @unchecked Sendable {
    private let recognizer: SherpaOnnxOfflineRecognizer

    init(modelPath: String, tokensPath: String) {
      let senseVoice = sherpaOnnxOfflineSenseVoiceModelConfig(
        model: modelPath,
        language: "auto",
        useInverseTextNormalization: true
      )
      let model = sherpaOnnxOfflineModelConfig(
        tokens: tokensPath,
        numThreads: 4,
        provider: "cpu",
        senseVoice: senseVoice
      )
      let features = sherpaOnnxFeatureConfig(sampleRate: 16_000, featureDim: 80)
      var config = sherpaOnnxOfflineRecognizerConfig(
        featConfig: features,
        modelConfig: model
      )
      recognizer = SherpaOnnxOfflineRecognizer(config: &config)
    }

    func decode(samples: [Float], sampleRate: Int) -> String {
      recognizer.decode(samples: samples, sampleRate: sampleRate).text
    }
  }
#else
  @MainActor
  final class SenseVoiceASREngine: SpeechRecognizing {
    func prepare(modelName: String) async throws {
      throw ASRError.modelUnavailable
    }

    func transcribe(
      _ clip: AudioClip, modelName: String, onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> String {
      throw ASRError.modelUnavailable
    }

    func unload() {}
  }
#endif

enum SenseVoiceError: LocalizedError {
  case modelNotInstalled(String)

  var errorDescription: String? {
    switch self {
    case .modelNotInstalled(let directory):
      "SenseVoice model is not installed at \(directory)."
    }
  }
}
