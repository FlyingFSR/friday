import AppKit
import ApplicationServices
import Foundation

final class HotkeyService {
  enum Transition: Equatable {
    case pressed
    case released
  }

  enum KeyDownAction: Equatable {
    case cancelAndConsume
    case suppressChord
    case passThrough
  }

  static let escapeKeyCode: Int64 = 0x35

  private var eventTap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private var globalMonitor: Any?
  private var localMonitor: Any?
  // keyCode of the physical key currently holding push-to-talk down, if any.
  private var pressedKeyCode: Int64?
  private var chordSuppressed = false
  private var interceptEscape = false
  private(set) var selectedHotkey: PushToTalkKey = .rightCommand

  var onPress: (() -> Void)?
  var onRelease: (() -> Void)?
  var onCancel: (() -> Void)?
  var onChordSuppress: (() -> Void)?

  func start() throws {
    if let tap = eventTap {
      if CFMachPortIsValid(tap) {
        if !CGEvent.tapIsEnabled(tap: tap) {
          CGEvent.tapEnable(tap: tap, enable: true)
        }
        return
      }
      teardownEventTap()
    }

    if installEventTap() {
      teardownFallbackMonitors()
      return
    }

    guard globalMonitor == nil else {
      return
    }

    globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
      guard let self else { return }
      self.handleNSEvent(event)
    }

    guard globalMonitor != nil else {
      throw FridayError.hotkeyTapUnavailable
    }

    localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
      guard let self else { return event }
      let shouldConsume = self.handleNSEvent(event)
      return shouldConsume ? nil : event
    }
  }

  func ensureHealthy() throws {
    if let tap = eventTap {
      if CFMachPortIsValid(tap) {
        if !CGEvent.tapIsEnabled(tap: tap) {
          CGEvent.tapEnable(tap: tap, enable: true)
        }
        if CGEvent.tapIsEnabled(tap: tap) {
          return
        }
      }
      teardownEventTap()
    }

    if installEventTap() {
      teardownFallbackMonitors()
      return
    }

    if globalMonitor == nil {
      try start()
    }
  }

  func stop() {
    teardownEventTap()
    teardownFallbackMonitors()
    pressedKeyCode = nil
    chordSuppressed = false
    interceptEscape = false
  }

  var isRunning: Bool {
    eventTap != nil || globalMonitor != nil
  }

  var isHoldingPhysicalKey: Bool {
    pressedKeyCode != nil && !chordSuppressed
  }

  func isPressedKeyPhysicallyDown() -> Bool {
    guard let code = pressedKeyCode else {
      return false
    }
    let modifier = selectedHotkey.physicalKeys.first(where: { $0.keyCode == code })?.modifier
    return Self.isModifierPhysicallyDown(
      for: modifier,
      nsModifierFlags: NSEvent.modifierFlags,
      cgFlags: CGEventSource.flagsState(.combinedSessionState),
      keyStateCombined: CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
    )
  }

  static func isModifierPhysicallyDown(
    for modifier: PushToTalkModifier?,
    nsModifierFlags: NSEvent.ModifierFlags,
    cgFlags: CGEventFlags,
    keyStateCombined: Bool
  ) -> Bool {
    if keyStateCombined {
      return true
    }
    guard let modifier else {
      return false
    }
    switch modifier {
    case .command:
      return nsModifierFlags.contains(.command) || cgFlags.contains(.maskCommand)
    case .option:
      return nsModifierFlags.contains(.option) || cgFlags.contains(.maskAlternate)
    case .control:
      return nsModifierFlags.contains(.control) || cgFlags.contains(.maskControl)
    }
  }

  func setInterceptEscape(_ enabled: Bool) {
    interceptEscape = enabled
  }

  func resetPressedState() {
    pressedKeyCode = nil
    chordSuppressed = false
  }

  func setSelectedHotkey(_ hotkey: PushToTalkKey) {
    guard selectedHotkey != hotkey else {
      return
    }

    let shouldNotifyRelease = pressedKeyCode != nil && !chordSuppressed
    pressedKeyCode = nil
    chordSuppressed = false
    if shouldNotifyRelease {
      DispatchQueue.main.async { [weak self] in
        self?.onRelease?()
      }
    }
    selectedHotkey = hotkey
  }

  private func installEventTap() -> Bool {
    guard let tap = makeEventTap() else {
      return false
    }
    eventTap = tap
    runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    if let source = runLoopSource {
      CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
  }

  private func teardownEventTap() {
    if let source = runLoopSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    }
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
    }
    runLoopSource = nil
    eventTap = nil
  }

  private func teardownFallbackMonitors() {
    if let globalMonitor {
      NSEvent.removeMonitor(globalMonitor)
      self.globalMonitor = nil
    }
    if let localMonitor {
      NSEvent.removeMonitor(localMonitor)
      self.localMonitor = nil
    }
  }

  @discardableResult
  private func handleNSEvent(_ event: NSEvent) -> Bool {
    switch event.type {
    case .flagsChanged:
      handleFlagsChanged(
        keyCode: Int64(event.keyCode),
        activeModifiers: Self.activeModifiers(in: event.modifierFlags)
      )
      return false
    case .keyDown:
      return handleKeyDown(
        keyCode: Int64(event.keyCode),
        activeModifiers: Self.activeModifiers(in: event.modifierFlags),
        hasShift: event.modifierFlags.contains(.shift)
      )
    default:
      return false
    }
  }

  private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = eventTap {
        CGEvent.tapEnable(tap: tap, enable: true)
      }
      if pressedKeyCode != nil, !isPressedKeyPhysicallyDown() {
        let shouldFireRelease = !chordSuppressed
        pressedKeyCode = nil
        chordSuppressed = false
        if shouldFireRelease {
          DispatchQueue.main.async { [weak self] in
            self?.onRelease?()
          }
        }
      }
      return Unmanaged.passUnretained(event)
    }

    if type == .flagsChanged {
      handleFlagsChanged(
        keyCode: event.getIntegerValueField(.keyboardEventKeycode),
        activeModifiers: Self.activeModifiers(in: event.flags)
      )
      return Unmanaged.passUnretained(event)
    }

    if type == .keyDown {
      // O(1) fast path when idle so the active event tap never delays normal typing.
      if pressedKeyCode == nil, !interceptEscape {
        return Unmanaged.passUnretained(event)
      }
      let consumed = handleKeyDown(
        keyCode: event.getIntegerValueField(.keyboardEventKeycode),
        activeModifiers: Self.activeModifiers(in: event.flags),
        hasShift: event.flags.contains(.maskShift)
      )
      return consumed ? nil : Unmanaged.passUnretained(event)
    }

    return Unmanaged.passUnretained(event)
  }

  private func makeEventTap() -> CFMachPort? {
    let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
      | CGEventMask(1 << CGEventType.keyDown.rawValue)

    let callback: CGEventTapCallBack = { _, type, event, userInfo in
      guard let userInfo else {
        return Unmanaged.passUnretained(event)
      }

      let service = Unmanaged<HotkeyService>.fromOpaque(userInfo).takeUnretainedValue()
      return service.handleEvent(type: type, event: event)
    }

    return CGEvent.tapCreate(
      tap: .cgSessionEventTap,
      place: .headInsertEventTap,
      options: .defaultTap,
      eventsOfInterest: mask,
      callback: callback,
      userInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
    )
  }

  private func handleFlagsChanged(keyCode: Int64, activeModifiers: Set<PushToTalkModifier>) {
    switch Self.transition(
      for: selectedHotkey,
      keyCode: keyCode,
      activeModifiers: activeModifiers,
      pressedKeyCode: pressedKeyCode
    ) {
    case .pressed:
      pressedKeyCode = keyCode
      chordSuppressed = false
      DispatchQueue.main.async { [weak self] in
        self?.onPress?()
      }
    case .released:
      let wasSuppressed = chordSuppressed
      pressedKeyCode = nil
      chordSuppressed = false
      if !wasSuppressed {
        DispatchQueue.main.async { [weak self] in
          self?.onRelease?()
        }
      }
    case nil:
      break
    }
  }

  private func handleKeyDown(
    keyCode: Int64,
    activeModifiers: Set<PushToTalkModifier>,
    hasShift: Bool
  ) -> Bool {
    let action = Self.keyDownAction(
      keyCode: keyCode,
      activeModifiers: activeModifiers,
      hasShift: hasShift,
      pressedKeyCode: pressedKeyCode,
      interceptEscape: interceptEscape
    )
    switch action {
    case .cancelAndConsume:
      if pressedKeyCode != nil {
        chordSuppressed = true
      }
      DispatchQueue.main.async { [weak self] in
        self?.onCancel?()
      }
      return true
    case .suppressChord:
      if !chordSuppressed {
        chordSuppressed = true
        DispatchQueue.main.async { [weak self] in
          self?.onChordSuppress?()
        }
      }
      return false
    case .passThrough:
      return false
    }
  }

  static func keyDownAction(
    keyCode: Int64,
    activeModifiers: Set<PushToTalkModifier>,
    hasShift: Bool = false,
    pressedKeyCode: Int64?,
    interceptEscape: Bool
  ) -> KeyDownAction {
    if keyCode == escapeKeyCode {
      if interceptEscape {
        // Allow Esc while holding the PTT key (recording) OR bare Esc (no Cmd/Opt/Ctrl/Shift) while transcribing.
        if pressedKeyCode != nil || (activeModifiers.isEmpty && !hasShift) {
          return .cancelAndConsume
        }
      }
      return .passThrough
    }

    if pressedKeyCode != nil {
      return .suppressChord
    }
    return .passThrough
  }

  static func transition(
    for hotkey: PushToTalkKey,
    keyCode: Int64,
    activeModifiers: Set<PushToTalkModifier>,
    pressedKeyCode: Int64?
  ) -> Transition? {
    if let pressedKeyCode {
      // flagsChanged is emitted for the held physical key's transition.
      // Release even if the same modifier on the other side is still held;
      // ignore the other accepted key while one is already holding.
      return keyCode == pressedKeyCode ? .released : nil
    }
    guard let key = hotkey.physicalKeys.first(where: { $0.keyCode == keyCode }) else {
      return nil
    }
    return activeModifiers.contains(key.modifier) ? .pressed : nil
  }

  private static func activeModifiers(in flags: CGEventFlags) -> Set<PushToTalkModifier> {
    var modifiers: Set<PushToTalkModifier> = []
    if flags.contains(.maskCommand) { modifiers.insert(.command) }
    if flags.contains(.maskAlternate) { modifiers.insert(.option) }
    if flags.contains(.maskControl) { modifiers.insert(.control) }
    return modifiers
  }

  private static func activeModifiers(in flags: NSEvent.ModifierFlags) -> Set<PushToTalkModifier> {
    var modifiers: Set<PushToTalkModifier> = []
    if flags.contains(.command) { modifiers.insert(.command) }
    if flags.contains(.option) { modifiers.insert(.option) }
    if flags.contains(.control) { modifiers.insert(.control) }
    return modifiers
  }
}
