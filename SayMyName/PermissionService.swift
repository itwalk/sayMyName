import AVFAudio
import AVFoundation
import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics

enum PermissionService {
  enum SettingsPane {
    case microphone
    case inputMonitoring
    case accessibility

    fileprivate var url: URL {
      let anchor =
        switch self {
        case .microphone: "Privacy_Microphone"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .accessibility: "Privacy_Accessibility"
        }
      return URL(
        string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
      )!
    }
  }

  static func hasMicrophone() -> Bool {
    AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
  }

  static var canRequestMicrophone: Bool {
    AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
  }

  static func requestMicrophone() async -> Bool {
    await AVAudioApplication.requestRecordPermission()
  }

  static func hasAccessibility() -> Bool {
    AXIsProcessTrusted()
  }

  static func requestAccessibility() -> Bool {
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
  }

  static func hasInputMonitoring() -> Bool {
    CGPreflightListenEventAccess()
  }

  static func requestInputMonitoring() -> Bool {
    CGRequestListenEventAccess()
  }

  @MainActor
  static func openSystemSettings(_ pane: SettingsPane) {
    NSWorkspace.shared.open(pane.url)
  }
}
