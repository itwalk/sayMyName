import AppKit
import SwiftUI

struct ModelFields: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var settings = SettingsStore.shared
  @ObservedObject private var downloads = ModelDownloads.shared
  @State private var consent = false
  @State private var confirmRemoval = false

  var body: some View {
    let package = settings.speechPackage
    Group {
      Picker("Engine", selection: $settings.localEngine) {
        ForEach(LocalASREngineKind.allCases) { engine in
          Text(LocalizedStringKey(engine.label)).tag(engine)
        }
      }
      if package == .senseVoice {
        Text("SenseVoiceSmall · 228 MB · Chinese and English. Includes Silero VAD for recordings up to five minutes.")
        Text("Alibaba Group (FunASR) · sherpa-onnx int8 · Silero Team")
          .font(.caption).foregroundStyle(.secondary)
        HStack {
          Link("Model terms", destination: URL(string: "https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE")!)
          Link("Conversion", destination: URL(string: "https://k2-fsa.github.io/sherpa/onnx/sense-voice/pretrained.html")!)
          Link("Silero VAD", destination: URL(string: "https://github.com/snakers4/silero-vad")!)
        }
        if SenseVoiceModelLocator.isInstalled && !SenseVoiceModelLocator.isVADInstalled {
          Text("Reinstall to add Silero VAD for long recordings.").foregroundStyle(.orange)
        }
      } else {
        Picker("Whisper model", selection: $settings.modelName) {
          ForEach(SpeechPackage.variants, id: \.self) { name in
            Text(name == "large-v3-v20240930_turbo" ? "Large v3 Turbo" : name.capitalized).tag(name)
          }
        }
        Picker("Language", selection: $settings.whisperLanguage) {
          Text("Automatic").tag("auto")
          Text("Chinese").tag("zh")
          Text("English").tag("en")
        }
        Link("WhisperKit model terms", destination: URL(string: "https://huggingface.co/argmaxinc/whisperkit-coreml")!)
        Text("Large models need more disk space and memory. The first run may download tokenizer files.")
          .font(.caption)
      }
      Toggle("I have read and accept the model terms", isOn: $consent)
    }
    .disabled(downloads.active != nil || !coordinator.canManageModels)
    .onChange(of: package) { _, _ in consent = false }

    if downloads.active != nil {
      HStack {
        ProgressView(value: downloads.progress)
        Text(downloads.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
        Button("Cancel") { downloads.cancel() }
      }
      Text("Downloading and checking files…").font(.caption)
    } else {
      HStack {
        if package.installed {
          Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          if case .whisper = package, !SpeechPackage.containsWhisper(at: package.folder) {
            Text("Shared cache").font(.caption)
          }
        }
        Spacer()
        if FileManager.default.fileExists(atPath: package.folder.path) {
          Button("Remove…", role: .destructive) { confirmRemoval = true }
            .disabled(!coordinator.canManageModels)
            .confirmationDialog("Move this model to Trash?", isPresented: $confirmRemoval) {
              Button("Move to Trash", role: .destructive) {
                downloads.remove(package, coordinator: coordinator)
              }
            }
        }
        Button {
          downloads.install(package, coordinator: coordinator)
        } label: {
          if downloads.failure != nil { Text("Retry") }
          else if package.installed { Text("Reinstall") }
          else { Text("Download and install") }
        }
        .disabled(!consent || !coordinator.canManageModels)
      }
      if let failure = downloads.failure {
        Text(failure).foregroundStyle(.red).font(.caption).textSelection(.enabled)
      }
    }
  }
}

@MainActor
final class SetupWindow: NSObject, NSWindowDelegate {
  static let shared = SetupWindow()
  private var window: NSWindow?
  private weak var coordinator: DictationCoordinator?

  func show(_ coordinator: DictationCoordinator) {
    if window == nil {
      guard coordinator.canManageModels else { return }
      self.coordinator = coordinator
      coordinator.setSetup(open: true)
      let view = SetupView(coordinator: coordinator)
      let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
      panel.title = "SayMyName"
      panel.styleMask = [.titled, .closable]
      panel.isReleasedWhenClosed = false
      panel.delegate = self
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  func finish() {
    SettingsStore.shared.completeSetup()
    window?.close()
  }

  func windowWillClose(_ notification: Notification) {
    coordinator?.setSetup(open: false)
    window = nil
    coordinator?.start()
  }
}

private struct InputLevel: View {
  @ObservedObject var recorder: AudioRecorder
  var body: some View { ProgressView(value: min(1, Double(recorder.level))) }
}

private struct SetupView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var settings = SettingsStore.shared
  @ObservedObject private var downloads = ModelDownloads.shared
  @State private var step = 0
  @State private var configureAI = false
  @State private var shortcutError = ""
  private let titles: [LocalizedStringKey] = [
    "Welcome to SayMyName", "Choose a speech model", "Allow access", "Try dictation", "Optional AI"
  ]

  private var ready: Bool {
    switch step {
    case 1: downloads.active == nil && settings.speechPackage.installed
    case 2: coordinator.hasMicrophonePermission && coordinator.hasAccessibilityPermission &&
      (!settings.shortcutRequiresInputMonitoring || coordinator.hasInputMonitoringPermission)
    case 3: !coordinator.trialText.isEmpty && coordinator.canManageModels
    default: true
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 16) {
        Image(systemName: ["waveform", "arrow.down.circle", "checkmark.shield", "mic", "sparkles"][step])
          .font(.system(size: 28, weight: .medium))
          .frame(width: 54, height: 54).foregroundStyle(.white)
          .background(.indigo.gradient, in: RoundedRectangle(cornerRadius: 14))
        VStack(alignment: .leading, spacing: 7) {
          Text(titles[step]).font(.title.bold())
          ProgressView(value: Double(step + 1), total: 5).tint(.indigo)
        }
        Text("\(step + 1) / 5").monospacedDigit().foregroundStyle(.secondary)
      }.padding(24)
      Divider()
      if step == 0 {
        VStack(spacing: 19) {
          Image(systemName: "waveform.and.mic").font(.system(size: 64)).foregroundStyle(.indigo)
          Text("Speak, release, and keep writing.").font(.title2.bold())
          Text("Speech recognition runs on this Mac. Download one model to start. No account or API key required.")
            .frame(maxWidth: 375).multilineTextAlignment(.center).foregroundStyle(.secondary)
          Text("Find SayMyName in the menu bar whenever you need it.").font(.callout)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Form {
          switch step {
          case 1: Section { ModelFields(coordinator: coordinator) }
          case 2:
            Section {
              Text(settings.shortcutLabel).font(.headline)
              if settings.shortcutRequiresInputMonitoring {
                Button("Use Option + Space without Input Monitoring") {
                  do {
                    try coordinator.setShortcut(.optionSpace)
                    coordinator.setTriggerMode(.toggle)
                    shortcutError = ""
                  } catch { shortcutError = error.localizedDescription }
                }
              }
              if !shortcutError.isEmpty { Text(shortcutError).foregroundStyle(.red) }
            }
            PermissionFields(coordinator: coordinator)
          case 3:
            Section {
              Text(settings.triggerMode.hint(shortcutLabel: settings.shortcutLabel))
              if coordinator.state == .recording {
                InputLevel(recorder: coordinator.recorder)
              }
              Text("This test stays local. Nothing is pasted or added to history.")
                .foregroundStyle(.secondary)
              HStack {
                Button {
                  coordinator.toggleTrial()
                } label: {
                  if coordinator.state == .recording { Text("Stop and transcribe") }
                  else { Text("Start recording") }
                }.disabled(!coordinator.canManageModels && coordinator.state != .recording)
                Text(LocalizedStringKey(coordinator.state.title))
              }
              if !coordinator.trialText.isEmpty {
                Text(coordinator.trialText).font(.title3).textSelection(.enabled)
              }
            }
          default:
            Section {
              Text("You can start dictating now. AI refinement, translation and selection rewrite send text to your chosen provider.")
              Toggle("Configure AI now", isOn: $configureAI)
                .onChange(of: configureAI) { _, enabled in
                  if settings.setupPending {
                    settings.refinementMode = enabled ? .smart : .localOnly
                  }
                }
              if configureAI {
                ProviderFields(coordinator: coordinator)
              } else {
                Text("You can change AI settings later from the menu bar.").foregroundStyle(.secondary)
              }
            }
          }
        }.formStyle(.grouped)
      }
      Divider()
      HStack {
        if step > 0 {
          Button("Back") { move(to: step - 1) }.disabled(downloads.active != nil)
        }
        Spacer()
        if step == 4 {
          Button("Finish") { SetupWindow.shared.finish() }.buttonStyle(.borderedProminent)
        } else {
          Button("Continue") { move(to: step + 1) }
            .buttonStyle(.borderedProminent).disabled(!ready)
        }
      }.padding(20)
    }
    .frame(width: 580, height: 550)
    .task {
      while !Task.isCancelled {
        if step == 2 { coordinator.refreshPermissionsAndStartHotKeyIfNeeded() }
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      }
    }
  }

  private func move(to next: Int) {
    coordinator.setSetup(open: true, trial: next == 3)
    if next == 3 { coordinator.start() }
    step = next
  }
}
