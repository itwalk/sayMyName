import CoreFoundation
import Foundation

enum SmartRefinementPolicy {
  private static let fillerPattern = #"(?i)(^|[，,。.!！？?\s])(嗯+|呃+|额+|um+|uh+)(?=$|[，,。.!！？?\s])"#
  private static let leadingFillerPattern = #"(?i)^(嗯+|呃+|额+|um+|uh+)(?=$|[，,。.!！？?\s])[，,\s]*"#

  /// Spoken self-corrections: the speaker negates and restates, so only the final
  /// intent matters (“明天三点，不对，四点开会”).
  private static let selfCorrectionPattern =
    #"不对不对|说错了|重来|改成|应该是|我的意思是|算了|不对|不是|等等|\bactually\b|\bwait\b|\bI mean\b|\bscratch that\b"#

  /// The same short phrase spoken twice in a row, e.g. “我们我们明天开会”.
  /// 1-char reduplications (谢谢, 刚刚) and legit verb reduplications of ≥3-char
  /// units may slip through; a false hit only costs one extra LLM call.
  private static let duplicatePhrasePattern = #"([\u{4E00}-\u{9FA5}]{2,6}|[A-Za-z]{3,10})\1"#

  static func locallyClean(_ text: String) -> String {
    guard let regex = try? NSRegularExpression(pattern: fillerPattern) else { return text }
    let stripped = text.replacingOccurrences(
      of: leadingFillerPattern,
      with: "",
      options: .regularExpression
    )
    let range = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
    let normalized = regex.stringByReplacingMatches(in: stripped, range: range, withTemplate: "$1")
      .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return simplifiedChinese(normalized)
  }

  static func simplifiedChinese(_ text: String) -> String {
    let mutable = NSMutableString(string: text)
    guard
      CFStringTransform(
        mutable,
        nil,
        "Traditional-Simplified" as CFString,
        false
      )
    else {
      return text
    }
    return mutable as String
  }

  static func shouldUseCloud(for text: String, mode: CloudRefinementMode) -> Bool {
    switch mode {
    case .localOnly:
      return false
    case .always:
      return true
    case .smart:
      if looksLikeCodeOrURL(text) { return false }
      // Self-correction signals and stuttered phrases bypass the length threshold:
      // a short “三点不对四点” needs the LLM as much as a long paragraph.
      if containsSelfCorrection(text) || hasDuplicatePhrase(text) { return true }
      if text.count >= 28 { return true }
      if text.range(of: fillerPattern, options: .regularExpression) != nil { return true }
      if text.range(of: leadingFillerPattern, options: .regularExpression) != nil { return true }
      let hasSentencePunctuation = text.range(of: #"[。！？.!?]"#, options: .regularExpression) != nil
      return text.count >= 16 && !hasSentencePunctuation
    }
  }

  /// Chat profiles often prefer no trailing period on the last sentence.
  static func strippedTrailingPeriod(_ text: String) -> String {
    var result = text
    while let last = result.last, last == "." || last == "。" {
      result.removeLast()
    }
    return result.trimmingCharacters(in: .whitespaces)
  }

  /// Whitespace-only normalization for the LLM input; never strips words.
  static func forLLM(_ text: String) -> String {
    text
      .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func containsSelfCorrection(_ text: String) -> Bool {
    text.range(of: selfCorrectionPattern, options: [.regularExpression, .caseInsensitive]) != nil
  }

  static func hasDuplicatePhrase(_ text: String) -> Bool {
    text.range(of: duplicatePhrasePattern, options: .regularExpression) != nil
  }

  private static func looksLikeCodeOrURL(_ text: String) -> Bool {
    text.contains("http://") || text.contains("https://") || text.contains("{")
      || text.contains("}") || text.contains("`")
  }
}
