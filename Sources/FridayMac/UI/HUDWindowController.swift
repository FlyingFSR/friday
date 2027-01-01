import AppKit
import ApplicationServices
import SwiftUI

@MainActor
final class HUDWindowController {
  private let viewModel = HUDViewModel()
  private let panel: NSPanel
  private let hostingView: NSHostingView<HUDView>
  private var placement: HUDPlacement = .bottomCenter
  private var hasAnchoredCurrentSession = false
  private var anchoredVisibleFrame: NSRect?

  nonisolated static let bottomCenterMargin: CGFloat = 80

  init() {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 160, height: 34),
      styleMask: [.nonactivatingPanel, .borderless],
      backing: .buffered,
      defer: true
    )
    panel.isReleasedWhenClosed = false
    // The window shadow follows the pill's opaque pixels, so it hugs the rounded shape.
    panel.hasShadow = true
    panel.level = .floating
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.ignoresMouseEvents = true

    let hostingView = NSHostingView(rootView: HUDView(model: viewModel))
    hostingView.wantsLayer = true
    hostingView.layer?.backgroundColor = NSColor.clear.cgColor
    panel.contentView = hostingView

    self.panel = panel
    self.hostingView = hostingView
  }

  func setPlacement(_ placement: HUDPlacement) {
    self.placement = placement
  }

  func show(
    state: PipelineState,
    message: String,
    duration: TimeInterval?,
    showsCompletionCheck: Bool = false
  ) {
    if state == .recording, viewModel.state != .recording {
      viewModel.resetLevels()
    }
    viewModel.state = state
    viewModel.message = message
    viewModel.duration = duration
    viewModel.showsCompletionCheck = showsCompletionCheck

    resizePanelToFitContent()

    if !hasAnchoredCurrentSession || !panel.isVisible {
      anchorPanelForCurrentSession()
      hasAnchoredCurrentSession = true
    } else if placement == .bottomCenter, let visibleFrame = anchoredVisibleFrame {
      let origin = Self.bottomCenterOrigin(
        panelSize: panel.frame.size,
        visibleFrame: visibleFrame,
        bottomMargin: Self.bottomCenterMargin
      )
      panel.setFrameOrigin(origin)
    }

    if !panel.isVisible {
      panel.orderFrontRegardless()
    }
  }

  func update(level: Float) {
    viewModel.push(level: level)
  }

  /// Updates only the recording timer label without triggering panel layout or repositioning.
  func update(duration: TimeInterval) {
    viewModel.duration = duration
  }

  func hide() {
    viewModel.showsCompletionCheck = false
    hasAnchoredCurrentSession = false
    anchoredVisibleFrame = nil
    panel.orderOut(nil)
  }

  private func resizePanelToFitContent() {
    hostingView.layoutSubtreeIfNeeded()
    let fitting = hostingView.fittingSize
    let targetWidth = ceil(fitting.width)
    let targetHeight = ceil(fitting.height)
    let current = panel.contentRect(forFrameRect: panel.frame).size

    guard abs(current.width - targetWidth) > 0.5 || abs(current.height - targetHeight) > 0.5 else {
      return
    }

    panel.setContentSize(NSSize(width: targetWidth, height: targetHeight))
    panel.invalidateShadow()
  }

  private func anchorPanelForCurrentSession() {
    switch placement {
    case .bottomCenter:
      anchorPanelAtBottomCenter()
    case .nearCursor:
      anchoredVisibleFrame = nil
      anchorPanelNearCursor()
    }
  }

  private func anchorPanelAtBottomCenter() {
    let screen = activeScreenForHUD()
    guard let screen else {
      anchorPanelNearCursor()
      return
    }
    anchoredVisibleFrame = screen.visibleFrame
    let origin = Self.bottomCenterOrigin(
      panelSize: panel.frame.size,
      visibleFrame: screen.visibleFrame,
      bottomMargin: Self.bottomCenterMargin
    )
    panel.setFrameOrigin(origin)
  }

  private func anchorPanelNearCursor() {
    let mouse = NSEvent.mouseLocation
    let size = panel.frame.size

    guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) else {
      panel.setFrameOrigin(NSPoint(x: mouse.x, y: mouse.y))
      return
    }

    let x = max(screen.visibleFrame.minX + 12, min(mouse.x + 16, screen.visibleFrame.maxX - size.width - 12))
    let y = max(screen.visibleFrame.minY + 12, min(mouse.y - size.height - 20, screen.visibleFrame.maxY - size.height - 12))
    panel.setFrameOrigin(NSPoint(x: x, y: y))
  }

  private func activeScreenForHUD() -> NSScreen? {
    if let focusedScreen = screenContainingFocusedWindow() {
      return focusedScreen
    }
    let mouse = NSEvent.mouseLocation
    if let mouseScreen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
      return mouseScreen
    }
    return NSScreen.main ?? NSScreen.screens.first
  }

  private func screenContainingFocusedWindow() -> NSScreen? {
    guard AXIsProcessTrusted() else {
      return nil
    }

    let systemWide = AXUIElementCreateSystemWide()
    var focusedAppValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(
      systemWide,
      kAXFocusedApplicationAttribute as CFString,
      &focusedAppValue
    ) == .success, let focusedAppValue else {
      return nil
    }

    let focusedApp = focusedAppValue as! AXUIElement
    var focusedWindowValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(
      focusedApp,
      kAXFocusedWindowAttribute as CFString,
      &focusedWindowValue
    ) == .success, let focusedWindowValue else {
      return nil
    }

    let focusedWindow = focusedWindowValue as! AXUIElement
    var positionValue: CFTypeRef?
    var sizeValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(focusedWindow, kAXPositionAttribute as CFString, &positionValue) == .success,
          AXUIElementCopyAttributeValue(focusedWindow, kAXSizeAttribute as CFString, &sizeValue) == .success,
          let positionValue,
          let sizeValue else {
      return nil
    }

    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
          AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
          size.width > 0,
          size.height > 0 else {
      return nil
    }

    let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
    guard let primaryHeight = primaryScreen?.frame.height else {
      return nil
    }

    // Accessibility window coordinates use Quartz top-left origin relative to the primary display.
    let centerPoint = NSPoint(
      x: origin.x + size.width / 2,
      y: primaryHeight - (origin.y + size.height / 2)
    )
    return NSScreen.screens.first(where: { $0.frame.contains(centerPoint) })
  }

  nonisolated static func bottomCenterOrigin(
    panelSize: NSSize,
    visibleFrame: NSRect,
    bottomMargin: CGFloat = bottomCenterMargin
  ) -> NSPoint {
    let x = max(
      visibleFrame.minX + 12,
      min(visibleFrame.midX - panelSize.width / 2, visibleFrame.maxX - panelSize.width - 12)
    )
    let y = max(
      visibleFrame.minY + 12,
      min(visibleFrame.minY + bottomMargin, visibleFrame.maxY - panelSize.height - 12)
    )
    return NSPoint(x: x, y: y)
  }
}
