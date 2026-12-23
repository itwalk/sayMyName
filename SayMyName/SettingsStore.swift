import Combine
import Foundation

@MainActor
final class SettingsStore: ObservableObject {
  static let shared = SettingsStore()

  private enum Key {
    static let setup = "settings.setupPending"
    static let modelName = "settings.modelName"
    static let customShortcut = "settings.customShortcut"
    static let localEngine = "settings.localEngine"
    static let refinementMode = "settings.refinementMode"
    static let keyEndpoint = "settings.keyEndpoint"
    static let llmBaseURL = "settings.llmBaseURL"
    static let llmModel = "settings.llmModel"
    static let llmTimeout = "settings.llmTimeout"
    static let prompt = "settings.prompt"
    static let triggerMode = "settings.triggerMode"
    static let shortcutSchema = "settings.shortcutSchema"
    static let persistHistory = "settings.persistHistory"
    static let historyRetention = "settings.historyRetention"
    static let translationTarget = "settings.translationTarget"
    static let rewriteShortcut = "settings.rewriteShortcut"
    static let rewriteConsent = "settings.rewriteConsent"

    // Keep reading the original v0.1 keys so existing DeepSeek settings migrate.
    static let legacyDeepSeekBaseURL = "settings.deepSeekBaseURL"
    static let legacyDeepSeekModel = "settings.deepSeekModel"
    static let legacyDeepSeekTimeout = "settings.deepSeekTimeout"
  }

  static let defaultPrompt = """
    You are a voice-input text post-processor. Correct only obvious speech-recognition errors, punctuation, and sentence boundaries. Remove meaningless filler words. Preserve the user's meaning, tone, names, numbers, dates, URLs, code, commands, and line breaks. When uncertain, preserve the original text. Return only the processed text with no explanation or Markdown.
    When the speaker interrupts themselves, negates what they said, and restates it (for example "明天三点，不对，四点开会" or "send it to Bob, wait, no, Bob was wrong, I mean Bill"), keep only the final corrected intent ("明天四点开会" / "send it to Bill"). Never merge both versions, never keep the wrong one. Clean only clear slips of the tongue and meaningless filler; do not rewrite, expand, or change the meaning otherwise.
    """

  /// v0.x default prompt; users who never customized it are migrated silently.
  static let legacyDefaultPrompt = """
    You are a voice-input text post-processor. Correct only obvious speech-recognition errors, punctuation, and sentence boundaries. Remove meaningless filler words. Preserve the user's meaning, tone, names, numbers, dates, URLs, code, commands, and line breaks. When uncertain, preserve the original text. Return only the processed text with no explanation or Markdown.
    """

  var setupPending: Bool { defaults.bool(forKey: Key.setup) }
  func completeSetup() { defaults.set(false, forKey: Key.setup) }

  var speechPackage: SpeechPackage {
    localEngine == .senseVoice ? .senseVoice : .whisper(modelName)
  }

  @Published var modelName: String {
    didSet { defaults.set(modelName, forKey: Key.modelName) }
  }

  @Published var shortcut: CustomDictationShortcut {
    didSet { persist(shortcut) }
  }

  @Published var triggerMode: DictationTriggerMode {
    didSet { defaults.set(triggerMode.rawValue, forKey: Key.triggerMode) }
  }

  var shortcutLabel: String { shortcut.label }
  var shortcutRequiresInputMonitoring: Bool { shortcut.requiresInputMonitoring }

  @Published var whisperLanguage: String {
    didSet { defaults.set(whisperLanguage, forKey: "settings.whisperLanguage") }
  }

  @Published var localEngine: LocalASREngineKind {
    didSet { defaults.set(localEngine.rawValue, forKey: Key.localEngine) }
  }

  @Published var refinementMode: CloudRefinementMode {
    didSet { defaults.set(refinementMode.rawValue, forKey: Key.refinementMode) }
  }

  var keyMatchesEndpoint: Bool {
    defaults.string(forKey: Key.keyEndpoint) == llmBaseURL
  }

  func bindSavedKey() {
    defaults.set(llmBaseURL, forKey: Key.keyEndpoint)
  }

  @Published var llmBaseURL: String {
    didSet { defaults.set(llmBaseURL, forKey: Key.llmBaseURL) }
  }

  @Published var llmModel: String {
    didSet { defaults.set(llmModel, forKey: Key.llmModel) }
  }

  @Published var llmTimeout: Double {
    didSet { defaults.set(llmTimeout, forKey: Key.llmTimeout) }
  }

  @Published var prompt: String {
    didSet { defaults.set(prompt, forKey: Key.prompt) }
  }

  /// Off by default: history stays in memory only and dies with the app.
  @Published var persistHistory: Bool {
    didSet { defaults.set(persistHistory, forKey: Key.persistHistory) }
  }

  @Published var historyRetention: HistoryRetention {
    didSet { defaults.set(historyRetention.rawValue, forKey: Key.historyRetention) }
  }

  /// Non-.off routes every dictation through an LLM translation instead of
  /// refinement. Requires an LLM; Local-only mode keeps plain dictation.
  @Published var translationTarget: TranslationTarget {
    didSet { defaults.set(translationTarget.rawValue, forKey: Key.translationTarget) }
  }

  /// Separate hotkey for voice-rewriting the selected text. nil = disabled.
  @Published var rewriteShortcut: CustomDictationShortcut? {
    didSet { persist(rewriteShortcut, key: Key.rewriteShortcut) }
  }

  /// One-time consent for sending selected text to the configured endpoint.
  @Published var rewriteConsentGranted: Bool {
    didSet { defaults.set(rewriteConsentGranted, forKey: Key.rewriteConsent) }
  }

  var rewriteLabel: String { rewriteShortcut?.label ?? "Off" }

  private let defaults: UserDefaults
  private let dictionary: PersonalDictionaryStore

  /// The shortcut migration can be overridden in tests.
  init(
    defaults: UserDefaults = .standard,
    dictionary: PersonalDictionaryStore = .shared,
    isFreshInstall: (() -> Bool)? = nil
  ) {
    self.dictionary = dictionary
    self.defaults = defaults
    let firstUse = !defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("settings.") }
    if firstUse {
      defaults.set(true, forKey: Key.setup)
      defaults.set(CloudRefinementMode.localOnly.rawValue, forKey: Key.refinementMode)
    }
    whisperLanguage = defaults.string(forKey: "settings.whisperLanguage") ?? "auto"
    let savedModel = defaults.string(forKey: Key.modelName) ?? "base"
    modelName = SpeechPackage.variants.contains(savedModel) ? savedModel : "base"
    let storedShortcut = defaults.data(forKey: Key.customShortcut).flatMap {
      try? JSONDecoder().decode(CustomDictationShortcut.self, from: $0)
    }
    if defaults.integer(forKey: Key.shortcutSchema) < ShortcutMigration.schemaVersion {
      // One-time migration: existing installs keep their keys, fresh installs get Right Option.
      let resolved = ShortcutMigration.resolve(
        stored: storedShortcut,
        isFreshInstall: isFreshInstall?() ?? firstUse
      )
      shortcut = resolved.shortcut
      triggerMode = resolved.triggerMode
      defaults.set(resolved.triggerMode.rawValue, forKey: Key.triggerMode)
      defaults.set(ShortcutMigration.schemaVersion, forKey: Key.shortcutSchema)
    } else {
      shortcut = storedShortcut ?? .fn
      triggerMode =
        DictationTriggerMode(rawValue: defaults.string(forKey: Key.triggerMode) ?? "")
        ?? .holdOrDoubleTapLock
    }
    localEngine =
      LocalASREngineKind(
        rawValue: defaults.string(forKey: Key.localEngine) ?? "senseVoice"
      ) ?? .senseVoice
    refinementMode =
      CloudRefinementMode(
        rawValue: defaults.string(forKey: Key.refinementMode) ?? "smart"
      ) ?? .smart
    llmBaseURL =
      defaults.string(forKey: Key.llmBaseURL)
      ?? defaults.string(forKey: Key.legacyDeepSeekBaseURL)
      ?? "https://api.deepseek.com"
    // Existing installs had one key and one endpoint. Bind once before edits.
    if defaults.string(forKey: Key.keyEndpoint) == nil {
      defaults.set(defaults.string(forKey: Key.llmBaseURL)
        ?? defaults.string(forKey: Key.legacyDeepSeekBaseURL)
        ?? "https://api.deepseek.com", forKey: Key.keyEndpoint)
    }
    llmModel =
      defaults.string(forKey: Key.llmModel)
      ?? defaults.string(forKey: Key.legacyDeepSeekModel)
      ?? "deepseek-flash"
    let configuredTimeout = defaults.double(forKey: Key.llmTimeout)
    let legacyTimeout = defaults.double(forKey: Key.legacyDeepSeekTimeout)
    llmTimeout =
      configuredTimeout > 0 ? configuredTimeout : (legacyTimeout > 0 ? legacyTimeout : 2.5)
    prompt = defaults.string(forKey: Key.prompt) ?? Self.defaultPrompt
    persistHistory = defaults.bool(forKey: Key.persistHistory)
    historyRetention =
      HistoryRetention(rawValue: defaults.string(forKey: Key.historyRetention) ?? "")
      ?? .twentyFourHours
    translationTarget =
      TranslationTarget(rawValue: defaults.string(forKey: Key.translationTarget) ?? "")
      ?? .off
    rewriteShortcut = defaults.data(forKey: Key.rewriteShortcut).flatMap {
      try? JSONDecoder().decode(CustomDictationShortcut.self, from: $0)
    }
    rewriteConsentGranted = defaults.bool(forKey: Key.rewriteConsent)
    if prompt == Self.legacyDefaultPrompt {
      // The default prompt gained self-correction rules; migrate non-customized installs.
      prompt = Self.defaultPrompt
    }
    persist(shortcut)
  }

  private func persist(_ shortcut: CustomDictationShortcut?, key: String = Key.customShortcut) {
    if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
      defaults.set(data, forKey: key)
    } else if shortcut == nil {
      defaults.removeObject(forKey: key)
    }
  }

  func effectiveMode(_ override: CloudRefinementMode?) -> CloudRefinementMode {
    refinementMode == .localOnly ? .localOnly : (override ?? refinementMode)
  }

  func connectionTestSettings() throws -> RuntimeSettings {
    guard refinementMode != .localOnly else { throw SettingsError.localOnly }
    return try snapshot(prompt: "Reply with OK.", includeDictionary: false)
  }

  /// - Parameters:
  ///   - prompt: App-profile prompt override, or nil for the global prompt.
  ///   - refinementMode: App-profile mode override, or nil for the global mode.
  func snapshot(
    prompt overridePrompt: String? = nil,
    refinementMode overrideMode: CloudRefinementMode? = nil,
    includeDictionary: Bool = true
  ) throws -> RuntimeSettings {
    guard let url = URL(string: llmBaseURL), let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
    else {
      throw SettingsError.invalidBaseURL
    }

    if url.scheme?.lowercased() != "https", !url.isLoopbackHTTP {
      throw SettingsError.insecureRemoteURL
    }

    return RuntimeSettings(
      localEngine: localEngine,
      modelName: modelName,
      refinementMode: effectiveMode(overrideMode),
      llmBaseURL: url,
      llmModel: llmModel,
      llmTimeout: llmTimeout,
      prompt: overridePrompt ?? prompt,
      dictionaryHint: includeDictionary ? dictionary.promptHint : nil
    )
  }
}

enum SettingsError: LocalizedError {
  case localOnly
  case invalidBaseURL
  case insecureRemoteURL

  var errorDescription: String? {
    switch self {
    case .localOnly: "LLM requests are disabled in Local only mode."
    case .invalidBaseURL: "Use a base URL without credentials, query or fragment."
    case .insecureRemoteURL: "Remote model endpoints must use HTTPS."
    }
  }
}

extension URL {
  fileprivate var isLoopbackHTTP: Bool {
    guard scheme?.lowercased() == "http" else { return false }
    return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
  }
}
