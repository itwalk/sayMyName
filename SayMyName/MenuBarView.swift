import AppKit
import SwiftUI

struct StatusIconView: View {
  @ObservedObject var coordinator: DictationCoordinator

  var body: some View {
    Image(systemName: coordinator.state.symbolName)
      .symbolEffect(.pulse, isActive: coordinator.state == .recording)
  }
}

struct MenuBarView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var settings = SettingsStore.shared
  @ObservedObject private var recorder: AudioRecorder
  init(coordinator: DictationCoordinator) {
    _coordinator = ObservedObject(wrappedValue: coordinator)
    _recorder = ObservedObject(wrappedValue: coordinator.recorder)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Image(systemName: coordinator.state.symbolName)
          .foregroundStyle(coordinator.state == .recording ? .red : .primary)
        Text(LocalizedStringKey(coordinator.state.title))
          .font(.headline)
        Spacer()
      }

      if coordinator.state == .recording {
        GeometryReader { proxy in
          Capsule()
            .fill(.quaternary)
            .overlay(alignment: .leading) {
              Capsule()
                .fill(.red)
                .frame(width: proxy.size.width * CGFloat(recorder.level))
            }
        }
        .frame(height: 6)
      }

      Picker("Mode", selection: $settings.refinementMode) {
        ForEach(CloudRefinementMode.allCases) { mode in
          Text(LocalizedStringKey(mode.label)).tag(mode)
        }
      }
      .pickerStyle(.menu)

      Text(settings.triggerMode.hint(shortcutLabel: settings.shortcutLabel))
        .font(.caption)
        .foregroundStyle(.secondary)

      Picker("Translate", selection: $settings.translationTarget) {
        ForEach(TranslationTarget.allCases) { target in
          Text(LocalizedStringKey(target.shortLabel == "—" ? "Translate: Off" : target.label)).tag(target)
        }
      }
      .pickerStyle(.menu)
      .disabled(settings.refinementMode == .localOnly)
      if settings.refinementMode == .localOnly {
        Text("Translation needs an LLM; unavailable in Local-only mode.")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }

      if settings.rewriteConsentGranted, settings.rewriteShortcut != nil {
        Text("Rewrite selection: hold \(settings.rewriteLabel)")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      if let hit = coordinator.profileName(
        for: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
      ) {
        Text("Profile: \(hit)")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Label(
        "Last run: \(coordinator.lastProcessingRoute.label)",
        systemImage: coordinator.lastProcessingRoute.symbolName
      )
      .font(.caption)
      .foregroundStyle(.secondary)

      if !coordinator.history.records.isEmpty {
        Divider()
        Text("Recent dictations (this launch)")
          .font(.caption)
          .foregroundStyle(.secondary)
        ForEach(Array(coordinator.history.records.prefix(6))) { record in
          TranscriptRowView(
            record: record,
            onCopy: { copy(record.finalText) },
            onRepaste: { coordinator.repaste(record.id) },
            onFixWord: { coordinator.openDictionarySeeded(with: record.finalText) }
          )
        }
        Button("Clear history") { coordinator.history.clearAll() }
          .controlSize(.small)
      }

      Divider()

      HStack {
        Button("Setup…") { SetupWindow.shared.show(coordinator) }
          .disabled(!coordinator.canManageModels)
        Button("Settings…") {
          SettingsWindowController.shared.show(coordinator: coordinator)
        }
        Spacer()
        Button("Quit") { coordinator.quit() }
      }
    }
    .padding(14)
    .frame(width: 360)
  }

  private func copy(_ text: String) {
    let board = NSPasteboard.general
    board.clearContents()
    board.setString(text, forType: .string)
  }
}

private struct TranscriptRowView: View {
  let record: TranscriptRecord
  let onCopy: () -> Void
  let onRepaste: () -> Void
  let onFixWord: () -> Void

  private static let timeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter
  }()

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 5) {
        Image(systemName: record.injectionStatus.symbolName)
          .foregroundStyle(statusColor)
          .font(.caption2)
          .help(record.injectionStatus.label)
        Text(Self.timeFormatter.string(from: record.createdAt))
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
        if let app = record.targetAppName {
          Text("→ \(app)")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Text(String(format: "%.0fs", record.durationSeconds))
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
      Text(record.finalText)
        .font(.caption)
        .lineLimit(2)
        .textSelection(.enabled)
      HStack(spacing: 8) {
        Button("Copy", action: onCopy)
        Button("Re-paste", action: onRepaste)
          .disabled(record.targetAppBundleID == nil)
        Button("Fix word…", action: onFixWord)
      }
      .controlSize(.small)
      .buttonStyle(.link)
    }
    .padding(.vertical, 2)
  }

  private var statusColor: Color {
    switch record.injectionStatus {
    case .pending, .dispatched: .secondary
    case .failed: .red
    case .cancelled: .orange
    }
  }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
  static let shared = SettingsWindowController()

  private var windowController: NSWindowController?

  func show(coordinator: DictationCoordinator) {
    let controller: NSWindowController
    if let windowController {
      controller = windowController
    } else {
      let hostingController = NSHostingController(
        rootView: SettingsView(coordinator: coordinator)
      )
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 620, height: 650),
        styleMask: [.titled, .closable, .miniaturizable],
        backing: .buffered,
        defer: false
      )
      window.title = String(localized: "SayMyName Settings")
      window.contentViewController = hostingController
      window.isReleasedWhenClosed = false
      window.center()
      window.delegate = self

      controller = NSWindowController(window: window)
      windowController = controller
    }

    NSApplication.shared.activate(ignoringOtherApps: true)
    controller.showWindow(nil)
    controller.window?.makeKeyAndOrderFront(nil)
  }
}
