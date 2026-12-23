import AppKit
@preconcurrency import ApplicationServices
import OSLog

/// Immutable description of a text selection captured when the user triggers a
/// rewrite. Contains only value types, so it is Sendable and unit-testable.
struct SelectionSnapshot: Equatable, Sendable {
  var processIdentifier: Int32
  var bundleIdentifier: String?
  var applicationName: String?
  var windowTitle: String?
  var selectedText: String
  /// Character length reported by the accessibility selection range, when the
  /// app exposes one. Used as an extra consistency signal during verification.
  var rangeLength: Int?

  enum SelectionError: LocalizedError, Equatable {
    case noFocusedApplication
    case noSelectedText
    case inaccessible

    var errorDescription: String? {
      switch self {
      case .noFocusedApplication: "No frontmost application to read a selection from."
      case .noSelectedText: "No selected text. Select the text to rewrite first."
      case .inaccessible: "The selection cannot be read in this application."
      }
    }
  }

  /// Pure consistency check against a freshly captured snapshot, run right
  /// before dispatching the rewritten text. Any change in process, app,
  /// window, selection length, or text means the user's context moved.
  func isStillValid(current: SelectionSnapshot?) -> Bool {
    guard let current else { return false }
    guard current.processIdentifier == processIdentifier else { return false }
    guard current.bundleIdentifier == bundleIdentifier else { return false }
    guard current.windowTitle == windowTitle else { return false }
    if let rangeLength, current.rangeLength != rangeLength { return false }
    return current.selectedText == selectedText
  }
}

private let selectionLogger = Logger(
  subsystem: "com.saymyname.mac",
  category: "SelectionReader"
)

/// Reads the focused application's selected text through the Accessibility API.
/// Clipboard round-trips are deliberately NOT used: a pasteboard change only
/// proves the pasteboard changed, not that it came from the selection.
@MainActor
final class SelectionReader {
  private let accessibilityAllowed: () -> Bool

  init(accessibilityAllowed: @escaping () -> Bool = { AXIsProcessTrusted() }) {
    self.accessibilityAllowed = accessibilityAllowed
  }

  /// Captures the current selection. Throws when there is nothing readable —
  /// callers must never fall back to the clipboard.
  func captureSelection() throws -> SelectionSnapshot {
    guard accessibilityAllowed() else { throw SelectionSnapshot.SelectionError.inaccessible }
    guard let frontmost = NSWorkspace.shared.frontmostApplication else {
      throw SelectionSnapshot.SelectionError.noFocusedApplication
    }

    let systemWide = AXUIElementCreateSystemWide()
    let focusedElement = try Self.copyElement(systemWide, kAXFocusedUIElementAttribute as CFString)
    let text = Self.copyString(focusedElement, kAXSelectedTextAttribute as CFString) ?? ""
    guard !text.isEmpty else {
      // Some apps expose a range but not the text; an empty selection either way.
      let hasRange = Self.copyRangeLength(focusedElement) != nil
      throw hasRange
        ? SelectionSnapshot.SelectionError.noSelectedText
        : SelectionSnapshot.SelectionError.inaccessible
    }

    var pid: pid_t = 0
    AXUIElementGetPid(focusedElement, &pid)
    // The AX focused element may belong to a helper process; prefer the element's
    // own app when resolvable, otherwise the frontmost app.
    let ownerApp = NSRunningApplication(processIdentifier: pid) ?? frontmost

    return SelectionSnapshot(
      processIdentifier: ownerApp.processIdentifier,
      bundleIdentifier: ownerApp.bundleIdentifier,
      applicationName: ownerApp.localizedName,
      windowTitle: Self.windowTitle(of: ownerApp),
      selectedText: text,
      rangeLength: Self.copyRangeLength(focusedElement)
    )
  }

  /// Re-captures and validates against the original snapshot.
  func verify(_ snapshot: SelectionSnapshot) -> Bool {
    do {
      let current = try captureSelection()
      let valid = snapshot.isStillValid(current: current)
      selectionLogger.notice(
        "Selection verify: valid=\(valid) currentChars=\(current.selectedText.count)"
      )
      return valid
    } catch {
      selectionLogger.notice("Selection verify: unreadable (\(error.localizedDescription, privacy: .public))")
      return false
    }
  }

  // MARK: - AX helpers

  private static func copyElement(_ element: AXUIElement, _ attribute: CFString) throws -> AXUIElement {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, attribute, &value)
    guard error == .success, let element = value else {
      throw error == .cannotComplete
        ? SelectionSnapshot.SelectionError.inaccessible
        : SelectionSnapshot.SelectionError.noFocusedApplication
    }
    return element as! AXUIElement
  }

  private static func copyString(_ element: AXUIElement, _ attribute: CFString) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
      let string = value as? String
    else { return nil }
    return string
  }

  private static func copyRangeLength(_ element: AXUIElement) -> Int? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value)
        == .success,
      let axValue = value
    else { return nil }
    var range = CFRange(location: 0, length: 0)
    guard AXValueGetValue(axValue as! AXValue, .cfRange, &range) else { return nil }
    return range.length
  }

  private static func windowTitle(of app: NSRunningApplication) -> String? {
    let appElement = AXUIElementCreateApplication(app.processIdentifier)
    guard let window = try? copyElement(appElement, kAXFocusedWindowAttribute as CFString) else {
      return nil
    }
    return copyString(window, kAXTitleAttribute as CFString)
  }
}

/// Keep the selection with its recording through teardown and asynchronous processing.
struct RecordingSession {
  let id: UInt64
  let selection: SelectionSnapshot?
  var mode: DictationMode { selection == nil ? .dictation : .rewrite }
}

extension SelectionSnapshot {
  func rewriteInput(instruction: String) -> (text: String, task: LLMTaskKind) {
    (selectedText, .rewriteSelection(instruction: instruction))
  }
}
