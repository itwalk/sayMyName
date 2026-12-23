import Foundation

struct AudioClip: Sendable {
  let samples: [Float]
  let sampleRate: Double

  var duration: TimeInterval {
    guard sampleRate > 0 else { return 0 }
    return Double(samples.count) / sampleRate
  }
}

enum DictationState: Equatable {
  case idle
  case recording
  case transcribing
  case refining
  case injecting
  case failed(String)

  var title: String {
    switch self {
    case .idle: "Ready"
    case .recording: "Listening…"
    case .transcribing: "Transcribing…"
    case .refining: "Refining…"
    case .injecting: "Pasting…"
    case .failed(let message): message
    }
  }

  var symbolName: String {
    switch self {
    case .idle: "waveform"
    case .recording: "mic.fill"
    case .transcribing, .refining: "ellipsis.bubble.fill"
    case .injecting: "text.cursor"
    case .failed: "exclamationmark.triangle.fill"
    }
  }
}

enum CloudRefinementMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case localOnly
  case smart
  case always

  var id: Self { self }

  var label: String {
    switch self {
    case .localOnly: "Local only"
    case .smart: "Smart LLM"
    case .always: "Always refine"
    }
  }
}

enum LocalASREngineKind: String, CaseIterable, Identifiable, Sendable {
  case senseVoice
  case whisperKit

  var id: Self { self }

  var label: String {
    switch self {
    case .senseVoice: "SenseVoice Small — Chinese optimized"
    case .whisperKit: "WhisperKit — multilingual"
    }
  }

  var shortLabel: String {
    switch self {
    case .senseVoice: "SenseVoice"
    case .whisperKit: "WhisperKit"
    }
  }
}

enum ProcessingRoute: Equatable {
  case none
  case localOnly(LocalASREngineKind)
  case llm(LocalASREngineKind)
  case cloudFallback(LocalASREngineKind)
  case translated(LocalASREngineKind)
  case rewritten(LocalASREngineKind)

  var label: String {
    switch self {
    case .none: "No transcription yet"
    case .localOnly(let engine): "Local \(engine.shortLabel) only"
    case .llm(let engine): "Local \(engine.shortLabel) + LLM"
    case .cloudFallback(let engine): "LLM failed — \(engine.shortLabel) fallback"
    case .translated(let engine): "Local \(engine.shortLabel) + translate"
    case .rewritten(let engine): "Local \(engine.shortLabel) + rewrite"
    }
  }

  var symbolName: String {
    switch self {
    case .none: "minus.circle"
    case .localOnly: "desktopcomputer"
    case .llm: "cloud.fill"
    case .cloudFallback: "exclamationmark.icloud.fill"
    case .translated: "character.book.closed.fill"
    case .rewritten: "wand.and.stars"
    }
  }
}

/// What the current/last dictation pipeline is being used for; the overlay and
/// history labels adapt to it.
enum DictationMode: Equatable, Sendable {
  case dictation
  case translate
  case rewrite
}

/// Menu-bar quick switch for whole-dictation translation (post-hoc, not
/// streaming). Off keeps the plain dictation behavior.
enum TranslationTarget: String, CaseIterable, Identifiable, Codable, Sendable {
  case off
  case english
  case japanese
  case chinese
  case german

  var id: Self { self }

  var label: String {
    switch self {
    case .off: "Off"
    case .english: "Translate to English"
    case .japanese: "Translate to Japanese"
    case .chinese: "Translate to Chinese"
    case .german: "Translate to German"
    }
  }

  var shortLabel: String {
    switch self {
    case .off: "—"
    case .english: "EN"
    case .japanese: "JA"
    case .chinese: "ZH"
    case .german: "DE"
    }
  }

  /// The natural language name used inside the translation system prompt.
  var promptLanguage: String {
    switch self {
    case .off: ""
    case .english: "English"
    case .japanese: "Japanese"
    case .chinese: "Simplified Chinese"
    case .german: "German"
    }
  }
}

struct RuntimeSettings: Sendable {
  let localEngine: LocalASREngineKind
  let modelName: String
  let refinementMode: CloudRefinementMode
  let llmBaseURL: URL
  let llmModel: String
  let llmTimeout: TimeInterval
  let prompt: String
  /// Personal dictionary hint appended to the system prompt, or nil when empty.
  let dictionaryHint: String?
}

enum InjectionStatus: String, Codable, Sendable, CaseIterable {
  /// Text produced; injection not attempted yet.
  case pending
  /// The paste shortcut was dispatched to the original target app.
  case dispatched
  /// Injection failed (write error, wrong target, focus lost…).
  case failed
  /// The session was cancelled before or during injection.
  case cancelled

  var label: String {
    switch self {
    case .pending: "Pending"
    case .dispatched: "Pasted"
    case .failed: "Paste failed"
    case .cancelled: "Cancelled"
    }
  }

  var symbolName: String {
    switch self {
    case .pending: "clock"
    case .dispatched: "checkmark.circle"
    case .failed: "xmark.circle"
    case .cancelled: "slash.circle"
    }
  }
}

struct TranscriptRecord: Identifiable, Codable, Equatable, Sendable {
  let id: UUID
  let createdAt: Date
  let finalText: String
  let rawText: String
  let route: String
  let targetAppName: String?
  let targetAppBundleID: String?
  let durationSeconds: TimeInterval
  var injectionStatus: InjectionStatus
}

enum HistoryRetention: String, CaseIterable, Identifiable, Codable, Sendable {
  case twentyFourHours
  case sevenDays
  case manual

  var id: Self { self }

  var label: String {
    switch self {
    case .twentyFourHours: "Keep 24 hours"
    case .sevenDays: "Keep 7 days"
    case .manual: "Keep until cleared"
    }
  }

  var cutoff: TimeInterval {
    switch self {
    case .twentyFourHours: 24 * 3600
    case .sevenDays: 7 * 24 * 3600
    case .manual: .greatestFiniteMagnitude
    }
  }
}
