import AppKit
import Foundation
import SwiftUI

@MainActor
final class FridayController: ObservableObject {
  @Published var settings: FridaySettings = .default
  @Published var vocabulary: VocabularyConfiguration = .cleanDefault
  @Published var permissions = PermissionSnapshot(microphone: false, accessibility: false, inputMonitoring: false)
  @Published var pipelineState: PipelineState = .idle
  @Published var statusMessage: String = "Ready"
  @Published var recordingDuration: TimeInterval = 0
  @Published var recordingLevel: Float = 0
  @Published var requiresOnboarding: Bool = true
  @Published var diagnostics: [String] = []
  @Published var downloadingModel: ModelTier?
  @Published var downloadProgress: ModelDownloadProgress?
  @Published var downloadErrorMessage: String?
  @Published var vocabularyErrorMessage: String?
  @Published var availableInputDevices: [AudioInputDevice] = []
  /// Ephemeral in-memory recent transcripts (max 5). Never written to disk (`retention = "none"`).
  @Published private(set) var recentTranscripts: [String] = []

  static let maxRecentTranscripts = 5
  static let maxRecordingDurationSeconds: TimeInterval = 300

  let settingsStore: any SettingsStoreControlling
  let vocabularyStore: any VocabularyStoreControlling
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
  let diagnosticsLogURL: URL?

  var recordingTimer: Timer?
  var onboardingWindowController: OnboardingWindowController?
  var settingsWindowController: SettingsWindowController?
  var statusBarController: StatusBarController?
  var didBecomeActiveObserver: NSObjectProtocol?
  var workspaceWakeObserver: NSObjectProtocol?
  var sessionActiveObserver: NSObjectProtocol?
  var screenParametersObserver: NSObjectProtocol?
  var wakeRecoveryTask: Task<Void, Never>?
  var permissionPollingTask: Task<Void, Never>?
  var pendingIdleResetTask: Task<Void, Never>?
  var audioCaptureStartTask: Task<Void, Never>?
  var modelDownloadTask: Task<Void, Never>?
  var activeDownloadID: UUID?
  var transcriptionTask: Task<Void, Never>?
  var transcriptionWatchdogTask: Task<Void, Never>?
  var inferredMicrophoneGranted = false
  var inferredAccessibilityGranted = false
  var inferredInputMonitoringGranted = false
  var didAutoPresentOnboardingThisSession = false
  var hasBootstrapped = false
  var originApp: NSRunningApplication?
  var activeSessionID: UUID?
  var loggedInputMonitoringPreflightMismatch = false
  var recordingTimerTicks = 0
  var missedPhysicalKeyTicks = 0
  var observedPhysicalKeyDownThisSession = false
  /// Optional override used by unit tests to trigger watchdog timeouts deterministically.
  var transcriptionWatchdogOverrideSeconds: TimeInterval?

  convenience init() {
    self.init(dependencies: .live())
  }

  init(dependencies: FridayDependencies) {
    settingsStore = dependencies.settingsStore
    vocabularyStore = dependencies.vocabularyStore
    permissionService = dependencies.permissionService
    hotkeyService = dependencies.hotkeyService
    audioCaptureService = dependencies.audioCaptureService
    postProcessService = dependencies.postProcessService
    focusSafetyService = dependencies.focusSafetyService
    pasteService = dependencies.pasteService
    autoLaunchService = dependencies.autoLaunchService
    hudController = dependencies.hudController
    modelManager = dependencies.modelManager
    transcriptionService = dependencies.transcriptionService
    speechEngine = dependencies.speechEngine
    fileManager = dependencies.fileManager
    diagnosticsLogURL = dependencies.diagnosticsLogURL
    prepareDiagnosticsLogFileIfNeeded()

    hotkeyService.onPress = { [weak self] in
      Task { @MainActor in
        self?.handleHotkeyDown()
      }
    }

    hotkeyService.onRelease = { [weak self] in
      Task { @MainActor in
        self?.handleHotkeyUp()
      }
    }

    hotkeyService.onCancel = { [weak self] in
      Task { @MainActor in
        self?.handleCancel()
      }
    }

    hotkeyService.onChordSuppress = { [weak self] in
      Task { @MainActor in
        self?.handleChordSuppress()
      }
    }

    audioCaptureService.onLevelUpdate = { [weak self] level in
      Task { @MainActor in
        self?.recordingLevel = level
        self?.hudController.update(level: level)
      }
    }

    audioCaptureService.onDiagnostic = { [weak self] message in
      Task { @MainActor in
        self?.log(message)
      }
    }

    audioCaptureService.onSessionFailure = { [weak self] sessionID, message in
      Task { @MainActor in
        guard let self, self.isSessionActive(sessionID), self.pipelineState == .recording else {
          return
        }
        self.stopRecordingTimer()
        self.hotkeyService.setInterceptEscape(false)
        self.fail(message, sessionID: sessionID)
      }
    }
  }

  /// Stores a transcript in RAM only (max `maxRecentTranscripts`), never written to disk.
  func recordRecentTranscript(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return
    }
    var updated = recentTranscripts
    if updated.first == trimmed {
      return
    }
    updated.insert(trimmed, at: 0)
    if updated.count > Self.maxRecentTranscripts {
      updated = Array(updated.prefix(Self.maxRecentTranscripts))
    }
    recentTranscripts = updated
  }

  func clearRecentTranscripts() {
    recentTranscripts = []
  }
}
