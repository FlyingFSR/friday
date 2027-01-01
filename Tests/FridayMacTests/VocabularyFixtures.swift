import Foundation
@testable import FridayMac

extension VocabularyConfiguration {
  /// The personal rules that were built into Friday before 0.5.4, kept as a test fixture: it covers aggressive aliases
  /// (ordinary English words), multi-word aliases and case-sensitive hot-word-only terms,
  /// and reproduces the pre-0.5.4 hardcoded rewrites for the regression cases.
  static let maintainerFixture = VocabularyConfiguration(
    schemaVersion: currentSchemaVersion,
    enableAIAndDevTerms: true,
    entries: [
      VocabularyEntry(
        id: UUID(uuidString: "11111111-1111-4111-8111-111111111101")!,
        term: "Claude",
        aliases: ["clouds", "cloud", "claud", "clode", "clored", "clord"],
        sendAsHotWord: true,
        applyInRawMode: true,
        aggressive: true,
        caseSensitive: false,
        enabled: true
      ),
      VocabularyEntry(
        id: UUID(uuidString: "11111111-1111-4111-8111-111111111102")!,
        term: "Codex",
        aliases: ["codecs", "codec", "codexes", "cortex", "cordex", "coatex", "code x", "code-x"],
        sendAsHotWord: true,
        applyInRawMode: true,
        aggressive: true,
        caseSensitive: false,
        enabled: true
      ),
      VocabularyEntry(
        id: UUID(uuidString: "11111111-1111-4111-8111-111111111103")!,
        term: "Fable",
        aliases: ["fables", "faible", "fabel"],
        sendAsHotWord: true,
        applyInRawMode: true,
        aggressive: false,
        caseSensitive: false,
        enabled: true
      ),
      VocabularyEntry(
        id: UUID(uuidString: "11111111-1111-4111-8111-111111111104")!,
        term: "Sol",
        aliases: ["souls", "soles", "soul", "sole"],
        sendAsHotWord: true,
        applyInRawMode: true,
        aggressive: true,
        caseSensitive: false,
        enabled: true
      ),
      VocabularyEntry(
        id: UUID(uuidString: "11111111-1111-4111-8111-111111111105")!,
        term: "quietsea",
        aliases: ["quiet sea", "quiet c", "quiet-sea", "quiet-c"],
        sendAsHotWord: true,
        applyInRawMode: true,
        aggressive: false,
        caseSensitive: false,
        enabled: true
      ),
      VocabularyEntry(
        id: UUID(uuidString: "11111111-1111-4111-8111-111111111106")!,
        term: "Grokbot",
        aliases: [],
        sendAsHotWord: true,
        applyInRawMode: true,
        aggressive: false,
        caseSensitive: false,
        enabled: true
      ),
      VocabularyEntry(
        id: UUID(uuidString: "11111111-1111-4111-8111-111111111107")!,
        term: "relay",
        aliases: [],
        sendAsHotWord: true,
        applyInRawMode: false,
        aggressive: false,
        caseSensitive: true,
        enabled: true
      )
    ]
  )
}
