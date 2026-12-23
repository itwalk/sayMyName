import AppKit
import Combine
import Foundation
import OSLog

private let dictationLogger = Logger(
  subsystem: "com.saymyname.mac",
  category: "DictationState"
)

@MainActor
final class DictationCoordinator: ObservableObject {
  @Published private(set) var state: DictationState = .idle {
    didSet {
      dictationLogger.debug("State icon: \(self.state.symbolName, privacy: .public)")
    }
  }
  /// True while hands-free recording (locked / toggle) ignores shortcut release.
  @Published private(set) var isLockedRecording = false
  /// Recording HUD timer: when the current capture started and its ceiling.
  @Published private(set) var recordingStartedAt: Date?
  @Published private(set) var maxRecordingDuration: TimeInterval = 60
  /// ASR decoding progress (0…1); nil while unknown or done.
  @Published private(set) var transcriptionProgress: Double?
  /// What the current pipeline run is for (dictation / translate / rewrite).
  @Published private(set) var mode: DictationMode = .dictation
  let history = TranscriptHistoryStore(
    persistence: JSONHistoryPersistence(),
    persistenceEnabled: { SettingsStore.shared.persistHistory },
    retention: { SettingsStore.shared.historyRetention }
  )
  @Published private(set) var lastProcessingRoute: ProcessingRoute = .none
  @Published private(set) var hasMicrophonePermission = false
  @Published private(set) var hasInputMonitoringPermission = false
  @Published private(set) var hasAccessibilityPermission = false

  let recorder = AudioRecorder()
  @Published private(set) var trialText = ""
  private(set) var setupOpen = false
  private var tryingSpeech = false

  var canManageModels: Bool {
    guard capture == nil, trigger.phase == .idle else { return false }
    if case .failed = state { return true }
    return state == .idle
  }

  func unloadModels() {
    modelUnloadTask?.cancel()
    senseVoiceRecognizer.unload()
    whisperRecognizer.unload()
  }

  func setSetup(open: Bool, trial: Bool = false) {
    if tryingSpeech { cancelCurrentRecording() }
    setupOpen = open
    tryingSpeech = open && trial
    trialText = ""
  }

  func toggleTrial() {
    guard tryingSpeech else { return }
    if capture != nil {
      trigger.reset()
      finishCapture()
    } else if canManageModels {
      beginCapture()
    }
  }

  private let settings = SettingsStore.shared
  private let hotKey = DictationHotKeyManager()
  private let whisperRecognizer: SpeechRecognizing = WhisperKitASREngine()
  private let senseVoiceRecognizer: SpeechRecognizing = SenseVoiceASREngine()
  private let llmClient = OpenAICompatibleLLMClient()
  private let injector = TextInjector()
  private let dictionary = PersonalDictionaryStore.shared
  private let appProfiles = AppProfileStore.shared
  private let selectionReader = SelectionReader()
  private let rewriteHotKey = DictationHotKeyManager()
  private let keychain = KeychainStore()
  private var activeSessionID: UInt64 = 0
  private var startTask: Task<Void, Never>?
  private var processingTask: Task<Void, Never>?
  private var modelUnloadTask: Task<Void, Never>?
  private var targetApplication: NSRunningApplication?
  /// Non-nil while the recorder owns audio for the current session (HUD may still be hidden).
  private var capture: RecordingSession?
  private var captureSessionID: UInt64? { capture?.id }
  private var isStartingRecording = false
  private var finishRequested = false
  var isEditingShortcut = false
  private var maximumRecordingTask: Task<Void, Never>?
  private var trigger: DictationTriggerStateMachine
  private var triggerTickTask: Task<Void, Never>?
  private var cancellables = Set<AnyCancellable>()

  init() {
    trigger = DictationTriggerStateMachine(mode: settings.triggerMode)
    recorder.onFailure = { [weak self] id, error in
      guard let self, self.activeSessionID == id else { return }
      self.cancelCurrentRecording()
      self.state = .failed(error.localizedDescription)
    }
    hotKey.onEvent = { [weak self] event in self?.handleHotKeyEvent(event) }
    settings.$triggerMode
      .removeDuplicates()
      .sink { [weak self] mode in
        guard let self, mode != self.trigger.mode else { return }
        self.apply(self.trigger.setMode(mode))
      }
      .store(in: &cancellables)
    settings.$persistHistory
      .removeDuplicates()
      .sink { [weak self] enabled in
        guard let self, !enabled else { return }
        self.history.persistenceWasDisabled()
      }
      .store(in: &cancellables)
    rewriteHotKey.onEvent = { [weak self] event in self?.handleRewriteHotKeyEvent(event) }
    settings.$rewriteShortcut
      .removeDuplicates()
      .sink { [weak self] _ in
        self?.restartRewriteHotKeyIfNeeded()
      }
      .store(in: &cancellables)
  }

  func startRewriteHotKeyIfNeeded() {
    restartRewriteHotKeyIfNeeded()
  }

  private func restartRewriteHotKeyIfNeeded() {
    guard let shortcut = settings.rewriteShortcut else {
      rewriteHotKey.stop()
      return
    }
    do {
      try rewriteHotKey.start(shortcut)
      dictationLogger.notice(
        "Rewrite hotkey active: \(shortcut.label, privacy: .public) tap=\(shortcut.requiresInputMonitoring)"
      )
    } catch {
      dictationLogger.error(
        "Rewrite hotkey unavailable: \(error.localizedDescription, privacy: .private)"
      )
    }
  }

  // MARK: - Selection rewrite

  private func handleRewriteHotKeyEvent(_ event: DictationHotKeyEvent) {
    dictationLogger.notice("Rewrite key event: \(event, privacy: .public)")
    guard !setupOpen, !isEditingShortcut, ModelDownloads.shared.active == nil else { return }
    switch event {
    case .shortcutDown: rewritePressed()
    case .shortcutUp: rewriteReleased()
    case .chord:
      // Foreign keys pressed WHILE HOLDING the instruction cancel it. The same
      // edges after release (the combo's own modifier lifts) are inert.
      if captureSessionID != nil {
        rewriteCancelled()
      }
    case .escape: rewriteCancelled()
    case .realign: break
    }
  }

  private func rewritePressed() {
    dictationLogger.notice(
      "Rewrite pressed: modeOK=\(self.mode == .dictation) idle=\(self.state == .idle) capturing=\(self.captureSessionID != nil)"
    )
    if case .failed = state { state = .idle }
    guard mode == .dictation, state == .idle, captureSessionID == nil else { return }
    guard settings.rewriteConsentGranted else {
      state = .failed("Allow selection rewrite in Settings first — it sends the selected text to your LLM endpoint.")
      return
    }
    guard settings.refinementMode != .localOnly else {
      state = .failed("Selection rewrite needs an LLM. Local-only mode cannot rewrite.")
      return
    }
    let selection: SelectionSnapshot
    do {
      selection = try selectionReader.captureSelection()
      dictationLogger.notice(
        "Rewrite selection captured: \(selection.selectedText.count) chars"
      )
    } catch {
      dictationLogger.error("Rewrite selection failed: \(error.localizedDescription, privacy: .private)")
      state = .failed(error.localizedDescription)
      return
    }
    beginCapture(rewriting: selection)
    let id = activeSessionID
    // Carbon-registered rewrite shortcuts have no event tap, so Esc must be
    // captured separately while the instruction is being held.
    rewriteHotKey.setEscapeCapture(true)
    // The rewrite path bypasses the trigger state machine, so schedule the same
    // 130 ms anti-flash HUD delay manually.
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(DictationTriggerTiming.overlayDelay))
      guard let self, self.mode == .rewrite, self.captureSessionID == id else { return }
      self.showOverlayIfCapturing()
    }
  }

  private func rewriteReleased() {
    dictationLogger.notice(
      "Rewrite released: modeOK=\(self.mode == .rewrite) capturing=\(self.captureSessionID != nil)"
    )
    guard mode == .rewrite, captureSessionID != nil else { return }
    finishCapture()
  }

  private func rewriteCancelled() {
    guard mode == .rewrite else { return }
    teardownSession()
  }

  /// Translation runs only when an LLM is actually usable; otherwise the
  /// dictation behaves normally instead of failing.
  private func willTranslateThisRun() -> DictationMode {
    guard settings.translationTarget != .off else { return .dictation }
    guard settings.refinementMode != .localOnly else { return .dictation }
    guard settings.keyMatchesEndpoint, let apiKey = try? keychain.readAPIKey(), !apiKey.isEmpty else { return .dictation }
    guard (try? settings.snapshot()) != nil else { return .dictation }
    return .translate
  }

  /// Transcribes the spoken rewrite instruction and sends it with the captured
  /// selection to the LLM.
  private func runRewriteInstruction(clip: AudioClip, sessionID id: UInt64, selection: SelectionSnapshot) async throws {
    let engine = settings.localEngine
    let runtime = try settings.snapshot()
    let profile = appProfiles.profile(for: selection.bundleIdentifier)
    guard settings.effectiveMode(profile?.refinementModeOverride) != .localOnly,
      settings.rewriteConsentGranted else { throw SettingsError.localOnly }
    let recognizer = recognizer(for: engine)
    transcriptionProgress = 0
    let instruction = try await recognizer.transcribe(
      clip,
      modelName: settings.modelName,
      onProgress: { [weak self] fraction in
        Task { @MainActor in
          self?.transcriptionProgress = fraction
        }
      }
    )
    transcriptionProgress = nil
    guard id == activeSessionID, !Task.isCancelled else { return }
    scheduleModelUnload(recognizer)
    guard settings.rewriteConsentGranted,
      settings.effectiveMode(appProfiles.profile(for: selection.bundleIdentifier)?.refinementModeOverride) != .localOnly,
      runtime.llmBaseURL.absoluteString == settings.llmBaseURL
    else { throw SettingsError.localOnly }
    guard settings.keyMatchesEndpoint, let apiKey = try? keychain.readAPIKey(), !apiKey.isEmpty else {
      throw LLMClientError.missingAPIKey
    }
    state = .refining
    let input = selection.rewriteInput(instruction: instruction)
    let rewritten = try await llmClient.refine(
      text: input.text,
      settings: runtime,
      apiKey: apiKey,
      taskKind: input.task
    )
    dictationLogger.notice("Rewrite LLM done: \(rewritten.count) chars")
    dictationLogger.notice(
      "Rewrite dispatching: sessionOK=\(id == self.activeSessionID) cancelled=\(Task.isCancelled)"
    )
    guard id == activeSessionID, !Task.isCancelled else { return }
    await dispatchRewrite(rewritten, engine: engine, selection: selection, sessionID: id)
  }

  /// Final verification + injection or preview fallback for a rewrite.
  private func dispatchRewrite(
    _ rewritten: String, engine: LocalASREngineKind, selection: SelectionSnapshot, sessionID id: UInt64
  ) async {
    let recordID = history.remember(
      TranscriptRecord(
        id: UUID(),
        createdAt: Date(),
        finalText: rewritten,
        rawText: selection.selectedText,
        route: ProcessingRoute.rewritten(engine).label,
        targetAppName: selection.applicationName,
        targetAppBundleID: selection.bundleIdentifier,
        durationSeconds: 0,
        injectionStatus: .pending
      )
    )
    let target = NSRunningApplication(processIdentifier: selection.processIdentifier)
    let verified = target != nil
      && selectionReader.verify(selection)
      && target?.bundleIdentifier == selection.bundleIdentifier
      && target?.isActive == true
    dictationLogger.notice("Rewrite verify: \(verified)")
    guard verified, let target else {
      // The user's context moved: never overwrite the selection. Copy the
      // result so nothing is lost; the record stays available in history.
      let board = NSPasteboard.general
      board.clearContents()
      board.setString(rewritten, forType: .string)
      history.updateStatus(recordID, to: .failed)
      mode = .dictation
      state = .failed("Selection changed — the rewrite was copied to the clipboard instead of pasting.")
      return
    }
    state = .injecting
    do {
      try await injector.inject(rewritten, into: target)
      history.updateStatus(recordID, to: .dispatched)
      guard id == activeSessionID else { return }
      mode = .dictation
      state = .idle
    } catch {
      history.updateStatus(recordID, to: error is CancellationError ? .cancelled : .failed)
      guard id == activeSessionID else { return }
      mode = .dictation
      if !(error is CancellationError) {
        state = .failed(error.localizedDescription)
      } else {
        state = .idle
      }
    }
  }

  func start() {
    refreshPermissions()
    history.loadFromDiskIfEnabled()
    restartRewriteHotKeyIfNeeded()
    do {
      try hotKey.start(settings.shortcut)
      if case .failed = state {
        state = .idle
      }
    } catch {
      state = .failed(error.localizedDescription)
    }
  }

  func setShortcut(_ shortcut: CustomDictationShortcut) throws {
    guard trigger.phase == .idle, captureSessionID == nil else {
      throw ShortcutChangeError.recordingInProgress
    }
    try hotKey.start(shortcut)
    settings.shortcut = shortcut
    if case .failed = state { state = .idle }
  }

  func setTriggerMode(_ mode: DictationTriggerMode) {
    settings.triggerMode = mode
  }

  func setRewriteShortcut(_ shortcut: CustomDictationShortcut?) throws {
    guard state == .idle, captureSessionID == nil else {
      throw ShortcutChangeError.recordingInProgress
    }
    if let shortcut, shortcut.isPasteShortcut {
      throw FnHotKeyError.reservedPasteShortcut
    }
    settings.rewriteShortcut = shortcut
    restartRewriteHotKeyIfNeeded()
  }

  /// Aborts whatever is in flight (capture, transcription, paste) without any UI.
  func cancelCurrentRecording() {
    trigger.reset()
    teardownSession()
  }

  /// Overlay button: finish a hands-free recording.
  func finishLockedRecording() {
    guard captureSessionID != nil else { return }
    trigger.reset()
    finishCapture()
  }

  private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

  // MARK: - Trigger state machine

  private func handleHotKeyEvent(_ event: DictationHotKeyEvent) {
    guard !isEditingShortcut, ModelDownloads.shared.active == nil,
      !setupOpen || tryingSpeech else { return }
    // An extra press after finishing a locked recording must not tear down
    // the pending transcript or paste.
    switch state {
    case .transcribing, .refining, .injecting: return
    case .idle, .recording, .failed: break
    }
    if mode == .rewrite {
      // A rewrite session is live. Edges arriving from the dictation manager
      // are noise — the rewrite combo's own modifier releases look like chords
      // here, and both taps see the same physical event that started the
      // rewrite. Cancellation is owned by the rewrite manager itself.
      return
    }
    let input: DictationTriggerInput
    switch event {
    case .shortcutDown: input = .shortcutDown
    case .shortcutUp: input = .shortcutUp
    case .chord: input = .chord
    case .escape: input = .escape
    case .realign: input = .realign
    }
    handleTriggerInput(input)
  }

  private func handleTriggerInput(_ input: DictationTriggerInput) {
    apply(trigger.send(input, at: now()))
    scheduleTriggerTick()
  }

  private func apply(_ effects: [DictationTriggerEffect]) {
    for effect in effects {
      switch effect {
      case .startCapture: beginCapture()
      case .showOverlay: showOverlayIfCapturing()
      case .lock:
        isLockedRecording = true
        showOverlayIfCapturing()
      case .finish: finishCapture()
      case .cancelSilently: teardownSession()
      }
    }
    updateEscapeCapture()
  }

  private func scheduleTriggerTick() {
    triggerTickTask?.cancel()
    guard let deadline = trigger.deadline else { return }
    let delay = max(0, deadline - now())
    triggerTickTask = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, let self, self.trigger.deadline == deadline else { return }
        self.handleTriggerInput(.tick)
      } catch {
        // A newer deadline or state change superseded this tick.
      }
    }
  }

  private func updateEscapeCapture() {
    hotKey.setEscapeCapture(trigger.phase.isCapturing)
  }

  // MARK: - Capture

  private func beginCapture(rewriting selection: SelectionSnapshot? = nil) {
    teardownSession()
    if tryingSpeech { trialText = "" }
    let id = activeSessionID
    let session = RecordingSession(id: id, selection: selection)
    capture = session
    mode = session.mode
    isStartingRecording = true
    maxRecordingDuration = DictationLimits.maximumRecordingDuration(
      engine: settings.localEngine,
      vadInstalled: SenseVoiceModelLocator.isVADInstalled
    )
    recordingStartedAt = Date()
    if !tryingSpeech, let frontmost = NSWorkspace.shared.frontmostApplication,
      frontmost.bundleIdentifier != Bundle.main.bundleIdentifier {
      targetApplication = frontmost
    }
    modelUnloadTask?.cancel()
    startTask = Task { [weak self] in
      guard let self, id == activeSessionID else { return }
      do {
        try await recorder.startRecording(session: id, maximumDuration: maxRecordingDuration)
        dictationLogger.notice("Capture started: session=\(id)")
        guard id == activeSessionID, captureSessionID == id, !Task.isCancelled else { return }
        isStartingRecording = false
        scheduleMaximumRecordingStop(id)
        if tryingSpeech || trigger.phase.wantsOverlay { state = .recording }
        if finishRequested {
          finishRequested = false
          finishCapture()
        }
      } catch {
        dictationLogger.error("Capture start failed: \(error.localizedDescription, privacy: .private)")
        guard id == activeSessionID, captureSessionID == id else { return }
        teardownSession()
        if !(error is CancellationError) { state = .failed(error.localizedDescription) }
      }
    }
  }

  private func showOverlayIfCapturing() {
    guard captureSessionID != nil, !isStartingRecording else { return }
    state = .recording
  }

  private func teardownSession() {
    if mode == .rewrite { rewriteHotKey.setEscapeCapture(false) }
    let previous = activeSessionID
    activeSessionID += 1
    startTask?.cancel()
    processingTask?.cancel()
    maximumRecordingTask?.cancel()
    triggerTickTask?.cancel()
    startTask = nil
    processingTask = nil
    maximumRecordingTask = nil
    triggerTickTask = nil
    recorder.cancel(session: previous)
    capture = nil
    isStartingRecording = false
    finishRequested = false
    isLockedRecording = false
    recordingStartedAt = nil
    transcriptionProgress = nil
    mode = .dictation
    targetApplication = nil
    state = .idle
  }

  private func finishCapture() {
    dictationLogger.notice(
      "Finish capture: session=\(self.captureSessionID ?? 0) starting=\(self.isStartingRecording) mode=\(String(describing: self.mode))"
    )
    guard let session = capture else { return }
    let id = session.id
    if isStartingRecording {
      finishRequested = true
      return
    }
    capture = nil
    if session.selection != nil { rewriteHotKey.setEscapeCapture(false) }
    isLockedRecording = false
    maximumRecordingTask?.cancel()
    maximumRecordingTask = nil
    updateEscapeCapture()
    let target = targetApplication
    state = .transcribing
    processingTask = Task { [weak self] in
      guard let self, id == activeSessionID else { return }
      do {
        let clip = try await recorder.stopRecording(session: id)
        dictationLogger.notice("Stop recording done: \(clip.duration)s")
        guard id == activeSessionID, !Task.isCancelled else { return }
        guard clip.duration >= 0.15 else {
          targetApplication = nil
          mode = .dictation
          state = .idle
          return
        }

        if tryingSpeech {
          // Never enter translation, profile lookup, history or paste for the demo.
          let engine = recognizer(for: settings.localEngine)
          let text = try await engine.transcribe(clip, modelName: settings.modelName, onProgress: nil)
          guard id == activeSessionID, tryingSpeech, !Task.isCancelled else { return }
          scheduleModelUnload(engine)
          trialText = SmartRefinementPolicy.locallyClean(text)
          if trialText.isEmpty { trialText = text }
          state = .idle
          return
        }
        if let selection = session.selection {
          try await runRewriteInstruction(clip: clip, sessionID: id, selection: selection)
          return
        }
        if mode == .dictation {
          mode = willTranslateThisRun()
        }

        let engine = settings.localEngine
        let profile = appProfiles.profile(for: target?.bundleIdentifier)
        let refinementMode = settings.effectiveMode(profile?.refinementModeOverride)
        let initialRuntime = refinementMode == .localOnly
          ? nil
          : try? settings.snapshot(
              prompt: profile?.promptOverride,
              refinementMode: refinementMode
            )
        let recognizer = recognizer(for: engine)
        transcriptionProgress = 0
        let rawText = try await recognizer.transcribe(
          clip,
          modelName: settings.modelName,
          onProgress: { [weak self] fraction in
            Task { @MainActor in
              self?.transcriptionProgress = fraction
            }
          }
        )
        transcriptionProgress = nil
        guard id == activeSessionID, !Task.isCancelled else { return }
        scheduleModelUnload(recognizer)
        let localText = SmartRefinementPolicy.locallyClean(rawText)
        var finalText = localText.isEmpty ? rawText : localText
        lastProcessingRoute = .localOnly(engine)
        let currentMode = settings.effectiveMode(
          appProfiles.profile(for: target?.bundleIdentifier)?.refinementModeOverride
        )
        let runtime = currentMode == refinementMode
          && initialRuntime?.llmBaseURL.absoluteString == settings.llmBaseURL ? initialRuntime : nil
        let apiKey = runtime == nil || !settings.keyMatchesEndpoint ? nil : try? keychain.readAPIKey()

        if mode == .translate, settings.translationTarget != .off, let runtime,
          let translationKey = apiKey, !translationKey.isEmpty {
          state = .refining
          do {
            let translated = try await llmClient.refine(
              text: SmartRefinementPolicy.forLLM(rawText),
              settings: runtime,
              apiKey: translationKey,
              taskKind: .translate(targetLanguage: settings.translationTarget.promptLanguage)
            )
            guard id == activeSessionID, !Task.isCancelled else { return }
            // Translation output keeps its target language — never force Simplified Chinese.
            finalText = translated
            lastProcessingRoute = .translated(engine)
          } catch {
            guard id == activeSessionID, !Task.isCancelled else { return }
            lastProcessingRoute = .cloudFallback(engine)
          }
        } else if mode == .dictation, let runtime,
          SmartRefinementPolicy.shouldUseCloud(for: rawText, mode: runtime.refinementMode),
          let refineKey = apiKey, !refineKey.isEmpty {
          state = .refining
          do {
            // The LLM must judge slips of the tongue on the FULL spoken context,
            // so send the raw transcript (only whitespace-collapsed), never the
            // locally-stripped text.
            let refined = try await llmClient.refine(
              text: SmartRefinementPolicy.forLLM(rawText),
              settings: runtime,
              apiKey: refineKey
            )
            guard id == activeSessionID, !Task.isCancelled else { return }
            finalText = SmartRefinementPolicy.simplifiedChinese(refined)
            lastProcessingRoute = .llm(engine)
          } catch {
            guard id == activeSessionID, !Task.isCancelled else { return }
            lastProcessingRoute = .cloudFallback(engine)
          }
        }

        if mode == .dictation {
          // Deterministic dictionary rules win over every route, including LLM output.
          finalText = dictionary.applyReplacements(finalText)
          if profile?.stripTrailingPeriod == true {
            finalText = SmartRefinementPolicy.strippedTrailingPeriod(finalText)
          }
        }

        // History first: the text must survive a failed paste.
        let record = TranscriptRecord(
          id: UUID(),
          createdAt: Date(),
          finalText: finalText,
          rawText: rawText,
          route: lastProcessingRoute.label,
          targetAppName: target?.localizedName,
          targetAppBundleID: target?.bundleIdentifier,
          durationSeconds: clip.duration,
          injectionStatus: .pending
        )
        history.remember(record)
        state = .injecting
        do {
          try await injector.inject(finalText, into: target)
          history.updateStatus(record.id, to: .dispatched)
          guard id == activeSessionID, !Task.isCancelled else { return }
          mode = .dictation
          state = .idle
        } catch {
          history.updateStatus(record.id, to: error is CancellationError ? .cancelled : .failed)
          throw error
        }
      } catch {
        dictationLogger.error("Pipeline error: \(error.localizedDescription, privacy: .private)")
        guard id == activeSessionID else { return }
        mode = .dictation
        state = error is CancellationError ? .idle : .failed(error.localizedDescription)
      }
    }
  }

  private func scheduleMaximumRecordingStop(_ id: UInt64) {
    maximumRecordingTask?.cancel()
    maximumRecordingTask = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: .seconds(self?.maxRecordingDuration ?? 60))
        guard let self, id == self.activeSessionID, self.captureSessionID == id else { return }
        self.trigger.reset()
        self.finishCapture()
      } catch {
        // Finishing the recording cancels this safety timeout.
      }
    }
  }

  func requestMicrophonePermission() async {
    if PermissionService.canRequestMicrophone {
      _ = await PermissionService.requestMicrophone()
    } else if !PermissionService.hasMicrophone() {
      PermissionService.openSystemSettings(.microphone)
    }
    refreshPermissions()
  }

  func requestInputMonitoringPermission() {
    _ = PermissionService.requestInputMonitoring()
    refreshPermissions()
    if !hasInputMonitoringPermission {
      PermissionService.openSystemSettings(.inputMonitoring)
    }
  }

  func requestAccessibilityPermission() {
    _ = PermissionService.requestAccessibility()
    refreshPermissions()
    if !hasAccessibilityPermission {
      PermissionService.openSystemSettings(.accessibility)
    }
  }

  func refreshPermissionsAndStartHotKeyIfNeeded() {
    let previouslyGranted = hasInputMonitoringPermission
    refreshPermissions()
    if settings.shortcutRequiresInputMonitoring, !previouslyGranted, hasInputMonitoringPermission {
      start()
    }
  }

  func refreshPermissions() {
    hasMicrophonePermission = PermissionService.hasMicrophone()
    hasInputMonitoringPermission = PermissionService.hasInputMonitoring()
    hasAccessibilityPermission = PermissionService.hasAccessibility()
  }

  func testLLMConnection() async throws {
    let runtime = try settings.connectionTestSettings()
    guard settings.keyMatchesEndpoint, let apiKey = try? keychain.readAPIKey(), !apiKey.isEmpty else {
      throw LLMClientError.missingAPIKey
    }
    _ = try await llmClient.refine(
      text: "连接测试",
      settings: runtime,
      apiKey: apiKey
    )
  }

  private func recognizer(for engine: LocalASREngineKind) -> SpeechRecognizing {
    switch engine {
    case .senseVoice:
      whisperRecognizer.unload()
      return senseVoiceRecognizer
    case .whisperKit:
      senseVoiceRecognizer.unload()
      return whisperRecognizer
    }
  }

  private func scheduleModelUnload(_ recognizer: SpeechRecognizing) {
    modelUnloadTask?.cancel()
    modelUnloadTask = Task {
      do {
        try await Task.sleep(for: .seconds(300))
        guard !Task.isCancelled else { return }
        recognizer.unload()
      } catch {
        // Cancellation means a new dictation needs the warm model.
      }
    }
  }

  func restorePasteboard() { injector.restoreIfOwned() }

  /// The profile bound to the given app, for menu-bar/overlay display.
  func profileName(for bundleIdentifier: String?) -> String? {
    guard let profile = appProfiles.profile(for: bundleIdentifier) else { return nil }
    return AppProfileTemplate.template(withID: profile.templateID).title
  }

  /// Menu-bar retry: activate the original target and paste the stored text again.
  func repaste(_ recordID: UUID) {
    guard state == .idle, captureSessionID == nil else { return }
    guard let record = history.record(with: recordID) else { return }
    let app = record.targetAppBundleID.flatMap {
      NSRunningApplication.runningApplications(withBundleIdentifier: $0).first
    }
    if let app { app.activate() }
    let text = record.finalText
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await self.injector.inject(text, into: app)
        self.history.updateStatus(recordID, to: .dispatched)
      } catch {
        self.history.updateStatus(recordID, to: .failed)
        if !(error is CancellationError) { self.state = .failed(error.localizedDescription) }
      }
    }
  }

  /// Opens Settings with the dictionary editor seeded from a transcript.
  func openDictionarySeeded(with text: String) {
    dictionary.pendingSeed = text
    SettingsWindowController.shared.show(coordinator: self)
  }

  func quit() {
    NSApplication.shared.terminate(nil)
  }

  func stopHotKey() {
    hotKey.stop()
  }
}

private enum ShortcutChangeError: LocalizedError {
  case recordingInProgress

  var errorDescription: String? { "Finish the current recording before changing the shortcut." }
}
