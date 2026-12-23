import Combine
import Foundation
import Darwin

/// Create the temporary file as 0600 before writing any private data.
/// Rename within the same directory so even an existing 0644 file is replaced.
enum PrivateJSON {
  static func write(_ data: Data, to url: URL) throws {
    var path = Array((url.deletingLastPathComponent().path + "/.smn.XXXXXX").utf8CString)
    let fd = mkstemp(&path)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { unlink(path) }
    try file.write(contentsOf: data)
    try file.close()
    guard rename(path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
}

@MainActor
protocol HistoryPersisting: AnyObject {
  func load() -> [TranscriptRecord]?
  func save(_ records: [TranscriptRecord])
  func clear()
}

/// JSON file persistence under Application Support. The file is created with
/// permission 0600 because transcripts are private. Retention is applied by the
/// owning store; this layer only reads and writes whole arrays.
@MainActor
final class JSONHistoryPersistence: HistoryPersisting {
  private let url: URL
  private let fileManager: FileManager

  init(url: URL? = nil, fileManager: FileManager = .default) {
    self.url = url ?? Self.defaultURL(fileManager: fileManager)
    self.fileManager = fileManager
  }

  nonisolated static func defaultURL(fileManager: FileManager = .default) -> URL {
    let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appending(path: "SayMyName", directoryHint: .isDirectory)
    try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appending(path: "history.json")
  }

  func load() -> [TranscriptRecord]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode([TranscriptRecord].self, from: data)
  }

  func save(_ records: [TranscriptRecord]) {
    guard let data = try? JSONEncoder().encode(records) else { return }
    try? PrivateJSON.write(data, to: url)
  }

  func clear() {
    try? fileManager.removeItem(at: url)
  }
}

/// In-memory transcript history capped at the most recent 20 entries. Disk
/// persistence is opt-in; when disabled nothing is ever written and any stored
/// file is deleted immediately. Every produced transcript is remembered here
/// before injection so failed pastes remain recoverable.
@MainActor
final class TranscriptHistoryStore: ObservableObject {
  static let capacity = 20

  @Published private(set) var records: [TranscriptRecord] = []

  private let persistence: HistoryPersisting?
  private let persistenceEnabled: () -> Bool
  private let retention: () -> HistoryRetention
  private let now: () -> Date

  init(
    persistence: HistoryPersisting? = nil,
    persistenceEnabled: @escaping () -> Bool = { false },
    retention: @escaping () -> HistoryRetention = { .twentyFourHours },
    now: @escaping () -> Date = Date.init
  ) {
    self.persistence = persistence
    self.persistenceEnabled = persistenceEnabled
    self.retention = retention
    self.now = now
  }

  /// Prepends a record and drops anything beyond the capacity. Call this before
  /// injection so the text survives paste failures.
  @discardableResult
  func remember(_ record: TranscriptRecord) -> UUID {
    records.insert(record, at: 0)
    trim()
    persistIfEnabled()
    return record.id
  }

  func updateStatus(_ id: UUID, to status: InjectionStatus) {
    guard let index = records.firstIndex(where: { $0.id == id }) else { return }
    records[index].injectionStatus = status
    persistIfEnabled()
  }

  func record(with id: UUID) -> TranscriptRecord? {
    records.first { $0.id == id }
  }

  /// Wipes memory and (when enabled) deletes the stored file.
  func clearAll() {
    records.removeAll()
    persistence?.clear()
  }

  /// Loads the stored file when persistence is on; purges by retention. Called
  /// once at app start. When persistence is off, deletes any leftover file.
  func loadFromDiskIfEnabled() {
    guard let persistence else { return }
    guard persistenceEnabled() else {
      persistence.clear()
      return
    }
    let cutoff = now().addingTimeInterval(-retention().cutoff)
    guard let stored = persistence.load() else { return }
    let loaded = stored
      .filter { $0.createdAt >= cutoff }
      .prefix(Self.capacity)
    records = Array(loaded)
    if records.count != stored.count { persistence.save(records) }
  }

  /// Toggling persistence off must erase the on-disk copy.
  func persistenceWasDisabled() {
    persistence?.clear()
  }

  private func trim() {
    if records.count > Self.capacity {
      records.removeLast(records.count - Self.capacity)
    }
  }

  private func persistIfEnabled() {
    guard let persistence, persistenceEnabled() else { return }
    let cutoff = now().addingTimeInterval(-retention().cutoff)
    persistence.save(Array(records.prefix(Self.capacity).filter { $0.createdAt >= cutoff }))
  }
}
