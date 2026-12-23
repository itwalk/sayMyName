import AppKit
import SwiftUI

@main
struct SayMyNameApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  var body: some Scene {
    MenuBarExtra {
      MenuBarView(coordinator: appDelegate.coordinator)
    } label: {
      StatusIconView(coordinator: appDelegate.coordinator)
    }
    .menuBarExtraStyle(.window)

    Settings {
      SettingsView(coordinator: appDelegate.coordinator)
    }
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let coordinator = DictationCoordinator()
  private lazy var overlayController = DictationOverlayWindowController(
    coordinator: coordinator
  )

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApplication.shared.setActivationPolicy(.accessory)
    overlayController.start()
    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
    if SettingsStore.shared.setupPending {
      SetupWindow.shared.show(coordinator)
    } else {
      coordinator.start()
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    overlayController.stop()
    coordinator.stopHotKey()
    coordinator.cancelCurrentRecording()
    coordinator.restorePasteboard()
  }
}
