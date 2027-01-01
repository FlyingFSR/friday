import Foundation
import Qwen3ASR
import Testing
@testable import FridayMac

@MainActor
struct FridayControllerPipelineTests {
  @Test
  func oldIdleResetDoesNotOverrideNewRecordingSession() async throws {
    let settingsStore = MockSettingsStore()
    let permissionService = MockPermissionService(allGranted: true)
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let pasteService = MockPasteService()
    let transcriptionService = MockTranscriptionService()
    transcriptionService.handler = { _ in
      TranscriptionResult(
        text: "hello world",
        detectedLanguage: .en,
        durationMs: 120,
        artifactPaths: []
      )
    }

    let controller = makeController(
      settingsStore: settingsStore,
      permissionService: permissionService,
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: pasteService,
      transcriptionService: transcriptionService
    )

    hotkeyService.triggerPress()
    hotkeyService.triggerRelease()

    for _ in 0..<20 {
      if controller.pipelineState == .pasted {
        break
      }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    #expect(controller.pipelineState == .pasted)

    hotkeyService.triggerPress()
    for _ in 0..<20 {
      if controller.pipelineState == .recording {
        break
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    #expect(controller.pipelineState == .recording)

    try await Task.sleep(nanoseconds: 1_000_000_000)
    #expect(controller.pipelineState == .recording)
  }

  @Test
  func transcriptionFailureStillCleansWavAndTxtArtifacts() async throws {
    let settingsStore = MockSettingsStore()
    let permissionService = MockPermissionService(allGranted: true)
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let pasteService = MockPasteService()
    let transcriptionService = MockTranscriptionService()
    let fileManager = FileManager.default

    let tempDirectory = fileManager.temporaryDirectory
    let wavPath = tempDirectory.appendingPathComponent("friday-test-\(UUID().uuidString).wav").path
    let txtPath = tempDirectory.appendingPathComponent("friday-test-\(UUID().uuidString).txt").path
    _ = fileManager.createFile(atPath: wavPath, contents: Data("wav".utf8))

    audioCaptureService.nextRecording = RecordingResult(
      fileURL: URL(fileURLWithPath: wavPath),
      duration: 0.8
    )
    transcriptionService.handler = { _ in
      _ = fileManager.createFile(atPath: txtPath, contents: Data("artifact".utf8))
      throw TranscriptionFailure(reason: "forced failure", artifactPaths: [txtPath])
    }

    let controller = makeController(
      settingsStore: settingsStore,
      permissionService: permissionService,
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: pasteService,
      transcriptionService: transcriptionService
    )
    #expect(controller.pipelineState == .idle)

    hotkeyService.triggerPress()
    hotkeyService.triggerRelease()
    try await Task.sleep(nanoseconds: 350_000_000)

    #expect(!fileManager.fileExists(atPath: wavPath))
    #expect(!fileManager.fileExists(atPath: txtPath))
  }

  @Test
  func engineErrorSurfacesWithoutRetry() async throws {
    let settingsStore = MockSettingsStore()
    let permissionService = MockPermissionService(allGranted: true)
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let pasteService = MockPasteService()
    let transcriptionService = MockTranscriptionService()

    // The engine runs in-process: there is no server to restart, so a failure is
    // reported once instead of being retried.
    transcriptionService.handler = { _ in
      throw FridayError.speechEngineNotReady
    }

    let controller = makeController(
      settingsStore: settingsStore,
      permissionService: permissionService,
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: pasteService,
      transcriptionService: transcriptionService
    )

    hotkeyService.triggerPress()
    hotkeyService.triggerRelease()

    for _ in 0..<40 {
      if controller.pipelineState == .error {
        break
      }
      try await Task.sleep(nanoseconds: 50_000_000)
    }

    #expect(controller.pipelineState == .error)
    #expect(transcriptionService.callCount == 1)
    #expect(pasteService.pastedText == nil)
  }

  @Test
  func speechEngineLoadSkipsWhenModelIsMissing() async throws {
    let settingsStore = MockSettingsStore()
    settingsStore.current.installedModels = []
    let modelManager = MockModelManager()
    modelManager.installed = []
    let speechEngine = MockSpeechEngine()

    let controller = makeController(
      settingsStore: settingsStore,
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: MockHotkeyService(),
      audioCaptureService: MockAudioCaptureService(),
      pasteService: MockPasteService(),
      transcriptionService: MockTranscriptionService(),
      modelManager: modelManager,
      speechEngine: speechEngine
    )
    controller.settings = settingsStore.current

    await controller.loadSpeechEngineIfModelReady()

    #expect(modelManager.ensureAttempts == 0)
    #expect(speechEngine.loadedDirectories.isEmpty)
  }

  @Test
  func installModelLoadsSpeechEngineAfterModelBecomesReady() async throws {
    let settingsStore = MockSettingsStore()
    settingsStore.current.installedModels = []
    let modelManager = MockModelManager()
    modelManager.installed = []
    let speechEngine = MockSpeechEngine()

    let controller = makeController(
      settingsStore: settingsStore,
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: MockHotkeyService(),
      audioCaptureService: MockAudioCaptureService(),
      pasteService: MockPasteService(),
      transcriptionService: MockTranscriptionService(),
      modelManager: modelManager,
      speechEngine: speechEngine
    )
    controller.settings = settingsStore.current

    controller.installModel(.qwen3ASR)
    for _ in 0..<40 {
      if !speechEngine.loadedDirectories.isEmpty {
        break
      }
      try await Task.sleep(nanoseconds: 25_000_000)
    }

    #expect(modelManager.ensureAttempts == 2)
    #expect(speechEngine.loadedDirectories == [URL(fileURLWithPath: "/tmp/mock-model")])
  }

  @Test
  func changingPushToTalkKeyPersistsAndReconfiguresListener() async throws {
    let settingsStore = MockSettingsStore()
    let hotkeyService = MockHotkeyService()
    let controller = makeController(
      settingsStore: settingsStore,
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: MockAudioCaptureService(),
      pasteService: MockPasteService(),
      transcriptionService: MockTranscriptionService()
    )

    controller.setPushToTalkKey(.rightOption)
    for _ in 0..<20 {
      if settingsStore.current.pushToTalkKey == .rightOption,
         hotkeyService.selectedHotkey == .rightOption {
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    #expect(controller.settings.pushToTalkKey == .rightOption)
    #expect(settingsStore.current.pushToTalkKey == .rightOption)
    #expect(hotkeyService.selectedHotkey == .rightOption)
  }

  private func makeController(
    settingsStore: MockSettingsStore,
    permissionService: MockPermissionService,
    hotkeyService: MockHotkeyService,
    audioCaptureService: MockAudioCaptureService,
    pasteService: MockPasteService,
    transcriptionService: MockTranscriptionService,
    postProcessService: MockPostProcessService = MockPostProcessService(),
    hudController: MockHUDController? = nil,
    modelManager: MockModelManager = MockModelManager(),
    speechEngine: MockSpeechEngine = MockSpeechEngine(),
    diagnosticsLogURL: URL? = nil
  ) -> FridayController {
    FridayController(
      dependencies: FridayDependencies(
        settingsStore: settingsStore,
        permissionService: permissionService,
        hotkeyService: hotkeyService,
        audioCaptureService: audioCaptureService,
        postProcessService: postProcessService,
        focusSafetyService: MockFocusSafetyService(),
        pasteService: pasteService,
        autoLaunchService: MockAutoLaunchService(),
        hudController: hudController ?? MockHUDController(),
        modelManager: modelManager,
        transcriptionService: transcriptionService,
        speechEngine: speechEngine,
        fileManager: .default,
        diagnosticsLogURL: diagnosticsLogURL
      )
    )
  }

  private func makeLoggingController(diagnosticsLogURL: URL?) -> FridayController {
    makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: MockHotkeyService(),
      audioCaptureService: MockAudioCaptureService(),
      pasteService: MockPasteService(),
      transcriptionService: MockTranscriptionService(),
      diagnosticsLogURL: diagnosticsLogURL
    )
  }

  @Test
  func logStaysInMemoryWhenNoLogFileIsGiven() {
    let controller = makeLoggingController(diagnosticsLogURL: nil)

    controller.log("in-memory only")

    #expect(controller.diagnostics.first?.hasSuffix("in-memory only") == true)
    #expect(controller.diagnosticsLogURL == nil)
  }

  @Test
  func logIsAppendedToTheGivenFile() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("friday-log-test-\(UUID().uuidString)", isDirectory: true)
    let logURL = directory.appendingPathComponent("diagnostics.log")
    defer { try? FileManager.default.removeItem(at: directory) }

    let controller = makeLoggingController(diagnosticsLogURL: logURL)
    controller.log("first line")
    controller.log("second line")

    let lines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n")
    #expect(lines.count == 2)
    #expect(lines.last?.hasSuffix("second line") == true)
  }

  @Test
  func realAppWritesToApplicationSupportLog() {
    let url = FridayDependencies.defaultDiagnosticsLogURL()
    #expect(url.path.hasSuffix("/Friday/Logs/diagnostics.log"))
  }

  @Test
  func missingAccessibilitySkipsCmdVAndCopiesToClipboard() async throws {
    let permissionService = MockPermissionService(microphone: true, accessibility: false, inputMonitoring: true)
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let pasteService = MockPasteService()
    let transcriptionService = MockTranscriptionService()
    transcriptionService.handler = { _ in
      TranscriptionResult(text: "hello fallback", detectedLanguage: .en, durationMs: 40)
    }

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: permissionService,
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: pasteService,
      transcriptionService: transcriptionService
    )

    hotkeyService.triggerPress()
    hotkeyService.triggerRelease()

    for _ in 0..<30 {
      if controller.pipelineState == .pasted { break }
      try await Task.sleep(nanoseconds: 25_000_000)
    }

    #expect(controller.pipelineState == .pasted)
    #expect(pasteService.pastedText == nil)
    #expect(pasteService.copiedText == "hello fallback")
    #expect(controller.statusMessage == "Copied (grant Accessibility to auto-paste)")
    #expect(controller.recentTranscripts == ["hello fallback"])
  }

  @Test
  func shortTapSilentlyResetsToIdleAndDeletesWav() async throws {
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let transcriptionService = MockTranscriptionService()
    let hudController = MockHUDController()
    let fileManager = FileManager.default
    let wavPath = fileManager.temporaryDirectory.appendingPathComponent("friday-short-\(UUID().uuidString).wav").path
    _ = fileManager.createFile(atPath: wavPath, contents: Data("short".utf8))
    audioCaptureService.nextRecording = RecordingResult(fileURL: URL(fileURLWithPath: wavPath), duration: 0.12)

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: MockPasteService(),
      transcriptionService: transcriptionService,
      hudController: hudController
    )

    hotkeyService.triggerPress()
    hotkeyService.triggerRelease()
    var waited = 0
    while waited < 200, controller.pipelineState != .idle || fileManager.fileExists(atPath: wavPath) {
      try await Task.sleep(nanoseconds: 10_000_000)
      waited += 1
    }

    #expect(controller.pipelineState == .idle)
    #expect(transcriptionService.callCount == 0)
    #expect(!fileManager.fileExists(atPath: wavPath))
    #expect(hotkeyService.escapeInterceptEnabled == false)
    #expect(hudController.hideCount >= 1)
  }

  @Test
  func chordSuppressionCancelsRecordingSilently() async throws {
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let transcriptionService = MockTranscriptionService()

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: MockPasteService(),
      transcriptionService: transcriptionService
    )

    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 30_000_000)
    #expect(controller.pipelineState == .recording)

    hotkeyService.triggerChordSuppress()
    try await Task.sleep(nanoseconds: 30_000_000)

    #expect(controller.pipelineState == .idle)
    #expect(audioCaptureService.cancelSessionCount == 1)
    #expect(transcriptionService.callCount == 0)
    #expect(hotkeyService.escapeInterceptEnabled == false)
  }

  @Test
  func escapeCancelsRecordingAndTranscribingWithoutErrorFlash() async throws {
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let pasteService = MockPasteService()
    let transcriptionService = MockTranscriptionService()

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: pasteService,
      transcriptionService: transcriptionService
    )

    // 1. Cancel during recording.
    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 30_000_000)
    #expect(controller.pipelineState == .recording)
    #expect(hotkeyService.escapeInterceptEnabled == true)

    hotkeyService.triggerCancel()
    try await Task.sleep(nanoseconds: 30_000_000)
    #expect(controller.pipelineState == .idle)
    #expect(audioCaptureService.cancelSessionCount == 1)
    #expect(hotkeyService.escapeInterceptEnabled == false)

    // 2. Cancel during in-flight transcription.
    transcriptionService.handler = { _ in
      try await Task.sleep(nanoseconds: 2_000_000_000)
      return TranscriptionResult(text: "should not paste", detectedLanguage: .en, durationMs: 2000)
    }

    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 20_000_000)
    hotkeyService.triggerRelease()
    for _ in 0..<20 {
      if controller.pipelineState == .transcribing { break }
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    #expect(controller.pipelineState == .transcribing)
    #expect(hotkeyService.escapeInterceptEnabled == true)

    hotkeyService.triggerCancel()
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(controller.pipelineState == .idle)
    #expect(pasteService.pastedText == nil)
    #expect(hotkeyService.escapeInterceptEnabled == false)
  }

  @Test
  func transcriptionWatchdogRecoversHungTranscription() async throws {
    let hotkeyService = MockHotkeyService()
    let audioCaptureService = MockAudioCaptureService()
    let pasteService = MockPasteService()
    let transcriptionService = MockTranscriptionService()
    transcriptionService.handler = { _ in
      try await Task.sleep(nanoseconds: 5_000_000_000)
      return TranscriptionResult(text: "too late", detectedLanguage: .en, durationMs: 5000)
    }

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: audioCaptureService,
      pasteService: pasteService,
      transcriptionService: transcriptionService
    )
    controller.transcriptionWatchdogOverrideSeconds = 0.08

    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 20_000_000)
    hotkeyService.triggerRelease()

    for _ in 0..<30 {
      if controller.pipelineState == .error { break }
      try await Task.sleep(nanoseconds: 20_000_000)
    }

    #expect(controller.pipelineState == .error)
    #expect(controller.statusMessage == "Transcription timed out.")
    #expect(pasteService.pastedText == nil)
    #expect(hotkeyService.escapeInterceptEnabled == false)
  }

  @Test
  func removeFillerWordsSettingIsForwardedToPostProcessService() async throws {
    let hotkeyService = MockHotkeyService()
    let postProcessService = MockPostProcessService()
    let transcriptionService = MockTranscriptionService()
    transcriptionService.handler = { _ in
      TranscriptionResult(text: "呃，测试一下", detectedLanguage: .zh, durationMs: 50)
    }

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: MockAudioCaptureService(),
      pasteService: MockPasteService(),
      transcriptionService: transcriptionService,
      postProcessService: postProcessService
    )
    controller.settings.removeFillerWords = false

    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 20_000_000)
    hotkeyService.triggerRelease()

    for _ in 0..<30 {
      if controller.pipelineState == .pasted { break }
      try await Task.sleep(nanoseconds: 20_000_000)
    }

    #expect(postProcessService.lastRemoveFillerWords == false)
  }

  @Test
  func recentTranscriptsKeepsNewestFiveInMemoryAndClearsOnShutdown() {
    let controller = makeLoggingController(diagnosticsLogURL: nil)

    for index in 1...7 {
      controller.recordRecentTranscript("item \(index)")
    }
    // Consecutive duplicate is ignored.
    controller.recordRecentTranscript("item 7")

    #expect(controller.recentTranscripts == ["item 7", "item 6", "item 5", "item 4", "item 3"])

    controller.shutdown()
    #expect(controller.recentTranscripts.isEmpty)
  }

  @Test
  func recordingTimerUpdatesHUDDurationWithoutReCallingShow() async throws {
    let hotkeyService = MockHotkeyService()
    let hudController = MockHUDController()

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: MockAudioCaptureService(),
      pasteService: MockPasteService(),
      transcriptionService: MockTranscriptionService(),
      hudController: hudController
    )

    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 160_000_000)

    #expect(hudController.showCount == 1)
    #expect(hudController.durationUpdateCount >= 2)
    #expect(hudController.lastPlacement == .bottomCenter)

    hotkeyService.triggerCancel()
    try await Task.sleep(nanoseconds: 20_000_000)
  }

  @Test
  func hudBottomCenterOriginCentersAndClampsWithinVisibleFrame() {
    let visibleFrame = NSRect(x: 0, y: 40, width: 1440, height: 860)
    let origin = HUDWindowController.bottomCenterOrigin(
      panelSize: NSSize(width: 200, height: 48),
      visibleFrame: visibleFrame
    )
    #expect(origin.x == 620)
    #expect(origin.y == 120)

    #expect(StatusBarController.truncatedMenuTitle(for: "hello\n   world") == "hello world")
    #expect(StatusBarController.truncatedMenuTitle(for: String(repeating: "a", count: 50), maxLength: 10) == "aaaaaaaaaa…")
  }

  @Test
  func recentTranscriptActionsWhileRecordingDoNotClobberRecordingState() async throws {
    let hotkeyService = MockHotkeyService()
    let pasteService = MockPasteService()
    let hudController = MockHUDController()

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: MockAudioCaptureService(),
      pasteService: pasteService,
      transcriptionService: MockTranscriptionService(),
      hudController: hudController
    )

    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 30_000_000)
    #expect(controller.pipelineState == .recording)
    let showsBefore = hudController.showCount

    controller.copyRecentTranscript("saved earlier")
    controller.repasteRecentTranscript("saved earlier")

    // Wait longer than copyRecentTranscript's 0.9s idle-reset timer to confirm recording survives.
    try await Task.sleep(nanoseconds: 1_050_000_000)

    #expect(controller.pipelineState == .recording)
    #expect(pasteService.copiedText == "saved earlier")
    #expect(pasteService.pastedText == nil)
    #expect(hudController.showCount == showsBefore)

    hotkeyService.triggerCancel()
    try await Task.sleep(nanoseconds: 20_000_000)
  }

  @Test
  func watchdogFiresEvenWhenSpeechEngineIsLoadedCheckBlocks() async throws {
    let hotkeyService = MockHotkeyService()
    let pasteService = MockPasteService()
    let speechEngine = MockSpeechEngine()
    speechEngine.isLoadedDelayNanoseconds = 5_000_000_000
    let transcriptionService = MockTranscriptionService()
    transcriptionService.handler = { _ in
      TranscriptionResult(text: "should not reach", detectedLanguage: .en, durationMs: 10)
    }

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: MockAudioCaptureService(),
      pasteService: pasteService,
      transcriptionService: transcriptionService,
      speechEngine: speechEngine
    )
    controller.transcriptionWatchdogOverrideSeconds = 0.08

    hotkeyService.triggerPress()
    try await Task.sleep(nanoseconds: 20_000_000)
    hotkeyService.triggerRelease()

    for _ in 0..<30 {
      if controller.pipelineState == .error { break }
      try await Task.sleep(nanoseconds: 20_000_000)
    }

    #expect(controller.pipelineState == .error)
    #expect(controller.statusMessage == "Transcription timed out.")
    #expect(pasteService.pastedText == nil)
    #expect(transcriptionService.callCount == 0)
  }

  @Test
  func recordingDoesNotPrematurelyStopWhenPhysicalKeyPollNeverReadsTrue() async throws {
    let hotkeyService = MockHotkeyService()
    hotkeyService.isHoldingPhysicalKey = true
    hotkeyService.physicalKeyDown = false

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: MockAudioCaptureService(),
      pasteService: MockPasteService(),
      transcriptionService: MockTranscriptionService()
    )

    hotkeyService.triggerPress()
    // Wait past multiple 200 ms poll ticks (which previously cut off recording at 400 ms).
    try await Task.sleep(nanoseconds: 650_000_000)

    #expect(controller.pipelineState == .recording)

    hotkeyService.triggerCancel()
    try await Task.sleep(nanoseconds: 20_000_000)
  }

  @Test
  func droppedKeyUpSynthesizesReleaseAfterTrueToFalseTransition() async throws {
    let hotkeyService = MockHotkeyService()
    hotkeyService.isHoldingPhysicalKey = true
    hotkeyService.physicalKeyDown = true
    let pasteService = MockPasteService()
    let transcriptionService = MockTranscriptionService()
    transcriptionService.handler = { _ in
      TranscriptionResult(text: "recovered dictation", detectedLanguage: .en, durationMs: 40)
    }

    let controller = makeController(
      settingsStore: MockSettingsStore(),
      permissionService: MockPermissionService(allGranted: true),
      hotkeyService: hotkeyService,
      audioCaptureService: MockAudioCaptureService(),
      pasteService: pasteService,
      transcriptionService: transcriptionService
    )

    hotkeyService.triggerPress()
    // Allow at least one 200 ms poll tick to observe the key physically down.
    try await Task.sleep(nanoseconds: 280_000_000)
    #expect(controller.pipelineState == .recording)

    // Simulate a dropped key-up event: physical key is now up without onRelease firing.
    hotkeyService.physicalKeyDown = false
    for _ in 0..<40 {
      if controller.pipelineState == .pasted { break }
      try await Task.sleep(nanoseconds: 25_000_000)
    }

    #expect(controller.pipelineState == .pasted)
    #expect(pasteService.pastedText == "recovered dictation")
  }
}

private final class MockSettingsStore: SettingsStoreControlling {
  var current = FridaySettings.default

  func load() async -> FridaySettings {
    current
  }

  func update(_ mutate: (inout FridaySettings) -> Void) async -> FridaySettings {
    mutate(&current)
    return current
  }
}

private final class MockPermissionService: PermissionServicing {
  let microphone: Bool
  let accessibility: Bool
  let inputMonitoring: Bool

  init(allGranted: Bool) {
    microphone = allGranted
    accessibility = allGranted
    inputMonitoring = allGranted
  }

  init(microphone: Bool, accessibility: Bool, inputMonitoring: Bool) {
    self.microphone = microphone
    self.accessibility = accessibility
    self.inputMonitoring = inputMonitoring
  }

  func snapshot() -> PermissionSnapshot {
    PermissionSnapshot(microphone: microphone, accessibility: accessibility, inputMonitoring: inputMonitoring)
  }

  func microphoneGranted() -> Bool { microphone }
  func requestMicrophone() async -> Bool { microphone }
  func accessibilityGranted() -> Bool { accessibility }
  func requestAccessibilityPrompt() -> Bool { accessibility }
  func inputMonitoringGranted() -> Bool { inputMonitoring }
  func requestInputMonitoringPrompt() -> Bool { inputMonitoring }
  func openMicrophoneSettings() {}
  func openAccessibilitySettings() {}
  func openInputMonitoringSettings() {}
}

private final class MockHotkeyService: HotkeyServicing {
  var onPress: (() -> Void)?
  var onRelease: (() -> Void)?
  var onCancel: (() -> Void)?
  var onChordSuppress: (() -> Void)?
  var isRunning: Bool = true
  var isHoldingPhysicalKey: Bool = false
  var physicalKeyDown: Bool = true
  var selectedHotkey: PushToTalkKey = .rightCommand
  var escapeInterceptEnabled: Bool = false

  func isPressedKeyPhysicallyDown() -> Bool {
    physicalKeyDown
  }

  func setSelectedHotkey(_ hotkey: PushToTalkKey) {
    selectedHotkey = hotkey
  }

  func setInterceptEscape(_ enabled: Bool) {
    escapeInterceptEnabled = enabled
  }

  func start() throws {
    isRunning = true
  }

  func ensureHealthy() throws {
    isRunning = true
  }

  func resetPressedState() {
    isHoldingPhysicalKey = false
  }

  func stop() {
    isRunning = false
  }

  func triggerPress() {
    onPress?()
  }

  func triggerRelease() {
    onRelease?()
  }

  func triggerCancel() {
    onCancel?()
  }

  func triggerChordSuppress() {
    onChordSuppress?()
  }
}

private final class MockAudioCaptureService: AudioCaptureServicing {
  var isContinuousCaptureRunning = false
  var onLevelUpdate: ((Float) -> Void)?
  var cancelSessionCount = 0
  var nextRecording = RecordingResult(
    fileURL: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).wav"),
    duration: 0.6
  )
  private var sessionActive = false

  func startContinuousCapture() throws {
    isContinuousCaptureRunning = true
  }

  func stopContinuousCapture() {
    isContinuousCaptureRunning = false
    sessionActive = false
  }

  func beginSession() throws {
    guard isContinuousCaptureRunning else {
      throw FridayError.recordingNotActive
    }
    guard !sessionActive else {
      throw FridayError.recordingAlreadyActive
    }
    sessionActive = true
  }

  func endSession() throws -> RecordingResult {
    guard sessionActive else {
      throw FridayError.recordingNotActive
    }
    sessionActive = false
    return nextRecording
  }

  func cancelSession() {
    cancelSessionCount += 1
    sessionActive = false
  }
}

private final class MockPostProcessService: PostProcessServicing {
  var lastRemoveFillerWords: Bool?

  func cleanup(_ rawText: String, mode: TextCleanupMode) -> String {
    rawText
  }

  func cleanup(_ rawText: String, mode: TextCleanupMode, removeFillerWords: Bool) -> String {
    lastRemoveFillerWords = removeFillerWords
    return rawText
  }
}

private final class MockFocusSafetyService: FocusSafetyServicing {
  func shouldBlockPaste(blockSecureInput: Bool) -> Bool {
    false
  }
}

private final class MockPasteService: PasteServicing {
  var pastedText: String?
  var copiedText: String?
  var lastTargetBundleIdentifier: String?

  func paste(_ text: String, restoreClipboard: Bool) throws {
    pastedText = text
  }

  func paste(_ text: String, restoreClipboard: Bool, targetBundleIdentifier: String?) throws {
    lastTargetBundleIdentifier = targetBundleIdentifier
    pastedText = text
  }

  func copyToClipboard(_ text: String) throws {
    copiedText = text
  }
}

private final class MockAutoLaunchService: AutoLaunchServicing {
  func setEnabled(_ enabled: Bool) throws {}
}

private final class MockModelManager: ModelManaging {
  var ensureAttempts = 0
  var installed: [ModelTier] = [.qwen3ASR]

  func ensureModelInstalled(_ tier: ModelTier) async throws -> URL {
    ensureAttempts += 1
    if !installed.contains(tier) {
      installed.append(tier)
    }
    return URL(fileURLWithPath: "/tmp/mock-model")
  }

  func installedModels() async -> [ModelTier] {
    installed
  }

  func removeModel(_ tier: ModelTier) async throws -> Bool {
    false
  }
}

private final class MockTranscriptionService: TranscriptionServicing {
  var handler: ((TranscriptionRequest) async throws -> TranscriptionResult)?
  private(set) var callCount = 0

  func transcribe(request: TranscriptionRequest) async throws -> TranscriptionResult {
    callCount += 1
    guard let handler else {
      throw FridayError.transcriptionFailed("missing mock handler")
    }
    return try await handler(request)
  }
}

private final class MockSpeechEngine: SpeechEngineControlling, @unchecked Sendable {
  private(set) var loadedDirectories: [URL] = []
  var isLoadedDelayNanoseconds: UInt64 = 0

  var isLoaded: Bool {
    get async {
      if isLoadedDelayNanoseconds > 0 {
        try? await Task.sleep(nanoseconds: isLoadedDelayNanoseconds)
      }
      return !loadedDirectories.isEmpty
    }
  }

  func load(modelDirectory: URL) async throws {
    loadedDirectories.append(modelDirectory)
  }

  func transcribe(samples: [Float], language: String, context: String) async throws -> TranscriptionOutput {
    TranscriptionOutput(text: "", language: language, finishReasons: ["eos"])
  }
}

@MainActor
private final class MockHUDController: HUDControlling {
  var showCount = 0
  var durationUpdateCount = 0
  var hideCount = 0
  var lastPlacement: HUDPlacement?

  func show(
    state: PipelineState,
    message: String,
    duration: TimeInterval?,
    showsCompletionCheck: Bool
  ) {
    showCount += 1
  }

  func update(level: Float) {}

  func update(duration: TimeInterval) {
    durationUpdateCount += 1
  }

  func setPlacement(_ placement: HUDPlacement) {
    lastPlacement = placement
  }

  func hide() {
    hideCount += 1
  }
}
