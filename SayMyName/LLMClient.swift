import Foundation

/// The kind of LLM task. Dictation keeps the original language and the
/// Simplified-Chinese guardrail; rewriting a selection or translating must be
/// allowed to change language and style freely.
enum LLMTaskKind: Equatable, Sendable {
  /// Post-process a dictation transcript (default, unchanged behavior).
  case dictationRefine
  /// Rewrite a selected text according to the spoken instruction.
  case rewriteSelection(instruction: String)
  /// Translate the whole dictation into the target language.
  case translate(targetLanguage: String)

  /// Only dictation pins the language; rewrite/translate may cross languages.
  var appliesLanguageGuardrail: Bool { self == .dictationRefine }
  /// Only dictation output is forced to Simplified Chinese afterwards.
  var forcesSimplifiedChineseOutput: Bool { self == .dictationRefine }

  /// Builds the system prompt. `base` is the user-configured dictation prompt;
  /// it only applies to the dictation task.
  func systemPrompt(base: String, dictionaryHint: String?) -> String {
    switch self {
    case .dictationRefine:
      var prompt = base + "\n\n" + Self.languageGuardrail
      if let hint = dictionaryHint, !hint.isEmpty {
        prompt += "\n\n" + hint
      }
      return prompt

    case .rewriteSelection(let instruction):
      var prompt = """
        You rewrite a selected text exactly as instructed by the user's spoken command.
        Spoken instruction: \(instruction)
        Apply only what the instruction asks; preserve everything it does not mention. The instruction may change style, tone, length, or language freely. Output only the rewritten text with no explanation, quotes, or Markdown.
        """
      if let hint = dictionaryHint, !hint.isEmpty {
        prompt += "\n\n" + hint
      }
      return prompt

    case .translate(let targetLanguage):
      var prompt = """
        Translate the user's dictation into \(targetLanguage). Output only the translation. Preserve the meaning, tone, names, numbers, dates, URLs, and code. Do not add explanations, transliterations, or the original text.
        """
      if let hint = dictionaryHint, !hint.isEmpty {
        prompt += "\n\n" + hint
      }
      return prompt
    }
  }

  static let languageGuardrail = """
    Preserve the language of the input exactly. Never translate Chinese into English or English into Chinese. Keep Chinese text in Simplified Chinese. English words already present in mixed Chinese-English input must remain English.
    """
}

private final class BlockRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

actor OpenAICompatibleLLMClient {
  private let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    return URLSession(configuration: config, delegate: BlockRedirects(), delegateQueue: nil)
  }()

  private struct Message: Encodable {
    let role: String
    let content: String
  }

  private struct RequestBody: Encodable {
    let model: String
    let messages: [Message]
    let stream = false
  }

  private struct ResponseBody: Decodable {
    struct Choice: Decodable {
      struct ResponseMessage: Decodable {
        let content: String?
      }
      let message: ResponseMessage
    }
    let choices: [Choice]
  }

  static func endpoint(for base: URL) -> URL {
    if base.pathComponents.suffix(2) == ["chat", "completions"] { return base }
    return base.appending(path: "chat/completions")
  }

  static func effectiveTimeout(configured: TimeInterval, textLength: Int) -> TimeInterval {
    max(configured, min(30.0, 3.0 + Double(textLength) / 40.0))
  }

  func refine(
    text: String,
    settings: RuntimeSettings,
    apiKey: String,
    taskKind: LLMTaskKind = .dictationRefine
  ) async throws -> String {
    guard settings.refinementMode != .localOnly else { throw SettingsError.localOnly }
    guard !apiKey.isEmpty else { throw LLMClientError.missingAPIKey }
    let endpoint = Self.endpoint(for: settings.llmBaseURL)
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    // A 5-minute dictation can exceed ~1000 characters; the user-configured
    // timeout stays the floor, a length-aware budget prevents premature fallback.
    request.timeoutInterval = Self.effectiveTimeout(
      configured: settings.llmTimeout, textLength: text.count
    )
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

    request.httpBody = try JSONEncoder().encode(
      RequestBody(
        model: settings.llmModel,
        messages: [
          Message(
            role: "system",
            content: taskKind.systemPrompt(base: settings.prompt, dictionaryHint: settings.dictionaryHint)
          ),
          Message(role: "user", content: text),
        ]
      ))

    try Task.checkCancellation()
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw LLMClientError.badResponse((response as? HTTPURLResponse)?.statusCode)
    }
    let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
    guard
      let output = decoded.choices.first?.message.content?
        .trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty
    else {
      throw LLMClientError.emptyResponse
    }
    return output
  }
}

enum LLMClientError: LocalizedError {
  case missingAPIKey
  case badResponse(Int?)
  case emptyResponse

  var errorDescription: String? {
    switch self {
    case .missingAPIKey: "No LLM API key is configured."
    case .badResponse(let status):
      if let status {
        "HTTP \(status) — \(HTTPURLResponse.localizedString(forStatusCode: status))"
      } else {
        "Invalid LLM response."
      }
    case .emptyResponse: "The LLM endpoint returned no text."
    }
  }
}
