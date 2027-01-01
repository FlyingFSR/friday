import AppKit
import Combine
import Foundation

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
  private var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  private weak var controller: FridayController?
  private var cancellables = Set<AnyCancellable>()
  private var startupVerifyWorkItem: DispatchWorkItem?
  private var startAtLoginItem: NSMenuItem?
  private var openSetupItem: NSMenuItem?
  private var copyLastTranscriptItem: NSMenuItem?
  private var repasteLastTranscriptItem: NSMenuItem?
  private var recentTranscriptsMenuItem: NSMenuItem?
  private var recentTranscriptsMenu = NSMenu()
  private var rebuildCount = 0
  private let maxRebuildCount = 3

  init(controller: FridayController) {
    self.controller = controller
    super.init()

    configureStatusItem()
    bindPipelineState()
    bindSettings()
    bindRecentTranscripts()
    schedulePostLaunchVerification()
  }

  deinit {
    startupVerifyWorkItem?.cancel()
    NSStatusBar.system.removeStatusItem(statusItem)
  }

  func ensureVisible() {
    statusItem.isVisible = true
    guard configureButtonIfPossible() else {
      rebuildStatusItem(reason: "button unavailable during ensureVisible")
      _ = configureButtonIfPossible()
      return
    }
  }

  /// Repairs a missing or unrendered status button after wake or display reconfiguration
  /// without forcing `isVisible = true` (which would fight menu bar managers like Ice/Bartender).
  func handleEnvironmentChange() {
    guard let button = statusItem.button else {
      rebuildStatusItem(reason: "status button missing after environment change")
      return
    }

    let hasVisibleContent = button.image != nil || !button.title.isEmpty
    if !hasVisibleContent {
      if !configureButtonIfPossible() {
        rebuildStatusItem(reason: "status button had no visible content after environment change")
      }
    }
  }

  private func configureStatusItem() {
    statusItem.length = NSStatusItem.variableLength
    statusItem.isVisible = true
    configureMenu()
    if !configureButtonIfPossible() {
      DispatchQueue.main.async { [weak self] in
        _ = self?.configureButtonIfPossible()
      }
    }
  }

  private func schedulePostLaunchVerification() {
    startupVerifyWorkItem?.cancel()
    let workItem = DispatchWorkItem { [weak self] in
      self?.handleEnvironmentChange()
    }
    startupVerifyWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
  }

  @discardableResult
  private func configureButtonIfPossible() -> Bool {
    guard let button = statusItem.button else {
      return false
    }

    button.title = ""
    button.imagePosition = .imageLeading
    button.toolTip = "Friday"
    updateIcon(for: controller?.pipelineState ?? .idle)
    return true
  }

  private func rebuildStatusItem(reason: String) {
    guard rebuildCount < maxRebuildCount else {
      return
    }
    rebuildCount += 1

    NSStatusBar.system.removeStatusItem(statusItem)
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    configureStatusItem()
    NSLog("Friday status item rebuilt (%d/%d): %@", rebuildCount, maxRebuildCount, reason)
  }

  private func configureMenu() {
    let menu = NSMenu()
    menu.autoenablesItems = false

    let versionItem = NSMenuItem(title: "Friday \(AppInfo.versionLabel)", action: nil, keyEquivalent: "")
    versionItem.isEnabled = false
    menu.addItem(versionItem)
    menu.addItem(.separator())

    let copyLast = NSMenuItem(title: "Copy Last Transcript", action: #selector(copyLastTranscript), keyEquivalent: "")
    copyLast.target = self
    copyLastTranscriptItem = copyLast

    let repasteLast = NSMenuItem(title: "Re-paste Last Transcript", action: #selector(repasteLastTranscript), keyEquivalent: "")
    repasteLast.target = self
    repasteLastTranscriptItem = repasteLast

    let recentItem = NSMenuItem(title: "Recent Transcripts", action: nil, keyEquivalent: "")
    recentTranscriptsMenu = NSMenu()
    recentTranscriptsMenu.autoenablesItems = false
    recentItem.submenu = recentTranscriptsMenu
    recentTranscriptsMenuItem = recentItem

    let openSettings = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
    openSettings.target = self

    let openSetup = NSMenuItem(title: "Open Setup Assistant…", action: #selector(openSetupAssistant), keyEquivalent: "")
    openSetup.target = self
    openSetup.isHidden = !(controller?.requiresOnboarding ?? true)
    openSetupItem = openSetup

    let startAtLogin = NSMenuItem(title: "Start at Login", action: #selector(toggleStartAtLogin), keyEquivalent: "")
    startAtLogin.target = self
    startAtLogin.state = (controller?.settings.autoStart ?? false) ? .on : .off
    startAtLoginItem = startAtLogin

    let quitItem = NSMenuItem(title: "Quit Friday", action: #selector(quitFriday), keyEquivalent: "q")
    quitItem.target = self

    menu.addItem(copyLast)
    menu.addItem(repasteLast)
    menu.addItem(recentItem)
    menu.addItem(.separator())
    menu.addItem(openSettings)
    menu.addItem(openSetup)
    menu.addItem(.separator())
    menu.addItem(startAtLogin)
    menu.addItem(.separator())
    menu.addItem(quitItem)

    refreshRecentTranscriptsMenu(controller?.recentTranscripts ?? [])

    menu.delegate = self
    statusItem.menu = menu
  }

  /// Re-reads the login item from macOS each time the menu opens, so the checkmark reflects a
  /// change the user made in System Settings > Login Items since Friday last looked.
  func menuNeedsUpdate(_ menu: NSMenu) {
    guard let controller else {
      return
    }
    refreshRecentTranscriptsMenu(controller.recentTranscripts)
    Task { @MainActor in
      await controller.syncAutoStartWithSystem()
    }
  }

  private func bindSettings() {
    controller?.$settings
      .map(\.autoStart)
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] enabled in
        self?.startAtLoginItem?.state = enabled ? .on : .off
      }
      .store(in: &cancellables)

    controller?.$requiresOnboarding
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] requiresOnboarding in
        self?.openSetupItem?.isHidden = !requiresOnboarding
      }
      .store(in: &cancellables)
  }

  private func bindPipelineState() {
    controller?.$pipelineState
      .receive(on: RunLoop.main)
      .sink { [weak self] state in
        self?.updateIcon(for: state)
      }
      .store(in: &cancellables)
  }

  private func bindRecentTranscripts() {
    controller?.$recentTranscripts
      .receive(on: RunLoop.main)
      .sink { [weak self] items in
        self?.refreshRecentTranscriptsMenu(items)
      }
      .store(in: &cancellables)
  }

  private func refreshRecentTranscriptsMenu(_ transcripts: [String]) {
    let hasItems = !transcripts.isEmpty
    copyLastTranscriptItem?.isEnabled = hasItems
    repasteLastTranscriptItem?.isEnabled = hasItems
    recentTranscriptsMenuItem?.isEnabled = hasItems

    recentTranscriptsMenu.removeAllItems()
    guard hasItems else {
      let empty = NSMenuItem(title: "No recent transcripts", action: nil, keyEquivalent: "")
      empty.isEnabled = false
      recentTranscriptsMenu.addItem(empty)
      return
    }

    for text in transcripts {
      let item = NSMenuItem(
        title: Self.truncatedMenuTitle(for: text),
        action: #selector(copyRecentTranscriptItem(_:)),
        keyEquivalent: ""
      )
      item.target = self
      item.representedObject = text
      recentTranscriptsMenu.addItem(item)
    }

    recentTranscriptsMenu.addItem(.separator())
    let clearItem = NSMenuItem(title: "Clear Recent", action: #selector(clearRecentTranscripts), keyEquivalent: "")
    clearItem.target = self
    recentTranscriptsMenu.addItem(clearItem)
  }

  static func truncatedMenuTitle(for text: String, maxLength: Int = 42) -> String {
    let singleLine = text
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    guard singleLine.count > maxLength else {
      return singleLine
    }
    return String(singleLine.prefix(maxLength)) + "…"
  }

  private func updateIcon(for state: PipelineState) {
    guard let button = statusItem.button else {
      return
    }

    let symbolName: String
    switch state {
    case .idle:
      symbolName = "mic"
    case .recording:
      symbolName = "waveform"
    case .transcribing:
      symbolName = "ellipsis.circle"
    case .pasted:
      symbolName = "checkmark.circle"
    case .error:
      symbolName = "exclamationmark.triangle"
    }

    if let icon = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Friday") {
      icon.isTemplate = true
      button.title = "FR"
      button.image = icon
      button.imagePosition = .imageLeading
    } else {
      configureFallbackTitle()
    }
  }

  private func configureFallbackTitle() {
    guard let button = statusItem.button else {
      return
    }
    button.image = nil
    button.title = "FR"
    button.imagePosition = .noImage
    button.toolTip = "Friday"
  }

  @objc
  private func copyLastTranscript() {
    guard let last = controller?.recentTranscripts.first else {
      return
    }
    controller?.copyRecentTranscript(last)
  }

  @objc
  private func repasteLastTranscript() {
    guard let last = controller?.recentTranscripts.first else {
      return
    }
    controller?.repasteRecentTranscript(last)
  }

  @objc
  private func copyRecentTranscriptItem(_ sender: NSMenuItem) {
    guard let text = sender.representedObject as? String else {
      return
    }
    controller?.copyRecentTranscript(text)
  }

  @objc
  private func clearRecentTranscripts() {
    controller?.clearRecentTranscripts()
  }

  @objc
  private func openSettingsWindow() {
    controller?.openSettingsWindow()
  }

  @objc
  private func openSetupAssistant() {
    controller?.openSetupAssistant()
  }

  @objc
  private func toggleStartAtLogin() {
    guard let controller else {
      return
    }
    controller.setAutoStart(!controller.settings.autoStart)
  }

  @objc
  private func quitFriday() {
    NSApplication.shared.terminate(nil)
  }
}
