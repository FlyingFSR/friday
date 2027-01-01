import Foundation

final class PostProcessService {
  private struct CompiledRule {
    let regex: NSRegularExpression
    let template: String
  }

  private struct CompiledVocabularyState {
    let configuration: VocabularyConfiguration
    let rawUserRules: [CompiledRule]
    let smartOnlyUserRules: [CompiledRule]
  }

  private let vocabularyLock = NSLock()
  private var vocabularyState: CompiledVocabularyState

  init(vocabulary: VocabularyConfiguration = .cleanDefault) {
    self.vocabularyState = Self.compileVocabularyState(vocabulary)
  }

  func updateVocabulary(_ configuration: VocabularyConfiguration) {
    let compiled = Self.compileVocabularyState(configuration)
    vocabularyLock.lock()
    vocabularyState = compiled
    vocabularyLock.unlock()
  }

  private func currentVocabularyState() -> CompiledVocabularyState {
    vocabularyLock.lock()
    defer { vocabularyLock.unlock() }
    return vocabularyState
  }

  private static func compileVocabularyState(_ configuration: VocabularyConfiguration) -> CompiledVocabularyState {
    var rawRules: [CompiledRule] = []
    var smartOnlyRules: [CompiledRule] = []
    for entry in configuration.entries where entry.enabled {
      guard let compiled = compileLiteralRule(for: entry) else {
        continue
      }
      if entry.applyInRawMode {
        rawRules.append(compiled)
      } else {
        smartOnlyRules.append(compiled)
      }
    }
    return CompiledVocabularyState(
      configuration: configuration,
      rawUserRules: rawRules,
      smartOnlyUserRules: smartOnlyRules
    )
  }

  /// Compiles a safe, literal-only replacement rule for a user `VocabularyEntry`.
  /// All user strings are escaped with `NSRegularExpression.escapedPattern(for:)`;
  /// arbitrary user regex syntax is never evaluated.
  private static func compileLiteralRule(for entry: VocabularyEntry) -> CompiledRule? {
    let target = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else {
      return nil
    }

    var rawVariants: [String] = []
    for alias in entry.aliases {
      let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        rawVariants.append(trimmed)
      }
    }
    if !entry.caseSensitive {
      rawVariants.append(target)
    }

    guard !rawVariants.isEmpty else {
      return nil
    }

    var seen = Set<String>()
    var uniqueVariants: [String] = []
    for variant in rawVariants {
      let key = entry.caseSensitive ? variant : variant.lowercased()
      if seen.insert(key).inserted {
        uniqueVariants.append(variant)
      }
    }

    // Longer variants first so e.g. "clouds" matches before "cloud" and "code x" before "code".
    uniqueVariants.sort { $0.count > $1.count }

    let variantPatterns = uniqueVariants.map { variant -> String in
      let pieces = variant
        .components(separatedBy: .whitespaces)
        .filter { !$0.isEmpty }
        .map { NSRegularExpression.escapedPattern(for: $0) }
      let body = pieces.joined(separator: "[\\s-]+")
      let leadingBoundary = isASCIIAlphanumeric(variant.first) ? "(?<![A-Za-z0-9])" : ""
      let trailingBoundary = isASCIIAlphanumeric(variant.last) ? "(?![A-Za-z0-9])" : ""
      return "\(leadingBoundary)\(body)\(trailingBoundary)"
    }

    let pattern = variantPatterns.count == 1
      ? variantPatterns[0]
      : "(?:" + variantPatterns.joined(separator: "|") + ")"
    let options: NSRegularExpression.Options = entry.caseSensitive ? [] : [.caseInsensitive]
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
      return nil
    }
    let escapedTemplate = NSRegularExpression.escapedTemplate(for: target)
    return CompiledRule(regex: regex, template: escapedTemplate)
  }

  private static func isASCIIAlphanumeric(_ character: Character?) -> Bool {
    guard let ascii = character?.asciiValue else {
      return false
    }
    return (48...57).contains(ascii) || (65...90).contains(ascii) || (97...122).contains(ascii)
  }

  private static func compile(
    _ pattern: String,
    options: NSRegularExpression.Options = []
  ) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: options)
  }

  private static func rule(
    _ pattern: String,
    _ template: String,
    options: NSRegularExpression.Options = [.caseInsensitive]
  ) -> CompiledRule {
    CompiledRule(regex: compile(pattern, options: options), template: template)
  }

  private static func replace(
    _ regex: NSRegularExpression,
    in text: String,
    with template: String
  ) -> String {
    regex.stringByReplacingMatches(
      in: text,
      range: NSRange(text.startIndex..<text.endIndex, in: text),
      withTemplate: template
    )
  }

  // MARK: - Layer 1: Built-in Safe Always-On Rules (Never Personal, Never Aggressive)

  private static let builtInSafeProductRules: [CompiledRule] = [
    rule("(?<![A-Za-z0-9])open\\s*ai(?![A-Za-z0-9])", "OpenAI"),
    rule("(?<![A-Za-z0-9])chat\\s*(?:gpt|gbt)(?![A-Za-z0-9])", "ChatGPT"),
    rule("(?<![A-Za-z0-9])mac\\s*os(?![A-Za-z0-9])", "macOS"),
    // "GPT5" / "gpt 4o" → "GPT-5" / "GPT-4o", the official hyphenated spelling.
    rule("(?<![A-Za-z0-9])(?:gpt|gbt)[\\s-]*(?=\\d)", "GPT-"),
    // Qwen3-ASR writes the version as a Chinese numeral ("GPT五"). Not before a measure
    // word, where 四/五 is a count ("GPT 四个版本").
    rule("(?<![A-Za-z0-9])(?:gpt|gbt)[\\s-]*四(?![个种次年位款家版名条只岁点分])", "GPT-4"),
    rule("(?<![A-Za-z0-9])(?:gpt|gbt)[\\s-]*五(?![个种次年位款家版名条只岁点分])", "GPT-5"),
    rule("(?<![A-Za-z0-9])(?:gpt|gbt)(?![A-Za-z0-9])", "GPT")
  ]

  // MARK: - Layer 2: Toggleable AI & Dev Terms Preset (Non-Aggressive, Zero Personal Names)

  /// Non-aggressive Claude / Codex / Whisper mis-hear & casing rules.
  /// Ordinary English words (`cloud`, `codec`, `cortex`) are NOT rewritten in this preset;
  /// users who want aggressive aliases add them in `vocabulary.json`.
  private static let aiAndDevAlwaysOnRules: [CompiledRule] = [
    rule("(?<![A-Za-z0-9])(?:claude|claud|clode|clored|clord)(?![A-Za-z0-9])", "Claude"),
    rule("(?<![A-Za-z0-9])(?:codexes|codex|cordex|coatex|code[\\s-]*x)(?![A-Za-z0-9])", "Codex"),
    /// The ".cpp" / "-" lookaheads keep lowercase proper nouns (`whisper.cpp`,
    /// `whisper-cli`) intact, while a sentence-final "whisper." still normalizes.
    rule("(?<![A-Za-z0-9])(?:whispers|wispers|whisper|wisper)(?![A-Za-z0-9])(?!\\.cpp)(?!-)", "Whisper"),
    rule("(?<![A-Za-z0-9])deep[\\s-]*(?:seek|seeq|seak|seq|sec|sik|sync)(?![A-Za-z0-9])", "DeepSeek"),
    rule("(?<![A-Za-z0-9])(?:kimi|kimmy|kemi)(?![A-Za-z0-9])", "Kimi"),
    rule("(?<![A-Za-z0-9])(?:q[\\s-]*w[ei]n|qn|qoan)(?![A-Za-z0-9])", "Qwen"),
    rule("(?<![求抽])签问", "千问"),
    rule("[通同][义意亿]千问", "通义千问"),
    // Qwen3-ASR writes 通义千问 as 通一千万 (2 of 3 recordings, docs/qwen3-asr-eval-2026-10.md).
    // 通一千万 is otherwise only the tail of 流通/开通/打通… 一千万, which stays.
    rule("(?<![流开打交联互畅贯沟融普变])通[一义意]千万", "通义千问"),
    rule("混源", "混元"),
    // Perplexity itself is smart-mode-only below; these two mis-hears are not words.
    rule("(?<![A-Za-z0-9])(?:pervlexity|pervoluxity)(?![A-Za-z0-9])", "Perplexity"),
    rule("质朴(?=\\s*的?\\s*glm(?![A-Za-z0-9]))", "智谱"),
    rule("(?<![A-Za-z0-9])(?:hiku|hai[\\s-]*coo)(?![A-Za-z0-9])", "Haiku"),
    rule("(?<![A-Za-z0-9])gemini(?![A-Za-z0-9])", "Gemini"),
    rule("(?<![A-Za-z0-9])anthropic(?![A-Za-z0-9])", "Anthropic"),
    rule("(?<![A-Za-z0-9])gro(?:ck|k)(?![A-Za-z0-9])", "Grok"),
    rule("(?<![A-Za-z0-9])(?:llama|(?<!dalai\\s)lama)(?![A-Za-z0-9])", "Llama"),
    rule("(?<![A-Za-z0-9])mistral(?![A-Za-z0-9])", "Mistral"),
    rule("(?<![A-Za-z0-9])mini[\\s-]*max(?![A-Za-z0-9])", "MiniMax"),
    rule("(?<![A-Za-z0-9])mid[\\s-]*journey(?![A-Za-z0-9])", "Midjourney"),
    rule("(?<![A-Za-z0-9])g\\s*l\\s*m(?![A-Za-z0-9])", "GLM")
  ]

  private static let pullRequestUpperRule = rule(
    "(?<![A-Za-z0-9])Pool(?=\\s+[Rr]equests?(?![A-Za-z0-9]))",
    "Pull",
    options: []
  )

  private static let pullRequestLowerRule = rule(
    "(?<![A-Za-z0-9])pool(?=\\s+requests?(?![A-Za-z0-9]))",
    "pull"
  )

  /// Fix the 订 / 定 homophone in booking contexts (订机票 heard as 定机票).
  private static let chineseBookingHomophoneRule: CompiledRule = {
    let compoundPrefixes = "不一决确规肯固稳设指约必否认鉴注制限特既暂裁判核锁选敲商断预假安淡搞内议拟平镇咬界划测审评法原铁笃绑"
    let bookingObjects = "机票|位子|酒店|餐厅|外卖|车票|门票|房间"
    let bookingMiddle = "了?(?:一?[个张间])?"
    let pattern = "(?<![\(compoundPrefixes)])定(\(bookingMiddle))(?=\(bookingObjects))"
    return rule(pattern, "订$1", options: [])
  }()

  // MARK: - Pre-compiled Smart-Mode Rules

  private static let aiAndDevSmartOnlyRules: [CompiledRule] = [
    rule("(?<![A-Za-z0-9])swift(?![A-Za-z0-9])", "Swift"),
    // AI product / model names that double as ordinary English words.
    rule("(?<![A-Za-z0-9])opus(?![A-Za-z0-9])", "Opus"),
    rule("(?<![A-Za-z0-9])sonnet(?![A-Za-z0-9])", "Sonnet"),
    rule("(?<![A-Za-z0-9])haiku(?![A-Za-z0-9])", "Haiku"),
    rule("(?<![A-Za-z0-9])cursor(?![A-Za-z0-9])", "Cursor"),
    rule("(?<![A-Za-z0-9])co-?pilot(?![A-Za-z0-9])", "Copilot"),
    rule("(?<![A-Za-z0-9])perplexity(?![A-Za-z0-9])", "Perplexity")
  ]

  private static let rawNewlineRegex = compile("\\s*\\n\\s*")
  private static let multiSpaceRegex = compile("[ \\t]+")
  private static let spacesAroundNewlineRegex = compile(" *\\n *")
  private static let excessNewlinesRegex = compile("\\n{3,}")
  private static let spaceBeforePunctuationRegex = compile("\\s+([,\\.!\\?;:，。！？；：])")
  private static let trailingLineSpaceRegex = compile("[ \\t]+\\n")
  private static let leadingLineSpaceRegex = compile("\\n[ \\t]+")
  private static let repeatedPhraseRegex = compile("(?i)\\b((?:\\S+\\s+){0,5}\\S+)(?:\\s+\\1){3,}\\b")
  private static let sentenceUnitRegex = compile("[^.!?。！？]+[.!?。！？]?")

  private static let dictationCommands: [(spoken: String, replacement: String)] = [
    ("新段落", "\n\n"),
    ("另起一段", "\n\n"),
    ("换行", "\n"),
    ("下一行", "\n"),
    ("冒号", "："),
    ("逗号", "，"),
    ("句号", "。")
  ]

  private static let dictationCommandMap: [String: String] = Dictionary(
    uniqueKeysWithValues: dictationCommands.map { ($0.spoken, $0.replacement) }
  )

  private static let dictatedPunctuationCommands: Set<String> = ["句号", "逗号", "冒号"]

  /// Deterministic C' exemption table: high-confidence literal uses of text
  /// that otherwise contain a dictation command.
  private static let protectedLiteralPhrases = [
    "换行业",
    "换行符",
    "换行键",
    "换行之后",
    "下一行动",
    "句号召",
    "句号后面",
    "逗号表达式",
    "新段落之前",
    "另起一段之前"
  ]

  private static let dictationCommandRegex: NSRegularExpression = {
    let commandPattern = dictationCommands
      .map { NSRegularExpression.escapedPattern(for: $0.spoken) }
      .joined(separator: "|")
    return compile("\\s*(\(commandPattern))\\s*")
  }()

  private static let terminalMarks: Set<Character> = ["。", "．", ".", "？", "?", "！", "!"]
  private static let sentenceEndStripSet: Set<Character> = [".", "!", "?", "。", "！", "？"]

  // MARK: - Public API

  func cleanup(_ rawText: String, mode: TextCleanupMode = .smart) -> String {
    cleanup(rawText, mode: mode, removeFillerWords: true)
  }

  func cleanup(_ rawText: String, mode: TextCleanupMode, removeFillerWords: Bool) -> String {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return ""
    }

    let vocab = currentVocabularyState()

    // Layer 3 user entries marked `applyInRawMode` run first so user-owned rules take
    // precedence, followed by Layer 2 AI/Dev preset (if enabled) and Layer 1 safe defaults.
    var normalized = applyRules(vocab.rawUserRules, in: trimmed)
    if vocab.configuration.enableAIAndDevTerms {
      normalized = applyRules(Self.aiAndDevAlwaysOnRules, in: normalized)
    }
    normalized = applyRules(Self.builtInSafeProductRules, in: normalized)
    normalized = normalizePullRequestPhrase(in: normalized)
    normalized = normalizeChineseBookingHomophone(in: normalized)

    switch mode {
    case .none:
      return normalized
    case .smart:
      return cleanupSmart(normalized, removeFillerWords: removeFillerWords, vocab: vocab)
    }
  }

  // MARK: - Rule Application Helpers

  private func applyRules(_ rules: [CompiledRule], in text: String) -> String {
    var output = text
    for rule in rules {
      output = Self.replace(rule.regex, in: output, with: rule.template)
    }
    return output
  }

  private func normalizePullRequestPhrase(in text: String) -> String {
    // Case-sensitive pass first so a sentence-initial "Pool request" keeps its
    // capital; the case-insensitive pass then covers every other spelling.
    let upper = Self.replace(Self.pullRequestUpperRule.regex, in: text, with: Self.pullRequestUpperRule.template)
    return Self.replace(Self.pullRequestLowerRule.regex, in: upper, with: Self.pullRequestLowerRule.template)
  }

  private func normalizeChineseBookingHomophone(in text: String) -> String {
    Self.replace(
      Self.chineseBookingHomophoneRule.regex,
      in: text,
      with: Self.chineseBookingHomophoneRule.template
    )
  }

  // MARK: - Smart Cleanup Pipeline

  private func cleanupSmart(
    _ trimmed: String,
    removeFillerWords: Bool,
    vocab: CompiledVocabularyState
  ) -> String {
    // 1. Flatten raw ASR segment newlines first; explicit voice commands below
    //    reintroduce only the breaks the user asked for.
    var text = Self.replace(Self.rawNewlineRegex, in: trimmed, with: " ")

    // 2. Replace dictation commands via deterministic C' exemption table and
    //    record whether the utterance ends with an explicitly dictated mark.
    let commandResult = replaceDictationCommands(in: text)
    text = commandResult.text
    let endsWithDictatedPunctuation = commandResult.endedWithDictatedPunctuation

    // 3. Smart-mode-only term normalization (user smart-only entries + AI/Dev preset).
    text = applyRules(vocab.smartOnlyUserRules, in: text)
    if vocab.configuration.enableAIAndDevTerms {
      text = applyRules(Self.aiAndDevSmartOnlyRules, in: text)
    }

    // 4. Whitespace normalization around newlines and punctuation.
    text = Self.replace(Self.multiSpaceRegex, in: text, with: " ")
    text = Self.replace(Self.spacesAroundNewlineRegex, in: text, with: "\n")
    text = Self.replace(Self.excessNewlinesRegex, in: text, with: "\n\n")
    text = Self.replace(Self.spaceBeforePunctuationRegex, in: text, with: "$1")

    // 5. Collapse ASR repetition loops before filler cleanup.
    text = collapseRepeatedPhrases(text)
    text = collapseRepeatedSentences(text)

    // 6. Standardize CJK punctuation before filler cleanup.
    text = normalizePunctuationForSmartMode(text)

    // 7. Conservative filler & mild-stutter cleanup (opt-out via settings).
    if removeFillerWords {
      text = FillerCleaner.clean(text)
    }

    // 8. Rejoin CJK characters (including across removed English fillers).
    text = removeUnnaturalCJKSpaces(text)

    // 9. Conservative breaks for long unpunctuated Chinese text.
    text = addConservativeChineseBreaksIfNeeded(text)

    // 10. Final whitespace cleanup and terminal-punctuation strip.
    //     Smart mode never adds or keeps guessed sentence endings.
    var normalized = Self.replace(Self.trailingLineSpaceRegex, in: text, with: "\n")
    normalized = Self.replace(Self.leadingLineSpaceRegex, in: normalized, with: "\n")
    normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    return stripTerminalPunctuation(
      normalized,
      keepingDictatedFinalMark: endsWithDictatedPunctuation
    )
  }

  /// Drop the sentence-terminal mark the utterance ends with, whoever produced
  /// it. Internal punctuation is untouched: only the very end of the text is trimmed.
  private func stripTerminalPunctuation(
    _ text: String,
    keepingDictatedFinalMark: Bool = false
  ) -> String {
    if keepingDictatedFinalMark, let dictatedMark = text.last {
      // The last character came from a spoken command, so keep it and apply the
      // normal strip to everything in front of it. "……结束了。句号" therefore ends
      // with a single 。 rather than a doubled one.
      return stripTerminalPunctuation(String(text.dropLast())) + String(dictatedMark)
    }

    // A run of three or more is a deliberate ellipsis ("..." / "。。。"), not a
    // sentence ending, so it stays. 中文省略号 …… never matches at all.
    let trailingRun = text.reversed().prefix(while: { Self.terminalMarks.contains($0) }).count
    guard (1...2).contains(trailingRun) else {
      return text
    }
    return String(text.dropLast(trailingRun))
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func replaceDictationCommands(in text: String) -> (text: String, endedWithDictatedPunctuation: Bool) {
    let protectedRanges = Self.protectedLiteralPhrases.flatMap { literalRanges(of: $0, in: text) }
    let matches = Self.dictationCommandRegex.matches(
      in: text,
      range: NSRange(text.startIndex..<text.endIndex, in: text)
    )
    guard !matches.isEmpty else {
      return (text, false)
    }

    var output = ""
    var cursor = text.startIndex
    var lastReplacedPunctuationEnd: String.Index?

    for match in matches {
      guard let fullRange = Range(match.range, in: text),
            let commandRange = Range(match.range(at: 1), in: text) else {
        continue
      }

      output += text[cursor..<fullRange.lowerBound]
      if protectedRanges.contains(where: { $0.overlaps(commandRange) }) {
        output += text[fullRange]
        lastReplacedPunctuationEnd = nil
      } else {
        let spoken = String(text[commandRange])
        output += Self.dictationCommandMap[spoken] ?? spoken
        lastReplacedPunctuationEnd = Self.dictatedPunctuationCommands.contains(spoken)
          ? fullRange.upperBound
          : nil
      }
      cursor = fullRange.upperBound
    }

    let trailing = text[cursor...]
    if let lastEnd = lastReplacedPunctuationEnd, lastEnd == cursor {
      let trimmedTrailing = trailing.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmedTrailing.isEmpty {
        return (output, true)
      }
      if (1...2).contains(trimmedTrailing.count),
         trimmedTrailing.allSatisfy({ Self.terminalMarks.contains($0) }) {
        // The ASR model appended its own terminal punctuation right after the
        // user's spoken command (e.g. "今天先到这里句号。" or "先记一下逗号。").
        // Drop the guessed trailing mark so the user's dictated mark survives.
        return (output, true)
      }
    }

    output += trailing
    return (output, false)
  }

  private func literalRanges(of literal: String, in text: String) -> [Range<String.Index>] {
    var ranges: [Range<String.Index>] = []
    var searchStart = text.startIndex

    while searchStart < text.endIndex,
          let range = text.range(
            of: literal,
            range: searchStart..<text.endIndex
          ) {
      ranges.append(range)
      searchStart = range.upperBound
    }
    return ranges
  }

  private func normalizePunctuationForSmartMode(_ text: String) -> String {
    guard containsCJK(text) else {
      return text
    }

    let characters = Array(text)
    var output = ""
    let replacements = [
      Character(","): Character("，"),
      Character(";"): Character("；"),
      Character(":"): Character("："),
      Character("?"): Character("？"),
      Character("!"): Character("！")
    ]

    for index in characters.indices {
      let character = characters[index]
      if let replacement = replacements[character],
         shouldConvertWesternPunctuation(at: index, in: characters) {
        output.append(replacement)
      } else {
        output.append(character)
      }
    }
    return output
  }

  private func shouldConvertWesternPunctuation(at index: Int, in characters: [Character]) -> Bool {
    let previous = nearestNonSpace(before: index, in: characters)
    let next = nearestNonSpace(after: index, in: characters)

    if previous.map(isLatinOrDigit) == true || next.map(isLatinOrDigit) == true {
      return false
    }
    return previous.map(isCJK) == true || next.map(isCJK) == true
  }

  private func removeUnnaturalCJKSpaces(_ text: String) -> String {
    let characters = Array(text)
    var output = ""

    for index in characters.indices {
      let character = characters[index]
      if character == " " {
        let previous = nearestNonSpace(before: index, in: characters)
        let next = nearestNonSpace(after: index, in: characters)
        if let previous, let next, shouldRemoveSpaceBetween(previous, next) {
          continue
        }
      }
      output.append(character)
    }

    return output
  }

  private func addConservativeChineseBreaksIfNeeded(_ text: String) -> String {
    guard containsCJK(text),
          !containsLatinLetter(text),
          text.count >= 40,
          !containsReadablePunctuation(text) else {
      return text
    }

    var output = text
    let commaMarkers = ["但是", "不过", "所以", "因为", "如果"]
    let sentenceMarkers = ["然后", "另外", "接下来", "最后"]

    for marker in commaMarkers {
      output = insertBreak(before: marker, punctuation: "，", in: output, minimumLeadingCharacters: 8)
    }
    for marker in sentenceMarkers {
      output = insertBreak(before: marker, punctuation: "。", in: output, minimumLeadingCharacters: 18)
    }
    return output
  }

  private func containsReadablePunctuation(_ text: String) -> Bool {
    text.contains { character in
      ",，;；:：.!?。！？\n".contains(character)
    }
  }

  private func containsLatinLetter(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in
      (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
    }
  }

  private func insertBreak(
    before marker: String,
    punctuation: Character,
    in text: String,
    minimumLeadingCharacters: Int
  ) -> String {
    var output = ""
    var searchStart = text.startIndex

    while let range = text.range(of: marker, range: searchStart..<text.endIndex) {
      let leadingDistance = text.distance(from: text.startIndex, to: range.lowerBound)
      output.append(contentsOf: text[searchStart..<range.lowerBound])

      if leadingDistance >= minimumLeadingCharacters,
         output.last.map({ !isBreakPunctuation($0) }) ?? false {
        output.append(punctuation)
      }

      output.append(contentsOf: text[range])
      searchStart = range.upperBound
    }

    output.append(contentsOf: text[searchStart..<text.endIndex])
    return output
  }

  private func isBreakPunctuation(_ character: Character) -> Bool {
    ",，;；:：.!?。！？\n".contains(character)
  }

  private func nearestNonSpace(before index: Int, in characters: [Character]) -> Character? {
    guard index > characters.startIndex else {
      return nil
    }
    var cursor = characters.index(before: index)
    while true {
      let character = characters[cursor]
      if character != " " {
        return character
      }
      if cursor == characters.startIndex {
        return nil
      }
      cursor = characters.index(before: cursor)
    }
  }

  private func nearestNonSpace(after index: Int, in characters: [Character]) -> Character? {
    var cursor = characters.index(after: index)
    while cursor < characters.endIndex {
      let character = characters[cursor]
      if character != " " {
        return character
      }
      cursor = characters.index(after: cursor)
    }
    return nil
  }

  private func shouldRemoveSpaceBetween(_ left: Character, _ right: Character) -> Bool {
    if isCJK(left), isCJK(right) {
      return true
    }
    if isCJK(left), isChinesePunctuation(right) {
      return true
    }
    if isChinesePunctuation(left), isCJK(right) {
      return true
    }
    return false
  }

  private func containsCJK(_ text: String) -> Bool {
    CJKScript.containsCJK(text)
  }

  private func isCJK(_ character: Character) -> Bool {
    CJKScript.isCJK(character)
  }

  private func isChinesePunctuation(_ character: Character) -> Bool {
    "，。！？；：、".contains(character)
  }

  private func isLatinOrDigit(_ character: Character) -> Bool {
    character.unicodeScalars.contains { scalar in
      (48...57).contains(scalar.value) ||
        (65...90).contains(scalar.value) ||
        (97...122).contains(scalar.value)
    }
  }

  private func collapseRepeatedPhrases(_ text: String) -> String {
    // The pattern matches whitespace-separated phrases, so spaceless text can never produce a hit —
    // but the engine still tries every start/length pair on it, which is quadratic on a long Chinese
    // paragraph. Chinese repeats are collapseRepeatedSentences' job.
    guard text.contains(where: \.isWhitespace) else {
      return text
    }
    let collapsed = Self.replace(Self.repeatedPhraseRegex, in: text, with: "$1")
    return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func collapseRepeatedSentences(_ text: String) -> String {
    let matches = Self.sentenceUnitRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    guard !matches.isEmpty else {
      return text
    }

    let units: [(raw: String, normalized: String)] = matches.compactMap { match in
      guard let range = Range(match.range, in: text) else {
        return nil
      }
      let raw = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !raw.isEmpty else {
        return nil
      }
      var normalized = raw.lowercased()
      while let last = normalized.last, Self.sentenceEndStripSet.contains(last) {
        normalized.removeLast()
      }
      return (raw, normalized)
    }

    guard !units.isEmpty else {
      return text
    }

    let minConsecutiveRepeats = 3
    var output: [String] = []
    var index = 0
    var didCollapse = false

    while index < units.count {
      var next = index + 1
      while next < units.count && units[next].normalized == units[index].normalized {
        next += 1
      }

      let repeatCount = next - index
      if repeatCount >= minConsecutiveRepeats {
        output.append(units[index].raw)
        didCollapse = true
      } else {
        output.append(contentsOf: units[index..<next].map(\.raw))
      }
      index = next
    }

    guard didCollapse else {
      return text
    }
    return output.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
