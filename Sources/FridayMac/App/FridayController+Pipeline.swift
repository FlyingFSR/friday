import AppKit
import Foundation

extension FridayController {
  func handleHotkeyDown() {
    guard pipelineState == .idle || pipelineState == .pasted || pipelineState == .error else {
      return
    }

    cancelPendingIdleReset()
    refreshPermissions()

    guard permissions.microphone else {
      fail(FridayError.microphonePermissionDenied.localizedDescription, sessionID: nil)
      return
    }

    originApp = NSWorkspace.shared.frontmostApplication

    if !permissions.inputMonitoring {
      inferredInputMonitoringGranted = true
      permissions.inputMonitoring = true
      log("Input monitoring inferred as granted (hotkey event received)")
      updateOnboardingRequirement()
    }

    let sessionID = UUID()
    activeSessionID = sessionID
    recordingDuration = 0
    recordingLevel = 0
    recordingTimerTicks = 0
    missedPhysicalKeyTicks = 0
    observedPhysicalKeyDownThisSession = false
    pipelineState = .recording
    statusMessage = "Recording..."
    hudController.setPlacement(settings.hudPlacement)
    hotkeyService.setInterceptEscape(true)
    hudController.show(state: .recording, message: statusMessage, duration: recordingDuration, showsCompletionCheck: false)
    updateOnboardingRequirement()
    startRecordingTimer()

    audioCaptureStartTask?.cancel()
    audioCaptureStartTask = Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await self.ensureCaptureSessionStarted(sessionID: sessionID)
        guard self.isSessionActive(sessionID) else { return }
        if !self.permissions.microphone {
          self.inferredMicrophoneGranted = true
          self.permissions.microphone = true
          self.log("Microphone inferred as granted (recording started)")
          self.updateOnboardingRequirement()
        }
      } catch is CancellationError {
        return
      } catch {
        guard self.isSessionActive(sessionID), self.pipelineState == .recording else {
          return
        }
        self.stopRecordingTimer()
        self.hotkeyService.setInterceptEscape(false)
        self.fail(error.localizedDescription, sessionID: sessionID)
      }
    }
  }

  func handleHotkeyUp() {
    guard pipelineState == .recording else {
      return
    }

    stopRecordingTimer()
    guard let sessionID = activeSessionID else {
      // pipelineState == .recording guarantees handleHotkeyDown set an active
      // session; bail defensively instead of fabricating a stray ID.
      return
    }

    let pendingStartTask = audioCaptureStartTask
    audioCaptureStartTask = nil
    audioCaptureService.markSessionEnding(id: sessionID)

    // Transition state immediately to prevent duplicate release handling, while deferring
    // the "Transcribing..." HUD until short-tap and silence checks pass.
    pipelineState = .transcribing
    hotkeyService.setInterceptEscape(true)

    transcriptionWatchdogTask?.cancel()
    transcriptionWatchdogTask = nil
    transcriptionTask?.cancel()
    transcriptionTask = Task { [weak self] in
      guard let self else { return }
      if Task.isCancelled { return }

      var cleanupPaths: [String] = []
      defer {
        if self.activeSessionID == sessionID {
          self.transcriptionWatchdogTask?.cancel()
          self.transcriptionWatchdogTask = nil
          self.originApp = nil
        }
        self.cleanupTempFiles(cleanupPaths)
      }

      if let pendingStartTask {
        await pendingStartTask.value
      }
      guard self.isSessionActive(sessionID), !Task.isCancelled else {
        self.audioCaptureService.cancelSession(id: sessionID)
        return
      }

      let recording: RecordingResult
      do {
        recording = try await self.audioCaptureService.endSession(id: sessionID)
      } catch is CancellationError {
        return
      } catch {
        guard self.isSessionActive(sessionID), !Task.isCancelled else {
          return
        }
        self.hotkeyService.setInterceptEscape(false)
        self.fail(error.localizedDescription, sessionID: sessionID)
        return
      }

      if let fileURL = recording.fileURL {
        cleanupPaths.append(fileURL.path)
      }

      guard self.isSessionActive(sessionID), !Task.isCancelled else {
        return
      }

      if recording.duration < 0.25 {
        // Accidental brush/tap: discard silently instead of flashing a red error banner.
        self.resetToIdleImmediately()
        self.log("Ignored short tap (\(Int((recording.duration * 1000).rounded())) ms)")
        return
      }

      let audioInput: AudioInput
      if let fileURL = recording.fileURL {
        audioInput = .wavFile(fileURL)
      } else {
        guard !recording.samples.isEmpty else {
          self.resetToIdleImmediately()
          self.log("Ignored empty recording (audio engine did not produce samples before release)")
          return
        }
        let silence = SilenceDetector.analyze(
          samples: recording.samples,
          sampleRate: recording.sampleRate
        )
        if silence.isPureSilence {
          self.resetToIdleImmediately()
          self.log(
            "Skipped pure silence (peak=\(String(format: "%.5f", silence.peak)), " +
            "maxRMS=\(String(format: "%.5f", silence.maxFrameRMS)))"
          )
          return
        }
        audioInput = .samples(recording.samples, sampleRate: recording.sampleRate)
      }

      self.statusMessage = "Transcribing..."
      self.hudController.show(state: .transcribing, message: self.statusMessage, duration: nil, showsCompletionCheck: false)

      // Arm watchdog BEFORE awaiting the SpeechEngine actor so a blocked warmup or prior
      // cancelled GPU job cannot hang this session indefinitely without timeout coverage.
      let coldTimeoutSeconds = self.transcriptionWatchdogTimeout(
        forAudioDuration: recording.duration,
        engineLoaded: false
      )
      self.startTranscriptionWatchdog(sessionID: sessionID, timeoutSeconds: coldTimeoutSeconds)

      let engineLoaded = await self.speechEngine.isLoaded
      guard self.isSessionActive(sessionID), !Task.isCancelled else {
        return
      }
      if engineLoaded {
        let warmTimeoutSeconds = self.transcriptionWatchdogTimeout(
          forAudioDuration: recording.duration,
          engineLoaded: true
        )
        self.startTranscriptionWatchdog(sessionID: sessionID, timeoutSeconds: warmTimeoutSeconds)
      }

      do {
        let model = self.resolveTranscriptionModel()

        let transcription: TranscriptionResult
        do {
          let request = TranscriptionRequest(
            audio: audioInput,
            model: model,
            language: self.settings.transcriptionLanguage,
            hotWords: self.vocabulary.hotWordsString()
          )
          transcription = try await self.transcriptionService.transcribe(request: request)
          self.log("Transcription route model=\(model.rawValue)")
          cleanupPaths.append(contentsOf: transcription.artifactPaths)
          if !transcription.diagnostics.isEmpty {
            self.log("Transcription diagnostics: \(transcription.diagnostics.joined(separator: " | "))")
          }
        } catch is CancellationError {
          return
        } catch let failure as TranscriptionFailure {
          cleanupPaths.append(contentsOf: failure.artifactPaths)
          self.log("Transcription failure reason=\(failure.reason)")
          if !failure.diagnostics.isEmpty {
            self.log("Transcription diagnostics: \(failure.diagnostics.joined(separator: " | "))")
          }
          throw FridayError.transcriptionFailed(failure.reason)
        }

        guard self.isSessionActive(sessionID), !Task.isCancelled else {
          return
        }

        self.transcriptionWatchdogTask?.cancel()
        self.transcriptionWatchdogTask = nil

        self.log("Raw transcript stats: \(self.transcriptScriptStats(transcription.text))")
        let cleaned = self.postProcessService.cleanup(
          transcription.text,
          mode: self.settings.textCleanup,
          removeFillerWords: self.settings.removeFillerWords
        )
        self.log("Cleaned transcript stats: \(self.transcriptScriptStats(cleaned))")
        self.log("Applied cleanup mode: \(self.settings.textCleanup.rawValue)")
        self.recordRecentTranscript(cleaned)

        if self.focusSafetyService.shouldBlockPaste(blockSecureInput: self.settings.blockSecureInput) {
          throw FridayError.secureInputEnabled
        }

        let accessibilityNow = self.permissionService.accessibilityGranted()
        if !accessibilityNow {
          self.startPermissionPolling(duration: 10)
          self.log("Accessibility permission unavailable; copying to clipboard instead of Cmd+V")
          try self.pasteService.copyToClipboard(cleaned)
          guard self.isSessionActive(sessionID), !Task.isCancelled else {
            return
          }

          self.hotkeyService.setInterceptEscape(false)
          self.pipelineState = .pasted
          self.statusMessage = "Copied (grant Accessibility to auto-paste)"
          self.hudController.show(
            state: .pasted,
            message: self.statusMessage,
            duration: nil,
            showsCompletionCheck: true
          )
          self.scheduleIdleReset(seconds: 1.4, sessionID: sessionID)
          return
        }

        if !self.permissions.accessibility {
          self.inferredAccessibilityGranted = true
          self.permissions.accessibility = true
          self.log("Accessibility verified before paste")
          self.updateOnboardingRequirement()
        }

        await self.reactivateOriginAppIfFridayIsFrontmost()
        guard self.isSessionActive(sessionID), !Task.isCancelled else {
          return
        }

        let targetBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
          ?? self.originApp?.bundleIdentifier

        do {
          try self.pasteService.paste(
            cleaned,
            restoreClipboard: self.settings.pasteRestoreClipboard,
            targetBundleIdentifier: targetBundleID
          )

          guard self.isSessionActive(sessionID), !Task.isCancelled else {
            return
          }

          self.hotkeyService.setInterceptEscape(false)
          self.pipelineState = .pasted
          self.statusMessage = "Done"
          self.hudController.show(
            state: .pasted,
            message: "Done",
            duration: nil,
            showsCompletionCheck: true
          )
          self.log(
            "Transcribed and pasted: model=\(self.settings.defaultModel.rawValue), " +
            "lang=\(transcription.detectedLanguage.rawValue), durationMs=\(transcription.durationMs), " +
            "cleanup=\(self.settings.textCleanup.rawValue)"
          )
          self.scheduleIdleReset(seconds: 0.8, sessionID: sessionID)
        } catch {
          try self.pasteService.copyToClipboard(cleaned)
          guard self.isSessionActive(sessionID), !Task.isCancelled else {
            return
          }

          self.hotkeyService.setInterceptEscape(false)
          self.pipelineState = .pasted
          self.statusMessage = "Copied to clipboard"
          self.hudController.show(
            state: .pasted,
            message: "Copied to clipboard",
            duration: nil,
            showsCompletionCheck: true
          )
          self.log("Paste failed, copied instead: \(error.localizedDescription)")
          self.scheduleIdleReset(seconds: 1.0, sessionID: sessionID)
        }
      } catch is CancellationError {
        return
      } catch {
        guard self.isSessionActive(sessionID), !Task.isCancelled else {
          return
        }
        self.fail(error.localizedDescription, sessionID: sessionID)
      }
    }
  }

  func handleCancel() {
    switch pipelineState {
    case .recording:
      cancelRecordingSilently(reason: "Escape pressed")
    case .transcribing:
      // Clear activeSessionID before cancelling so any racing completion drops cleanly,
      // and cancel any audio session that has not yet reached `endSession`.
      let cancelledSessionID = activeSessionID
      activeSessionID = nil
      audioCaptureStartTask?.cancel()
      audioCaptureStartTask = nil
      audioCaptureService.cancelSession(id: cancelledSessionID)
      transcriptionWatchdogTask?.cancel()
      transcriptionWatchdogTask = nil
      transcriptionTask?.cancel()
      transcriptionTask = nil
      originApp = nil
      hotkeyService.setInterceptEscape(false)
      cancelPendingIdleReset()
      pipelineState = .idle
      statusMessage = "Ready"
      recordingDuration = 0
      recordingLevel = 0
      hudController.hide()
      log("Cancelled transcription (Escape pressed)")
    case .idle, .pasted, .error:
      hotkeyService.setInterceptEscape(false)
    }
  }

  func handleChordSuppress() {
    guard pipelineState == .recording else {
      return
    }
    cancelRecordingSilently(reason: "keyboard shortcut detected")
  }

  func cancelRecordingSilently(reason: String) {
    let sessionID = activeSessionID
    stopRecordingTimer()
    audioCaptureStartTask?.cancel()
    audioCaptureStartTask = nil
    audioCaptureService.cancelSession(id: sessionID)
    resetToIdleImmediately()
    log("Cancelled recording (\(reason))")
  }

  private var isPipelineBusy: Bool {
    pipelineState == .recording || pipelineState == .transcribing
  }

  func copyRecentTranscript(_ text: String) {
    do {
      try pasteService.copyToClipboard(text)
      guard !isPipelineBusy else {
        return
      }
      hudController.setPlacement(settings.hudPlacement)
      hudController.show(
        state: .pasted,
        message: "Copied to clipboard",
        duration: nil,
        showsCompletionCheck: true
      )
      scheduleIdleReset(seconds: 0.9, sessionID: nil)
    } catch {
      guard !isPipelineBusy else {
        log("Copy recent transcript failed while busy: \(error.localizedDescription)")
        return
      }
      fail(error.localizedDescription, sessionID: nil)
    }
  }

  func repasteRecentTranscript(_ text: String) {
    guard !isPipelineBusy else {
      return
    }
    Task { @MainActor [weak self] in
      guard let self else { return }
      // Give the status-bar menu a moment to dismiss so focus returns to the target app.
      try? await Task.sleep(nanoseconds: 80_000_000)
      guard !self.isPipelineBusy else {
        return
      }

      if self.focusSafetyService.shouldBlockPaste(blockSecureInput: self.settings.blockSecureInput) {
        self.fail(FridayError.secureInputEnabled.localizedDescription, sessionID: nil)
        return
      }

      self.hudController.setPlacement(self.settings.hudPlacement)
      if !self.permissionService.accessibilityGranted() {
        self.copyRecentTranscript(text)
        return
      }

      let targetBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
      do {
        try self.pasteService.paste(
          text,
          restoreClipboard: self.settings.pasteRestoreClipboard,
          targetBundleIdentifier: targetBundleID
        )
        guard !self.isPipelineBusy else {
          return
        }
        self.hudController.show(
          state: .pasted,
          message: "Pasted",
          duration: nil,
          showsCompletionCheck: true
        )
        self.scheduleIdleReset(seconds: 0.8, sessionID: nil)
      } catch {
        self.copyRecentTranscript(text)
      }
    }
  }

  func transcriptionWatchdogTimeout(forAudioDuration audioDuration: TimeInterval, engineLoaded: Bool) -> TimeInterval {
    if let override = transcriptionWatchdogOverrideSeconds {
      return override
    }
    let base = max(20.0, min(120.0, audioDuration * 2.5 + 15.0))
    return engineLoaded ? base : base + 20.0
  }

  private func startTranscriptionWatchdog(sessionID: UUID, timeoutSeconds: TimeInterval) {
    transcriptionWatchdogTask?.cancel()
    transcriptionWatchdogTask = Task { @MainActor [weak self] in
      let clamped = max(0.01, timeoutSeconds)
      try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
      guard let self, !Task.isCancelled else { return }
      self.handleTranscriptionTimeout(sessionID: sessionID, timeoutSeconds: timeoutSeconds)
    }
  }

  private func handleTranscriptionTimeout(sessionID: UUID, timeoutSeconds: TimeInterval) {
    guard isSessionActive(sessionID), pipelineState == .transcribing else {
      return
    }
    transcriptionWatchdogTask = nil
    transcriptionTask?.cancel()
    transcriptionTask = nil
    originApp = nil
    hotkeyService.setInterceptEscape(false)
    log("Transcription watchdog triggered after \(String(format: "%.1f", timeoutSeconds))s")
    fail("Transcription timed out.", sessionID: sessionID)
  }

  private func reactivateOriginAppIfFridayIsFrontmost() async {
    let ownPID = ProcessInfo.processInfo.processIdentifier
    guard let origin = originApp,
          !origin.isTerminated,
          origin.processIdentifier != ownPID,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID else {
      return
    }

    origin.activate()
    await waitForFrontmostApplication(pid: origin.processIdentifier, maxWaitSeconds: 0.3, settleSeconds: 0.03)
  }

  private func waitForFrontmostApplication(
    pid: pid_t,
    maxWaitSeconds: TimeInterval,
    settleSeconds: TimeInterval
  ) async {
    let deadline = Date().addingTimeInterval(maxWaitSeconds)
    while Date() < deadline {
      if Task.isCancelled { return }
      if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
        try? await Task.sleep(nanoseconds: UInt64(settleSeconds * 1_000_000_000))
        return
      }
      try? await Task.sleep(nanoseconds: 15_000_000)
    }
  }

  private func resetToIdleImmediately() {
    cancelPendingIdleReset()
    activeSessionID = nil
    originApp = nil
    hotkeyService.setInterceptEscape(false)
    pipelineState = .idle
    statusMessage = "Ready"
    recordingDuration = 0
    recordingLevel = 0
    recordingTimerTicks = 0
    missedPhysicalKeyTicks = 0
    observedPhysicalKeyDownThisSession = false
    hudController.hide()
  }

  func startRecordingTimer() {
    stopRecordingTimer()
    recordingTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.pipelineState == .recording else { return }
        self.recordingDuration += 0.05
        self.recordingTimerTicks += 1
        self.hudController.update(duration: self.recordingDuration)

        if self.recordingDuration >= Self.maxRecordingDurationSeconds {
          self.log("Max recording duration reached (\(Int(Self.maxRecordingDurationSeconds))s); finalizing")
          self.hotkeyService.resetPressedState()
          self.handleHotkeyUp()
          return
        }

        // Every 200 ms, check physical key state to recover from dropped key-up events.
        // Only synthesize release after observing a real `true -> false` transition during this
        // session so hardware/OS quirks that always return `false` can never cut off recording.
        if self.recordingTimerTicks % 4 == 0, self.hotkeyService.isHoldingPhysicalKey {
          if self.hotkeyService.isPressedKeyPhysicallyDown() {
            self.observedPhysicalKeyDownThisSession = true
            self.missedPhysicalKeyTicks = 0
          } else if self.observedPhysicalKeyDownThisSession {
            self.missedPhysicalKeyTicks += 1
            if self.missedPhysicalKeyTicks >= 2 {
              self.log("Synthesizing hotkey release (physical key no longer pressed)")
              self.hotkeyService.resetPressedState()
              self.handleHotkeyUp()
            }
          }
        }
      }
    }
    if let recordingTimer {
      RunLoop.main.add(recordingTimer, forMode: .common)
    }
  }

  func stopRecordingTimer() {
    recordingTimer?.invalidate()
    recordingTimer = nil
    recordingTimerTicks = 0
    missedPhysicalKeyTicks = 0
    observedPhysicalKeyDownThisSession = false
  }

  func scheduleIdleReset(seconds: Double, sessionID: UUID?) {
    cancelPendingIdleReset()
    pendingIdleResetTask = Task { @MainActor [weak self] in
      guard let self else { return }
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      if Task.isCancelled {
        return
      }
      if let sessionID, self.activeSessionID != sessionID {
        return
      }
      if sessionID == nil, self.isPipelineBusy {
        return
      }

      self.hotkeyService.setInterceptEscape(false)
      self.pipelineState = .idle
      self.statusMessage = "Ready"
      self.recordingDuration = 0
      self.recordingLevel = 0
      self.hudController.hide()
      if let sessionID, self.activeSessionID == sessionID {
        self.activeSessionID = nil
      }
    }
  }

  func cancelPendingIdleReset() {
    pendingIdleResetTask?.cancel()
    pendingIdleResetTask = nil
  }

  func fail(_ message: String, sessionID: UUID?) {
    if let sessionID, !isSessionActive(sessionID) {
      return
    }

    hotkeyService.setInterceptEscape(false)
    pipelineState = .error
    statusMessage = message
    hudController.show(state: .error, message: message, duration: nil, showsCompletionCheck: false)
    log("Error: \(message)")
    scheduleIdleReset(seconds: 1.8, sessionID: sessionID)
  }

  func isSessionActive(_ sessionID: UUID) -> Bool {
    activeSessionID == sessionID
  }

  func cleanupTempFiles(_ paths: [String]) {
    for path in Set(paths) where !path.isEmpty {
      cleanupTempFile(at: path)
    }
  }

  func cleanupTempFile(at path: String) {
    try? fileManager.removeItem(atPath: path)
  }

  func ensureCaptureSessionStarted(sessionID: UUID) async throws {
    if !audioCaptureService.isContinuousCaptureRunning {
      try audioCaptureService.startContinuousCapture()
    }

    do {
      try await audioCaptureService.startSession(id: sessionID)
    } catch {
      guard isSessionActive(sessionID) else {
        throw CancellationError()
      }
      // Recover once for transient engine interruptions.
      audioCaptureService.stopContinuousCapture()
      try audioCaptureService.startContinuousCapture()
      try await audioCaptureService.startSession(id: sessionID)
    }
  }

  func resolveTranscriptionModel() -> ModelTier {
    Self.preferredTranscriptionModel(
      defaultModel: settings.defaultModel,
      installedModels: settings.installedModels
    ) ?? .qwen3ASR
  }
}
