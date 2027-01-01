import AppKit
import ApplicationServices
import Carbon
import Foundation

final class PasteService {
  /// Marker from the nspasteboard.org convention: clipboard history tools (Maccy, Paste, Raycast,
  /// Alfred, ...) skip anything carrying it. Friday only borrows the clipboard for a moment to
  /// paste, so neither the dictated text nor the user's restored content should land in history.
  static let transientMarker = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
  /// Private marker attached only to Friday's own transient paste payload (never to restored user
  /// items) so an overlapping or un-restored paste never snapshots Friday's dictated text as user data.
  static let fridayInjectionMarker = NSPasteboard.PasteboardType("com.friday.dictation.activePaste")

  static let defaultNativeRestoreDelay: TimeInterval = 0.5
  static let defaultUnknownRestoreDelay: TimeInterval = 0.75
  static let slowAppRestoreDelay: TimeInterval = 0.9
  static let maxSnapshotBytes: Int = 10 * 1024 * 1024

  private static let slowAppBundleIDs: Set<String> = [
    "com.raycast.macos",
    "com.google.Chrome",
    "com.google.Chrome.canary",
    "com.brave.Browser",
    "company.thebrowser.Browser",
    "com.microsoft.edgemac",
    "com.microsoft.VSCode",
    "com.microsoft.VSCodeInsiders",
    "com.todesktop.230313mzl4w4u92",
    "com.tinyspeck.slackmacgap",
    "notion.id",
    "com.hnc.Discord",
    "md.obsidian",
    "com.anthropic.claudefordesktop",
    "com.openai.chat",
    "com.linear",
    "com.figma.Desktop"
  ]

  private var activeRestoreToken: UUID?
  private var pendingOriginalSnapshot: PasteboardSnapshot?
  private var lastInjectedChangeCount: Int?
  private var cachedKeyCodeV: (sourceID: String, keyCode: CGKeyCode)?

  struct PasteboardPayload {
    let type: NSPasteboard.PasteboardType
    let data: Data
  }

  struct PasteboardSnapshot {
    let items: [[PasteboardPayload]]
    /// True only when the pasteboard genuinely had no non-transient user items before injection.
    /// When false and `items` is empty (e.g., all payloads exceeded `maxSnapshotBytes`), `restore`
    /// leaves the pasteboard untouched instead of calling `clearContents()`.
    let wasOriginallyEmpty: Bool

    init(items: [[PasteboardPayload]], wasOriginallyEmpty: Bool? = nil) {
      self.items = items
      self.wasOriginallyEmpty = wasOriginallyEmpty ?? items.isEmpty
    }
  }

  func paste(_ text: String, restoreClipboard: Bool) throws {
    try paste(text, restoreClipboard: restoreClipboard, targetBundleIdentifier: nil)
  }

  func paste(_ text: String, restoreClipboard: Bool, targetBundleIdentifier: String?) throws {
    let pasteboard = NSPasteboard.general
    let prepared = try prepareAndInject(text, on: pasteboard, restoreClipboard: restoreClipboard)

    try sendCommandV()

    if let snapshot = prepared.snapshot, let restoreToken = prepared.restoreToken {
      let delay = Self.restoreDelay(for: targetBundleIdentifier)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        self?.completeScheduledRestore(
          token: restoreToken,
          snapshot: snapshot,
          expectedChangeCount: prepared.changeCountAfterInjection,
          on: pasteboard
        )
      }
    }
  }

  func prepareAndInject(
    _ text: String,
    on pasteboard: NSPasteboard,
    restoreClipboard: Bool,
    maxSnapshotBytes: Int = PasteService.maxSnapshotBytes
  ) throws -> (snapshot: PasteboardSnapshot?, restoreToken: UUID?, changeCountAfterInjection: Int) {
    if !restoreClipboard {
      activeRestoreToken = nil
      pendingOriginalSnapshot = nil
      lastInjectedChangeCount = nil
      try writeTransient(text, to: pasteboard)
      return (nil, nil, pasteboard.changeCount)
    }

    let snapshot: PasteboardSnapshot
    if let pending = pendingOriginalSnapshot,
       activeRestoreToken != nil,
       pasteboard.changeCount == lastInjectedChangeCount {
      snapshot = pending
    } else if pasteboardCarriesFridayInjection(pasteboard) {
      snapshot = pendingOriginalSnapshot ?? PasteboardSnapshot(items: [], wasOriginallyEmpty: true)
    } else {
      snapshot = captureSnapshot(from: pasteboard, maxBytes: maxSnapshotBytes)
    }

    let restoreToken = UUID()
    pendingOriginalSnapshot = snapshot
    activeRestoreToken = restoreToken

    try writeTransient(text, to: pasteboard)
    let changeCountAfterInjection = pasteboard.changeCount
    lastInjectedChangeCount = changeCountAfterInjection
    return (snapshot, restoreToken, changeCountAfterInjection)
  }

  func completeScheduledRestore(
    token: UUID,
    snapshot: PasteboardSnapshot,
    expectedChangeCount: Int,
    on pasteboard: NSPasteboard
  ) {
    guard activeRestoreToken == token else {
      return
    }
    defer {
      activeRestoreToken = nil
      pendingOriginalSnapshot = nil
      lastInjectedChangeCount = nil
    }

    // Skip restore if user or another app already changed clipboard content.
    guard pasteboard.changeCount == expectedChangeCount else {
      return
    }
    restore(snapshot, to: pasteboard)
  }

  func copyToClipboard(_ text: String) throws {
    let pasteboard = NSPasteboard.general
    activeRestoreToken = nil
    pendingOriginalSnapshot = nil
    lastInjectedChangeCount = nil
    pasteboard.clearContents()
    guard pasteboard.setString(text, forType: .string) else {
      throw FridayError.pasteFailed
    }
  }

  /// Writes text that is only on the clipboard long enough to be pasted. Unlike `copyToClipboard`
  /// (the fallback where the user is meant to paste it themselves), it is marked so clipboard
  /// history tools do not record it.
  func writeTransient(_ text: String, to pasteboard: NSPasteboard) throws {
    pasteboard.clearContents()
    let item = NSPasteboardItem()
    guard
      item.setString(text, forType: .string),
      item.setData(Data(), forType: Self.transientMarker),
      item.setData(Data(), forType: Self.fridayInjectionMarker),
      pasteboard.writeObjects([item])
    else {
      throw FridayError.pasteFailed
    }
  }

  static func restoreDelay(for targetBundleIdentifier: String?) -> TimeInterval {
    guard let bundleID = targetBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
          !bundleID.isEmpty else {
      return defaultUnknownRestoreDelay
    }
    if slowAppBundleIDs.contains(bundleID) || bundleID.hasPrefix("com.electron.") {
      return slowAppRestoreDelay
    }
    return defaultNativeRestoreDelay
  }

  static func virtualKeyCode(
    forCharacter target: Character,
    layoutData: Data,
    keyboardType: UInt32 = UInt32(LMGetKbdType())
  ) -> CGKeyCode? {
    let expected = String(target).lowercased()
    return layoutData.withUnsafeBytes { rawBuffer -> CGKeyCode? in
      guard rawBuffer.count >= MemoryLayout<UCKeyboardLayout>.size,
            let layoutPtr = rawBuffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
        return nil
      }

      for keyCode in UInt16(0)..<UInt16(128) {
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var actualLength = 0
        let status = UCKeyTranslate(
          layoutPtr,
          keyCode,
          UInt16(kUCKeyActionDown),
          0,
          keyboardType,
          OptionBits(kUCKeyTranslateNoDeadKeysBit),
          &deadKeyState,
          chars.count,
          &actualLength,
          &chars
        )
        if status == noErr, actualLength > 0 {
          let produced = String(utf16CodeUnits: chars, count: actualLength).lowercased()
          if produced == expected {
            return CGKeyCode(keyCode)
          }
        }
      }
      return nil
    }
  }

  func resolveKeyCodeForV() -> CGKeyCode {
    guard Thread.isMainThread else {
      return cachedKeyCodeV?.keyCode ?? CGKeyCode(kVK_ANSI_V)
    }

    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else {
      return CGKeyCode(kVK_ANSI_V)
    }

    let sourceID: String
    if let rawID = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
      sourceID = Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String
    } else {
      sourceID = ""
    }

    if !sourceID.isEmpty, let cached = cachedKeyCodeV, cached.sourceID == sourceID {
      return cached.keyCode
    }

    guard let rawLayout = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
      return CGKeyCode(kVK_ANSI_V)
    }
    let layoutData = Unmanaged<CFData>.fromOpaque(rawLayout).takeUnretainedValue() as Data
    let resolved = Self.virtualKeyCode(forCharacter: "v", layoutData: layoutData) ?? CGKeyCode(kVK_ANSI_V)

    if !sourceID.isEmpty {
      cachedKeyCodeV = (sourceID: sourceID, keyCode: resolved)
    }
    return resolved
  }

  private func sendCommandV() throws {
    // Use `.privateState` so lingering physical modifier flags from the just-released
    // push-to-talk key cannot contaminate the synthesized Cmd+V keystroke.
    guard let source = CGEventSource(stateID: .privateState) else {
      throw FridayError.pasteFailed
    }

    let keyCodeV = resolveKeyCodeForV()

    guard
      let down = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false)
    else {
      throw FridayError.pasteFailed
    }

    down.flags = .maskCommand
    up.flags = .maskCommand

    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
  }

  private func pasteboardCarriesFridayInjection(_ pasteboard: NSPasteboard) -> Bool {
    guard let items = pasteboard.pasteboardItems, !items.isEmpty else {
      return false
    }
    return items.allSatisfy { $0.types.contains(Self.fridayInjectionMarker) }
  }

  private static func snapshotTypePriority(_ type: NSPasteboard.PasteboardType) -> Int {
    switch type {
    case .string, .URL, .fileURL:
      return 0
    case .rtf, .html:
      return 1
    default:
      return 2
    }
  }

  func captureSnapshot(
    from pasteboard: NSPasteboard,
    maxBytes: Int = PasteService.maxSnapshotBytes
  ) -> PasteboardSnapshot {
    var remainingBytes = max(0, maxBytes)
    var sawNonTransientContent = false
    let payload = (pasteboard.pasteboardItems ?? []).compactMap { item -> [PasteboardPayload]? in
      let candidateTypes = item.types
        .filter { $0 != Self.transientMarker && $0 != Self.fridayInjectionMarker }
        .sorted { Self.snapshotTypePriority($0) < Self.snapshotTypePriority($1) }

      if !candidateTypes.isEmpty {
        sawNonTransientContent = true
      }

      var itemPayloads: [PasteboardPayload] = []
      for type in candidateTypes {
        guard let data = item.data(forType: type) else {
          continue
        }
        guard data.count <= remainingBytes else {
          continue
        }
        remainingBytes -= data.count
        itemPayloads.append(PasteboardPayload(type: type, data: data))
      }
      return itemPayloads.isEmpty ? nil : itemPayloads
    }
    return PasteboardSnapshot(items: payload, wasOriginallyEmpty: !sawNonTransientContent)
  }

  func restore(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
    guard !snapshot.items.isEmpty else {
      if snapshot.wasOriginallyEmpty {
        pasteboard.clearContents()
      }
      return
    }

    pasteboard.clearContents()
    let pasteboardItems = snapshot.items.map { payloads -> NSPasteboardItem in
      let item = NSPasteboardItem()
      for payload in payloads {
        item.setData(payload.data, forType: payload.type)
      }
      // The user's own content was already recorded when they copied it; putting it back is not
      // a new copy, so history tools should not list it again.
      item.setData(Data(), forType: Self.transientMarker)
      return item
    }

    pasteboard.writeObjects(pasteboardItems)
  }
}
