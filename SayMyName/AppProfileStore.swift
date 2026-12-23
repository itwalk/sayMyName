import Combine
import Foundation

/// Per-application dictation profile: switches prompt and refinement mode by
/// foreground app (terminal keeps code intact, chat drops the trailing period…).
struct AppDictationProfile: Identifiable, Codable, Equatable, Sendable {
  var id: String { bundleIdentifier }
  let bundleIdentifier: String
  var appName: String
  /// Built-in template this binding derives from (display + re-apply).
  var templateID: String
  var refinementModeOverride: CloudRefinementMode?
  var promptOverride: String?
  var stripTrailingPeriod: Bool
}

/// Built-in, ready-to-bind templates. Users bind a template to an installed app;
/// per-profile overrides stay editable through the stored profile.
struct AppProfileTemplate: Identifiable, Equatable, Sendable {
  let id: String
  let title: String
  let detail: String
  let prompt: String?
  let refinementMode: CloudRefinementMode?
  let stripTrailingPeriod: Bool

  static let general = AppProfileTemplate(
    id: "general",
    title: "General",
    detail: "Global settings apply. No prompt or mode override.",
    prompt: nil,
    refinementMode: nil,
    stripTrailingPeriod: false
  )
  static let code = AppProfileTemplate(
    id: "code",
    title: "Code & Terminal",
    detail: "For Xcode, VS Code, Cursor, Terminal, iTerm2, Ghostty. Keeps technical terms, file paths, and code symbols verbatim.",
    prompt: """
    You are a voice-input post-processor for code editors and terminals. Preserve technical nouns, English identifiers, file paths, shell commands, flags, symbols, and numbers exactly. Correct only obvious speech-recognition errors and add minimal punctuation. Never convert code style, never translate, never expand. Return only the processed text.
    """,
    refinementMode: .smart,
    stripTrailingPeriod: false
  )
  static let chat = AppProfileTemplate(
    id: "chat",
    title: "Instant Messaging",
    detail: "For WeChat, Telegram, Slack, Feishu, Discord. Natural spoken tone, optionally without the trailing period.",
    prompt: """
    You are a voice-input post-processor for instant messages. Keep a natural spoken tone. Fix obvious speech-recognition errors and punctuation. Do not formalize, do not add greeting or sign-off, do not split into paragraphs. Return only the processed text.
    """,
    refinementMode: .smart,
    stripTrailingPeriod: true
  )
  static let docs = AppProfileTemplate(
    id: "docs",
    title: "Documents & Mail",
    detail: "For Notion, Obsidian, Mail, Pages. Clear structure, formal punctuation, paragraphing.",
    prompt: """
    You are a voice-input post-processor for documents and email. Use clear, written-style punctuation and structure spoken content into short paragraphs where the speaker lists or transitions topics. Fix speech-recognition errors. Preserve meaning, names, numbers, and lists. Do not expand. Return only the processed text.
    """,
    refinementMode: .always,
    stripTrailingPeriod: false
  )

  static let all: [AppProfileTemplate] = [.general, .code, .chat, .docs]

  static func template(withID id: String) -> AppProfileTemplate {
    all.first { $0.id == id } ?? .general
  }
}

/// Stores user bindings (Application Support `app-profiles.json`). The file
/// holds prompts only, but stays 0600 for consistency with other local state.
@MainActor
final class AppProfileStore: ObservableObject {
  @Published private(set) var profiles: [AppDictationProfile] = []

  private let url: URL?
  private let fileManager: FileManager

  static let shared = AppProfileStore(url: AppProfileStore.defaultURL())

  init(url: URL? = nil, fileManager: FileManager = .default) {
    self.url = url
    self.fileManager = fileManager
    guard let url, let data = try? Data(contentsOf: url),
      let stored = try? JSONDecoder().decode([AppDictationProfile].self, from: data)
    else { return }
    profiles = stored
  }

  nonisolated static func defaultURL(fileManager: FileManager = .default) -> URL {
    let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appending(path: "SayMyName", directoryHint: .isDirectory)
    try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appending(path: "app-profiles.json")
  }

  func profile(for bundleIdentifier: String?) -> AppDictationProfile? {
    guard let bundleIdentifier else { return nil }
    return profiles.first { $0.bundleIdentifier == bundleIdentifier }
  }

  /// Binds a template to an app, replacing any previous binding for it.
  func bind(bundleIdentifier: String, appName: String, templateID: String) {
    let template = AppProfileTemplate.template(withID: templateID)
    let profile = AppDictationProfile(
      bundleIdentifier: bundleIdentifier,
      appName: appName,
      templateID: template.id,
      refinementModeOverride: template.refinementMode,
      promptOverride: template.prompt,
      stripTrailingPeriod: template.stripTrailingPeriod
    )
    profiles.removeAll { $0.bundleIdentifier == bundleIdentifier }
    profiles.append(profile)
    save()
  }

  func update(_ profile: AppDictationProfile) {
    guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
    profiles[index] = profile
    save()
  }

  func remove(bundleIdentifier: String) {
    profiles.removeAll { $0.bundleIdentifier == bundleIdentifier }
    save()
  }

  private func save() {
    guard let url else { return }
    guard let data = try? JSONEncoder().encode(profiles) else { return }
    try? PrivateJSON.write(data, to: url)
  }
}
