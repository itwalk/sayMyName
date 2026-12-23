import AppKit
import Carbon
import CoreGraphics
import Foundation
import IOKit.hidsystem
import OSLog

private let hotKeyLogger = Logger(
  subsystem: "com.saymyname.mac",
  category: "DictationHotKey"
)

/// Raw key edges reported to the trigger state machine.
enum DictationHotKeyEvent: Equatable, Sendable, CustomStringConvertible {
  case shortcutDown
  case shortcutUp
  /// Any non-target key went down while the shortcut was held (Opt+←, Fn+Delete, Cmd+C…).
  case chord
  case escape
  /// The event tap was re-enabled after being disabled; key state is uncertain.
  case realign

  var description: String {
    switch self {
    case .shortcutDown: "down"
    case .shortcutUp: "up"
    case .chord: "chord"
    case .escape: "esc"
    case .realign: "realign"
    }
  }
}

@MainActor
final class DictationHotKeyManager {
  private static let escapeKeyCode: UInt32 = UInt32(kVK_Escape)
  private static let signature: OSType = 0x534D4E4D // SMNM

  var onEvent: ((DictationHotKeyEvent) -> Void)?

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var shortcutHandler: EventHandlerRef?
  private var shortcutRef: EventHotKeyRef?
  private var escapeRef: EventHotKeyRef?
  private var shortcutID: UInt32 = 0
  private var escapeID: UInt32 = 0
  private var registeredShortcut: CustomDictationShortcut?
  private var modifierShortcut: CustomDictationShortcut?
  // Some keyboards keep the Fn flag set after release. We trust the flag when it
  // changes and fall back to the physical event when it does not.
  private var fnTrackedDown = false
  private var fnLastFlagDown = false

  /// Modifier shortcuts observe Esc through the event tap; Carbon shortcuts do not.
  var observesEscapeThroughTap: Bool { eventTap != nil }

  func start(_ shortcut: CustomDictationShortcut) throws {
    stop()
    if shortcut.modifierKeyCodes != nil {
      try startModifierListener(shortcut)
    } else {
      try register(shortcut)
    }
  }

  func stop() {
    stopModifierListener()
    unregisterShortcut()
    unregisterEscape()
    if let shortcutHandler {
      RemoveEventHandler(shortcutHandler)
      self.shortcutHandler = nil
    }
    modifierShortcut = nil
  }

  /// Carbon shortcuts temporarily capture plain Esc while recording so that
  /// "Esc cancels" works without Input Monitoring permission.
  func setEscapeCapture(_ enabled: Bool) {
    guard eventTap == nil else { return }
    if enabled {
      try? registerEscape()
    } else {
      unregisterEscape()
    }
  }

  // MARK: - Carbon hot keys (⌥+Space, F5, ⌘+…)

  private func register(_ shortcut: CustomDictationShortcut) throws {
    guard !shortcut.isPasteShortcut else { throw FnHotKeyError.reservedPasteShortcut }
    guard shortcut.isValid else { throw FnHotKeyError.unsupportedShortcut }
    guard registeredShortcut != shortcut else { return }
    if shortcutHandler == nil {
      let events = [
        EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
        EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
      ]
      let status = InstallEventHandler(
        GetApplicationEventTarget(), shortcutEventCallback, events.count, events,
        Unmanaged.passUnretained(self).toOpaque(), &shortcutHandler
      )
      guard status == noErr else { throw FnHotKeyError.cannotRegisterShortcut }
    }

    let nextID = shortcutID &+ 1
    let id = EventHotKeyID(signature: Self.signature, id: nextID)
    var newRef: EventHotKeyRef?
    let status = RegisterEventHotKey(
      UInt32(shortcut.keyCode), shortcut.modifiers, id, GetApplicationEventTarget(),
      UInt32(kEventHotKeyExclusive), &newRef
    )
    guard status == noErr, let newRef else { throw FnHotKeyError.cannotRegisterShortcut }
    // Swap only after the new registration succeeded so the handler never goes silent.
    if let shortcutRef { UnregisterEventHotKey(shortcutRef) }
    shortcutRef = newRef
    shortcutID = nextID
    registeredShortcut = shortcut
    stopModifierListener()
    modifierShortcut = nil
  }

  private func unregisterShortcut() {
    guard let shortcutRef else { return }
    UnregisterEventHotKey(shortcutRef)
    self.shortcutRef = nil
    registeredShortcut = nil
  }

  private func registerEscape() throws {
    guard escapeRef == nil else { return }
    let nextID = escapeID &+ 1
    let id = EventHotKeyID(signature: Self.signature, id: nextID)
    var newRef: EventHotKeyRef?
    let status = RegisterEventHotKey(
      Self.escapeKeyCode, 0, id, GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &newRef
    )
    guard status == noErr, let newRef else { throw FnHotKeyError.cannotRegisterEscape }
    escapeRef = newRef
    escapeID = nextID
  }

  private func unregisterEscape() {
    guard let escapeRef else { return }
    UnregisterEventHotKey(escapeRef)
    self.escapeRef = nil
  }

  fileprivate func handleShortcut(id: EventHotKeyID, pressed: Bool) -> OSStatus {
    guard id.signature == Self.signature else { return OSStatus(eventNotHandledErr) }
    if escapeRef != nil, id.id == escapeID {
      if pressed { onEvent?(.escape) }
      return noErr
    }
    if shortcutRef != nil, id.id == shortcutID {
      onEvent?(pressed ? .shortcutDown : .shortcutUp)
      return noErr
    }
    return OSStatus(eventNotHandledErr)
  }

  // MARK: - Modifier shortcuts (Right Option, Right Command, Fn, combos)

  private func startModifierListener(_ shortcut: CustomDictationShortcut) throws {
    guard PermissionService.hasInputMonitoring() else {
      throw FnHotKeyError.inputMonitoringDenied
    }
    if eventTap == nil {
      // keyDown is required for Chord Guard: any other key while the modifier is
      // held cancels the recording silently.
      let mask = CGEventMask(
        (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
      )
      guard
        let tap = CGEvent.tapCreate(
          tap: .cgSessionEventTap,
          place: .headInsertEventTap,
          options: .listenOnly,
          eventsOfInterest: mask,
          callback: modifierEventTapCallback,
          userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
      else {
        throw FnHotKeyError.cannotCreateEventTap
      }
      let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
      CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
      CGEvent.tapEnable(tap: tap, enable: true)
      eventTap = tap
      runLoopSource = source
    }
    realignFnState()
    modifierShortcut = shortcut
  }

  private func stopModifierListener() {
    guard let eventTap else { return }
    if let source = runLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    }
    CGEvent.tapEnable(tap: eventTap, enable: false)
    CFMachPortInvalidate(eventTap)
    runLoopSource = nil
    self.eventTap = nil
    fnTrackedDown = false
    fnLastFlagDown = false
  }

  private func realignFnState() {
    let flags = CGEventSource.flagsState(.hidSystemState).rawValue
    let flagDown = flags & CustomDictationShortcut.fnMask != 0
    fnLastFlagDown = flagDown
    fnTrackedDown = flagDown
  }

  fileprivate func handle(type: CGEventType, keyCode: CGKeyCode, flags: UInt64) {
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
      hotKeyLogger.notice("Event tap disabled; re-enabling")
      if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
      realignFnState()
      onEvent?(.realign)
    case .keyDown:
      onEvent?(UInt32(keyCode) == Self.escapeKeyCode ? .escape : .chord)
    case .flagsChanged:
      guard let shortcut = modifierShortcut, let target = shortcut.modifierKeyCodes else { return }
      if keyCode == CGKeyCode(kVK_Function) {
        // Trust the flag when it flips; otherwise the physical event wins over a sticky flag.
        let flagDown = flags & CustomDictationShortcut.fnMask != 0
        fnTrackedDown = flagDown != fnLastFlagDown ? flagDown : !fnTrackedDown
        fnLastFlagDown = flagDown
      }
      // Always derive Fn from the tracked state so a sticky flag cannot pollute other shortcuts.
      var effective = flags
      if fnTrackedDown {
        effective |= CustomDictationShortcut.fnMask
      } else {
        effective &= ~CustomDictationShortcut.fnMask
      }
      let active = Set(CustomDictationShortcut.activeModifierCodes(in: effective))
      let wanted = Set(target)
      let changed = UInt16(keyCode)
      if wanted.contains(changed) {
        guard active.contains(changed) else {
          onEvent?(.shortcutUp)
          return
        }
        if active == wanted {
          onEvent?(.shortcutDown)
        } else if !wanted.isSuperset(of: active) {
          // A non-target modifier is held: this is Cmd+Right Option, not our shortcut.
          onEvent?(.chord)
        }
        // Partially pressed combo: wait for the remaining keys.
      } else if active.contains(changed) {
        onEvent?(.chord)
      }
    default:
      break
    }
  }
}

private func modifierEventTapCallback(
  proxy: CGEventTapProxy,
  type: CGEventType,
  event: CGEvent,
  userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  guard let userInfo else { return Unmanaged.passUnretained(event) }
  let manager = Unmanaged<DictationHotKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
  let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
  let flags = event.flags.rawValue
  MainActor.assumeIsolated {
    manager.handle(type: type, keyCode: keyCode, flags: flags)
  }
  return Unmanaged.passUnretained(event)
}

private func shortcutEventCallback(
  _: EventHandlerCallRef?,
  event: EventRef?,
  userInfo: UnsafeMutableRawPointer?
) -> OSStatus {
  guard let event, let userInfo else { return OSStatus(eventNotHandledErr) }
  var id = EventHotKeyID()
  let status = GetEventParameter(
    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
    MemoryLayout<EventHotKeyID>.size, nil, &id
  )
  guard status == noErr else { return status }
  let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
  let manager = Unmanaged<DictationHotKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
  return MainActor.assumeIsolated {
    manager.handleShortcut(id: id, pressed: pressed)
  }
}

// MARK: - Shortcut model

struct CustomDictationShortcut: Codable, Hashable, Sendable {
  let keyCode: UInt16
  let modifiers: UInt32
  let keyName: String
  /// Device-level modifier keys for modifier-only shortcuts (detected via CGEventTap).
  var modifierKeyCodes: [UInt16]? = nil

  init(keyCode: UInt16, modifiers: UInt32, keyName: String, modifierKeyCodes: [UInt16]? = nil) {
    self.keyCode = keyCode
    self.modifiers = modifiers
    self.keyName = keyName
    self.modifierKeyCodes = modifierKeyCodes
  }

  static let fnMask: UInt64 = UInt64(NX_SECONDARYFNMASK)

  private static let modifierKeys: [(code: Int, mask: UInt64, name: String)] = [
    (kVK_Control, UInt64(NX_DEVICELCTLKEYMASK), "Left Control"),
    (kVK_RightControl, UInt64(NX_DEVICERCTLKEYMASK), "Right Control"),
    (kVK_Option, UInt64(NX_DEVICELALTKEYMASK), "Left Option"),
    (kVK_RightOption, UInt64(NX_DEVICERALTKEYMASK), "Right Option"),
    (kVK_Shift, UInt64(NX_DEVICELSHIFTKEYMASK), "Left Shift"),
    (kVK_RightShift, UInt64(NX_DEVICERSHIFTKEYMASK), "Right Shift"),
    (kVK_Command, UInt64(NX_DEVICELCMDKEYMASK), "Left Command"),
    (kVK_RightCommand, UInt64(NX_DEVICERCMDKEYMASK), "Right Command"),
    (kVK_Function, fnMask, "Fn"),
  ]

  private static let carbonModifiers: UInt32 = UInt32(cmdKey | controlKey | optionKey)

  /// Function keys that may be used without modifiers because they never type characters.
  /// Keycodes are scattered (F13=0x69 but F19=0x50), so they must be listed explicitly —
  /// a `kVK_F13...kVK_F19` range is invalid and traps at runtime.
  static let standaloneFunctionKeys: Set<UInt16> = [
    UInt16(kVK_F5), UInt16(kVK_F13), UInt16(kVK_F14), UInt16(kVK_F15),
    UInt16(kVK_F16), UInt16(kVK_F17), UInt16(kVK_F18), UInt16(kVK_F19),
  ]

  /// Records a shortcut from a key event inside the app (Settings → Record Shortcut).
  init?(event: NSEvent) {
    let flags = event.modifierFlags
    if event.type == .flagsChanged {
      let rawFlags = UInt64(flags.rawValue)
      guard
        let changedKey = Self.modifierKeys.first(where: { $0.code == Int(event.keyCode) }),
        rawFlags & changedKey.mask != 0
      else { return nil }
      let heldKeys = Self.modifierKeys.filter { rawFlags & $0.mask != 0 }
      keyCode = event.keyCode
      modifiers = 0
      keyName = heldKeys.map(\.name).joined(separator: " + ")
      modifierKeyCodes = heldKeys.map { UInt16($0.code) }
      return
    }
    keyCode = event.keyCode
    modifiers = Self.supportedModifiers.reduce(0) { mask, modifier in
      flags.contains(modifier.0) ? mask | UInt32(modifier.1) : mask
    }
    guard Self.isAllowedCarbonShortcut(keyCode: keyCode, modifiers: modifiers) else { return nil }

    switch Int(keyCode) {
    case kVK_Space: keyName = "Space"
    case kVK_Tab: keyName = "Tab"
    case kVK_Return, kVK_ANSI_KeypadEnter: keyName = "Return"
    case kVK_Escape: keyName = "Esc"
    case kVK_Delete: keyName = "Delete"
    case kVK_ForwardDelete: keyName = "Forward Delete"
    case kVK_LeftArrow: keyName = "←"
    case kVK_RightArrow: keyName = "→"
    case kVK_UpArrow: keyName = "↑"
    case kVK_DownArrow: keyName = "↓"
    case kVK_Home: keyName = "Home"
    case kVK_End: keyName = "End"
    case kVK_PageUp: keyName = "Page Up"
    case kVK_PageDown: keyName = "Page Down"
    default:
      let characters = event.characters(byApplyingModifiers: [])
        ?? event.charactersIgnoringModifiers ?? ""
      if let scalar = characters.unicodeScalars.first, (0xF704...0xF726).contains(scalar.value) {
        keyName = "F\(scalar.value - 0xF703)"
      } else {
        keyName = characters.isEmpty ? "Key \(keyCode)" : characters.uppercased()
      }
    }
  }

  private static let supportedModifiers: [(NSEvent.ModifierFlags, Int, String)] = [
    (.control, controlKey, "⌃"),
    (.option, optionKey, "⌥"),
    (.shift, shiftKey, "⇧"),
    (.command, cmdKey, "⌘"),
  ]

  /// Carbon-registered shortcuts must include ⌘, ⌃ or ⌥ (⇧ alone types characters)
  /// or be a function key that never types. Paste combinations stay reserved.
  static func isAllowedCarbonShortcut(keyCode: UInt16, modifiers: UInt32) -> Bool {
    if isPasteShortcut(keyCode: keyCode, modifiers: modifiers) { return false }
    if modifiers & carbonModifiers != 0 { return true }
    if modifiers == 0 { return standaloneFunctionKeys.contains(keyCode) }
    return false
  }

  static func isPasteShortcut(keyCode: UInt16, modifiers: UInt32) -> Bool {
    keyCode == UInt16(kVK_ANSI_V)
      && (modifiers == UInt32(cmdKey) || modifiers == UInt32(controlKey))
  }

  var label: String {
    if modifierKeyCodes != nil { return keyName }
    let symbols = Self.supportedModifiers.compactMap { _, bit, symbol in
      modifiers & UInt32(bit) == 0 ? nil : symbol
    }
    return symbols.joined() + keyName
  }

  var isPasteShortcut: Bool {
    Self.isPasteShortcut(keyCode: keyCode, modifiers: modifiers)
  }

  var isValid: Bool {
    if modifierKeyCodes != nil { return !modifierKeyCodes!.isEmpty }
    return Self.isAllowedCarbonShortcut(keyCode: keyCode, modifiers: modifiers)
  }

  /// Modifier shortcuts need a CGEventTap (Input Monitoring); Carbon hot keys do not.
  var requiresInputMonitoring: Bool { modifierKeyCodes != nil }

  static func activeModifierCodes(in flags: UInt64) -> [UInt16] {
    modifierKeys.filter { flags & $0.mask != 0 }.map { UInt16($0.code) }
  }

  /// Exact match: the set of held modifiers must equal the recorded set. A subset
  /// (⌘ held together with Right Option) must never count as the shortcut.
  func matchesModifierFlags(_ flags: UInt64) -> Bool {
    guard let modifierKeyCodes, !modifierKeyCodes.isEmpty else { return false }
    return Set(Self.activeModifierCodes(in: flags)) == Set(modifierKeyCodes)
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    if lhs.modifierKeyCodes != nil || rhs.modifierKeyCodes != nil {
      return lhs.modifierKeyCodes == rhs.modifierKeyCodes
    }
    return lhs.keyCode == rhs.keyCode && lhs.modifiers == rhs.modifiers
  }

  func hash(into hasher: inout Hasher) {
    if let modifierKeyCodes {
      hasher.combine(modifierKeyCodes)
    } else {
      hasher.combine(keyCode)
      hasher.combine(modifiers)
    }
  }
}

// MARK: - Presets

struct DictationShortcutPreset: Identifiable, Hashable {
  let title: String
  let shortcut: CustomDictationShortcut
  let recommendedMode: DictationTriggerMode
  let detail: String

  var id: String { title }

  static let rightOption = DictationShortcutPreset(
    title: "Right Option (右 ⌥)",
    shortcut: .rightOption,
    recommendedMode: .holdOrDoubleTapLock,
    detail: "Recommended. Hold to talk, double-tap to lock hands-free. Needs Input Monitoring permission."
  )
  static let optionSpace = DictationShortcutPreset(
    title: "Option + Space (⌥ + Space)",
    shortcut: .optionSpace,
    recommendedMode: .toggle,
    detail: "Tap to start, tap again to finish. Works without Input Monitoring permission."
  )
  static let rightCommand = DictationShortcutPreset(
    title: "Right Command (右 ⌘)",
    shortcut: .rightCommand,
    recommendedMode: .holdOrDoubleTapLock,
    detail: "Single-key alternative. Hold to talk, double-tap to lock. Needs Input Monitoring permission."
  )
  static let f5 = DictationShortcutPreset(
    title: "F5",
    shortcut: .f5,
    recommendedMode: .toggle,
    detail: "Tap to start, tap again to finish. If F5 is the system dictation key, enable “Use F1, F2, etc. keys as standard function keys” in Keyboard settings."
  )
  static let fn = DictationShortcutPreset(
    title: "Fn",
    shortcut: .fn,
    recommendedMode: .holdOrDoubleTapLock,
    detail: "Legacy. Set “Press fn key to” to “Do Nothing” in System Settings → Keyboard. Fn + key combos cancel the recording silently."
  )

  static let all: [DictationShortcutPreset] = [.rightOption, .optionSpace, .rightCommand, .f5, .fn]
}

extension CustomDictationShortcut {
  static let fn = CustomDictationShortcut(
    keyCode: UInt16(kVK_Function), modifiers: 0, keyName: "Fn",
    modifierKeyCodes: [UInt16(kVK_Function)]
  )
  static let rightOption = CustomDictationShortcut(
    keyCode: UInt16(kVK_RightOption), modifiers: 0, keyName: "Right Option",
    modifierKeyCodes: [UInt16(kVK_RightOption)]
  )
  static let rightCommand = CustomDictationShortcut(
    keyCode: UInt16(kVK_RightCommand), modifiers: 0, keyName: "Right Command",
    modifierKeyCodes: [UInt16(kVK_RightCommand)]
  )
  static let optionSpace = CustomDictationShortcut(
    keyCode: UInt16(kVK_Space), modifiers: UInt32(optionKey), keyName: "Space"
  )
  static let f5 = CustomDictationShortcut(keyCode: UInt16(kVK_F5), modifiers: 0, keyName: "F5")

  var preset: DictationShortcutPreset? {
    DictationShortcutPreset.all.first { $0.shortcut == self }
  }
}

/// One-time migration to the Right Option default. Existing installs keep whatever
/// they had (including the legacy default Fn); only a fresh install gets the new default.
enum ShortcutMigration {
  static let schemaVersion = 2

  static func resolve(
    stored: CustomDictationShortcut?,
    isFreshInstall: Bool
  ) -> (shortcut: CustomDictationShortcut, triggerMode: DictationTriggerMode) {
    if let stored { return (stored, .holdOrDoubleTapLock) }
    return (isFreshInstall ? .rightOption : .fn, .holdOrDoubleTapLock)
  }
}

enum FnHotKeyError: LocalizedError {
  case inputMonitoringDenied
  case cannotCreateEventTap
  case cannotRegisterShortcut
  case cannotRegisterEscape
  case reservedPasteShortcut
  case unsupportedShortcut

  var errorDescription: String? {
    switch self {
    case .inputMonitoringDenied: "Input Monitoring permission is required for modifier shortcuts."
    case .cannotCreateEventTap: "Unable to create the shortcut event listener."
    case .cannotRegisterShortcut:
      "This shortcut is unavailable. Choose a different key combination."
    case .cannotRegisterEscape:
      "The Esc key is in use by another app, so Esc cannot cancel recording right now."
    case .reservedPasteShortcut:
      "Command–V is used to paste dictated text. Choose a different shortcut."
    case .unsupportedShortcut:
      "Use ⌘, ⌃ or ⌥ with a key, a single modifier key, or F5 / F13–F19 without modifiers."
    }
  }
}
