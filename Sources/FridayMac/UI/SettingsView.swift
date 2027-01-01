import SwiftUI

@MainActor
final class SettingsViewModel: ObservableObject {
  enum Tab: String, CaseIterable, Identifiable {
    case general = "General"
    case vocabulary = "Vocabulary"
    case modelAndDiagnostics = "Model & Diagnostics"

    var id: String { rawValue }
  }

  @Published var selectedTab: Tab = .general
  @Published var editingEntryID: UUID?
  @Published var draftTerm: String = ""
  @Published var draftAliases: String = ""
  @Published var draftSendAsHotWord: Bool = true
  @Published var draftApplyInRawMode: Bool = true
  @Published var draftAggressive: Bool = false
  @Published var draftCaseSensitive: Bool = false
  @Published var formError: String?

  func beginAddingEntry() {
    editingEntryID = nil
    draftTerm = ""
    draftAliases = ""
    draftSendAsHotWord = true
    draftApplyInRawMode = true
    draftAggressive = false
    draftCaseSensitive = false
    formError = nil
  }

  func beginEditing(_ entry: VocabularyEntry) {
    editingEntryID = entry.id
    draftTerm = entry.term
    draftAliases = entry.aliases.joined(separator: ", ")
    draftSendAsHotWord = entry.sendAsHotWord
    draftApplyInRawMode = entry.applyInRawMode
    draftAggressive = entry.aggressive
    draftCaseSensitive = entry.caseSensitive
    formError = nil
  }

  func buildDraftEntry(existingEnabled: Bool = true) -> VocabularyEntry? {
    let trimmedTerm = draftTerm.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedTerm.isEmpty else {
      formError = "Term cannot be empty."
      return nil
    }
    formError = nil
    let parsedAliases = draftAliases
      .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }

    return VocabularyEntry(
      id: editingEntryID ?? UUID(),
      term: trimmedTerm,
      aliases: parsedAliases,
      sendAsHotWord: draftSendAsHotWord,
      applyInRawMode: draftApplyInRawMode,
      aggressive: draftAggressive,
      caseSensitive: draftCaseSensitive,
      enabled: existingEnabled
    )
  }
}

/// Independent Settings UI (`⌘,`).
/// Strictly uses `@ObservedObject` + explicit `Binding` (no `@State` or `@Observable`)
/// to remain compatible with CLT-only `swift build --build-system native`.
struct SettingsView: View {
  @ObservedObject var controller: FridayController
  @ObservedObject var viewModel: SettingsViewModel

  private static let systemDefaultDeviceTag = "__friday_system_default__"

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          switch viewModel.selectedTab {
          case .general:
            generalTab
          case .vocabulary:
            vocabularyTab
          case .modelAndDiagnostics:
            modelAndDiagnosticsTab
          }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(minWidth: 640, minHeight: 540)
  }

  private var headerBar: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text("Friday Settings")
            .font(.system(size: 18, weight: .semibold))
          Text(AppInfo.versionLabel)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
        }
      }

      Spacer()

      Picker("Section", selection: Binding(
        get: { viewModel.selectedTab },
        set: { viewModel.selectedTab = $0 }
      )) {
        ForEach(SettingsViewModel.Tab.allCases) { tab in
          Text(tab.rawValue).tag(tab)
        }
      }
      .labelsHidden()
      .pickerStyle(.segmented)
      .frame(maxWidth: 360)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }

  // MARK: - Tab 1: General

  private var generalTab: some View {
    VStack(alignment: .leading, spacing: 16) {
      settingsCard(title: "Input & Language") {
        labeledRow("Push-to-talk key") {
          Picker("Push-to-talk key", selection: Binding(
            get: { controller.settings.pushToTalkKey },
            set: { controller.setPushToTalkKey($0) }
          )) {
            ForEach(PushToTalkKey.allCases) { key in
              Text(key.displayName).tag(key)
            }
          }
          .labelsHidden()
          .pickerStyle(.menu)
        }

        labeledRow("Dictation language") {
          Picker("Dictation language", selection: Binding(
            get: {
              TranscriptionService.engineLanguage(for: controller.settings.transcriptionLanguage) == "English"
                ? "en"
                : "auto"
            },
            set: { controller.setTranscriptionLanguage($0) }
          )) {
            Text("Chinese + English (Recommended)").tag("auto")
            Text("English Only").tag("en")
          }
          .labelsHidden()
          .pickerStyle(.menu)
        }

        Text("Chinese + English keeps mixed Chinese/English dictation in its original languages without triggering unwanted translation.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)

        labeledRow("Microphone") {
          HStack(spacing: 8) {
            Picker("Microphone", selection: Binding(
              get: { controller.settings.selectedInputDeviceUID ?? Self.systemDefaultDeviceTag },
              set: { selected in
                controller.setSelectedInputDeviceUID(selected == Self.systemDefaultDeviceTag ? nil : selected)
              }
            )) {
              Text("System Default").tag(Self.systemDefaultDeviceTag)
              ForEach(controller.availableInputDevices) { device in
                Text(device.name).tag(device.uid)
              }
              if let savedUID = controller.settings.selectedInputDeviceUID,
                 !controller.availableInputDevices.contains(where: { $0.uid == savedUID }) {
                Text("Disconnected Device (\(savedUID))").tag(savedUID)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)

            Button("Refresh") {
              controller.refreshAvailableInputDevices()
            }
            .buttonStyle(.bordered)
          }
        }
      }

      settingsCard(title: "Text Cleanup") {
        labeledRow("Cleanup mode") {
          Picker("Cleanup mode", selection: Binding(
            get: { controller.settings.textCleanup },
            set: { controller.setTextCleanupMode($0) }
          )) {
            Text("Smart (Recommended)").tag(TextCleanupMode.smart)
            Text("None (Raw transcript + raw-mode terms)").tag(TextCleanupMode.none)
          }
          .labelsHidden()
          .pickerStyle(.menu)
        }

        Toggle(
          "Clean spoken fillers (嗯、啊、额、呃 / um, uh) and mild stutters",
          isOn: Binding(
            get: { controller.settings.removeFillerWords },
            set: { controller.setRemoveFillerWords($0) }
          )
        )
        .disabled(controller.settings.textCleanup != .smart)

        Text("Runs locally with deterministic rules (<1 ms) and preserves quoted speech, URLs, short replies, and natural modal particles.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }

      settingsCard(title: "HUD, Paste & Behavior") {
        labeledRow("HUD position") {
          Picker("HUD position", selection: Binding(
            get: { controller.settings.hudPlacement },
            set: { controller.setHUDPlacement($0) }
          )) {
            Text("Screen Bottom Center (Recommended)").tag(HUDPlacement.bottomCenter)
            Text("Near Mouse Cursor").tag(HUDPlacement.nearCursor)
          }
          .labelsHidden()
          .pickerStyle(.menu)
        }

        Toggle(
          "Restore clipboard after pasting",
          isOn: Binding(
            get: { controller.settings.pasteRestoreClipboard },
            set: { controller.setPasteRestoreClipboard($0) }
          )
        )

        Toggle(
          "Block pasting into password / secure input fields",
          isOn: Binding(
            get: { controller.settings.blockSecureInput },
            set: { controller.setBlockSecureInput($0) }
          )
        )

        Toggle(
          "Start Friday at Login",
          isOn: Binding(
            get: { controller.settings.autoStart },
            set: { controller.setAutoStart($0) }
          )
        )
      }
    }
  }

  // MARK: - Tab 2: Vocabulary

  private var vocabularyTab: some View {
    VStack(alignment: .leading, spacing: 16) {
      settingsCard(title: "Built-in Presets & File") {
        Toggle(
          "Enable AI & Developer Terms preset (DeepSeek, Kimi, Qwen, Swift, Cursor…)",
          isOn: Binding(
            get: { controller.vocabulary.enableAIAndDevTerms },
            set: { controller.setEnableAIAndDevTerms($0) }
          )
        )

        Text("Safe built-in normalizations (OpenAI, ChatGPT, macOS, pull request, 订机票) stay on. User entries below accept literal aliases only (no raw regex).")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)

        HStack(spacing: 8) {
          Button("Reveal vocabulary.json") {
            controller.revealVocabularyFileInFinder()
          }
          .buttonStyle(.bordered)

          Button("Reload from Disk") {
            controller.reloadVocabularyFromDisk()
          }
          .buttonStyle(.bordered)
        }

        if let vocabError = controller.vocabularyErrorMessage, !vocabError.isEmpty {
          Text(vocabError)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.red)
        }
      }

      settingsCard(title: viewModel.editingEntryID == nil ? "Add Vocabulary Entry" : "Edit Vocabulary Entry") {
        HStack(spacing: 10) {
          TextField("Canonical term (e.g. Kubernetes, Figma)", text: Binding(
            get: { viewModel.draftTerm },
            set: { viewModel.draftTerm = $0 }
          ))
          .textFieldStyle(.roundedBorder)

          TextField("Literal aliases, comma-separated (optional)", text: Binding(
            get: { viewModel.draftAliases },
            set: { viewModel.draftAliases = $0 }
          ))
          .textFieldStyle(.roundedBorder)
        }

        HStack(spacing: 16) {
          Toggle("Send as hot word", isOn: Binding(
            get: { viewModel.draftSendAsHotWord },
            set: { viewModel.draftSendAsHotWord = $0 }
          ))
          Toggle("Apply in Raw mode", isOn: Binding(
            get: { viewModel.draftApplyInRawMode },
            set: { viewModel.draftApplyInRawMode = $0 }
          ))
          Toggle("Case sensitive", isOn: Binding(
            get: { viewModel.draftCaseSensitive },
            set: { viewModel.draftCaseSensitive = $0 }
          ))
        }
        .font(.system(size: 12))

        if let formError = viewModel.formError {
          Text(formError)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.red)
        }

        HStack(spacing: 8) {
          Button(viewModel.editingEntryID == nil ? "Add Entry" : "Save Changes") {
            let existingEnabled = viewModel.editingEntryID.flatMap { id in
              controller.vocabulary.entries.first(where: { $0.id == id })?.enabled
            } ?? true
            if let entry = viewModel.buildDraftEntry(existingEnabled: existingEnabled) {
              controller.upsertVocabularyEntry(entry)
              viewModel.beginAddingEntry()
            }
          }
          .buttonStyle(.borderedProminent)

          if viewModel.editingEntryID != nil || !viewModel.draftTerm.isEmpty || !viewModel.draftAliases.isEmpty {
            Button("Clear") {
              viewModel.beginAddingEntry()
            }
            .buttonStyle(.bordered)
          }
        }
      }

      settingsCard(title: "Custom Entries (\(controller.vocabulary.entries.count))") {
        if controller.vocabulary.entries.isEmpty {
          Text("No custom entries yet. Add product names, nicknames, or frequently misheard words above.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        } else {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(controller.vocabulary.entries) { entry in
              HStack(alignment: .center, spacing: 10) {
                Toggle("", isOn: Binding(
                  get: { entry.enabled },
                  set: { controller.setVocabularyEntryEnabled(entry.id, enabled: $0) }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)

                VStack(alignment: .leading, spacing: 2) {
                  HStack(spacing: 6) {
                    Text(entry.term)
                      .font(.system(size: 13, weight: .semibold))
                    if entry.sendAsHotWord {
                      badge("Hot word")
                    }
                    if entry.applyInRawMode {
                      badge("Raw")
                    }
                    if entry.aggressive {
                      badge("Aggressive")
                    }
                  }
                  if !entry.aliases.isEmpty {
                    Text("Aliases: \(entry.aliases.joined(separator: ", "))")
                      .font(.system(size: 11))
                      .foregroundStyle(.secondary)
                  }
                }

                Spacer()

                Button("Edit") {
                  viewModel.beginEditing(entry)
                }
                .buttonStyle(.bordered)

                Button("Delete") {
                  if viewModel.editingEntryID == entry.id {
                    viewModel.beginAddingEntry()
                  }
                  controller.deleteVocabularyEntry(entry.id)
                }
                .buttonStyle(.bordered)
              }
              .padding(8)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(Color.primary.opacity(0.04))
              )
            }
          }
        }
      }
    }
  }

  // MARK: - Tab 3: Model & Diagnostics

  private var modelAndDiagnosticsTab: some View {
    VStack(alignment: .leading, spacing: 16) {
      settingsCard(title: "Speech Model") {
        if let descriptor = controller.descriptor(for: .qwen3ASR) {
          let isInstalled = controller.settings.installedModels.contains(.qwen3ASR)
          let isDownloading = controller.downloadingModel == .qwen3ASR

          HStack {
            VStack(alignment: .leading, spacing: 3) {
              Text("\(descriptor.displayName) • ~\(descriptor.approxSizeMB) MB")
                .font(.system(size: 13, weight: .semibold))
              Text(isInstalled ? "Installed locally (on-device MLX, zero cloud upload)." : "Not installed yet.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }

            Spacer()

            if isDownloading {
              Button("Cancel") {
                controller.cancelModelDownload()
              }
              .buttonStyle(.bordered)
            } else if isInstalled {
              Label("Installed", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.green)
            } else {
              Button("Download Model") {
                controller.installModel(.qwen3ASR)
              }
              .buttonStyle(.borderedProminent)
            }
          }

          if isDownloading {
            downloadProgressBlock
          }

          if let error = controller.downloadErrorMessage, !error.isEmpty {
            Text(error)
              .font(.system(size: 11))
              .foregroundStyle(.red)
          }
        }
      }

      settingsCard(title: "Permissions") {
        permissionRow(
          title: "Microphone",
          granted: controller.permissions.microphone,
          grantAction: controller.requestMicrophoneAccess,
          settingsAction: controller.openMicrophoneSettings
        )
        permissionRow(
          title: "Accessibility (Auto-Paste)",
          granted: controller.permissions.accessibility,
          grantAction: controller.requestAccessibilityAccess,
          settingsAction: controller.openAccessibilitySettings
        )
        permissionRow(
          title: "Input Monitoring (Global Hotkey)",
          granted: controller.permissions.inputMonitoring,
          grantAction: controller.requestInputMonitoringAccess,
          settingsAction: controller.openInputMonitoringSettings
        )

        HStack(spacing: 8) {
          Button("Re-check Permissions") {
            controller.refreshPermissions()
          }
          .buttonStyle(.bordered)

          Button("Open Setup Assistant") {
            controller.openSetupAssistant()
          }
          .buttonStyle(.bordered)
        }
      }

      settingsCard(title: "Diagnostics") {
        HStack {
          Text(RuntimeVersionInfo.diagnosticsSummary)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
          Spacer()
          Button("Reveal diagnostics.log") {
            controller.revealDiagnosticsLogInFinder()
          }
          .buttonStyle(.bordered)
        }

        ScrollView {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(controller.diagnostics.prefix(30).enumerated()), id: \.offset) { _, line in
              Text(line)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
          }
          .padding(8)
        }
        .frame(height: 150)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(0.04))
        )
      }
    }
  }

  private var downloadProgressBlock: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let progress = controller.downloadProgress {
        ProgressView(value: progress.fractionCompleted)
          .progressViewStyle(.linear)
        HStack {
          Text("File \(progress.fileIndex)/\(progress.totalFiles): \(progress.fileName)")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
          Spacer()
          Text("\(progress.formattedProgress) (\(Int((progress.fractionCompleted * 100).rounded()))%)")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
        }
      } else {
        ProgressView()
          .progressViewStyle(.linear)
        Text("Preparing download…")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }
    }
    .padding(.top, 4)
  }

  // MARK: - Reusable Layout Helpers

  private func settingsCard<Content: View>(
    title: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(title)
        .font(.system(size: 14, weight: .semibold))
      content()
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(Color.primary.opacity(0.05))
    )
  }

  private func labeledRow<Control: View>(
    _ label: String,
    @ViewBuilder control: () -> Control
  ) -> some View {
    HStack(alignment: .center, spacing: 12) {
      Text(label)
        .font(.system(size: 13))
        .frame(width: 150, alignment: .leading)
      control()
      Spacer(minLength: 0)
    }
  }

  private func permissionRow(
    title: String,
    granted: Bool,
    grantAction: @escaping () -> Void,
    settingsAction: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 10) {
      Label(title, systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(granted ? .green : .orange)
      Spacer()
      if !granted {
        Button("Grant", action: grantAction)
          .buttonStyle(.borderedProminent)
        Button("System Settings", action: settingsAction)
          .buttonStyle(.bordered)
      } else {
        Text("Granted")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }
    }
  }

  private func badge(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10, weight: .medium))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(
        Capsule(style: .continuous)
          .fill(Color.accentColor.opacity(0.16))
      )
  }
}
