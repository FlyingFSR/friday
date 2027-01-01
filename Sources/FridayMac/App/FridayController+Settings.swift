import AppKit
import Foundation

extension FridayController {
  // MARK: - General Settings Mutations

  func setTranscriptionLanguage(_ language: String) {
    let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "en"
      ? "en"
      : "auto"
    guard settings.transcriptionLanguage != normalized else { return }

    Task {
      let updated = await settingsStore.update { settings in
        settings.transcriptionLanguage = normalized
      }
      settings = updated
      log("Transcription language set to \(normalized) (engine=\(TranscriptionService.engineLanguage(for: normalized)))")
    }
  }

  func refreshAvailableInputDevices() {
    availableInputDevices = audioCaptureService.availableInputDevices()
  }

  func setSelectedInputDeviceUID(_ uid: String?) {
    let normalized = uid?.trimmingCharacters(in: .whitespacesAndNewlines)
    let value = (normalized?.isEmpty == false) ? normalized : nil
    guard settings.selectedInputDeviceUID != value else { return }

    audioCaptureService.setSelectedInputDeviceUID(value)
    Task {
      let updated = await settingsStore.update { settings in
        settings.selectedInputDeviceUID = value
      }
      settings = updated
      log("Input device set to \(value ?? "system_default")")
    }
  }

  func setTextCleanupMode(_ mode: TextCleanupMode) {
    guard settings.textCleanup != mode else { return }

    Task {
      let updated = await settingsStore.update { settings in
        settings.textCleanup = mode
      }
      settings = updated
      log("Text cleanup mode set to \(mode.rawValue)")
    }
  }

  func setRemoveFillerWords(_ enabled: Bool) {
    guard settings.removeFillerWords != enabled else { return }

    Task {
      let updated = await settingsStore.update { settings in
        settings.removeFillerWords = enabled
      }
      settings = updated
      log("Filler word cleanup set to \(enabled)")
    }
  }

  func setHUDPlacement(_ placement: HUDPlacement) {
    guard settings.hudPlacement != placement else { return }

    hudController.setPlacement(placement)
    Task {
      let updated = await settingsStore.update { settings in
        settings.hudPlacement = placement
      }
      settings = updated
      log("HUD placement set to \(placement.rawValue)")
    }
  }

  func setPasteRestoreClipboard(_ enabled: Bool) {
    guard settings.pasteRestoreClipboard != enabled else { return }

    Task {
      let updated = await settingsStore.update { settings in
        settings.pasteRestoreClipboard = enabled
      }
      settings = updated
      log("Paste restore clipboard set to \(enabled)")
    }
  }

  func setBlockSecureInput(_ enabled: Bool) {
    guard settings.blockSecureInput != enabled else { return }

    Task {
      let updated = await settingsStore.update { settings in
        settings.blockSecureInput = enabled
      }
      settings = updated
      log("Block secure input set to \(enabled)")
    }
  }

  // MARK: - Vocabulary Mutations

  func setEnableAIAndDevTerms(_ enabled: Bool) {
    guard vocabulary.enableAIAndDevTerms != enabled else { return }

    Task {
      let updated = await vocabularyStore.update { config in
        config.enableAIAndDevTerms = enabled
      }
      // Update the post-processor first, so no dictation or observer sees the new
      // `vocabulary` while cleanup still runs on the old one.
      postProcessService.updateVocabulary(updated)
      vocabulary = updated
      vocabularyErrorMessage = await vocabularyStore.lastLoadError
      log("AI & Dev vocabulary preset set to \(enabled)")
    }
  }

  func upsertVocabularyEntry(_ entry: VocabularyEntry) {
    let trimmedTerm = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedTerm.isEmpty else { return }

    var cleanedEntry = entry
    cleanedEntry.term = trimmedTerm
    cleanedEntry.aliases = entry.aliases
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }

    Task {
      let updated = await vocabularyStore.update { config in
        if let index = config.entries.firstIndex(where: { $0.id == cleanedEntry.id }) {
          config.entries[index] = cleanedEntry
        } else {
          config.entries.append(cleanedEntry)
        }
      }
      // Update the post-processor first, so no dictation or observer sees the new
      // `vocabulary` while cleanup still runs on the old one.
      postProcessService.updateVocabulary(updated)
      vocabulary = updated
      vocabularyErrorMessage = await vocabularyStore.lastLoadError
      log("Saved vocabulary entry '\(cleanedEntry.term)' (aliases=\(cleanedEntry.aliases.count))")
    }
  }

  func setVocabularyEntryEnabled(_ id: UUID, enabled: Bool) {
    Task {
      let updated = await vocabularyStore.update { config in
        if let index = config.entries.firstIndex(where: { $0.id == id }) {
          config.entries[index].enabled = enabled
        }
      }
      // Update the post-processor first, so no dictation or observer sees the new
      // `vocabulary` while cleanup still runs on the old one.
      postProcessService.updateVocabulary(updated)
      vocabulary = updated
      vocabularyErrorMessage = await vocabularyStore.lastLoadError
    }
  }

  func deleteVocabularyEntry(_ id: UUID) {
    Task {
      let updated = await vocabularyStore.update { config in
        config.entries.removeAll { $0.id == id }
      }
      // Update the post-processor first, so no dictation or observer sees the new
      // `vocabulary` while cleanup still runs on the old one.
      postProcessService.updateVocabulary(updated)
      vocabulary = updated
      vocabularyErrorMessage = await vocabularyStore.lastLoadError
      log("Deleted vocabulary entry \(id.uuidString)")
    }
  }

  func reloadVocabularyFromDisk() {
    Task {
      let loaded = await vocabularyStore.load()
      // Update the post-processor first, so no dictation or observer sees the new
      // `vocabulary` while cleanup still runs on the old one.
      postProcessService.updateVocabulary(loaded)
      vocabulary = loaded
      vocabularyErrorMessage = await vocabularyStore.lastLoadError
      log("Reloaded vocabulary from disk (\(loaded.entries.count) user entries)")
    }
  }

  func revealVocabularyFileInFinder() {
    let url = vocabularyStore.fileURL
    Task {
      // Ensure the file exists before revealing.
      if !fileManager.fileExists(atPath: url.path) {
        _ = await vocabularyStore.load()
      }
      NSWorkspace.shared.activateFileViewerSelecting([url])
    }
  }

  func revealDiagnosticsLogInFinder() {
    guard let url = diagnosticsLogURL else { return }
    prepareDiagnosticsLogFileIfNeeded()
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }
}
