import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController {
  private let window: NSWindow
  private let viewModel: SettingsViewModel

  init(controller: FridayController) {
    let viewModel = SettingsViewModel()
    self.viewModel = viewModel
    let contentView = SettingsView(controller: controller, viewModel: viewModel)

    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "Friday Settings"
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 640, height: 540)
    window.center()
    window.contentView = NSHostingView(rootView: contentView)
  }

  func show() {
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func hide() {
    window.orderOut(nil)
  }
}
