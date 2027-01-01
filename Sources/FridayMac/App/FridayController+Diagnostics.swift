import Foundation

extension FridayController {
  func logRuntimeVersions() {
    log(RuntimeVersionInfo.diagnosticsSummary)
  }

  func prepareDiagnosticsLogFileIfNeeded() {
    guard let diagnosticsLogURL else {
      return
    }
    let directory = diagnosticsLogURL.deletingLastPathComponent()
    try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    if !fileManager.fileExists(atPath: diagnosticsLogURL.path) {
      fileManager.createFile(atPath: diagnosticsLogURL.path, contents: Data())
    }
  }

  func appendDiagnosticsToDisk(_ line: String) {
    guard let diagnosticsLogURL else {
      return
    }
    rotateDiagnosticsLogIfNeeded()
    guard let handle = try? FileHandle(forWritingTo: diagnosticsLogURL) else {
      return
    }
    defer {
      try? handle.close()
    }

    do {
      try handle.seekToEnd()
      if let payload = (line + "\n").data(using: .utf8) {
        try handle.write(contentsOf: payload)
      }
    } catch {
      // Swallow logging I/O errors to avoid impacting runtime flow.
    }
  }

  func rotateDiagnosticsLogIfNeeded() {
    let maxBytes: Int64 = 512 * 1024
    guard let diagnosticsLogURL,
          let attributes = try? fileManager.attributesOfItem(atPath: diagnosticsLogURL.path),
          let fileSize = attributes[.size] as? Int64,
          fileSize > maxBytes else {
      return
    }

    try? fileManager.removeItem(at: diagnosticsLogURL)
    fileManager.createFile(atPath: diagnosticsLogURL.path, contents: Data())
  }

  func setDefaultModel(_ tier: ModelTier) {
    guard settings.installedModels.contains(tier) else {
      statusMessage = "\(tier.displayName) is not installed."
      log("Ignored default model change: \(tier.rawValue) is not installed")
      return
    }

    Task {
      let updated = await settingsStore.update { settings in
        settings.defaultModel = tier
      }
      settings = updated
      statusMessage = "Switching to \(tier.displayName)…"
      log("Default model set to \(tier.rawValue), loading speech engine")
      await loadSpeechEngineIfModelReady()
      updateOnboardingRequirement()
    }
  }

  func installModel(_ tier: ModelTier) {
    modelDownloadTask?.cancel()
    let attemptID = UUID()
    activeDownloadID = attemptID
    downloadingModel = tier
    downloadProgress = nil
    downloadErrorMessage = nil
    statusMessage = "Downloading \(tier.displayName)..."
    log("Starting model install for \(tier.rawValue)")

    modelDownloadTask = Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        _ = try await self.modelManager.ensureModelInstalled(tier) { [weak self] progress in
          Task { @MainActor [weak self] in
            guard let self, self.activeDownloadID == attemptID else { return }
            self.downloadProgress = progress
          }
        }
        guard self.activeDownloadID == attemptID, !Task.isCancelled else { return }
        await self.refreshInstalledModelsFromDisk()
        guard self.activeDownloadID == attemptID, !Task.isCancelled else { return }
        await self.loadSpeechEngineIfModelReady()
        guard self.activeDownloadID == attemptID, !Task.isCancelled else { return }
        self.statusMessage = "\(tier.displayName) model ready"
        self.log("Model install finished for \(tier.rawValue)")
      } catch is CancellationError {
        guard self.activeDownloadID == attemptID else { return }
        self.statusMessage = "Download cancelled"
        self.log("Model install cancelled for \(tier.rawValue)")
      } catch {
        guard self.activeDownloadID == attemptID else { return }
        self.downloadErrorMessage = error.localizedDescription
        self.statusMessage = error.localizedDescription
        self.log("Model install failed for \(tier.rawValue): \(error.localizedDescription)")
      }
      guard self.activeDownloadID == attemptID else { return }
      self.activeDownloadID = nil
      self.downloadingModel = nil
      self.downloadProgress = nil
      self.modelDownloadTask = nil
      self.updateOnboardingRequirement()
    }
  }

  func cancelModelDownload() {
    guard downloadingModel != nil else {
      return
    }
    activeDownloadID = nil
    modelDownloadTask?.cancel()
    modelDownloadTask = nil
    downloadingModel = nil
    downloadProgress = nil
    statusMessage = "Download cancelled"
    log("Cancelled model download by user request")
  }

  func descriptor(for tier: ModelTier) -> ModelDescriptor? {
    ModelCatalog.all[tier]
  }

  private static let diagnosticsTimestampFormatter = ISO8601DateFormatter()

  func log(_ message: String) {
    let stamp = Self.diagnosticsTimestampFormatter.string(from: Date())
    let line = "[\(stamp)] \(message)"
    diagnostics.insert(line, at: 0)
    appendDiagnosticsToDisk(line)
    if diagnostics.count > 120 {
      diagnostics = Array(diagnostics.prefix(120))
    }
  }

  func transcriptScriptStats(_ text: String) -> String {
    let counts = LanguageDetector.scriptCounts(in: text)
    return "len=\(text.count), cjk=\(counts.cjk), latin=\(counts.latin)"
  }
}
