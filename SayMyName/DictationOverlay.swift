import AppKit
import Combine
import SwiftUI

@MainActor
final class DictationOverlayWindowController {
  private let coordinator: DictationCoordinator
  private let panel: NSPanel
  private var stateObservation: AnyCancellable?
  private var lockObservation: AnyCancellable?
  private var delayedHideTask: Task<Void, Never>?
  // Button frames in window coordinates, reported by the SwiftUI overlay.
  private var buttonFrames: [NSRect] = []
  private var mouseMonitors: [Any] = []

  init(coordinator: DictationCoordinator) {
    self.coordinator = coordinator

    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 340, height: 72),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    self.panel = panel

    let contentView = DictationOverlayView(coordinator: coordinator) { [weak self] frames in
      MainActor.assumeIsolated {
        self?.buttonFrames = frames
        self?.refreshPassthrough()
      }
    }
    let hostingController = NSHostingController(rootView: contentView)
    hostingController.view.wantsLayer = true

    panel.contentViewController = hostingController
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.hidesOnDeactivate = false
    panel.ignoresMouseEvents = true
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [
      .canJoinAllSpaces,
      .fullScreenAuxiliary,
      .stationary,
      .ignoresCycle,
    ]
  }

  func start() {
    stateObservation = coordinator.$state
      .removeDuplicates()
      .sink { [weak self] state in
        self?.handle(state)
      }
    lockObservation = coordinator.$isLockedRecording
      .removeDuplicates()
      .sink { [weak self] locked in
        self?.setInteractive(locked)
      }
  }

  func stop() {
    delayedHideTask?.cancel()
    stateObservation = nil
    lockObservation = nil
    setInteractive(false)
    panel.orderOut(nil)
  }

  /// Hands-free recordings expose Done / Cancel buttons. Everything outside the
  /// buttons keeps passing clicks through to the app underneath.
  private func setInteractive(_ interactive: Bool) {
    if interactive {
      panel.ignoresMouseEvents = false
      if mouseMonitors.isEmpty {
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) {
          [weak self] _ in
          MainActor.assumeIsolated { self?.refreshPassthrough() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) {
          [weak self] event in
          MainActor.assumeIsolated { self?.refreshPassthrough() }
          return event
        }
        mouseMonitors = [global, local].compactMap { $0 }
      }
    } else {
      mouseMonitors.forEach { NSEvent.removeMonitor($0) }
      mouseMonitors = []
      buttonFrames = []
      panel.ignoresMouseEvents = true
    }
    refreshPassthrough()
  }

  private func refreshPassthrough() {
    guard coordinator.isLockedRecording else {
      if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
      return
    }
    // Until the buttons report their frames, keep the panel clickable so they stay reachable.
    guard !buttonFrames.isEmpty else { return }
    let mouse = panel.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
    let overButton = buttonFrames.contains { $0.insetBy(dx: -6, dy: -6).contains(mouse) }
    let ignores = !overButton
    if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
  }

  private func handle(_ state: DictationState) {
    delayedHideTask?.cancel()
    delayedHideTask = nil

    switch state {
    case .idle:
      panel.orderOut(nil)
    case .failed:
      showPanel()
      delayedHideTask = Task { @MainActor [weak self] in
        do {
          try await Task.sleep(for: .seconds(3))
          guard !Task.isCancelled else { return }
          self?.panel.orderOut(nil)
        } catch {
          // A new dictation state superseded this delayed hide.
        }
      }
    case .recording, .transcribing, .refining, .injecting:
      showPanel()
    }
  }

  private func showPanel() {
    positionPanel()
    panel.orderFrontRegardless()
  }

  private func positionPanel() {
    let mouseLocation = NSEvent.mouseLocation
    let screen =
      NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
      ?? NSScreen.main
      ?? NSScreen.screens.first
    guard let screen else { return }

    let visibleFrame = screen.visibleFrame
    let origin = NSPoint(
      x: visibleFrame.midX - panel.frame.width / 2,
      y: visibleFrame.minY + 72
    )
    panel.setFrameOrigin(origin)
  }
}

private struct OverlayButtonFramesKey: PreferenceKey {
  static let defaultValue: [NSRect] = []
  static func reduce(value: inout [NSRect], nextValue: () -> [NSRect]) {
    value += nextValue()
  }
}

private struct DictationOverlayView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var recorder: AudioRecorder
  private let onButtonFrames: ([NSRect]) -> Void

  init(coordinator: DictationCoordinator, onButtonFrames: @escaping ([NSRect]) -> Void) {
    self.coordinator = coordinator
    self.onButtonFrames = onButtonFrames
    _recorder = ObservedObject(wrappedValue: coordinator.recorder)
  }

  var body: some View {
    HStack(spacing: 13) {
      ZStack {
        Circle()
          .fill(iconColor.opacity(0.16))
        Image(systemName: coordinator.state.symbolName)
          .font(.system(size: 18, weight: .semibold))
          .foregroundStyle(iconColor)
          .symbolEffect(.pulse, isActive: coordinator.state == .recording)
      }
      .frame(width: 42, height: 42)

      VStack(alignment: .leading, spacing: 7) {
        Text(LocalizedStringKey(title))
          .font(.system(size: 14, weight: .semibold))
          .lineLimit(1)

        if coordinator.state == .recording {
          HStack(spacing: 10) {
            AudioLevelBar(level: recorder.level)
            RecordingTimerView(coordinator: coordinator)
          }
        } else {
          Text(LocalizedStringKey(detail))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      if coordinator.state == .recording, coordinator.isLockedRecording {
        VStack(spacing: 6) {
          overlayButton("Done", prominent: true) { coordinator.finishLockedRecording() }
          overlayButton("Cancel", prominent: false) { coordinator.cancelCurrentRecording() }
        }
      }
    }
    .padding(.horizontal, 14)
    .frame(width: coordinator.isLockedRecording ? 400 : 340, height: 72)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    .overlay {
      RoundedRectangle(cornerRadius: 18)
        .strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
    }
    .onPreferenceChange(OverlayButtonFramesKey.self) { frames in
      onButtonFrames(frames)
    }
  }

  private func overlayButton(
    _ title: String, prominent: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Text(LocalizedStringKey(title))
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(
          prominent ? Color.accentColor : Color.primary.opacity(0.08),
          in: Capsule()
        )
        .foregroundStyle(prominent ? Color.white : Color.primary)
    }
    .buttonStyle(.plain)
    .background {
      GeometryReader { proxy in
        Color.clear.preference(key: OverlayButtonFramesKey.self, value: [proxy.frame(in: .global)])
      }
    }
  }

  private var title: String {
    switch coordinator.state {
    case .idle: "Ready"
    case .recording:
      coordinator.mode == .rewrite
        ? "Listening · rewrite instruction"
        : (coordinator.isLockedRecording ? "Listening · hands-free" : "Listening")
    case .transcribing: "Transcribing"
    case .refining: coordinator.mode == .translate ? "Translating" : "Refining"
    case .injecting: "Pasting"
    case .failed: "Dictation failed"
    }
  }

  private var detail: String {
    switch coordinator.state {
    case .idle: SettingsStore.shared.triggerMode.hint(shortcutLabel: SettingsStore.shared.shortcutLabel)
    case .recording:
      coordinator.mode == .rewrite
        ? "Speak the instruction, then release the rewrite shortcut"
        : (coordinator.isLockedRecording
          ? "Press \(SettingsStore.shared.shortcutLabel) to finish · Esc cancels"
          : "Release \(SettingsStore.shared.shortcutLabel) to finish · Esc cancels")
    case .transcribing:
      if let progress = coordinator.transcriptionProgress, progress > 0 {
        "Transcribing \(Int(progress * 100))% with \(SettingsStore.shared.localEngine.shortLabel)…"
      } else {
        "Processing audio with \(SettingsStore.shared.localEngine.shortLabel)…"
      }
    case .refining:
      coordinator.mode == .translate
        ? "Translating into \(SettingsStore.shared.translationTarget.promptLanguage)…"
        : "Improving the transcript…"
    case .injecting: "Pasting into the original app…"
    case .failed(let message): message
    }
  }

  private var iconColor: Color {
    switch coordinator.state {
    case .recording: .red
    case .failed: .orange
    default: .accentColor
    }
  }
}

private struct RecordingTimerView: View {
  @ObservedObject var coordinator: DictationCoordinator

  var body: some View {
    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
      Text(formatted)
        .font(.caption.monospacedDigit().weight(.medium))
        .foregroundStyle(nearlyFull ? Color.red : Color.secondary)
    }
  }

  private var elapsed: TimeInterval {
    guard let started = coordinator.recordingStartedAt else { return 0 }
    return Date().timeIntervalSince(started)
  }

  private var nearlyFull: Bool {
    coordinator.maxRecordingDuration - elapsed <= 15
  }

  private var formatted: String {
    let limit = coordinator.maxRecordingDuration
    return "\(Self.clock(elapsed)) / \(Self.clock(limit))"
  }

  private static func clock(_ interval: TimeInterval) -> String {
    let total = Int(interval.rounded())
    return String(format: "%02d:%02d", total / 60, total % 60)
  }
}

private struct AudioLevelBar: View {
  let level: Float

  var body: some View {
    GeometryReader { proxy in
      Capsule()
        .fill(.secondary.opacity(0.16))
        .overlay(alignment: .leading) {
          Capsule()
            .fill(.red.gradient)
            .frame(
              width: max(
                8,
                proxy.size.width * CGFloat(min(max(level, 0), 1))
              )
            )
            .animation(.linear(duration: 0.08), value: level)
        }
    }
    .frame(height: 5)
  }
}
