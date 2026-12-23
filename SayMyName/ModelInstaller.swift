import Combine
import Foundation
import WhisperKit

private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let report: @Sendable (Double) -> Void
  private var observation: NSKeyValueObservation?
  init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

  func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
    observation = task.progress.observe(\.fractionCompleted, options: [.new]) { [report] progress, _ in
      report(progress.fractionCompleted)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(request.url?.scheme == "https" ? request : nil)
  }
}

extension ModelInstaller {
  private static func fetch(_ name: String, to file: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    let url = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/" + name)!
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (temp, response) = try await session.download(from: url, delegate: DownloadProgress(progress))
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw InstallFailure.download }
    try FileManager.default.moveItem(at: temp, to: file)
  }

  static func checkDestination(_ folder: URL, senseVoice: Bool) throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: folder.path) else { return }
    guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
      throw InstallFailure.files
    }
    if senseVoice {
      let known = Set(hashes.keys).union(["MODEL_LICENSE_REFERENCE.txt", ".DS_Store"])
      guard Set(try fm.contentsOfDirectory(atPath: folder.path)).isSubset(of: known) else {
        throw InstallFailure.files
      }
    } else if !fm.fileExists(atPath: folder.appending(path: ".saymyname").path) {
      throw InstallFailure.files
    }
  }

  static func install(_ package: SpeechPackage, progress: @escaping @Sendable (Double) -> Void) async throws {
    let fm = FileManager.default
    let target = package.folder
    let temp = target.deletingLastPathComponent().appending(path: ".install-" + UUID().uuidString)
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }
    let stage: URL
    switch package {
    case .senseVoice:
      stage = temp.appending(path: "ready")
      try fm.createDirectory(at: stage, withIntermediateDirectories: false)
      let source = temp.appending(path: "download.tar.bz2")
      try await fetch(archive + ".tar.bz2", to: source) { progress(0.75 * $0) }
      progress(0.76)
      for name in ["model.int8.onnx", "tokens.txt"] {
        try Task.checkCancellation()
        try extract(name, from: source, into: stage)
        try verify(stage.appending(path: name), expected: hashes[name]!)
        progress(name == "tokens.txt" ? 0.94 : 0.87)
      }
      let vad = "silero_vad.onnx"
      try await fetch(vad, to: stage.appending(path: vad)) { progress(0.94 + 0.05 * $0) }
      try verify(stage.appending(path: vad), expected: hashes[vad]!)
      let reference = "SenseVoiceSmall — Alibaba Group, FunASR. Converted by sherpa-onnx.\nhttps://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE\nSilero VAD — Silero Team, MIT. https://github.com/snakers4/silero-vad"
      try reference.write(to: stage.appending(path: "MODEL_LICENSE_REFERENCE.txt"), atomically: true, encoding: .utf8)
    case .whisper(let name):
      guard SpeechPackage.variants.contains(name) else { throw InstallFailure.files }
      stage = try await WhisperKit.download(variant: "openai_whisper-" + name, downloadBase: temp) {
        progress($0.fractionCompleted)
      }
      guard stage.standardizedFileURL.path.hasPrefix(temp.standardizedFileURL.path + "/"),
        SpeechPackage.containsWhisper(at: stage) else { throw InstallFailure.archive }
      try Data().write(to: stage.appending(path: ".saymyname"))
    }
    try Task.checkCancellation()
    try checkDestination(target, senseVoice: package == .senseVoice)
    if fm.fileExists(atPath: target.path) {
      _ = try fm.replaceItemAt(target, withItemAt: stage)
    } else {
      try fm.moveItem(at: stage, to: target)
    }
  }
}

@MainActor
final class ModelDownloads: ObservableObject {
  static let shared = ModelDownloads()
  @Published private(set) var active: SpeechPackage?
  @Published private(set) var progress = 0.0
  @Published private(set) var failure: String?
  private var operation: Task<Void, Never>?
  private var generation = UUID()

  func install(_ package: SpeechPackage, coordinator: DictationCoordinator) {
    guard active == nil, coordinator.canManageModels else { return }
    let id = UUID()
    generation = id
    failure = nil
    progress = 0
    active = package
    coordinator.unloadModels()
    operation = Task {
      defer { active = nil; operation = nil }
      do {
        try await ModelInstaller.install(package) { value in
          Task { @MainActor in
            if self.generation == id, self.active != nil {
              self.progress = max(self.progress, min(1, value))
            }
          }
        }
      } catch {
        if !Task.isCancelled { failure = error.localizedDescription }
      }
    }
  }

  func cancel() { operation?.cancel() }

  func remove(_ package: SpeechPackage, coordinator: DictationCoordinator) {
    guard active == nil, coordinator.canManageModels else { return }
    do {
      try ModelInstaller.checkDestination(package.folder, senseVoice: package == .senseVoice)
      coordinator.unloadModels()
      try FileManager.default.trashItem(at: package.folder, resultingItemURL: nil)
      failure = nil
    } catch { failure = error.localizedDescription }
  }
}
