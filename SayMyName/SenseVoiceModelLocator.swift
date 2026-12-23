import CryptoKit
import Foundation

enum SenseVoiceModelLocator {
  struct Paths {
    let directory: URL
    let model: URL
    let tokens: URL
  }

  static var paths: Paths {
    let base = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first!
    let directory =
      base
      .appending(path: "SayMyName", directoryHint: .isDirectory)
      .appending(path: "Models", directoryHint: .isDirectory)
      .appending(path: "sensevoice-small-int8", directoryHint: .isDirectory)
    return Paths(
      directory: directory,
      model: directory.appending(path: "model.int8.onnx"),
      tokens: directory.appending(path: "tokens.txt")
    )
  }

  /// Silero VAD powers segmented decoding of long recordings. Installed by the
  /// same setup script; without it, SenseVoice recordings are capped at 60 s.
  static var vadModel: URL {
    paths.directory.appending(path: "silero_vad.onnx")
  }

  static var isVADInstalled: Bool {
    FileManager.default.fileExists(atPath: vadModel.path)
  }

  static var isInstalled: Bool {
    let paths = paths
    return FileManager.default.fileExists(atPath: paths.model.path)
      && FileManager.default.fileExists(atPath: paths.tokens.path)
  }
}

enum SpeechPackage: Hashable, Sendable {
  case senseVoice
  case whisper(String)

  static let variants = ["tiny", "base", "small", "medium", "large-v3-v20240930_turbo"]

  var folder: URL {
    let base = SenseVoiceModelLocator.paths.directory
    switch self {
    case .senseVoice: return base
    case .whisper(let name):
      // Never interpret user defaults as an arbitrary filesystem path.
      let safe = Self.variants.contains(name) ? name : "base"
      return base.deletingLastPathComponent().appending(path: "whisper-" + safe)
    }
  }

  static func containsWhisper(at directory: URL) -> Bool {
    ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"].allSatisfy {
      FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
    }
  }

  /// Previously WhisperKit downloaded into its shared cache. Read it, never delete it.
  var whisperLocation: URL? {
    guard case .whisper(let name) = self, Self.variants.contains(name) else { return nil }
    if Self.containsWhisper(at: folder) { return folder }
    let previous = URL.documentsDirectory
      .appending(path: "huggingface/models/argmaxinc/whisperkit-coreml/openai_whisper-" + name)
    return Self.containsWhisper(at: previous) ? previous : nil
  }

  var installed: Bool {
    switch self {
    case .senseVoice: SenseVoiceModelLocator.isInstalled && SenseVoiceModelLocator.isVADInstalled
    case .whisper: whisperLocation != nil
    }
  }
}

enum InstallFailure: LocalizedError {
  case download, archive, checksum, files
  var errorDescription: String? {
    switch self {
    case .download: String(localized: "Download failed. Check the network and retry.")
    case .archive: String(localized: "The downloaded archive is incomplete. Please retry.")
    case .checksum: String(localized: "Checksum mismatch. Installation stopped.")
    case .files: String(localized: "Unexpected files in the model folder. Check the folder before replacing it.")
    }
  }
}

enum ModelInstaller {
  static let archive = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
  static let hashes = [
    "model.int8.onnx": "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51",
    "tokens.txt": "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc",
    "silero_vad.onnx": "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6",
  ]

  static func verify(_ file: URL, expected: String) throws {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
      try Task.checkCancellation()
      hash.update(data: data)
    }
    guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
      throw InstallFailure.checksum
    }
  }

  static func extract(_ member: String, from source: URL, into destination: URL) throws {
    let output = destination.appending(path: member)
    guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
      throw InstallFailure.archive
    }
    let handle = try FileHandle(forWritingTo: output)
    defer { try? handle.close() }
    let tar = Process()
    tar.executableURL = URL(filePath: "/usr/bin/tar")
    tar.arguments = ["-xjOf", source.path, archive + "/" + member]
    tar.standardOutput = handle
    tar.standardError = FileHandle.nullDevice
    try tar.run()
    tar.waitUntilExit()
    guard tar.terminationStatus == 0 else { throw InstallFailure.archive }
  }

}
