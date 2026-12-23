import Foundation

/// How physical shortcut gestures map to recording start / stop.
enum DictationTriggerMode: String, CaseIterable, Identifiable, Codable, Sendable {
  /// Hold to talk. A quick double-tap locks hands-free recording; the next press finishes.
  case holdOrDoubleTapLock
  /// Tap to start, tap again to finish.
  case toggle
  /// Hold to talk only; short taps are ignored.
  case holdOnly
  /// Only a double-tap starts recording; a single tap finishes. For users who fear accidental taps.
  case doubleTapOnly

  var id: Self { self }

  var label: String {
    switch self {
    case .holdOrDoubleTapLock: "Hold or double-tap to lock"
    case .toggle: "Tap to toggle"
    case .holdOnly: "Hold only"
    case .doubleTapOnly: "Double-tap to start"
    }
  }

  var detail: String {
    switch self {
    case .holdOrDoubleTapLock:
      "Hold to talk and release to paste. Double-tap to lock hands-free; press again or press Esc to stop."
    case .toggle:
      "Tap to start and tap again to finish. Esc cancels."
    case .holdOnly:
      "Hold to talk and release to paste. Short taps are ignored."
    case .doubleTapOnly:
      "Double-tap to start hands-free and tap once to finish. Esc cancels."
    }
  }

  func hint(shortcutLabel: String) -> String {
    switch self {
    case .holdOrDoubleTapLock: String(localized: "Hold \(shortcutLabel) to talk · double-tap to lock · Esc cancels")
    case .toggle: String(localized: "Tap \(shortcutLabel) to start · tap again to finish · Esc cancels")
    case .holdOnly: String(localized: "Hold \(shortcutLabel) to talk, release to paste")
    case .doubleTapOnly: String(localized: "Double-tap \(shortcutLabel) to start · tap to finish · Esc cancels")
    }
  }
}

enum DictationTriggerTiming {
  /// A press released before this never shows the HUD, so accidental taps stay invisible.
  static let overlayDelay: TimeInterval = 0.130
  /// Maximum span from the first press to the second press that counts as a double-tap.
  static let doubleTapWindow: TimeInterval = 0.320
}

/// Raw edges reported by the hot-key layer. All timing is supplied by the caller.
enum DictationTriggerInput: Equatable, Sendable {
  case shortcutDown
  case shortcutUp
  /// Another key or a non-target modifier went down while the shortcut was held.
  case chord
  case escape
  /// The key state is uncertain (event tap re-enabled); reconcile without losing audio.
  case realign
  /// The timer for the current deadline fired.
  case tick
}

enum DictationTriggerEffect: Equatable, Sendable {
  /// Start capturing audio immediately but keep the HUD hidden.
  case startCapture
  /// The HUD may appear now.
  case showOverlay
  /// Hands-free recording: releasing the shortcut no longer finishes it.
  case lock
  /// Stop capturing and transcribe.
  case finish
  /// Drop the audio without any UI or error.
  case cancelSilently
}

enum DictationTriggerPhase: Equatable, Sendable {
  case idle
  /// Capture running, HUD hidden, waiting for the overlay delay.
  case pendingHold
  /// Capture running, HUD visible.
  case holding
  /// First tap released early; capture keeps running until the double-tap window closes.
  case pendingDoubleTap
  /// Hands-free recording; the next clean press finishes it.
  case locked
  /// Held too long in double-tap-only mode; waiting for release, then discard.
  case disarmed

  var isCapturing: Bool { self != .idle && self != .disarmed }
  var wantsOverlay: Bool { self == .holding || self == .locked }
}

/// Pure decision logic for the trigger system. The coordinator feeds inputs with a
/// monotonic clock and applies the returned effects; `deadline` tells it when to send `.tick`.
struct DictationTriggerStateMachine: Sendable {
  private(set) var mode: DictationTriggerMode
  private(set) var phase: DictationTriggerPhase = .idle
  private(set) var pressTime: TimeInterval = 0
  private(set) var deadline: TimeInterval?

  init(mode: DictationTriggerMode) {
    self.mode = mode
  }

  /// Switching modes mid-recording aborts the recording so no stale phase survives.
  mutating func setMode(_ mode: DictationTriggerMode) -> [DictationTriggerEffect] {
    guard mode != self.mode else { return [] }
    self.mode = mode
    let effects: [DictationTriggerEffect] = phase.isCapturing ? [.cancelSilently] : []
    reset()
    return effects
  }

  mutating func reset() {
    phase = .idle
    deadline = nil
  }

  mutating func send(_ input: DictationTriggerInput, at now: TimeInterval) -> [DictationTriggerEffect] {
    switch input {
    case .shortcutDown: shortcutDown(now)
    case .shortcutUp: shortcutUp(now)
    case .chord: chord()
    case .escape: escape()
    case .realign: realign()
    case .tick: tick(now)
    }
  }

  // MARK: - Transitions

  private mutating func shortcutDown(_ now: TimeInterval) -> [DictationTriggerEffect] {
    switch phase {
    case .idle:
      return beginPress(now)
    case .pendingDoubleTap:
      // The second tap locks. If the timer was late and the window already closed, restart cleanly.
      if now - pressTime <= DictationTriggerTiming.doubleTapWindow {
        return transition(to: .locked, [.lock, .showOverlay])
      }
      let effects = beginPress(now)
      return [.cancelSilently] + effects
    case .locked:
      return transition(to: .idle, [.finish])
    case .pendingHold, .holding, .disarmed:
      // Duplicate press edges (key repeat, sticky flags) must not restart anything.
      return []
    }
  }

  private mutating func beginPress(_ now: TimeInterval) -> [DictationTriggerEffect] {
    pressTime = now
    return transition(to: .pendingHold, deadline: now + DictationTriggerTiming.overlayDelay, [.startCapture])
  }

  private mutating func shortcutUp(_ now: TimeInterval) -> [DictationTriggerEffect] {
    let held = now - pressTime
    switch phase {
    case .pendingHold:
      switch mode {
      case .toggle:
        return transition(to: .locked, [.lock, .showOverlay])
      case .holdOrDoubleTapLock:
        return held <= DictationTriggerTiming.overlayDelay
          ? transition(to: .pendingDoubleTap, deadline: pressTime + DictationTriggerTiming.doubleTapWindow, [])
          : transition(to: .idle, [.finish])
      case .holdOnly:
        return transition(to: .idle, held <= DictationTriggerTiming.overlayDelay ? [.cancelSilently] : [.finish])
      case .doubleTapOnly:
        return held <= DictationTriggerTiming.overlayDelay
          ? transition(to: .pendingDoubleTap, deadline: pressTime + DictationTriggerTiming.doubleTapWindow, [])
          : transition(to: .idle, [.cancelSilently])
      }
    case .holding:
      return transition(to: mode == .toggle ? .locked : .idle, mode == .toggle ? [.lock, .showOverlay] : [.finish])
    case .disarmed:
      return transition(to: .idle, [])
    case .idle, .locked, .pendingDoubleTap:
      return []
    }
  }

  private mutating func chord() -> [DictationTriggerEffect] {
    switch phase {
    case .pendingHold, .holding, .pendingDoubleTap:
      return transition(to: .idle, [.cancelSilently])
    case .locked:
      // Hands-free recording survives unrelated typing; Esc or the shortcut finishes it.
      return []
    case .idle, .disarmed:
      return []
    }
  }

  private mutating func escape() -> [DictationTriggerEffect] {
    switch phase {
    case .pendingHold, .holding, .pendingDoubleTap, .locked:
      return transition(to: .idle, [.cancelSilently])
    case .idle, .disarmed:
      return transition(to: .idle, [])
    }
  }

  private mutating func realign() -> [DictationTriggerEffect] {
    switch phase {
    case .pendingHold, .holding:
      // We no longer know whether the key is held; keep what was recorded instead of dropping it.
      return transition(to: .idle, [.finish])
    case .pendingDoubleTap:
      return transition(to: .idle, [.cancelSilently])
    case .locked:
      // Hands-free recording does not depend on the tap's key state.
      return []
    case .idle:
      return []
    case .disarmed:
      return transition(to: .idle, [])
    }
  }

  private mutating func tick(_ now: TimeInterval) -> [DictationTriggerEffect] {
    guard let deadline, now >= deadline else { return [] }
    switch phase {
    case .pendingHold:
      switch mode {
      case .holdOrDoubleTapLock, .holdOnly, .toggle:
        return transition(to: .holding, [.showOverlay])
      case .doubleTapOnly:
        return transition(to: .disarmed, [.cancelSilently])
      }
    case .pendingDoubleTap:
      return transition(to: .idle, [.cancelSilently])
    case .idle, .holding, .locked, .disarmed:
      return []
    }
  }

  private mutating func transition(
    to phase: DictationTriggerPhase,
    deadline: TimeInterval? = nil,
    _ effects: [DictationTriggerEffect]
  ) -> [DictationTriggerEffect] {
    self.phase = phase
    self.deadline = deadline
    return effects
  }
}
