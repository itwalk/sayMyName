import AppKit
import AVFAudio
import Carbon
import XCTest

final class PhaseZeroTests: XCTestCase {
  @MainActor
  func testLatePermissionCannotTakeNewSession() async {
    var requests: [CheckedContinuation<Bool, Never>] = []
    let recorder = AudioRecorder {
      await withCheckedContinuation { requests.append($0) }
    }
    for id in 1...100 {
      let first = Task { try await recorder.startRecording(session: UInt64(id)) }
      while requests.isEmpty { await Task.yield() }
      recorder.cancel(session: UInt64(id))
      let next = Task { try await recorder.startRecording(session: 101) }
      while requests.count < 2 { await Task.yield() }
      requests.removeFirst().resume(returning: true)
      do { try await first.value; XCTFail("Stale session started") }
      catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertEqual(recorder.owner, 101)
      requests.removeFirst().resume(returning: false)
      _ = await next.result
      XCTAssertNil(recorder.owner)
    }
  }

  func testResamplingAndTail() async throws {
    for rate in [44100, 48000] {
      let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2))
      let stream = try AudioPipeline(format: format)
      let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
      block.frameLength = UInt32(rate / 10)
      let channels = try XCTUnwrap(block.floatChannelData)
      for index in 0..<10 {
        for frame in 0..<Int(block.frameLength) {
          channels[0][frame] = index == 9 && frame >= Int(block.frameLength) - 200 ? 0.5 : 0
          channels[1][frame] = 0
        }
        stream.submit(block)
      }
      let clip = try await stream.finish()
      XCTAssertEqual(clip.samples.count, 16000, accuracy: 2)
      XCTAssertTrue(clip.samples.prefix(15000).allSatisfy { abs($0) < 0.001 })
      XCTAssertGreaterThan(clip.samples.suffix(80).max() ?? 0, 0.1)
    }
  }

  func testOverflowFailsExplicitly() async throws {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let stream = try AudioPipeline(format: format)
    let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9000))
    block.frameLength = 9000
    stream.submit(block)
    do { _ = try await stream.finish(); XCTFail("Overflow ignored") }
    catch { XCTAssertEqual(error as? AudioRecorderError, .overflow) }
  }

  @MainActor
  func testPasteCancellationAndExternalCopy() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let injector = TextInjector(board: board)
    for externalCopy in [false, true] {
      board.clearContents()
      board.setString("original", forType: .string)
      let task = Task {
        try await injector.paste("draft", isCurrent: { true }) {
          XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
          if externalCopy {
            board.clearContents()
            board.setString("new", forType: .string)
          }
          withUnsafeCurrentTask { $0?.cancel() }
        }
      }
      _ = await task.result
      XCTAssertEqual(board.string(forType: .string), externalCopy ? "new" : "original")
    }
  }

  @MainActor
  func testFocusChangeAndEventFailure() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("original", forType: .string)
    let injector = TextInjector(board: board)
    for allowed in 0...2 {
      var checks = 0
      var events = 0
      do {
        try await injector.paste("draft", isCurrent: { checks += 1; return checks <= allowed }) {
          events += 1
          throw TextInjectorError.cannotCreateEvents
        }
        XCTFail("Paste should fail")
      } catch {
        XCTAssertEqual(events, allowed == 2 ? 1 : 0)
        XCTAssertEqual(board.string(forType: .string), "original")
      }
    }
  }
}

extension PhaseZeroTests {
  func testEndpointNormalization() throws {
    for path in ["/v1", "/v1/", "/v1/chat/completions", "/v1/chat/completions/"] {
      let url = try XCTUnwrap(URL(string: "https://example.invalid" + path))
      XCTAssertEqual(OpenAICompatibleLLMClient.endpoint(for: url).pathComponents,
                     ["/", "v1", "chat", "completions"])
    }
  }

  func testMeaningfulPrefixesSurviveCleanup() {
    for text in ["那个项目明天上线", "额度已经用完", "额外增加一个参数", "umbrella", "然后，我们回家"] {
      XCTAssertEqual(SmartRefinementPolicy.locallyClean(text), text)
      XCTAssertFalse(SmartRefinementPolicy.shouldUseCloud(for: text, mode: .localOnly))
    }
    XCTAssertEqual(SmartRefinementPolicy.locallyClean("嗯，开会"), "开会")
  }
}

extension PhaseZeroTests {
  func testDiscardDoesNotContaminateNextRecording() async throws {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
    block.frameLength = 2048
    let channel = try XCTUnwrap(block.floatChannelData)[0]
    for _ in 0..<20 {
      let previous = try AudioPipeline(format: format)
      channel.update(repeating: 0.75, count: 2048)
      previous.submit(block)
      previous.discard()
    }
    let next = try AudioPipeline(format: format)
    channel.update(repeating: 0, count: 2048)
    next.submit(block)
    let clip = try await next.finish()
    XCTAssertTrue(clip.samples.allSatisfy { abs($0) < 0.001 })
  }
}

extension PhaseZeroTests {
  @MainActor
  func testFailedWriteRestoresOriginal() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("original", forType: .string)
    let injector = TextInjector(board: board, writeItem: { _, _ in false })
    do {
      try await injector.paste("draft", isCurrent: { true }) { XCTFail("Unexpected dispatch") }
      XCTFail("Write failure ignored")
    } catch {
      XCTAssertEqual(error as? TextInjectorError, .cannotWritePasteboard)
      XCTAssertEqual(board.string(forType: .string), "original")
    }
  }

  @MainActor
  func testMemoryHistoryEvictsOldest() {
    let history = TranscriptHistoryStore()
    for i in 1...50 {
      history.remember(Self.makeRecord("\(i)"))
    }
    XCTAssertEqual(history.records.map(\.finalText), (31...50).reversed().map(String.init))
  }

  static func makeRecord(
    _ text: String, minutesAgo: Double = 0, status: InjectionStatus = .pending
  ) -> TranscriptRecord {
    TranscriptRecord(
      id: UUID(),
      createdAt: Date().addingTimeInterval(-minutesAgo * 60),
      finalText: text,
      rawText: text,
      route: "Local",
      targetAppName: "Finder",
      targetAppBundleID: "com.apple.finder",
      durationSeconds: 2.5,
      injectionStatus: status
    )
  }
}

// MARK: - Phase 2 history, dictionary, smart refinement

@MainActor
final class PhaseTwoTests: XCTestCase {
  private typealias Fixture = PhaseZeroTests

  func testHistoryPersistenceRoundTripAndRetention() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("history.json")
    let clock = { Date() }
    let persistence = JSONHistoryPersistence(url: url)

    let writer = TranscriptHistoryStore(
      persistence: persistence, persistenceEnabled: { true }, retention: { .twentyFourHours }, now: clock
    )
    let recent = writer.remember(Fixture.makeRecord("fresh", minutesAgo: 30))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    let staleID = writer.remember(Fixture.makeRecord("stale", minutesAgo: 3 * 24 * 60))
    writer.updateStatus(recent, to: .dispatched)
    writer.updateStatus(staleID, to: .failed)

    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
    let reader = TranscriptHistoryStore(
      persistence: persistence, persistenceEnabled: { true }, retention: { .twentyFourHours }, now: clock
    )
    reader.loadFromDiskIfEnabled()
    XCTAssertEqual(reader.records.map(\.finalText), ["fresh"], "Retention must purge stale records")
    XCTAssertEqual(reader.records.first?.injectionStatus, .dispatched)

    // Disabling persistence erases the stored file.
    reader.persistenceWasDisabled()
    XCTAssertNil(persistence.load())
    try FileManager.default.removeItem(at: directory)
  }

  func testHistoryClearAllAndCapacity() {
    let store = TranscriptHistoryStore()
    for index in 1...25 { store.remember(Fixture.makeRecord("t\(index)")) }
    XCTAssertEqual(store.records.count, TranscriptHistoryStore.capacity)
    store.clearAll()
    XCTAssertTrue(store.records.isEmpty)
  }

  func testAddTermValidationAndPersistence() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let url = directory.appendingPathComponent("dictionary.json")
    let store = PersonalDictionaryStore(url: url)
    XCTAssertEqual(store.addTerm("  "), .empty)
    XCTAssertEqual(store.addTerm("测试词"), .saveFailed)
    XCTAssertTrue(store.terms.isEmpty)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    XCTAssertEqual(store.addTerm(" 测试词 "), .added)
    XCTAssertEqual(store.addTerm("测试词"), .duplicate)
    XCTAssertEqual(store.addTerm("SayMyName"), .added)
    XCTAssertEqual(PersonalDictionaryStore(url: url).terms, ["SayMyName", "测试词"])
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
  }

  func testDictionaryLongestFirstNoCascade() {
    let store = PersonalDictionaryStore(url: nil)
    store.addRule(ReplacementRule(source: "外斯帕", target: "Whisper"))
    store.addRule(ReplacementRule(source: "外斯帕模型", target: "WhisperKit"))
    // Longer rule wins; the Whisper output is never re-matched by other rules.
    XCTAssertEqual(store.applyReplacements("用外斯帕模型转写"), "用WhisperKit转写")
    XCTAssertEqual(store.applyReplacements("外斯帕很准"), "Whisper很准")
  }

  func testDictionaryWholeWordAndCase() {
    let store = PersonalDictionaryStore(url: nil)
    store.addRule(ReplacementRule(source: "ai", target: "AI"))
    XCTAssertEqual(store.applyReplacements("main file"), "main file", "ai must not land inside main")
    XCTAssertEqual(store.applyReplacements("the ai model"), "the AI model")
    store.addRule(ReplacementRule(source: "chat gpt", target: "ChatGPT"))
    XCTAssertEqual(store.applyReplacements("问下CHAT GPT吧"), "问下ChatGPT吧")
  }

  func testDictionaryDisabledAndTerms() {
    let store = PersonalDictionaryStore(url: nil)
    store.addTerm("张伟")
    store.addTerm("WhisperKit")
    store.addTerm("Duplicate")
    store.addTerm("Duplicate")
    XCTAssertEqual(store.terms, ["Duplicate", "WhisperKit", "张伟"], "no duplicate terms")

    let rule = ReplacementRule(source: "外斯帕", target: "Whisper")
    store.addRule(rule)
    XCTAssertEqual(store.applyReplacements("外斯帕"), "Whisper")
    var disabled = rule
    disabled.isEnabled = false
    store.updateRule(disabled)
    XCTAssertEqual(store.applyReplacements("外斯帕"), "外斯帕", "disabled rules are skipped")

    // The LLM hint includes terms and enabled rules only.
    let hint = store.promptHint
    XCTAssertNotNil(hint)
    XCTAssertTrue(hint!.contains("WhisperKit"))
    XCTAssertFalse(hint!.contains("外斯帕"), "disabled rule stays out of the hint")
    store.updateRule(rule)
    XCTAssertTrue(store.promptHint!.contains("外斯帕 → Whisper"))

    store.removeTerm("Duplicate")
    store.removeRule(rule.id)
    store.clearAll()
    XCTAssertNil(store.promptHint)
  }

  func testDictionaryImportExportRoundTrip() throws {
    let store = PersonalDictionaryStore(url: nil)
    store.addTerm("张伟")
    store.addRule(ReplacementRule(source: "外斯帕", target: "Whisper"))
    let data = try XCTUnwrap(store.exportJSON())
    let restored = PersonalDictionaryStore(url: nil)
    try restored.importJSON(data)
    XCTAssertEqual(restored.terms, ["张伟"])
    XCTAssertEqual(restored.replacements.first?.target, "Whisper")
    XCTAssertEqual(restored.applyReplacements("外斯帕"), "Whisper")
  }

  func testSelfCorrectionTriggersCloudBypassingLength() {
    XCTAssertTrue(SmartRefinementPolicy.containsSelfCorrection("明天三点不对四点开会"))
    XCTAssertTrue(SmartRefinementPolicy.containsSelfCorrection("发给 bob wait 不对他叫 bill"))
    XCTAssertTrue(SmartRefinementPolicy.hasDuplicatePhrase("我们我们明天开会"))
    XCTAssertTrue(SmartRefinementPolicy.shouldUseCloud(for: "三点不对四点", mode: .smart))
    XCTAssertFalse(SmartRefinementPolicy.shouldUseCloud(for: "明天四点开会", mode: .smart))
    XCTAssertFalse(
      SmartRefinementPolicy.shouldUseCloud(for: "三点不对四点 https://a.com", mode: .smart),
      "code/URL guard wins"
    )
    XCTAssertFalse(SmartRefinementPolicy.shouldUseCloud(for: "三点不对四点", mode: .localOnly))
    XCTAssertTrue(SmartRefinementPolicy.shouldUseCloud(for: "ok", mode: .always))
  }

  func testLLMInputNormalizationKeepsWords() {
    XCTAssertEqual(
      SmartRefinementPolicy.forLLM("嗯 那个  明天\n 三点 不对 四点 开会"),
      "嗯 那个 明天 三点 不对 四点 开会",
      "forLLM collapses whitespace only; the LLM sees filler words"
    )
  }

  func testLocalOnlyTakesPrecedenceAndBlocksProbe() throws {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    let store = SettingsStore(defaults: defaults, dictionary: PersonalDictionaryStore())
    store.refinementMode = .localOnly
    XCTAssertEqual(try store.snapshot(refinementMode: .always).refinementMode, .localOnly)
    XCTAssertEqual(store.effectiveMode(.smart), .localOnly)
    XCTAssertThrowsError(try store.connectionTestSettings())
    store.refinementMode = .always
    XCTAssertEqual(store.effectiveMode(.localOnly), .localOnly)
    for base in ["http://example.com", "https://user@example.com", "https://example.com/?key=test", "https://example.com/#test"] {
      store.llmBaseURL = base
      XCTAssertThrowsError(try store.snapshot())
    }
    store.llmBaseURL = "http://127.0.0.1:11434/v1"
    XCTAssertFalse(store.keyMatchesEndpoint)
    store.bindSavedKey()
    XCTAssertTrue(store.keyMatchesEndpoint)
    store.llmBaseURL = "https://example.com"
    XCTAssertFalse(store.keyMatchesEndpoint)
    store.llmBaseURL = "http://127.0.0.1:11434/v1"
    XCTAssertNoThrow(try store.snapshot())
  }

  func testRuntimeSettingsCarriesDictionaryHint() throws {
    let defaults = UserDefaults(suiteName: "test.hint")!
    defaults.removePersistentDomain(forName: "test.hint")
    defaults.set("https://api.example.com", forKey: "settings.llmBaseURL")
    let dictionary = PersonalDictionaryStore()
    dictionary.addTerm("WhisperKit")
    let settings = SettingsStore(defaults: defaults, dictionary: dictionary)
    let runtime = try settings.snapshot()
    XCTAssertEqual(runtime.dictionaryHint?.contains("WhisperKit"), true)
    let probe = try settings.connectionTestSettings()
    XCTAssertNil(probe.dictionaryHint)
    XCTAssertEqual(probe.prompt, "Reply with OK.")
    dictionary.clearAll()
    let empty = try settings.snapshot()
    XCTAssertNil(empty.dictionaryHint)
  }
}

// MARK: - Phase 1 trigger state machine

final class PhaseOneTriggerTests: XCTestCase {
  private var effects: [DictationTriggerEffect] = []
  private var machine = DictationTriggerStateMachine(mode: .holdOrDoubleTapLock)

  private func send(_ input: DictationTriggerInput, at t: TimeInterval) -> [DictationTriggerEffect] {
    let produced = machine.send(input, at: t)
    effects += produced
    return produced
  }

  override func setUp() {
    super.setUp()
    effects = []
    machine = DictationTriggerStateMachine(mode: .holdOrDoubleTapLock)
  }

  func testHoldTalkShowsOverlayAndFinishes() {
    XCTAssertTrue(send(.shortcutDown, at: 0).contains(.startCapture))
    XCTAssertEqual(send(.tick, at: 0.10), [])
    XCTAssertEqual(send(.shortcutUp, at: 0.15), [.finish])
    XCTAssertFalse(effects.contains(.showOverlay), "HUD must stay hidden for a short hold under the delay")
    XCTAssertEqual(machine.phase, .idle)
  }

  func testShortTapThenDoubleTapLocks() {
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.08)
    XCTAssertTrue(send(.shortcutDown, at: 0.25).contains(.lock))
    XCTAssertTrue(send(.shortcutUp, at: 0.30).isEmpty, "Release while locked must not finish")
    XCTAssertTrue(send(.shortcutDown, at: 1.0).contains(.finish), "A press while locked finishes")
    XCTAssertEqual(machine.phase, .idle)
    XCTAssertEqual(send(.shortcutUp, at: 1.2), [])
  }

  func testDoubleTapWindowExpiryDiscardsSilently() {
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.08)
    XCTAssertTrue(send(.tick, at: 0.33).contains(.cancelSilently))
    XCTAssertEqual(machine.phase, .idle)
  }

  func testExpiredWindowPressRestartsCleanly() {
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.08)
    // Time decides: past the window the press starts a fresh recording (old audio dropped),
    // even if the tick has not fired yet.
    let produced = send(.shortcutDown, at: 0.5)
    XCTAssertTrue(produced.contains(.cancelSilently))
    XCTAssertTrue(produced.contains(.startCapture))
    XCTAssertEqual(machine.phase, .pendingHold)
    // A press inside the window still locks even when the tick is late.
    machine = DictationTriggerStateMachine(mode: .holdOrDoubleTapLock)
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.08)
    XCTAssertTrue(send(.shortcutDown, at: 0.319).contains(.lock))
  }

  func testChordGuardCancelsSilently() {
    _ = send(.shortcutDown, at: 0)
    _ = send(.tick, at: 0.2)
    XCTAssertTrue(send(.chord, at: 0.25).contains(.cancelSilently))
    XCTAssertEqual(machine.phase, .idle)
    // The next press starts a clean capture.
    XCTAssertTrue(send(.shortcutDown, at: 0.4).contains(.startCapture))
  }

  func testChordDuringHandsFreeKeepsRecording() {
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.08)
    _ = send(.shortcutDown, at: 0.25)
    XCTAssertEqual(send(.chord, at: 0.3), [], "Typing in the target app must not kill hands-free dictation")
    XCTAssertEqual(machine.phase, .locked)
    XCTAssertEqual(send(.shortcutUp, at: 0.4), [])
    XCTAssertTrue(send(.shortcutDown, at: 0.6).contains(.finish))
    XCTAssertEqual(machine.phase, .idle)
  }

  func testEscapeCancelsEveryCapturingPhase() {
    for (actions, phase) in [
      ([DictationTriggerInput.shortcutDown], DictationTriggerPhase.pendingHold),
    ] as [( [DictationTriggerInput], DictationTriggerPhase)] {
      machine = DictationTriggerStateMachine(mode: .holdOrDoubleTapLock)
      effects = []
      actions.forEach { _ = send($0, at: 0) }
      XCTAssertEqual(machine.phase, phase)
      XCTAssertTrue(send(.escape, at: 0.05).contains(.cancelSilently))
      XCTAssertEqual(machine.phase, .idle)
    }
    // Locked phase
    machine = DictationTriggerStateMachine(mode: .holdOrDoubleTapLock)
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.08)
    _ = send(.shortcutDown, at: 0.25)
    XCTAssertTrue(send(.escape, at: 0.3).contains(.cancelSilently))
    XCTAssertEqual(machine.phase, .idle)
  }

  func testRealignedHoldFinishesInsteadOfDropping() {
    _ = send(.shortcutDown, at: 0)
    XCTAssertEqual(send(.realign, at: 0.5), [.finish], "Uncertain key state must keep recorded audio")
    XCTAssertEqual(machine.phase, .idle)
  }

  func testToggleModeTapTap() {
    machine = DictationTriggerStateMachine(mode: .toggle)
    XCTAssertTrue(send(.shortcutDown, at: 0).contains(.startCapture))
    let up = send(.shortcutUp, at: 0.05)
    XCTAssertTrue(up.contains(.lock))
    XCTAssertTrue(up.contains(.showOverlay))
    XCTAssertTrue(send(.shortcutDown, at: 1.0).contains(.finish))
    XCTAssertEqual(machine.phase, .idle)
  }

  func testToggleModeChordKeepsRecording() {
    machine = DictationTriggerStateMachine(mode: .toggle)
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.05)
    XCTAssertEqual(send(.chord, at: 0.4), [], "Typing in the target app must not kill hands-free dictation")
    XCTAssertEqual(machine.phase, .locked)
    XCTAssertEqual(send(.shortcutUp, at: 0.5), [])
    XCTAssertTrue(send(.shortcutDown, at: 0.8).contains(.finish))
    XCTAssertEqual(machine.phase, .idle)
  }

  func testHoldOnlyIgnoresShortTaps() {
    machine = DictationTriggerStateMachine(mode: .holdOnly)
    _ = send(.shortcutDown, at: 0)
    XCTAssertTrue(send(.shortcutUp, at: 0.05).contains(.cancelSilently))
    _ = send(.shortcutDown, at: 0.5)
    XCTAssertEqual(send(.shortcutUp, at: 1.2), [.finish])
  }

  func testDoubleTapOnlyStartsOnSecondTapAndDisarmsLongHold() {
    machine = DictationTriggerStateMachine(mode: .doubleTapOnly)
    _ = send(.shortcutDown, at: 0)
    _ = send(.shortcutUp, at: 0.05)
    let lock = send(.shortcutDown, at: 0.2)
    _ = send(.shortcutUp, at: 0.25)
    XCTAssertTrue(lock.contains(.lock))
    XCTAssertTrue(lock.contains(.showOverlay))
    XCTAssertTrue(send(.shortcutDown, at: 1.0).contains(.finish))
    // Long hold without a second tap is disarmed silently.
    machine = DictationTriggerStateMachine(mode: .doubleTapOnly)
    effects = []
    _ = send(.shortcutDown, at: 0)
    XCTAssertTrue(send(.tick, at: 0.15).contains(.cancelSilently))
    _ = send(.shortcutUp, at: 0.4)
    XCTAssertTrue(effects.filter { $0 == .finish || $0 == .lock }.isEmpty)
  }

  func testModeSwitchAbortsRecordingSilently() {
    _ = send(.shortcutDown, at: 0)
    _ = send(.tick, at: 0.2)
    let produced = machine.setMode(.toggle)
    XCTAssertTrue(produced.contains(.cancelSilently))
    XCTAssertEqual(machine.phase, .idle)
  }

  func testDuplicatePressEdgesAreIgnored() {
    _ = send(.shortcutDown, at: 0)
    XCTAssertEqual(send(.shortcutDown, at: 0.02), [], "Key repeat must not restart capture")
    XCTAssertEqual(send(.shortcutUp, at: 0.5), [.finish])
    XCTAssertEqual(send(.shortcutUp, at: 0.6), [], "Duplicate release must be inert")
    XCTAssertEqual(machine.phase, .idle)
  }

  func testBoundary130ms() {
    // Released exactly at the overlay delay: still considered a tap, lockable.
    _ = send(.shortcutDown, at: 0)
    let up = send(.shortcutUp, at: 0.130)
    XCTAssertTrue(up.isEmpty, "Release at the boundary goes to the double-tap window")
    XCTAssertEqual(machine.phase, .pendingDoubleTap)
    // Released just after the delay: finishes.
    machine = DictationTriggerStateMachine(mode: .holdOrDoubleTapLock)
    _ = send(.shortcutDown, at: 0)
    XCTAssertEqual(send(.shortcutUp, at: 0.131), [.finish])
  }

  func testBoundary320msWindow() {
    for (gap, shouldLock) in [(0.319, true), (0.320, true), (0.321, false)] {
      machine = DictationTriggerStateMachine(mode: .holdOrDoubleTapLock)
      effects = []
      _ = send(.shortcutDown, at: 0)
      _ = send(.shortcutUp, at: 0.08)
      let second = send(.shortcutDown, at: gap)
      XCTAssertEqual(second.contains(.lock), shouldLock, "gap \(gap)")
    }
  }

  func testExactModifierMatching() {
    let right = CustomDictationShortcut.rightOption
    XCTAssertTrue(right.matchesModifierFlags(UInt64(NX_DEVICERALTKEYMASK)))
    XCTAssertFalse(
      right.matchesModifierFlags(UInt64(NX_DEVICERALTKEYMASK | NX_DEVICELCMDKEYMASK)),
      "Right Option + Cmd must not match Right Option alone"
    )
    XCTAssertFalse(right.matchesModifierFlags(UInt64(NX_DEVICELALTKEYMASK)))
    let fn = CustomDictationShortcut.fn
    XCTAssertTrue(fn.matchesModifierFlags(CustomDictationShortcut.fnMask))
    XCTAssertFalse(
      fn.matchesModifierFlags(CustomDictationShortcut.fnMask | UInt64(NX_DEVICERCTLKEYMASK))
    )
  }

  func testRecordingRules() {
    // Allowed: Option combos and standalone function keys.
    XCTAssertTrue(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_Space), modifiers: UInt32(optionKey)))
    XCTAssertTrue(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_ANSI_S), modifiers: UInt32(optionKey)))
    XCTAssertTrue(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_F5), modifiers: 0))
    XCTAssertTrue(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_F13), modifiers: 0))
    // Rejected: plain letters, shift-only, paste combos, modifiers alone (they use the tap path).
    XCTAssertFalse(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_ANSI_S), modifiers: 0))
    XCTAssertFalse(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_ANSI_S), modifiers: UInt32(shiftKey)))
    XCTAssertFalse(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_ANSI_V), modifiers: UInt32(cmdKey)))
    XCTAssertFalse(CustomDictationShortcut.isAllowedCarbonShortcut(keyCode: UInt16(kVK_ANSI_V), modifiers: UInt32(controlKey)))
  }

  func testMigrationPreservesStoredAndDefaultsFreshToRightOption() {
    let stored = CustomDictationShortcut.optionSpace
    let kept = ShortcutMigration.resolve(stored: stored, isFreshInstall: false)
    XCTAssertEqual(kept.shortcut, stored)
    let fresh = ShortcutMigration.resolve(stored: nil, isFreshInstall: true)
    XCTAssertEqual(fresh.shortcut, .rightOption)
    let legacy = ShortcutMigration.resolve(stored: nil, isFreshInstall: false)
    XCTAssertEqual(legacy.shortcut, .fn)
    XCTAssertEqual(legacy.triggerMode, .holdOrDoubleTapLock)
  }

  @MainActor
  func testSettingsStoreMigratesOnce() {
    let defaults = UserDefaults(suiteName: "test.migration")!
    defaults.removePersistentDomain(forName: "test.migration")
    // Existing install with a stored shortcut: untouched by the schema bump.
    if let data = try? JSONEncoder().encode(CustomDictationShortcut.optionSpace) {
      defaults.set(data, forKey: "settings.customShortcut")
    }
    let store = SettingsStore(defaults: defaults, isFreshInstall: { false })
    XCTAssertEqual(store.shortcut, .optionSpace)
    XCTAssertEqual(defaults.integer(forKey: "settings.shortcutSchema"), ShortcutMigration.schemaVersion)
    // Fresh install resolves to Right Option without any stored keys.
    defaults.removePersistentDomain(forName: "test.migration")
    let fresh = SettingsStore(defaults: defaults, isFreshInstall: { true })
    XCTAssertEqual(fresh.shortcut, .rightOption)
    XCTAssertEqual(fresh.triggerMode, .holdOrDoubleTapLock)
  }
}

// MARK: - Phase 3 long audio + app profiles

final class PhaseThreeTests: XCTestCase {
  private let rate = 16_000

  func testVADReceivesSingleWindowsWithPaddedTail() {
    let audio = (1...1030).map { Float($0) }
    var windows: [[Float]] = []
    SpeechSegmenter.feedWindows(audio) { windows.append($0) }
    XCTAssertEqual(windows.map(\.count), [512, 512, 512])
    let rebuilt = windows.flatMap { $0 }
    XCTAssertEqual(Array(rebuilt.prefix(audio.count)), audio)
    XCTAssertTrue(rebuilt.dropFirst(audio.count).allSatisfy { $0 == 0 })
    SpeechSegmenter.feedWindows([]) { _ in XCTFail("Empty input") }
  }

  func testLongDictationKeepsEverySampleWhenVADMissesSpeech() {
    for seconds in [26, 27, 33, 58, 61, 299, 300] {
      let total = seconds * rate
      for ranges in [[], [(total - 5120, 5120)], [(rate, 17 * rate), (20 * rate, rate)]] {
        let chunks = SpeechSegmenter.fullCoverageChunks(
          totalSamples: total, speechRanges: ranges, maxChunkSamples: 25 * rate, overlapSamples: 4800
        )
        XCTAssertEqual(chunks.first?.startSample, 0)
        XCTAssertEqual(chunks.last?.endSample, total)
        XCTAssertTrue(chunks.allSatisfy { $0.length <= 25 * rate && $0.length > rate })
        for (a, b) in zip(chunks, chunks.dropFirst()) {
          XCTAssertEqual(a.endSample - b.startSample, b.followsForcedSplit ? 4800 : 0)
        }
      }
    }
  }

  func testPauseIsUsedAsCutWithoutDroppingQuietAudio() {
    let chunks = SpeechSegmenter.fullCoverageChunks(
      totalSamples: 33 * rate, speechRanges: [(rate, 17 * rate), (20 * rate, rate)],
      maxChunkSamples: 25 * rate, overlapSamples: 4800
    )
    XCTAssertEqual(chunks.map(\.startSample), [0, 19 * rate])
    XCTAssertFalse(chunks[1].followsForcedSplit)
    XCTAssertEqual(TranscriptJoiner.join([("下午我们。", false), ("我们开会", true)]), "下午我们开会")
  }

  func testSegmenterPassesShortRangesThrough() {
    let chunks = SpeechSegmenter.decodeChunks(
      totalSamples: 20 * rate,
      speechRanges: [(start: 2 * rate, length: 10 * rate)],
      maxChunkSamples: 25 * rate,
      overlapSamples: 4800
    )
    XCTAssertEqual(chunks.count, 1)
    XCTAssertEqual(chunks[0].startSample, 2 * rate)
    XCTAssertEqual(chunks[0].length, 10 * rate)
    XCTAssertFalse(chunks[0].followsForcedSplit)
  }

  func testSegmenterForceSplitsLongSpeechWithOverlap() {
    // 60 s of continuous speech, chunk limit 25 s, overlap 0.3 s.
    let chunks = SpeechSegmenter.decodeChunks(
      totalSamples: 60 * rate,
      speechRanges: [(0, 60 * rate)],
      maxChunkSamples: 25 * rate,
      overlapSamples: 4800
    )
    XCTAssertGreaterThan(chunks.count, 1)
    for pair in zip(chunks, chunks.dropFirst()) {
      // Each continuation overlaps the previous tail by the shared window.
      XCTAssertEqual(pair.1.startSample, pair.0.startSample + 25 * rate - 4800)
      XCTAssertTrue(pair.1.followsForcedSplit)
    }
    XCTAssertFalse(chunks[0].followsForcedSplit)
    // Coverage is contiguous: no samples between the segment start and end are skipped.
    for pair in zip(chunks, chunks.dropFirst()) {
      XCTAssertLessThanOrEqual(pair.0.startSample + pair.0.length, pair.1.startSample + 4800)
    }
    let last = chunks.last!
    XCTAssertLessThanOrEqual(last.startSample + last.length, 60 * rate)
  }

  func testSegmenterBoundsAndMultipleRanges() {
    let chunks = SpeechSegmenter.decodeChunks(
      totalSamples: 20 * rate,
      speechRanges: [(0, 30 * rate), (12 * rate, 5 * rate)],
      maxChunkSamples: 25 * rate,
      overlapSamples: 4800
    )
    // First range is clamped to the buffer (30 s claimed, 20 s available) and
    // decodes as one piece; the second range passes through whole.
    XCTAssertEqual(chunks.first?.length, 20 * rate)
    XCTAssertTrue(chunks.contains(where: { $0.startSample == 12 * rate && $0.length == 5 * rate }))
  }

  func testJoinerDeduplicatesForcedSplitOverlap() {
    let parts: [(text: String, dedup: Bool)] = [
      ("今天下午三点我们在会议室开产品会", false),
      ("产品会讨论新版本排期", true),
    ]
    XCTAssertEqual(TranscriptJoiner.join(parts), "今天下午三点我们在会议室开产品会讨论新版本排期")
  }

  func testJoinerKeepsNaturalBoundariesAndLatin() {
    let natural: [(text: String, dedup: Bool)] = [("hello world", false), ("second part", false)]
    XCTAssertEqual(TranscriptJoiner.join(natural), "hello world second part")
    let english: [(text: String, dedup: Bool)] = [
      ("run the build script", false), ("build script now", true),
    ]
    XCTAssertEqual(TranscriptJoiner.join(english), "run the build script now")
  }

  func testLLMDynamicTimeout() {
    XCTAssertEqual(
      OpenAICompatibleLLMClient.effectiveTimeout(configured: 2.5, textLength: 40),
      4.0, accuracy: 0.001
    )
    // Long dictation (~1000 chars) gets a 28 s budget, capped at 30.
    XCTAssertEqual(
      OpenAICompatibleLLMClient.effectiveTimeout(configured: 2.5, textLength: 1000),
      28.0, accuracy: 0.001
    )
    XCTAssertEqual(
      OpenAICompatibleLLMClient.effectiveTimeout(configured: 2.5, textLength: 10_000),
      30.0, accuracy: 0.001
    )
    // The user's configured timeout stays the floor.
    XCTAssertEqual(
      OpenAICompatibleLLMClient.effectiveTimeout(configured: 30, textLength: 10),
      30.0, accuracy: 0.001
    )
  }

  @MainActor
  func testMaximumRecordingDurationDependsOnVAD() {
    XCTAssertEqual(
      DictationLimits.maximumRecordingDuration(engine: .senseVoice, vadInstalled: false), 60
    )
    XCTAssertEqual(
      DictationLimits.maximumRecordingDuration(engine: .senseVoice, vadInstalled: true), 300
    )
    XCTAssertEqual(
      DictationLimits.maximumRecordingDuration(engine: .whisperKit, vadInstalled: false), 300
    )
  }

  @MainActor
  func testStripTrailingPeriod() {
    XCTAssertEqual(SmartRefinementPolicy.strippedTrailingPeriod("好的。"), "好的")
    XCTAssertEqual(SmartRefinementPolicy.strippedTrailingPeriod("ok."), "ok")
    XCTAssertEqual(SmartRefinementPolicy.strippedTrailingPeriod(".."), "")
    XCTAssertEqual(SmartRefinementPolicy.strippedTrailingPeriod("这个方案行吗？"), "这个方案行吗？")
    XCTAssertEqual(SmartRefinementPolicy.strippedTrailingPeriod("等一下，我再想想"), "等一下，我再想想")
  }

  @MainActor
  func testAppProfileBindingAndLookup() {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let store = AppProfileStore(url: directory.appendingPathComponent("app-profiles.json"))
    XCTAssertNil(store.profile(for: "com.apple.Terminal"))

    store.bind(bundleIdentifier: "com.apple.Terminal", appName: "Terminal", templateID: "code")
    let profile = store.profile(for: "com.apple.Terminal")
    XCTAssertEqual(profile?.templateID, "code")
    XCTAssertEqual(profile?.promptOverride, AppProfileTemplate.code.prompt)
    XCTAssertEqual(profile?.refinementModeOverride, .smart)

    // Rebinding replaces, removing clears; persistence round-trips.
    store.bind(bundleIdentifier: "com.apple.Terminal", appName: "Terminal", templateID: "chat")
    XCTAssertEqual(store.profile(for: "com.apple.Terminal")?.stripTrailingPeriod, true)
    XCTAssertTrue(store.profiles.count == 1)
    let reloaded = AppProfileStore(url: directory.appendingPathComponent("app-profiles.json"))
    XCTAssertEqual(reloaded.profile(for: "com.apple.Terminal")?.templateID, "chat")
    reloaded.remove(bundleIdentifier: "com.apple.Terminal")
    XCTAssertNil(reloaded.profile(for: "com.apple.Terminal"))
    try? FileManager.default.removeItem(at: directory)
  }

  @MainActor
  func testSnapshotHonorsProfileOverrides() throws {
    let defaults = UserDefaults(suiteName: "test.profile")!
    defaults.removePersistentDomain(forName: "test.profile")
    defaults.set("https://api.example.com", forKey: "settings.llmBaseURL")
    let settings = SettingsStore(defaults: defaults)
    let overridden = try settings.snapshot(
      prompt: "profile prompt", refinementMode: .always
    )
    XCTAssertEqual(overridden.prompt, "profile prompt")
    XCTAssertEqual(overridden.refinementMode, .always)
    let global = try settings.snapshot()
    XCTAssertEqual(global.refinementMode, .smart)
    XCTAssertNotEqual(global.prompt, "profile prompt")
  }

  @MainActor
  func testTemplateCatalog() {
    XCTAssertEqual(AppProfileTemplate.all.count, 4)
    XCTAssertEqual(AppProfileTemplate.template(withID: "chat").stripTrailingPeriod, true)
    XCTAssertEqual(AppProfileTemplate.template(withID: "code").refinementMode, .smart)
    XCTAssertNil(AppProfileTemplate.general.prompt)
    XCTAssertNil(AppProfileTemplate.general.refinementModeOverrideHelper)
  }
}

extension AppProfileTemplate {
  /// Test helper naming the "no override" nature of the general template.
  var refinementModeOverrideHelper: CloudRefinementMode? { refinementMode }
}

// MARK: - Phase 4 LLM task kinds, translation, selection rewrite

@MainActor
final class PhaseFourTests: XCTestCase {
  func testRewriteRecordingKeepsOriginalSelectionAfterCaptureEnds() throws {
    let original = SelectionSnapshot(
      processIdentifier: 42, bundleIdentifier: nil, applicationName: nil,
      windowTitle: nil, selectedText: "第一行\n  第二行", rangeLength: nil
    )
    var capture: RecordingSession? = RecordingSession(id: 1, selection: original)
    let processing = try XCTUnwrap(capture)
    capture = RecordingSession(id: 2, selection: nil)
    XCTAssertEqual(processing.mode, .rewrite)
    XCTAssertEqual(processing.selection, original)
    let input = try XCTUnwrap(processing.selection).rewriteInput(instruction: "改得更随和")
    XCTAssertEqual(input.text, original.selectedText)
    XCTAssertEqual(input.task, .rewriteSelection(instruction: "改得更随和"))
    XCTAssertEqual(capture?.mode, .dictation)
    XCTAssertNil(capture?.selection)
  }

  func testTaskKindPromptComposition() {
    let base = "You are a voice-input text post-processor."
    let hint = "Preferred terminology: WhisperKit"

    let dictation = LLMTaskKind.dictationRefine.systemPrompt(base: base, dictionaryHint: hint)
    XCTAssertTrue(dictation.contains(base))
    XCTAssertTrue(dictation.contains("Never translate"))
    XCTAssertTrue(dictation.contains("WhisperKit"))

    let rewrite = LLMTaskKind.rewriteSelection(
      instruction: "make this more formal"
    ).systemPrompt(base: base, dictionaryHint: hint)
    XCTAssertTrue(rewrite.contains("make this more formal"))
    XCTAssertFalse(rewrite.contains("Never translate"), "rewrite may cross languages")
    XCTAssertTrue(rewrite.contains("WhisperKit"), "terms still guide rewriting")

    let translate = LLMTaskKind.translate(
      targetLanguage: "Japanese"
    ).systemPrompt(base: base, dictionaryHint: hint)
    XCTAssertTrue(translate.contains("Japanese"))
    XCTAssertFalse(translate.contains(base), "dictation prompt must not leak into translation")
    XCTAssertFalse(translate.contains("Never translate"))
  }

  func testGuardrailScope() {
    XCTAssertTrue(LLMTaskKind.dictationRefine.appliesLanguageGuardrail)
    XCTAssertTrue(LLMTaskKind.dictationRefine.forcesSimplifiedChineseOutput)
    XCTAssertFalse(LLMTaskKind.translate(targetLanguage: "English").appliesLanguageGuardrail)
    XCTAssertFalse(LLMTaskKind.translate(targetLanguage: "English").forcesSimplifiedChineseOutput)
    XCTAssertFalse(LLMTaskKind.rewriteSelection(instruction: "x").forcesSimplifiedChineseOutput)
  }

  func testTranslationTargets() {
    XCTAssertEqual(TranslationTarget.allCases.count, 5)
    XCTAssertEqual(TranslationTarget.english.promptLanguage, "English")
    XCTAssertEqual(TranslationTarget.japanese.promptLanguage, "Japanese")
    XCTAssertEqual(TranslationTarget.chinese.promptLanguage, "Simplified Chinese")
    XCTAssertEqual(TranslationTarget.german.promptLanguage, "German")
    XCTAssertEqual(TranslationTarget.off.promptLanguage, "")
  }

  func testSelectionSnapshotVerification() {
    let original = SelectionSnapshot(
      processIdentifier: 42,
      bundleIdentifier: "com.apple.Notes",
      applicationName: "Notes",
      windowTitle: "Meeting notes",
      selectedText: "draft paragraph",
      rangeLength: 15
    )
    XCTAssertTrue(original.isStillValid(current: original))
    XCTAssertTrue(
      original.isStillValid(
        current: SelectionSnapshot(
          processIdentifier: 42, bundleIdentifier: "com.apple.Notes",
          applicationName: "Notes", windowTitle: "Meeting notes",
          selectedText: "draft paragraph", rangeLength: 15
        )
      )
    )
    // Different process, app, window, text, or range length invalidates.
    func with(_ mutate: (inout SelectionSnapshot) -> Void) -> SelectionSnapshot {
      var copy = original
      mutate(&copy)
      return copy
    }
    XCTAssertFalse(original.isStillValid(current: with { $0.processIdentifier = 43 }))
    XCTAssertFalse(original.isStillValid(current: with { $0.bundleIdentifier = "com.other" }))
    XCTAssertFalse(original.isStillValid(current: with { $0.windowTitle = "Other window" }))
    XCTAssertFalse(original.isStillValid(current: with { $0.selectedText = "changed text" }))
    XCTAssertFalse(original.isStillValid(current: with { $0.rangeLength = 12 }))
    XCTAssertFalse(original.isStillValid(current: nil), "unreadable selection blocks dispatch")
  }

  func testTranslationAndRewriteSettingsPersist() {
    let defaults = UserDefaults(suiteName: "test.phase4")!
    defaults.removePersistentDomain(forName: "test.phase4")
    let settings = SettingsStore(defaults: defaults)
    XCTAssertEqual(settings.translationTarget, .off)
    XCTAssertNil(settings.rewriteShortcut)
    XCTAssertFalse(settings.rewriteConsentGranted)
    XCTAssertEqual(settings.rewriteLabel, "Off")

    settings.translationTarget = .japanese
    settings.rewriteConsentGranted = true
    settings.rewriteShortcut = .rightOption
    XCTAssertEqual(settings.rewriteLabel, "Right Option")

    let reloaded = SettingsStore(defaults: defaults)
    XCTAssertEqual(reloaded.translationTarget, .japanese)
    XCTAssertTrue(reloaded.rewriteConsentGranted)
    XCTAssertEqual(reloaded.rewriteShortcut, .rightOption)
  }
}

@MainActor
final class SetupTests: XCTestCase {
  func testNewInstallStaysLocalAndResumesUntilFinished() {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    let first = SettingsStore(defaults: defaults, dictionary: PersonalDictionaryStore())
    XCTAssertTrue(first.setupPending)
    XCTAssertEqual(first.refinementMode, .localOnly)
    XCTAssertEqual(first.shortcut, .rightOption)
    XCTAssertEqual(first.speechPackage, .senseVoice)
    let resumed = SettingsStore(defaults: defaults)
    XCTAssertTrue(resumed.setupPending)
    resumed.completeSetup()
    XCTAssertFalse(SettingsStore(defaults: defaults).setupPending)
  }

  func testUpgradePreservesExistingChoices() {
    let name = UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("always", forKey: "settings.refinementMode")
    defaults.set("whisperKit", forKey: "settings.localEngine")
    defaults.set("small", forKey: "settings.modelName")
    let store = SettingsStore(defaults: defaults)
    XCTAssertFalse(store.setupPending)
    XCTAssertEqual(store.refinementMode, .always)
    XCTAssertEqual(store.speechPackage, .whisper("small"))
    defaults.set("../../outside", forKey: "settings.modelName")
    XCTAssertEqual(SettingsStore(defaults: defaults).modelName, "base")
  }

  func testInstallerExtractsSelectedMemberAndRejectsTampering() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
    let src = dir.appending(path: ModelInstaller.archive)
    try fm.createDirectory(at: src, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    try Data("abc".utf8).write(to: src.appending(path: "tokens.txt"))
    try Data().write(to: src.appending(path: "other.txt"))
    let archive = dir.appending(path: "fixture.tar.bz2")
    let tar = Process()
    tar.executableURL = URL(filePath: "/usr/bin/tar")
    tar.arguments = ["-cjf", archive.path, "-C", dir.path, ModelInstaller.archive]
    try tar.run()
    tar.waitUntilExit()
    XCTAssertEqual(tar.terminationStatus, 0)
    try ModelInstaller.extract("tokens.txt", from: archive, into: dir)
    let dest = dir.appending(path: "tokens.txt")
    XCTAssertFalse(fm.fileExists(atPath: dir.appending(path: "other.txt").path))
    let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    try ModelInstaller.verify(dest, expected: expected)
    try Data("modified".utf8).write(to: dest)
    XCTAssertThrowsError(try ModelInstaller.verify(dest, expected: expected))
    XCTAssertThrowsError(try ModelInstaller.extract("missing", from: archive, into: dir))
  }

  nonisolated func testLongRecordingKeepsSamplesAfterMinuteOne() async throws {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let duration = DictationLimits.maximumRecordingDuration(engine: .senseVoice, vadInstalled: true)
    let stream = try AudioPipeline(format: format, capacity: 260, limit: Int(duration * 16_000))
    let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4000))
    block.frameLength = 4000
    let channel = try XCTUnwrap(block.floatChannelData)[0]
    for i in 0..<244 {
      channel.update(repeating: i < 240 ? 0 : 0.25, count: 4000)
      stream.submit(block)
    }
    let clip = try await stream.finish()
    XCTAssertEqual(clip.samples.count, 61 * 16_000, accuracy: 2)
    XCTAssertGreaterThan(clip.samples.last ?? 0, 0.1)
  }
}
