import Combine
import Foundation

struct ReplacementRule: Identifiable, Codable, Equatable, Sendable {
  let id: UUID
  var source: String
  var target: String
  var caseSensitive: Bool
  /// Pure-ASCII English words default to true so "ai" never lands inside "main".
  var wholeWordOnly: Bool
  var isEnabled: Bool

  init(
    id: UUID = UUID(),
    source: String,
    target: String,
    caseSensitive: Bool = false,
    wholeWordOnly: Bool? = nil,
    isEnabled: Bool = true
  ) {
    self.id = id
    self.source = source
    self.target = target
    self.caseSensitive = caseSensitive
    self.wholeWordOnly = wholeWordOnly ?? Self.defaultWholeWord(for: source)
    self.isEnabled = isEnabled
  }

  static func defaultWholeWord(for source: String) -> Bool {
    !source.isEmpty && source.unicodeScalars.allSatisfy { scalar in
      (scalar.value >= 48 && scalar.value <= 57)
        || (scalar.value >= 65 && scalar.value <= 90)
        || (scalar.value >= 97 && scalar.value <= 122)
    }
  }
}

private struct DictionaryFile: Codable {
  var terms: [String] = []
  var replacements: [ReplacementRule] = []
}

/// Personal dictionary: proper nouns fed to the LLM as a terminology hint plus
/// deterministic misspelling replacements that run on the final output of every
/// route — local-only, LLM success, and LLM fallback alike.
///
/// Replacement pass guarantees: rules are matched longest-first, every match is
/// resolved against the ORIGINAL text in a single scan, so targets can never be
/// re-matched by later rules (no cascading replacements).
@MainActor
final class PersonalDictionaryStore: ObservableObject {
  static let maxTerms = 100

  @Published private(set) var terms: [String] = []
  @Published private(set) var replacements: [ReplacementRule] = []
  /// Sentence passed from menu bar ("fix a wrong word") into the Settings editor.
  @Published var pendingSeed: String?

  private let url: URL?
  private let fileManager: FileManager

  static let shared = PersonalDictionaryStore(url: PersonalDictionaryStore.defaultURL())

  init(url: URL? = nil, fileManager: FileManager = .default) {
    self.url = url
    self.fileManager = fileManager
    guard let url, let data = try? Data(contentsOf: url),
      let file = try? JSONDecoder().decode(DictionaryFile.self, from: data)
    else { return }
    terms = file.terms
    replacements = file.replacements
  }

  static func defaultURL(fileManager: FileManager = .default) -> URL {
    let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appending(path: "SayMyName", directoryHint: .isDirectory)
    try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appending(path: "dictionary.json")
  }

  // MARK: - Mutations

  enum AddTermResult { case added, empty, duplicate, saveFailed }

  @discardableResult
  func addTerm(_ term: String) -> AddTermResult {
    let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .empty }
    guard !terms.contains(trimmed) else { return .duplicate }
    let updated = [trimmed] + Array(terms.prefix(Self.maxTerms - 1))
    guard save(terms: updated) else { return .saveFailed }
    terms = updated
    return .added
  }

  func removeTerm(_ term: String) {
    terms.removeAll { $0 == term }
    save()
  }

  func addRule(_ rule: ReplacementRule) {
    let source = rule.source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !source.isEmpty, !rule.target.isEmpty else { return }
    var normalized = rule
    normalized.source = source
    replacements.insert(normalized, at: 0)
    save()
  }

  func updateRule(_ rule: ReplacementRule) {
    guard let index = replacements.firstIndex(where: { $0.id == rule.id }) else { return }
    replacements[index] = rule
    save()
  }

  func removeRule(_ id: UUID) {
    replacements.removeAll { $0.id == id }
    save()
  }

  func clearAll() {
    terms.removeAll()
    replacements.removeAll()
    save()
  }

  // MARK: - Deterministic replacement

  /// Single pass over the original text, longest source first. Enabled rules only.
  func applyReplacements(_ text: String) -> String {
    let rules = replacements
      .filter { $0.isEnabled && !$0.source.isEmpty }
      .sorted { $0.source.count != $1.source.count ? $0.source.count > $1.source.count : $0.source < $1.source }
    guard !rules.isEmpty, !text.isEmpty else { return text }

    // Per-rule inverse-word lookarounds keep ASCII words whole without \b, which
    // misbehaves around CJK.
    let pattern = rules.map { rule -> String in
      let escaped = NSRegularExpression.escapedPattern(for: rule.source)
      guard rule.wholeWordOnly else { return escaped }
      return "(?<![A-Za-z0-9])" + escaped + "(?![A-Za-z0-9])"
    }.joined(separator: "|")

    guard
      let regex = try? NSRegularExpression(
        pattern: pattern,
        options: rules.contains { !$0.caseSensitive } ? .caseInsensitive : []
      )
    else { return text }

    let full = NSRange(text.startIndex..., in: text)
    let matches = regex.matches(in: text, options: [], range: full)
    guard !matches.isEmpty else { return text }

    var result = ""
    var cursor = text.startIndex
    for match in matches where match.range.location != NSNotFound {
      guard let range = Range(match.range, in: text) else { continue }
      result += text[cursor..<range.lowerBound]
      let matched = String(text[range])
      result += resolvedTarget(for: matched, rules: rules) ?? matched
      cursor = range.upperBound
    }
    result += text[cursor...]
    return result
  }

  /// Finds the rule behind a matched snippet. Alternation is ordered longest
  /// first, so the first case-accurate rule wins.
  private func resolvedTarget(for matched: String, rules: [ReplacementRule]) -> String? {
    for rule in rules {
      if rule.caseSensitive {
        if rule.source == matched { return rule.target }
      } else if rule.source.caseInsensitiveCompare(matched) == .orderedSame {
        return rule.target
      }
    }
    return nil
  }

  // MARK: - LLM hint

  /// Appended to the system prompt so the model prefers exact user spellings.
  /// Nil when there is nothing to hint.
  var promptHint: String? {
    let enabledRules = replacements.filter { $0.isEnabled && !$0.source.isEmpty }
    guard !terms.isEmpty || !enabledRules.isEmpty else { return nil }
    var sections: [String] = []
    if !terms.isEmpty {
      sections.append(
        "Preferred terminology (prefer these exact spellings when phonetically similar): "
          + terms.prefix(Self.maxTerms).joined(separator: ", ")
      )
    }
    if !enabledRules.isEmpty {
      let pairs = enabledRules
        .map { rule in
          let arrow = "\(rule.source) → \(rule.target)"
          return rule.caseSensitive ? arrow : arrow + " (any letter case)"
        }
        .joined(separator: "; ")
      sections.append(
        "Fixed replacements (always rewrite the left side as the right side): " + pairs
      )
    }
    return sections.joined(separator: "\n")
  }

  // MARK: - Import / export

  func exportJSON() -> Data? {
    let file = DictionaryFile(terms: terms, replacements: replacements)
    return try? JSONEncoder().encode(file)
  }

  enum ImportError: LocalizedError {
    case malformed

    var errorDescription: String? { "The file is not a valid SayMyName dictionary export." }
  }

  func importJSON(_ data: Data) throws {
    let file = try JSONDecoder().decode(DictionaryFile.self, from: data)
    terms = Array(file.terms.prefix(Self.maxTerms))
    replacements = file.replacements
    save()
  }

  // MARK: - Persistence

  @discardableResult
  private func save(terms updated: [String]? = nil) -> Bool {
    guard let url else { return true }
    let file = DictionaryFile(terms: updated ?? terms, replacements: replacements)
    do {
      let data = try JSONEncoder().encode(file)
      try PrivateJSON.write(data, to: url)
      return true
    } catch {
      return false
    }
  }
}
