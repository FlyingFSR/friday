import AppKit
import Foundation
import Qwen3ASR

protocol SettingsStoreControlling: AnyObject {
  func load() async -> FridaySettings
  func update(_ mutate: (inout FridaySettings) -> Void) async -> FridaySettings
}

protocol VocabularyStoreControlling: AnyObject {
  nonisolated var fileURL: URL { get }
  var lastLoadError: String? { get async }
  func load() async -> VocabularyConfiguration
  func save(_ configuration: VocabularyConfiguration) async
  func update(_ mutate: (inout VocabularyConfiguration) -> Void) async -> VocabularyConfiguration
}

extension VocabularyStoreControlling {
  var lastLoadError: String? {
    get async { nil }
  }
}

protocol PermissionServicing: AnyObject {
  func snapshot() -> PermissionSnapshot
  func microphoneGranted() -> Bool
  func requestMicrophone() async -> Bool
  func accessibilityGranted() -> Bool
  func requestAccessibilityPrompt() -> Bool
  func inputMonitoringGranted() -> Bool
  func requestInputMonitoringPrompt() -> Bool
  func openMicrophoneSettings()
  func openAccessibilitySettings()
  func openInputMonitoringSettings()
}

protocol HotkeyServicing: AnyObject {
  var onPress: (() -> Void)? { get set }
  var onRelease: (() -> Void)? { get set }
  var onCancel: (() -> Void)? { get set }
  var onChordSuppress: (() -> Void)? { get set }
  var isRunning: Bool { get }
  var isHoldingPhysicalKey: Bool { get }
  func isPressedKeyPhysicallyDown() -> Bool
  func setSelectedHotkey(_ hotkey: PushToTalkKey)
  func setInterceptEscape(_ enabled: Bool)
  func start() throws
  func ensureHealthy() throws
  func resetPressedState()
  func stop()
}

extension HotkeyServicing {
  var onCancel: (() -> Void)? {
    get { nil }
    set {}
  }

  var onChordSuppress: (() -> Void)? {
    get { nil }
    set {}
  }

  var isHoldingPhysicalKey: Bool { false }
  func isPressedKeyPhysicallyDown() -> Bool { true }
  func setInterceptEscape(_ enabled: Bool) {}
  func ensureHealthy() throws { try start() }
  func resetPressedState() {}
}

protocol AudioCaptureServicing: AnyObject {
  var isContinuousCaptureRunning: Bool { get }
  var onLevelUpdate: ((Float) -> Void)? { get set }
  var onDiagnostic: ((String) -> Void)? { get set }
  var onSessionFailure: ((UUID, String) -> Void)? { get set }
  func startContinuousCapture() throws
  func stopContinuousCapture()
  func setSelectedInputDeviceUID(_ uid: String?)
  func availableInputDevices() -> [AudioInputDevice]
  func beginSession() throws
  func endSession() throws -> RecordingResult
  func startSession(id: UUID) async throws
  func markSessionEnding(id: UUID)
  func endSession(id: UUID) async throws -> RecordingResult
  func cancelSession()
  func cancelSession(id: UUID?)
}

extension AudioCaptureServicing {
  var onDiagnostic: ((String) -> Void)? {
    get { nil }
    set {}
  }

  var onSessionFailure: ((UUID, String) -> Void)? {
    get { nil }
    set {}
  }

  func setSelectedInputDeviceUID(_ uid: String?) {}
  func availableInputDevices() -> [AudioInputDevice] { [] }

  func startSession(id: UUID) async throws {
    try beginSession()
  }

  func markSessionEnding(id: UUID) {}

  func endSession(id: UUID) async throws -> RecordingResult {
    try endSession()
  }

  func cancelSession() {
    _ = try? endSession()
  }

  func cancelSession(id: UUID?) {
    cancelSession()
  }
}

protocol PostProcessServicing: AnyObject {
  func cleanup(_ rawText: String, mode: TextCleanupMode) -> String
  func cleanup(_ rawText: String, mode: TextCleanupMode, removeFillerWords: Bool) -> String
  func updateVocabulary(_ configuration: VocabularyConfiguration)
}

extension PostProcessServicing {
  func cleanup(_ rawText: String, mode: TextCleanupMode, removeFillerWords: Bool) -> String {
    cleanup(rawText, mode: mode)
  }

  func updateVocabulary(_ configuration: VocabularyConfiguration) {}
}

protocol FocusSafetyServicing: AnyObject {
  func shouldBlockPaste(blockSecureInput: Bool) -> Bool
}

protocol PasteServicing: AnyObject {
  func paste(_ text: String, restoreClipboard: Bool) throws
  func paste(_ text: String, restoreClipboard: Bool, targetBundleIdentifier: String?) throws
  func copyToClipboard(_ text: String) throws
}

extension PasteServicing {
  func paste(_ text: String, restoreClipboard: Bool, targetBundleIdentifier: String?) throws {
    try paste(text, restoreClipboard: restoreClipboard)
  }
}

protocol AutoLaunchServicing: AnyObject {
  func setEnabled(_ enabled: Bool) throws
  func systemState() -> AutoLaunchSystemState
  func openLoginItemsSettings()
}

extension AutoLaunchServicing {
  func systemState() -> AutoLaunchSystemState { .unknown }
  func openLoginItemsSettings() {}
}

protocol ModelManaging: AnyObject {
  /// Returns the directory holding the verified model files, downloading them if needed.
  func ensureModelInstalled(_ tier: ModelTier) async throws -> URL
  func ensureModelInstalled(
    _ tier: ModelTier,
    onProgress: (@Sendable (ModelDownloadProgress) -> Void)?
  ) async throws -> URL
  func installedModels() async -> [ModelTier]
  func removeModel(_ tier: ModelTier) async throws -> Bool
}

extension ModelManaging {
  func ensureModelInstalled(
    _ tier: ModelTier,
    onProgress: (@Sendable (ModelDownloadProgress) -> Void)?
  ) async throws -> URL {
    try await ensureModelInstalled(tier)
  }
}

protocol TranscriptionServicing: AnyObject {
  func transcribe(request: TranscriptionRequest) async throws -> TranscriptionResult
}

protocol SpeechEngineControlling: Sendable {
  var isLoaded: Bool { get async }
  func load(modelDirectory: URL) async throws
  func transcribe(samples: [Float], language: String, context: String) async throws -> TranscriptionOutput
  func transcribe(
    modelDirectory: URL,
    samples: [Float],
    language: String,
    context: String
  ) async throws -> TranscriptionOutput
}

extension SpeechEngineControlling {
  func transcribe(
    modelDirectory: URL,
    samples: [Float],
    language: String,
    context: String
  ) async throws -> TranscriptionOutput {
    try await load(modelDirectory: modelDirectory)
    return try await transcribe(samples: samples, language: language, context: context)
  }
}

@MainActor
protocol HUDControlling: AnyObject {
  func show(
    state: PipelineState,
    message: String,
    duration: TimeInterval?,
    showsCompletionCheck: Bool
  )
  func update(level: Float)
  func update(duration: TimeInterval)
  func setPlacement(_ placement: HUDPlacement)
  func hide()
}

extension HUDControlling {
  func update(duration: TimeInterval) {}
  func setPlacement(_ placement: HUDPlacement) {}
}

struct FridayDependencies {
  let settingsStore: any SettingsStoreControlling
  var vocabularyStore: any VocabularyStoreControlling = InMemoryVocabularyStore()
  let permissionService: any PermissionServicing
  let hotkeyService: any HotkeyServicing
  let audioCaptureService: any AudioCaptureServicing
  let postProcessService: any PostProcessServicing
  let focusSafetyService: any FocusSafetyServicing
  let pasteService: any PasteServicing
  let autoLaunchService: any AutoLaunchServicing
  let hudController: any HUDControlling
  let modelManager: any ModelManaging
  let transcriptionService: any TranscriptionServicing
  let speechEngine: any SpeechEngineControlling
  let fileManager: FileManager
  /// Where the diagnostics log is appended on disk. Only the real app sets it (in `live()`);
  /// left nil, as in tests, log lines stay in memory so a test run never writes made-up events
  /// such as "forced failure" into the user's real log.
  var diagnosticsLogURL: URL? = nil

  /// ~/Library/Application Support/Friday/Logs/diagnostics.log
  static func defaultDiagnosticsLogURL(fileManager: FileManager = .default) -> URL {
    let appSupportRoot = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return appSupportRoot
      .appendingPathComponent("Friday", isDirectory: true)
      .appendingPathComponent("Logs", isDirectory: true)
      .appendingPathComponent("diagnostics.log")
  }

  @MainActor
  static func live() -> FridayDependencies {
    let settingsStore = SettingsStore()
    let vocabularyStore = VocabularyStore()
    let modelManager = ModelManager(settingsStore: settingsStore)
    let speechEngine = SpeechEngine()
    let transcriptionService = TranscriptionService(speechEngine: speechEngine, modelManager: modelManager)

    return FridayDependencies(
      settingsStore: settingsStore,
      vocabularyStore: vocabularyStore,
      permissionService: PermissionService(),
      hotkeyService: HotkeyService(),
      audioCaptureService: AudioCaptureService(),
      postProcessService: PostProcessService(),
      focusSafetyService: FocusSafetyService(),
      pasteService: PasteService(),
      autoLaunchService: AutoLaunchService(),
      hudController: HUDWindowController(),
      modelManager: modelManager,
      transcriptionService: transcriptionService,
      speechEngine: speechEngine,
      fileManager: .default,
      diagnosticsLogURL: defaultDiagnosticsLogURL()
    )
  }
}

extension SettingsStore: SettingsStoreControlling {}
extension VocabularyStore: VocabularyStoreControlling {}
extension PermissionService: PermissionServicing {}
extension HotkeyService: HotkeyServicing {}
extension AudioCaptureService: AudioCaptureServicing {}
extension PostProcessService: PostProcessServicing {}
extension FocusSafetyService: FocusSafetyServicing {}
extension PasteService: PasteServicing {}
extension AutoLaunchService: AutoLaunchServicing {}
extension ModelManager: ModelManaging {}
extension TranscriptionService: TranscriptionServicing {}
extension HUDWindowController: HUDControlling {}
extension SpeechEngine: SpeechEngineControlling {}
