import Foundation

@MainActor
protocol SpeechRecognizing {
  func prepare(modelName: String) async throws
  /// `onProgress` reports 0…1 during decoding so long recordings show progress
  /// in the overlay instead of looking stuck.
  func transcribe(
    _ clip: AudioClip, modelName: String, onProgress: (@Sendable (Double) -> Void)?
  ) async throws -> String
  func unload()
}

#if canImport(WhisperKit)
  import CoreML
  // WhisperKit's class is not yet marked Sendable in the pinned revision;
  // the instance is stored and used only on the MainActor.
  @preconcurrency import WhisperKit

  @MainActor
  final class WhisperKitASREngine: SpeechRecognizing {
    private var whisperKit: WhisperKit?
    private var loadedModelName: String?

    func prepare(modelName: String) async throws {
      guard whisperKit == nil || loadedModelName != modelName else { return }
      whisperKit = nil
      loadedModelName = nil

      let compute = ModelComputeOptions(
        melCompute: .cpuAndGPU,
        audioEncoderCompute: .cpuAndNeuralEngine,
        textDecoderCompute: .cpuAndNeuralEngine
      )
      let package = SpeechPackage.whisper(modelName)
      guard let local = package.whisperLocation else { throw ASRError.modelUnavailable }
      let instance = try await WhisperKit(
        model: modelName,
        modelFolder: local.path,
        computeOptions: compute,
        verbose: false,
        prewarm: true,
        load: true,
        download: false
      )
      whisperKit = instance
      loadedModelName = modelName
    }

    func transcribe(
      _ clip: AudioClip, modelName: String, onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> String {
      let language = SettingsStore.shared.whisperLanguage
      try await prepare(modelName: modelName)
      try Task.checkCancellation()
      guard let whisperKit else { throw ASRError.modelUnavailable }
      let decodingOptions = DecodingOptions(
        task: .transcribe,
        language: language == "auto" ? nil : language,
        usePrefillPrompt: true,
        detectLanguage: language == "auto",
        skipSpecialTokens: true,
        withoutTimestamps: true
      )
      // WhisperKit slides a 30 s window; report window progress for long audio.
      let expectedWindows = max(1, Int((clip.duration / 30.0).rounded(.up)))
      var callback: TranscriptionCallback? = nil
      if let onProgress {
        callback = { @Sendable progress in
          onProgress(min(1, Double(progress.windowId + 1) / Double(expectedWindows)))
          return nil
        }
      }
      let results = try await whisperKit.transcribe(
        audioArray: clip.samples,
        decodeOptions: decodingOptions,
        callback: callback
      )
      let text = results.map(\.text).joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { throw ASRError.emptyTranscript }
      return text
    }

    func unload() {
      whisperKit = nil
      loadedModelName = nil
    }
  }
#else
  @MainActor
  final class WhisperKitASREngine: SpeechRecognizing {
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

enum ASRError: LocalizedError {
  case modelUnavailable
  case emptyTranscript

  var errorDescription: String? {
    switch self {
    case .modelUnavailable: String(localized: "Download a speech model in Settings first.")
    case .emptyTranscript: "No speech was recognized."
    }
  }
}
