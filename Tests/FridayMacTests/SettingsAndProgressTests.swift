import Foundation
import Qwen3ASR
import Testing
@testable import FridayMac

@MainActor
struct SettingsAndProgressTests {
  @Test
  func settingsViewModelBuildsAndValidatesDraftEntries() throws {
    let vm = SettingsViewModel()
    vm.draftTerm = "   "
    #expect(vm.buildDraftEntry() == nil)
    #expect(vm.formError != nil)

    vm.draftTerm = "  Antigravity  "
    vm.draftAliases = "anti gravity, 反重力， anti-gravity"
    vm.draftSendAsHotWord = true
    vm.draftApplyInRawMode = false
    vm.draftCaseSensitive = false

    let built = try #require(vm.buildDraftEntry())
    #expect(vm.formError == nil)
    #expect(built.term == "Antigravity")
    #expect(built.aliases == ["anti gravity", "反重力", "anti-gravity"])
    #expect(built.sendAsHotWord == true)
    #expect(built.applyInRawMode == false)
    #expect(built.enabled == true)
  }

  @Test
  func pureSilenceInMemoryRecordingSkipsGPUAndResetsToIdle() async throws {
    let capture = InMemorySilenceMockCaptureService()
    capture.nextResult = RecordingResult(
      samples: [Float](repeating: 0.0001, count: 16_000),
      sampleRate: 16_000,
      duration: 1.0,
      fileURL: nil
    )
    let transcription = CountingMockTranscriptionService()
    let hotkey = SimpleMockHotkeyService()
    let hud = SimpleMockHUDController()

    let controller = FridayController(
      dependencies: FridayDependencies(
        settingsStore: SimpleMockSettingsStore(),
        vocabularyStore: InMemoryVocabularyStore(),
        permissionService: SimpleMockPermissionService(),
        hotkeyService: hotkey,
        audioCaptureService: capture,
        postProcessService: PostProcessService(vocabulary: .cleanDefault),
        focusSafetyService: SimpleMockFocusSafetyService(),
        pasteService: SimpleMockPasteService(),
        autoLaunchService: SimpleMockAutoLaunchService(),
        hudController: hud,
        modelManager: SimpleMockModelManager(),
        transcriptionService: transcription,
        speechEngine: SimpleMockSpeechEngine(),
        fileManager: .default,
        diagnosticsLogURL: nil
      )
    )

    hotkey.onPress?()
    try await Task.sleep(nanoseconds: 30_000_000)
    hotkey.onRelease?()
    try await Task.sleep(nanoseconds: 100_000_000)

    #expect(controller.pipelineState == .idle)
    #expect(transcription.callCount == 0)
    #expect(hud.transcribingShowCount == 0)
    #expect(hud.hideCount >= 1)
  }

  @Test
  func installModelUpdatesDownloadProgressWithoutHijackingDictationHUD() async throws {
    let hud = SimpleMockHUDController()
    let modelManager = ProgressMockModelManager()
    let controller = FridayController(
      dependencies: FridayDependencies(
        settingsStore: SimpleMockSettingsStore(),
        vocabularyStore: InMemoryVocabularyStore(),
        permissionService: SimpleMockPermissionService(),
        hotkeyService: SimpleMockHotkeyService(),
        audioCaptureService: InMemorySilenceMockCaptureService(),
        postProcessService: PostProcessService(vocabulary: .cleanDefault),
        focusSafetyService: SimpleMockFocusSafetyService(),
        pasteService: SimpleMockPasteService(),
        autoLaunchService: SimpleMockAutoLaunchService(),
        hudController: hud,
        modelManager: modelManager,
        transcriptionService: CountingMockTranscriptionService(),
        speechEngine: SimpleMockSpeechEngine(),
        fileManager: .default,
        diagnosticsLogURL: nil
      )
    )

    controller.installModel(.qwen3ASR)
    for _ in 0..<40 {
      if controller.downloadingModel == nil {
        break
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }

    #expect(hud.showCount == 0)
    #expect(controller.downloadingModel == nil)
    #expect(controller.statusMessage == "Qwen3-ASR 1.7B model ready")
  }

  @Test
  func vocabularyMutationsPersistAndImmediatelyUpdatePostProcessAndHotWords() async throws {
    let vocabStore = InMemoryVocabularyStore(initial: .cleanDefault)
    let postProcess = PostProcessService(vocabulary: .cleanDefault)
    let controller = FridayController(
      dependencies: FridayDependencies(
        settingsStore: SimpleMockSettingsStore(),
        vocabularyStore: vocabStore,
        permissionService: SimpleMockPermissionService(),
        hotkeyService: SimpleMockHotkeyService(),
        audioCaptureService: InMemorySilenceMockCaptureService(),
        postProcessService: postProcess,
        focusSafetyService: SimpleMockFocusSafetyService(),
        pasteService: SimpleMockPasteService(),
        autoLaunchService: SimpleMockAutoLaunchService(),
        hudController: SimpleMockHUDController(),
        modelManager: SimpleMockModelManager(),
        transcriptionService: CountingMockTranscriptionService(),
        speechEngine: SimpleMockSpeechEngine(),
        fileManager: .default,
        diagnosticsLogURL: nil
      )
    )

    let entry = VocabularyEntry(term: "Antigravity", aliases: ["anti gravity"], sendAsHotWord: true, applyInRawMode: true)
    controller.upsertVocabularyEntry(entry)
    for _ in 0..<30 {
      if controller.vocabulary.entries.count == 1 { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    #expect(controller.vocabulary.entries.count == 1)
    #expect(postProcess.cleanup("try anti gravity now", mode: .none) == "try Antigravity now")
    #expect(controller.vocabulary.hotWordsString().contains("Antigravity"))

    controller.deleteVocabularyEntry(entry.id)
    for _ in 0..<30 {
      if controller.vocabulary.entries.isEmpty { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(postProcess.cleanup("try anti gravity now", mode: .none) == "try anti gravity now")
  }

  @Test
  func escapeBetweenKeyUpAndEndSessionCancelsAudioCaptureSession() async throws {
    let capture = SlowStartMockCaptureService()
    let hotkey = SimpleMockHotkeyService()
    let controller = FridayController(
      dependencies: FridayDependencies(
        settingsStore: SimpleMockSettingsStore(),
        vocabularyStore: InMemoryVocabularyStore(),
        permissionService: SimpleMockPermissionService(),
        hotkeyService: hotkey,
        audioCaptureService: capture,
        postProcessService: PostProcessService(vocabulary: .cleanDefault),
        focusSafetyService: SimpleMockFocusSafetyService(),
        pasteService: SimpleMockPasteService(),
        autoLaunchService: SimpleMockAutoLaunchService(),
        hudController: SimpleMockHUDController(),
        modelManager: SimpleMockModelManager(),
        transcriptionService: CountingMockTranscriptionService(),
        speechEngine: SimpleMockSpeechEngine(),
        fileManager: .default,
        diagnosticsLogURL: nil
      )
    )

    hotkey.onPress?()
    try await Task.sleep(nanoseconds: 15_000_000)
    // Release while startSession is still in-flight, then press Escape immediately.
    hotkey.onRelease?()
    try await Task.sleep(nanoseconds: 5_000_000)
    hotkey.onCancel?()
    try await Task.sleep(nanoseconds: 120_000_000)

    #expect(controller.pipelineState == .idle)
    #expect(capture.cancelledSessionCount >= 1)
  }

  @Test
  func cancelAndImmediateRestartDownloadDoesNotClobberNewDownloadState() async throws {
    let modelManager = SequencedDownloadMockModelManager()
    let controller = FridayController(
      dependencies: FridayDependencies(
        settingsStore: SimpleMockSettingsStore(),
        vocabularyStore: InMemoryVocabularyStore(),
        permissionService: SimpleMockPermissionService(),
        hotkeyService: SimpleMockHotkeyService(),
        audioCaptureService: InMemorySilenceMockCaptureService(),
        postProcessService: PostProcessService(vocabulary: .cleanDefault),
        focusSafetyService: SimpleMockFocusSafetyService(),
        pasteService: SimpleMockPasteService(),
        autoLaunchService: SimpleMockAutoLaunchService(),
        hudController: SimpleMockHUDController(),
        modelManager: modelManager,
        transcriptionService: CountingMockTranscriptionService(),
        speechEngine: SimpleMockSpeechEngine(),
        fileManager: .default,
        diagnosticsLogURL: nil
      )
    )

    controller.installModel(.qwen3ASR)
    try await Task.sleep(nanoseconds: 20_000_000)
    controller.cancelModelDownload()
    controller.installModel(.qwen3ASR)
    try await Task.sleep(nanoseconds: 40_000_000)

    // The second download must still be active and visible in the UI while running.
    #expect(controller.downloadingModel == .qwen3ASR)
    controller.cancelModelDownload()
  }
}

private final class SimpleMockSettingsStore: SettingsStoreControlling {
  var current = FridaySettings.default
  func load() async -> FridaySettings { current }
  func update(_ mutate: (inout FridaySettings) -> Void) async -> FridaySettings {
    mutate(&current)
    return current
  }
}

private final class SimpleMockPermissionService: PermissionServicing {
  func snapshot() -> PermissionSnapshot {
    PermissionSnapshot(microphone: true, accessibility: true, inputMonitoring: true)
  }
  func microphoneGranted() -> Bool { true }
  func requestMicrophone() async -> Bool { true }
  func accessibilityGranted() -> Bool { true }
  func requestAccessibilityPrompt() -> Bool { true }
  func inputMonitoringGranted() -> Bool { true }
  func requestInputMonitoringPrompt() -> Bool { true }
  func openMicrophoneSettings() {}
  func openAccessibilitySettings() {}
  func openInputMonitoringSettings() {}
}

private final class SimpleMockHotkeyService: HotkeyServicing {
  var onPress: (() -> Void)?
  var onRelease: (() -> Void)?
  var onCancel: (() -> Void)?
  var isRunning = true
  func setSelectedHotkey(_ hotkey: PushToTalkKey) {}
  func start() throws {}
  func stop() {}
}

private final class SlowStartMockCaptureService: AudioCaptureServicing {
  var isContinuousCaptureRunning = true
  var onLevelUpdate: ((Float) -> Void)?
  var cancelledSessionCount = 0

  func startContinuousCapture() throws { isContinuousCaptureRunning = true }
  func stopContinuousCapture() { isContinuousCaptureRunning = false }
  func beginSession() throws {}
  func endSession() throws -> RecordingResult { RecordingResult(samples: [], sampleRate: 16_000, duration: 0.5) }

  func startSession(id: UUID) async throws {
    try? await Task.sleep(nanoseconds: 80_000_000)
  }

  func endSession(id: UUID) async throws -> RecordingResult {
    RecordingResult(samples: [], sampleRate: 16_000, duration: 0.5)
  }

  func cancelSession(id: UUID?) {
    cancelledSessionCount += 1
  }
}

private final class SequencedDownloadMockModelManager: ModelManaging {
  func ensureModelInstalled(_ tier: ModelTier) async throws -> URL {
    try await ensureModelInstalled(tier, onProgress: nil)
  }

  func ensureModelInstalled(
    _ tier: ModelTier,
    onProgress: (@Sendable (ModelDownloadProgress) -> Void)?
  ) async throws -> URL {
    try await Task.sleep(nanoseconds: 500_000_000)
    return URL(fileURLWithPath: "/tmp/m")
  }

  func installedModels() async -> [ModelTier] { [.qwen3ASR] }
  func removeModel(_ tier: ModelTier) async throws -> Bool { false }
}

private final class InMemorySilenceMockCaptureService: AudioCaptureServicing {
  var isContinuousCaptureRunning = true
  var onLevelUpdate: ((Float) -> Void)?
  var nextResult = RecordingResult(samples: [], sampleRate: 16_000, duration: 0.8)
  func startContinuousCapture() throws { isContinuousCaptureRunning = true }
  func stopContinuousCapture() { isContinuousCaptureRunning = false }
  func beginSession() throws {}
  func endSession() throws -> RecordingResult { nextResult }
}

private final class SimpleMockFocusSafetyService: FocusSafetyServicing {
  func shouldBlockPaste(blockSecureInput: Bool) -> Bool { false }
}

private final class SimpleMockPasteService: PasteServicing {
  func paste(_ text: String, restoreClipboard: Bool) throws {}
  func copyToClipboard(_ text: String) throws {}
}

private final class SimpleMockAutoLaunchService: AutoLaunchServicing {
  func setEnabled(_ enabled: Bool) throws {}
}

private final class SimpleMockModelManager: ModelManaging {
  func ensureModelInstalled(_ tier: ModelTier) async throws -> URL { URL(fileURLWithPath: "/tmp/m") }
  func installedModels() async -> [ModelTier] { [.qwen3ASR] }
  func removeModel(_ tier: ModelTier) async throws -> Bool { false }
}

private final class ProgressMockModelManager: ModelManaging {
  func ensureModelInstalled(_ tier: ModelTier) async throws -> URL {
    try await ensureModelInstalled(tier, onProgress: nil)
  }

  func ensureModelInstalled(
    _ tier: ModelTier,
    onProgress: (@Sendable (ModelDownloadProgress) -> Void)?
  ) async throws -> URL {
    onProgress?(ModelDownloadProgress(
      tier: tier,
      fileName: "model.safetensors",
      fileIndex: 1,
      totalFiles: 1,
      bytesCompleted: 50,
      totalBytes: 100
    ))
    try await Task.sleep(nanoseconds: 20_000_000)
    onProgress?(ModelDownloadProgress(
      tier: tier,
      fileName: "model.safetensors",
      fileIndex: 1,
      totalFiles: 1,
      bytesCompleted: 100,
      totalBytes: 100
    ))
    return URL(fileURLWithPath: "/tmp/m")
  }

  func installedModels() async -> [ModelTier] { [.qwen3ASR] }
  func removeModel(_ tier: ModelTier) async throws -> Bool { false }
}

private final class CountingMockTranscriptionService: TranscriptionServicing {
  var callCount = 0
  func transcribe(request: TranscriptionRequest) async throws -> TranscriptionResult {
    callCount += 1
    return TranscriptionResult(text: "ok", detectedLanguage: .en, durationMs: 10)
  }
}

private final class SimpleMockSpeechEngine: SpeechEngineControlling, @unchecked Sendable {
  var isLoaded: Bool { true }
  func load(modelDirectory: URL) async throws {}
  func transcribe(samples: [Float], language: String, context: String) async throws -> TranscriptionOutput {
    TranscriptionOutput(text: "ok", language: language, finishReasons: ["eos"])
  }
}

@MainActor
private final class SimpleMockHUDController: HUDControlling {
  var showCount = 0
  var transcribingShowCount = 0
  var hideCount = 0

  func show(state: PipelineState, message: String, duration: TimeInterval?, showsCompletionCheck: Bool) {
    showCount += 1
    if state == .transcribing {
      transcribingShowCount += 1
    }
  }

  func update(level: Float) {}
  func hide() { hideCount += 1 }
}
