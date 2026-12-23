import AppKit
import Carbon
import SwiftUI

struct SettingsView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var settings = SettingsStore.shared
  @State private var showsShortcutRecorder = false
  @State private var showsRewriteRecorder = false
  @State private var shortcutError: String?
  @State private var showsTermEditor = false
  @State private var ruleSource = ""
  @State private var ruleTarget = ""
  @State private var ruleWholeWord = true
  @State private var ruleCaseSensitive = false
  @State private var seedSource = ""
  @State private var seedTarget = ""
  @ObservedObject private var dictionary = PersonalDictionaryStore.shared
  @ObservedObject private var appProfiles = AppProfileStore.shared
  @State private var profileBundleID = ""
  @State private var profileAppName = ""
  @State private var profileTemplateID = AppProfileTemplate.code.id

  private var activePreset: DictationShortcutPreset? { settings.shortcut.preset }

  private var termList: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(dictionary.terms, id: \.self) { term in
          HStack {
            Text(term).font(.caption)
            Spacer()
            Button {
              dictionary.removeTerm(term)
            } label: {
              Image(systemName: "minus.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
          }
        }
      }
      .padding(.horizontal, 4)
    }
    .frame(height: min(110, CGFloat(dictionary.terms.count) * 24))
    .id(dictionary.terms.first)
  }

  private var ruleList: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(dictionary.replacements) { rule in
          HStack {
            Text("\(rule.source) → \(rule.target)")
              .font(.caption)
              .foregroundStyle(rule.isEnabled ? .primary : .secondary)
            Spacer()
            Toggle("", isOn: enabledBinding(for: rule))
              .toggleStyle(.switch)
              .labelsHidden()
              .controlSize(.mini)
            Button {
              dictionary.removeRule(rule.id)
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
          }
        }
      }
      .padding(.horizontal, 4)
    }
    .frame(maxHeight: 140)
  }

  private func enabledBinding(for rule: ReplacementRule) -> Binding<Bool> {
    Binding {
      rule.isEnabled
    } set: { value in
      var updated = rule
      updated.isEnabled = value
      dictionary.updateRule(updated)
    }
  }



  private var profileList: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(appProfiles.profiles) { profile in
          HStack {
            VStack(alignment: .leading, spacing: 1) {
              Text("\(profile.appName) — \(AppProfileTemplate.template(withID: profile.templateID).title)")
                .font(.caption)
              Text(profile.bundleIdentifier)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            }
            Spacer()
            if profile.stripTrailingPeriod {
              Text("no trailing period")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Button {
              appProfiles.remove(bundleIdentifier: profile.bundleIdentifier)
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
          }
        }
      }
      .padding(.horizontal, 4)
    }
    .frame(maxHeight: 110)
  }

  private func bindProfile() {
    let bundleID = profileBundleID.trimmingCharacters(in: .whitespaces)
    guard !bundleID.isEmpty else { return }
    var name = profileAppName.trimmingCharacters(in: .whitespaces)
    if name.isEmpty {
      name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?
        .deletingPathExtension().lastPathComponent ?? bundleID
    }
    appProfiles.bind(bundleIdentifier: bundleID, appName: name, templateID: profileTemplateID)
    profileBundleID = ""
    profileAppName = ""
  }

  private func exportDictionary() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "saymyname-dictionary.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    try? dictionary.exportJSON()?.write(to: url)
  }

  private func importDictionary() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try dictionary.importJSON(Data(contentsOf: url))
    } catch {
      shortcutError = error.localizedDescription
    }
  }

  private var presetSelection: Binding<DictationShortcutPreset?> {
    Binding {
      settings.shortcut.preset
    } set: { preset in
      applyPreset(preset)
    }
  }

  private func applyPreset(_ preset: DictationShortcutPreset?) {
    guard let preset else { return }
    do {
      try coordinator.setShortcut(preset.shortcut)
      settings.triggerMode = preset.recommendedMode
      shortcutError = nil
    } catch {
      shortcutError = error.localizedDescription
    }
  }


  var body: some View {
    Form {
      Section("Trigger") {
        Picker("Shortcut", selection: presetSelection) {
          ForEach(DictationShortcutPreset.all) { preset in
            Text(LocalizedStringKey(preset.title)).tag(Optional(preset))
          }
          Text("Custom…").tag(Optional<DictationShortcutPreset>.none)
        }
        if let activePreset {
          Text(LocalizedStringKey(activePreset.detail))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if shortcutError == nil, activePreset == nil {
          Text("Current: \(settings.shortcutLabel)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Button("Record Custom Shortcut…") { showsShortcutRecorder = true }
          .controlSize(.small)

        Picker("Trigger mode", selection: $settings.triggerMode) {
          ForEach(DictationTriggerMode.allCases) { mode in
            Text(LocalizedStringKey(mode.label)).tag(mode)
          }
        }
        Text(LocalizedStringKey(settings.triggerMode.detail))
          .font(.caption)
          .foregroundStyle(.secondary)

        if let shortcutError {
          Text(shortcutError)
            .font(.caption)
            .foregroundStyle(.red)
        }
        if settings.shortcut == .fn {
          Text(
            "Set “Press fn key to” to “Do Nothing” in System Settings → Keyboard to avoid conflicts."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      PermissionFields(coordinator: coordinator)
      Section("Local speech recognition") {
        ModelFields(coordinator: coordinator)
      }

      Section("OpenAI-compatible LLM") {
        ProviderFields(coordinator: coordinator)
        Stepper(
          "Timeout: \(settings.llmTimeout, specifier: "%.1f") seconds (extended for long text automatically)",
          value: $settings.llmTimeout,
          in: 2...30,
          step: 0.5
        )
        TextEditor(text: $settings.prompt)
          .font(.body.monospaced())
          .frame(minHeight: 120)
      }

      Section("Dictionary") {
        if let seed = dictionary.pendingSeed {
          VStack(alignment: .leading, spacing: 6) {
            Label("Fix a word from the last dictation", systemImage: "wand.and.stars")
              .font(.caption.weight(.semibold))
            Text(seed)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(3)
              .textSelection(.enabled)
            HStack {
              TextField("Wrong word", text: $seedSource)
              TextField("Correct word", text: $seedTarget)
              Button("Add") {
                dictionary.addRule(
                  ReplacementRule(source: seedSource, target: seedTarget)
                )
                seedSource = ""
                seedTarget = ""
                dictionary.pendingSeed = nil
              }
              .disabled(seedSource.trimmingCharacters(in: .whitespaces).isEmpty || seedTarget.trimmingCharacters(in: .whitespaces).isEmpty)
              Button("Dismiss") {
                dictionary.pendingSeed = nil
                seedSource = ""
              }
            }
          }
          .padding(8)
          .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
          .onAppear { seedSource = seed }
        }

        HStack {
          Text("Terms (\(dictionary.terms.count))")
          Spacer()
          Button("Add Term…") { showsTermEditor = true }
            .buttonStyle(.bordered)
        }
        if !dictionary.terms.isEmpty {
          termList
        }

        HStack {
          TextField("Wrong word", text: $ruleSource)
          TextField("Correct word", text: $ruleTarget)
          Toggle("Whole word", isOn: $ruleWholeWord)
          Button("Add Rule") {
            dictionary.addRule(
              ReplacementRule(
                source: ruleSource,
                target: ruleTarget,
                caseSensitive: ruleCaseSensitive,
                wholeWordOnly: ruleWholeWord
              )
            )
            ruleSource = ""
            ruleTarget = ""
          }
          .disabled(ruleSource.trimmingCharacters(in: .whitespaces).isEmpty || ruleTarget.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        Toggle("Case-sensitive rule above", isOn: $ruleCaseSensitive)

        if !dictionary.replacements.isEmpty {
          ruleList
        }

        HStack {
          Button("Export…") { exportDictionary() }
          Button("Import…") { importDictionary() }
          Spacer()
          Button("Clear Dictionary", role: .destructive) { dictionary.clearAll() }
            .disabled(dictionary.terms.isEmpty && dictionary.replacements.isEmpty)
        }
        Text(
          "Terms are suggested to the LLM as preferred spellings. Replacement rules run locally on every transcript, even in Local-only mode. Stored in Application Support with user-only permissions."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      Section("App Profiles") {
        if dictionary.pendingSeed == nil, !appProfiles.profiles.isEmpty {
          profileList
        }
        Picker("Template", selection: $profileTemplateID) {
          ForEach(AppProfileTemplate.all) { template in
            Text(LocalizedStringKey(template.title)).tag(template.id)
          }
        }
        Text(LocalizedStringKey(AppProfileTemplate.template(withID: profileTemplateID).detail))
          .font(.caption)
          .foregroundStyle(.secondary)
        HStack {
          TextField("com.apple.Terminal", text: $profileBundleID)
          TextField("Display name", text: $profileAppName)
          Button("Bind") { bindProfile() }
            .disabled(profileBundleID.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        Text(
          "The template's prompt and mode apply whenever the bound app is in front. Tip: the bundle ID of the frontmost app is shown below."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        if let front = NSWorkspace.shared.frontmostApplication {
          Text("Frontmost: \(front.bundleIdentifier ?? "—")")
            .font(.caption.monospaced())
            .foregroundStyle(.tertiary)
            .textSelection(.enabled)
        }
      }

      Section("Selection Rewrite") {
        Toggle(
          "Allow voice rewrite of selected text",
          isOn: $settings.rewriteConsentGranted
        )
        .disabled(settings.refinementMode == .localOnly)
        Text(
          "When enabled, holding the rewrite shortcut captures the selected text via Accessibility. The selection and your spoken instruction are sent to the LLM endpoint configured above. The original selection is re-verified before anything replaces it; if the focus or selection changed, the rewrite is copied to the clipboard instead of pasting."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        if settings.refinementMode == .localOnly {
          Text("Rewrite needs an LLM and is unavailable in Local-only mode.")
            .font(.caption)
            .foregroundStyle(.orange)
        }
        LabeledContent("Rewrite shortcut") {
          HStack {
            Text(settings.rewriteLabel)
              .foregroundStyle(.secondary)
            Button("Record…") { showsRewriteRecorder = true }
              .disabled(!settings.rewriteConsentGranted)
            if settings.rewriteShortcut != nil {
              Button("Clear", role: .destructive) {
                try? coordinator.setRewriteShortcut(nil)
              }
            }
          }
        }
        Text(
          "Hold the shortcut, speak the instruction (e.g. \"make this more formal\"), release to rewrite. The dictation shortcut stays untouched."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      Section("History") {
        Toggle("Keep dictation history on disk", isOn: $settings.persistHistory)
        if settings.persistHistory {
          Picker("Retention", selection: $settings.historyRetention) {
            ForEach(HistoryRetention.allCases) { option in
              Text(LocalizedStringKey(option.label)).tag(option)
            }
          }
          Button("Clear All History", role: .destructive) {
            coordinator.history.clearAll()
          }
        }
        Text(
          "Off by default: recent transcripts stay in memory only and are erased when the app quits. When enabled, transcripts are stored locally in Application Support (user-only permissions) and never leave this Mac."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

    }
    .sheet(isPresented: $showsTermEditor) {
      TermEditor(dictionary: dictionary)
    }
    .sheet(isPresented: $showsRewriteRecorder) {
      ShortcutRecorderView(coordinator: coordinator) { candidate in
        try coordinator.setRewriteShortcut(candidate)
      }
    }
    .formStyle(.grouped)
    .frame(width: 620, height: 650)
    .sheet(isPresented: $showsShortcutRecorder) {
      ShortcutRecorderView(coordinator: coordinator) { candidate in
        try coordinator.setShortcut(candidate)
        shortcutError = nil
      }
    }
    .task {
      coordinator.refreshPermissionsAndStartHotKeyIfNeeded()
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: .seconds(1))
          coordinator.refreshPermissionsAndStartHotKeyIfNeeded()
        } catch {
          return
        }
      }
    }
  }

}

struct PermissionFields: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var settings = SettingsStore.shared
  private var allPermissionsGranted: Bool {
    coordinator.hasMicrophonePermission
      && (!settings.shortcutRequiresInputMonitoring || coordinator.hasInputMonitoringPermission)
      && coordinator.hasAccessibilityPermission
  }

  var body: some View {
      Section("Permissions") {
        if allPermissionsGranted {
          Label("All permissions are ready.", systemImage: "checkmark.shield.fill")
            .foregroundStyle(.green)
        } else {
          Text(
            "Grant each permission separately. Return to SayMyName after changing System Settings; status refreshes automatically."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        PermissionStatusRow(
          name: "Microphone",
          detail: "Records speech during dictation or a voice test.",
          isGranted: coordinator.hasMicrophonePermission,
          actionTitle: PermissionService.canRequestMicrophone ? "Request" : "Open Settings"
        ) {
          Task { await coordinator.requestMicrophonePermission() }
        }
        if settings.shortcutRequiresInputMonitoring {
          PermissionStatusRow(
            name: "Input Monitoring",
            detail: "Detects global modifier key press and release events.",
            isGranted: coordinator.hasInputMonitoringPermission,
            actionTitle: "Open Settings"
          ) {
            coordinator.requestInputMonitoringPermission()
          }
        } else {
          Label(
            "The current shortcut needs no Input Monitoring permission.",
            systemImage: "checkmark.shield.fill"
          )
          .foregroundStyle(.green)
          .font(.caption)
        }
        PermissionStatusRow(
          name: "Accessibility",
          detail: "Pastes recognized text into the active application.",
          isGranted: coordinator.hasAccessibilityPermission,
          actionTitle: "Open Settings"
        ) {
          coordinator.requestAccessibilityPermission()
        }

        Button("Refresh Status") {
          coordinator.refreshPermissionsAndStartHotKeyIfNeeded()
        }
        .controlSize(.small)
      }

  }
}

enum ServicePreset: String, CaseIterable {
  case deepSeek = "DeepSeek", openAI = "OpenAI", ollama = "Ollama", custom = "Custom"
  var defaults: (url: String, model: String)? {
    switch self {
    case .deepSeek: ("https://api.deepseek.com", "deepseek-flash")
    case .openAI: ("https://api.openai.com/v1", "gpt-5-mini")
    case .ollama: ("http://127.0.0.1:11434/v1", "qwen2.5:7b")
    case .custom: nil
    }
  }
}

struct ProviderFields: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var settings = SettingsStore.shared
  private let keychain = KeychainStore()
  @State private var preset: ServicePreset = .custom
  @State private var apiKey = ""
  @State private var keyStatus = ""
  @State private var connectionStatus: ConnectionTestStatus = .idle

  var body: some View {
    Group {
      Picker("Provider", selection: Binding(get: { preset }, set: { selected in
        preset = selected
        if let values = selected.defaults {
          settings.llmBaseURL = values.url
          settings.llmModel = values.model
        }
      })) {
        ForEach(ServicePreset.allCases, id: \.self) { item in
          Text(LocalizedStringKey(item.rawValue)).tag(item)
        }
      }
      if preset == .ollama {
        Text("Start Ollama first. Enter the exact installed model name and use ollama as the API key.")
          .font(.caption)
      }
        Picker("Usage", selection: $settings.refinementMode) {
          ForEach(CloudRefinementMode.allCases) { mode in
            Text(LocalizedStringKey(mode.label)).tag(mode)
          }
        }
        TextField("Base URL", text: $settings.llmBaseURL)
          .onChange(of: settings.llmBaseURL) { _, _ in
            if preset.defaults?.url != settings.llmBaseURL { preset = .custom }
            loadAPIKey()
            keyStatus = settings.keyMatchesEndpoint ? "" : "Save a key for this URL"
            connectionStatus = .idle
          }
        TextField("Model", text: $settings.llmModel)
        SecureField("API Key", text: $apiKey)
        HStack {
          Button("Save API Key") { saveAPIKey() }
          Button("Test Connection") { testConnection() }
            .disabled(connectionStatus.isTesting || settings.refinementMode == .localOnly)
          if !keyStatus.isEmpty {
            Text(LocalizedStringKey(keyStatus)).font(.caption).foregroundStyle(.secondary)
          }
        }
        Text("LLM requests include your text and dictionary hints. Test Connection uses a fixed prompt only. Use HTTPS or loopback HTTP. Redirects are blocked.")
          .font(.caption).foregroundStyle(.secondary)
        connectionStatusView
    }
    .onAppear {
      loadAPIKey()
      preset = ServicePreset.allCases.first { $0.defaults?.url == settings.llmBaseURL } ?? .custom
    }
  }

  private func loadAPIKey() {
    apiKey = settings.keyMatchesEndpoint ? ((try? keychain.readAPIKey()) ?? "") : ""
  }

  @discardableResult
  private func saveAPIKey() -> Bool {
    do {
      let value = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
      if !value.isEmpty {
        _ = try settings.snapshot(includeDictionary: false)
      } else if !settings.keyMatchesEndpoint {
        throw LLMClientError.missingAPIKey
      }
      try keychain.saveAPIKey(value)
      settings.bindSavedKey()
      apiKey = value
      keyStatus = apiKey.isEmpty ? "Removed" : "Saved in Keychain"
      return true
    } catch {
      keyStatus = error.localizedDescription
      return false
    }
  }

  private func testConnection() {
    guard !apiKey.isEmpty, saveAPIKey() else {
      connectionStatus = .failed(apiKey.isEmpty ? LLMClientError.missingAPIKey.localizedDescription : keyStatus)
      return
    }
    connectionStatus = .testing
    Task {
      do {
        try await coordinator.testLLMConnection()
        connectionStatus = .succeeded
      } catch {
        connectionStatus = .failed(error.localizedDescription)
      }
    }
  }

  @ViewBuilder
  private var connectionStatusView: some View {
    switch connectionStatus {
    case .idle:
      EmptyView()
    case .testing:
      HStack(spacing: 8) {
        ProgressView()
          .controlSize(.small)
        Text("Testing LLM connection…")
      }
      .font(.caption)
      .foregroundStyle(.secondary)
    case .succeeded:
      Label("LLM connection succeeded.", systemImage: "checkmark.circle.fill")
        .font(.caption)
        .foregroundStyle(.green)
    case .failed(let message):
      Label("LLM connection failed: \(message)", systemImage: "xmark.circle.fill")
        .font(.caption)
        .foregroundStyle(.red)
        .textSelection(.enabled)
    }
  }
}

private struct ShortcutRecorderView: View {
  @Environment(\.dismiss) private var dismiss
  let coordinator: DictationCoordinator
  let onSave: (CustomDictationShortcut) throws -> Void

  @State private var monitor: Any?
  @State private var candidate: CustomDictationShortcut?
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Record Shortcut").font(.headline)
      Text("Use ⌘, ⌃ or ⌥ with any key (⌥+Space works great), a single modifier key such as Right Option, or a function key like F5 or F13.")
      if let candidate, candidate.requiresInputMonitoring {
        Text("This shortcut needs the Input Monitoring permission.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Text(candidate?.label ?? "Waiting for keys…")
        .font(.title3.monospaced())
        .foregroundStyle(candidate == nil ? Color.secondary : Color.primary)
        .accessibilityLabel("New shortcut")
        .accessibilityValue(candidate?.label ?? "Waiting for keys")
      if let errorMessage {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(.red)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }
        Button("Save") { save() }
          .disabled(candidate == nil)
      }
    }
    .padding(20)
    .frame(width: 390)
    .onAppear {
      coordinator.isEditingShortcut = true
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
        capture(event)
      }
    }
    .onDisappear {
      if let monitor {
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
      }
      coordinator.isEditingShortcut = false
    }
  }

  private func capture(_ event: NSEvent) -> NSEvent? {
    if event.type == .flagsChanged {
      if event.modifierFlags.contains(.function) {
        errorMessage = "Fn is available as the default shortcut in Settings."
      } else if let shortcut = CustomDictationShortcut(event: event) {
        candidate = shortcut
        errorMessage = nil
      }
      return event
    }
    if event.isARepeat { return nil }
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if flags.isEmpty {
      switch Int(event.keyCode) {
      case kVK_Escape:
        dismiss()
        return nil
      case kVK_Tab, kVK_Return, kVK_ANSI_KeypadEnter:
        return event
      default:
        break
      }
    }
    candidate = CustomDictationShortcut(event: event)
    if candidate == nil {
      errorMessage =
        "Use ⌘, ⌃ or ⌥ with a key, or a function key such as F5 / F13–F19 without modifiers."
    } else if candidate?.isPasteShortcut == true {
      candidate = nil
      errorMessage = "Command–V is reserved for pasting dictated text."
    } else {
      errorMessage = nil
    }
    return nil
  }

  private func save() {
    guard let candidate else { return }
    do {
      try onSave(candidate)
      dismiss()
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}

private enum ConnectionTestStatus {
  case idle
  case testing
  case succeeded
  case failed(String)

  var isTesting: Bool {
    if case .testing = self { return true }
    return false
  }
}

private struct PermissionStatusRow: View {
  let name: String
  let detail: String
  let isGranted: Bool
  let actionTitle: String
  let action: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(LocalizedStringKey(name))
        Spacer()
        Label(
          LocalizedStringKey(isGranted ? "Granted" : "Not granted"),
          systemImage: isGranted ? "checkmark.circle.fill" : "xmark.circle.fill"
        )
        .foregroundStyle(isGranted ? .green : .red)
        if !isGranted {
          Button(LocalizedStringKey(actionTitle), action: action)
        }
      }
      Text(LocalizedStringKey(detail))
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }
}

private struct TermEditor: View {
  @ObservedObject var dictionary: PersonalDictionaryStore
  @Environment(\.dismiss) private var dismiss
  @FocusState private var focused: Bool
  @State private var term = ""
  @State private var saveFailed = false

  private var trimmed: String { term.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var duplicate: Bool { dictionary.terms.contains(trimmed) }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Add Term").font(.headline)
      TextField("Name, product, or technical term", text: $term)
        .textFieldStyle(.roundedBorder)
        .focused($focused)
        .onChange(of: term) { _, _ in saveFailed = false }
      if duplicate {
        Text("This term is already in your dictionary.").foregroundStyle(.orange)
      } else if saveFailed {
        Text("Couldn’t save the dictionary. Check file permissions and available disk space.")
          .foregroundStyle(.red)
      } else if dictionary.terms.count >= PersonalDictionaryStore.maxTerms {
        Text("Adding a term will remove the oldest term.").foregroundStyle(.orange)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Add") {
          switch dictionary.addTerm(term) {
          case .added: dismiss()
          case .saveFailed: saveFailed = true
          case .empty, .duplicate: break
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(trimmed.isEmpty || duplicate)
      }
    }
    .padding(20)
    .frame(width: 380)
    .onAppear { focused = true }
  }
}
