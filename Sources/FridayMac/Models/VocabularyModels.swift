import Foundation
import Qwen3ASR

struct VocabularyEntry: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  /// Canonical target spelling (e.g. `"Claude"`, `"quietsea"`).
  var term: String
  /// Plain-text literal variants mapped to `term`. Automatically regex-escaped; raw regexes are not supported.
  var aliases: [String]
  /// Include `term` in the Qwen3-ASR hot-word context prompt.
  var sendAsHotWord: Bool
  /// Apply alias/term normalization even when text cleanup mode is `.none`.
  var applyInRawMode: Bool
  /// Marks entries whose aliases include ordinary English words (e.g. `"cloud"`, `"codec"`, `"soul"`).
  var aggressive: Bool
  /// Match aliases/term case-sensitively when true.
  var caseSensitive: Bool
  var enabled: Bool

  init(
    id: UUID = UUID(),
    term: String,
    aliases: [String] = [],
    sendAsHotWord: Bool = true,
    applyInRawMode: Bool = true,
    aggressive: Bool = false,
    caseSensitive: Bool = false,
    enabled: Bool = true
  ) {
    self.id = id
    self.term = term
    self.aliases = aliases
    self.sendAsHotWord = sendAsHotWord
    self.applyInRawMode = applyInRawMode
    self.aggressive = aggressive
    self.caseSensitive = caseSensitive
    self.enabled = enabled
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case term
    case aliases
    case sendAsHotWord
    case applyInRawMode
    case aggressive
    case caseSensitive
    case enabled
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
    term = try container.decode(String.self, forKey: .term)
    aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
    sendAsHotWord = try container.decodeIfPresent(Bool.self, forKey: .sendAsHotWord) ?? true
    applyInRawMode = try container.decodeIfPresent(Bool.self, forKey: .applyInRawMode) ?? true
    aggressive = try container.decodeIfPresent(Bool.self, forKey: .aggressive) ?? false
    caseSensitive = try container.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
    enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
  }
}

struct VocabularyConfiguration: Codable, Equatable, Sendable {
  static let currentSchemaVersion = 1

  var schemaVersion: Int
  /// Layer 2 toggle: mainstream AI and developer tool terms (non-aggressive, zero personal names).
  var enableAIAndDevTerms: Bool
  /// Layer 3: user-defined terms and literal aliases stored in `vocabulary.json`.
  var entries: [VocabularyEntry]

  init(
    schemaVersion: Int = VocabularyConfiguration.currentSchemaVersion,
    enableAIAndDevTerms: Bool = true,
    entries: [VocabularyEntry] = []
  ) {
    self.schemaVersion = schemaVersion
    self.enableAIAndDevTerms = enableAIAndDevTerms
    self.entries = entries
  }

  private enum CodingKeys: String, CodingKey {
    case schemaVersion
    case enableAIAndDevTerms
    case entries
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
      ?? Self.currentSchemaVersion
    enableAIAndDevTerms = try container.decodeIfPresent(Bool.self, forKey: .enableAIAndDevTerms)
      ?? true
    entries = try container.decodeIfPresent([VocabularyEntry].self, forKey: .entries) ?? []
  }

  /// Default whenever `vocabulary.json` is absent (new installs and upgrades alike): generic
  /// AI/dev terms on, zero personal names.
  static let cleanDefault = VocabularyConfiguration(
    schemaVersion: currentSchemaVersion,
    enableAIAndDevTerms: true,
    entries: []
  )

  /// Clean, non-personal Layer 2 hot words sent to Qwen3-ASR when `enableAIAndDevTerms` is enabled.
  /// Drops Whisper-era generic phrases ("voice input flow", "component", "system prompt", "VAD")
  /// and single-letter "X", while including high-value brand terms like "Cursor" and "Kimi".
  static let aiAndDevPresetHotWords: [String] = [
    "Friday",
    "Codex",
    "Claude",
    "ChatGPT",
    "OpenAI",
    "DeepSeek",
    "Qwen",
    "通义千问",
    "Haiku",
    "Kimi",
    "GLM",
    "Grok",
    "xAI",
    "Whisper",
    "whisper.cpp",
    "macOS",
    "Swift",
    "Git",
    "React",
    "Cursor"
  ]

  /// Assembles a deduplicated, prompt-injection-sanitized hot-word context string for Qwen3-ASR.
  func hotWordsString(presetHotWords: [String] = VocabularyConfiguration.aiAndDevPresetHotWords) -> String {
    var ordered: [String] = []
    var seenIndex: [String: Int] = [:]

    func add(_ raw: String, preferOverride: Bool) {
      let safe = Qwen3ASRModel.sanitizeContext(raw)
      guard !safe.isEmpty else { return }
      let key = safe.lowercased()
      if let existing = seenIndex[key] {
        if preferOverride {
          ordered[existing] = safe
        }
        return
      }
      seenIndex[key] = ordered.count
      ordered.append(safe)
    }

    add("Friday", preferOverride: false)
    if enableAIAndDevTerms {
      for word in presetHotWords {
        add(word, preferOverride: false)
      }
    }
    for entry in entries where entry.enabled && entry.sendAsHotWord {
      add(entry.term, preferOverride: true)
    }

    return Qwen3ASRModel.sanitizeContext(ordered.joined(separator: " "))
  }
}
