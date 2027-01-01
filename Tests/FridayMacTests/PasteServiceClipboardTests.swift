import Testing
import AppKit
@testable import FridayMac

struct PasteServiceClipboardTests {
  // Use an isolated, uniquely-named pasteboard so tests never touch the user's
  // real clipboard and can run in parallel without interfering with each other.
  private func makeScratchPasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("friday-test-\(UUID().uuidString)"))
  }

  @Test
  func snapshotRestoreRoundTripsMultipleItemsAndTypes() {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    let plain = NSPasteboardItem()
    plain.setString("hello world", forType: .string)
    let rich = NSPasteboardItem()
    rich.setString("https://example.com", forType: .string)
    rich.setString("<a href=\"https://example.com\">link</a>", forType: .html)
    pasteboard.clearContents()
    pasteboard.writeObjects([plain, rich])

    let service = PasteService()
    let snapshot = service.captureSnapshot(from: pasteboard)

    // Simulate Friday overwriting the clipboard with the transcribed text.
    pasteboard.clearContents()
    pasteboard.setString("TRANSCRIBED", forType: .string)

    service.restore(snapshot, to: pasteboard)

    let items = pasteboard.pasteboardItems ?? []
    #expect(items.count == 2)
    #expect(items.first?.string(forType: .string) == "hello world")
    let restoredRich = items.dropFirst().first
    #expect(restoredRich?.string(forType: .string) == "https://example.com")
    #expect(restoredRich?.string(forType: .html) == "<a href=\"https://example.com\">link</a>")
  }

  @Test
  func snapshotIsAValueCopyUnaffectedByLaterClipboardChanges() {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    let service = PasteService()
    let snapshot = service.captureSnapshot(from: pasteboard)

    // The clipboard changes after the snapshot is taken; restore must still
    // reproduce what was captured, not the later content.
    pasteboard.clearContents()
    pasteboard.setString("overwritten", forType: .string)

    service.restore(snapshot, to: pasteboard)

    #expect(pasteboard.string(forType: .string) == "original")
  }

  @Test
  func dictatedTextIsMarkedSoClipboardHistoryToolsSkipIt() throws {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    try PasteService().writeTransient("你好 Friday", to: pasteboard)

    #expect(pasteboard.string(forType: .string) == "你好 Friday")
    #expect(pasteboard.types?.contains(PasteService.transientMarker) == true)
  }

  @Test
  func restoredClipboardIsMarkedButKeepsOriginalContent() {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    pasteboard.clearContents()
    pasteboard.setString("original", forType: .string)

    let service = PasteService()
    let snapshot = service.captureSnapshot(from: pasteboard)
    pasteboard.clearContents()
    pasteboard.setString("TRANSCRIBED", forType: .string)

    service.restore(snapshot, to: pasteboard)

    #expect(pasteboard.string(forType: .string) == "original")
    #expect(pasteboard.types?.contains(PasteService.transientMarker) == true)
    #expect(pasteboard.types?.contains(PasteService.fridayInjectionMarker) != true)
  }

  @Test
  func rapidOverlappingPastesPreserveOriginalClipboardInsteadOfFirstTranscript() throws {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    pasteboard.clearContents()
    pasteboard.setString("user-original", forType: .string)

    let service = PasteService()
    let first = try service.prepareAndInject("first dictation", on: pasteboard, restoreClipboard: true)
    #expect(pasteboard.string(forType: .string) == "first dictation")

    let second = try service.prepareAndInject("second dictation", on: pasteboard, restoreClipboard: true)
    #expect(pasteboard.string(forType: .string) == "second dictation")

    // First restore fires late and must be ignored without clearing the pending original snapshot.
    if let snap1 = first.snapshot, let token1 = first.restoreToken {
      service.completeScheduledRestore(
        token: token1,
        snapshot: snap1,
        expectedChangeCount: first.changeCountAfterInjection,
        on: pasteboard
      )
    }
    #expect(pasteboard.string(forType: .string) == "second dictation")

    // Second restore fires and restores the user's original clipboard, not "first dictation".
    let snap2 = try #require(second.snapshot)
    let token2 = try #require(second.restoreToken)
    service.completeScheduledRestore(
      token: token2,
      snapshot: snap2,
      expectedChangeCount: second.changeCountAfterInjection,
      on: pasteboard
    )
    #expect(pasteboard.string(forType: .string) == "user-original")
  }

  @Test
  func externalCopyDuringPendingRestoreBecomesNewOriginalForNextPaste() throws {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    pasteboard.clearContents()
    pasteboard.setString("initial", forType: .string)

    let service = PasteService()
    let first = try service.prepareAndInject("first dictation", on: pasteboard, restoreClipboard: true)

    // User copies new text before the first restore timer fires.
    pasteboard.clearContents()
    pasteboard.setString("user-new-copy", forType: .string)

    let second = try service.prepareAndInject("second dictation", on: pasteboard, restoreClipboard: true)

    if let snap1 = first.snapshot, let token1 = first.restoreToken {
      service.completeScheduledRestore(
        token: token1,
        snapshot: snap1,
        expectedChangeCount: first.changeCountAfterInjection,
        on: pasteboard
      )
    }

    let snap2 = try #require(second.snapshot)
    let token2 = try #require(second.restoreToken)
    service.completeScheduledRestore(
      token: token2,
      snapshot: snap2,
      expectedChangeCount: second.changeCountAfterInjection,
      on: pasteboard
    )
    #expect(pasteboard.string(forType: .string) == "user-new-copy")
  }

  @Test
  func orphanedFridayInjectionIsNotCapturedAsUserClipboard() throws {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    let service = PasteService()
    try service.writeTransient("stale-injection", to: pasteboard)

    // Fresh service instance has no pending snapshot, yet detects fridayInjectionMarker.
    let nextService = PasteService()
    let prepared = try nextService.prepareAndInject("new-dictation", on: pasteboard, restoreClipboard: true)
    let snapshot = try #require(prepared.snapshot)
    #expect(snapshot.items.isEmpty)
  }

  @Test
  func captureSnapshotSkipsPayloadsExceedingByteBudget() throws {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    let item = NSPasteboardItem()
    item.setString("small", forType: .string)
    item.setData(Data(repeating: 0xAB, count: 2048), forType: .tiff)
    pasteboard.clearContents()
    pasteboard.writeObjects([item])

    let service = PasteService()
    let snapshot = service.captureSnapshot(from: pasteboard, maxBytes: 256)

    #expect(snapshot.items.count == 1)
    let firstItem = try #require(snapshot.items.first)
    let types = firstItem.map(\.type)
    #expect(types.contains(.string))
    #expect(!types.contains(.tiff))
  }

  @Test
  func oversizedOnlyClipboardDoesNotClearContentsOnRestore() {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    let oversized = NSPasteboardItem()
    oversized.setData(Data(repeating: 0xCD, count: 2048), forType: .tiff)
    pasteboard.clearContents()
    pasteboard.writeObjects([oversized])

    let service = PasteService()
    let snapshot = service.captureSnapshot(from: pasteboard, maxBytes: 256)
    #expect(snapshot.items.isEmpty)
    #expect(snapshot.wasOriginallyEmpty == false)

    // Restore must NOT call clearContents() when original content existed but exceeded budget.
    service.restore(snapshot, to: pasteboard)
    #expect(pasteboard.data(forType: .tiff)?.count == 2048)
  }

  @Test
  func captureSnapshotPrioritizesLightweightTextOverOversizedBinaryPayload() throws {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }

    let item = NSPasteboardItem()
    // Register oversized binary before string to ensure priority ordering does not depend on type order.
    item.setData(Data(repeating: 0xEF, count: 2048), forType: .tiff)
    item.setString("lightweight-text", forType: .string)
    pasteboard.clearContents()
    pasteboard.writeObjects([item])

    let service = PasteService()
    let snapshot = service.captureSnapshot(from: pasteboard, maxBytes: 64)
    let firstItem = try #require(snapshot.items.first)
    #expect(firstItem.map(\.type) == [.string])
  }

  @Test
  func genuinelyEmptyClipboardStillClearsOnRestore() throws {
    let pasteboard = makeScratchPasteboard()
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()

    let service = PasteService()
    let prepared = try service.prepareAndInject("dictated", on: pasteboard, restoreClipboard: true)
    let snapshot = try #require(prepared.snapshot)
    let token = try #require(prepared.restoreToken)
    #expect(snapshot.items.isEmpty)
    #expect(snapshot.wasOriginallyEmpty == true)

    service.completeScheduledRestore(
      token: token,
      snapshot: snapshot,
      expectedChangeCount: prepared.changeCountAfterInjection,
      on: pasteboard
    )
    #expect((pasteboard.pasteboardItems ?? []).isEmpty)
  }

  @Test
  func restoreDelayAdaptsToSlowAndNativeBundleIdentifiers() {
    #expect(PasteService.restoreDelay(for: "com.raycast.macos") == PasteService.slowAppRestoreDelay)
    #expect(PasteService.restoreDelay(for: "com.microsoft.VSCode") == PasteService.slowAppRestoreDelay)
    #expect(PasteService.restoreDelay(for: "com.electron.custom") == PasteService.slowAppRestoreDelay)
    #expect(PasteService.restoreDelay(for: "com.apple.Notes") == PasteService.defaultNativeRestoreDelay)
    #expect(PasteService.restoreDelay(for: nil) == PasteService.defaultUnknownRestoreDelay)
  }

  @Test
  @MainActor
  func resolveKeyCodeForVReturnsValidMacVirtualKeyCode() {
    let keyCode = PasteService().resolveKeyCodeForV()
    #expect(keyCode < 128)
  }
}
