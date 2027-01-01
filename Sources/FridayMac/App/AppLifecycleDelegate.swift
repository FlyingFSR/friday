import AppKit
import Foundation

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
  private let controller = FridayController()

  private let singleInstanceService = SingleInstanceService()
  private var isObservingActivationRequest = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    switch singleInstanceService.acquireLock() {
    case .acquired:
      break
    case .alreadyRunning:
      singleInstanceService.notifyExistingInstanceToActivate()
      NSApplication.shared.terminate(nil)
      return
    case let .failed(reason):
      // Keep launching to avoid silent startup failure when lock setup breaks.
      NSLog("Friday single-instance lock unavailable: %@", reason)
    }

    configureMainMenu()
    registerActivationObserverIfNeeded()
    controller.bootstrap()
  }

  func applicationWillTerminate(_ notification: Notification) {
    controller.shutdown()
    unregisterActivationObserverIfNeeded()
    singleInstanceService.releaseLock()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if controller.requiresOnboarding {
      controller.openSetupAssistant()
    } else {
      controller.openSettingsWindow()
    }
    return true
  }

  @objc
  private func openSettingsFromMenu() {
    controller.openSettingsWindow()
  }

  private func configureMainMenu() {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    let appMenu = NSMenu(title: "Friday")
    let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
    settingsItem.target = self
    appMenu.addItem(settingsItem)
    appMenu.addItem(.separator())
    let quitItem = NSMenuItem(
      title: "Quit Friday",
      action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q"
    )
    appMenu.addItem(quitItem)
    appMenuItem.submenu = appMenu
    mainMenu.addItem(appMenuItem)

    let editMenuItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu
    mainMenu.addItem(editMenuItem)

    let windowMenuItem = NSMenuItem()
    let windowMenu = NSMenu(title: "Window")
    windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    windowMenuItem.submenu = windowMenu
    mainMenu.addItem(windowMenuItem)

    NSApp.mainMenu = mainMenu
  }

  @objc
  private func handleActivationRequest(_ notification: Notification) {
    guard singleInstanceService.shouldAcceptActivation(notification.userInfo) else {
      NSLog("Friday ignored activation request with invalid token")
      return
    }
    controller.handleExternalActivationRequest()
  }

  private func registerActivationObserverIfNeeded() {
    guard !isObservingActivationRequest else { return }

    DistributedNotificationCenter.default().addObserver(
      self,
      selector: #selector(handleActivationRequest(_:)),
      name: .fridayActivateExisting,
      object: nil,
      suspensionBehavior: .deliverImmediately
    )
    isObservingActivationRequest = true
  }

  private func unregisterActivationObserverIfNeeded() {
    guard isObservingActivationRequest else { return }
    DistributedNotificationCenter.default().removeObserver(self, name: .fridayActivateExisting, object: nil)
    isObservingActivationRequest = false
  }
}
