import Foundation

/// Conservative, deterministic, local-only cleaner for Chinese and CN/EN mixed
/// speech fillers and mild consecutive stutters.
///
/// Design invariants:
/// - Zero LLM calls, zero `NLTokenizer` dependency, all regexes pre-compiled.
/// - Never alters quoted speech or URLs.
/// - Never strips an utterance to empty or removes standalone short replies.
/// - Never alters semantic hedges (`其实`, `大概`, `反正`), modal particles
///   (`啊`, `吧`, `呢`, `嘛`, `哦`), demonstratives (`那个方案`), or Chinese
///   AA/AABB reduplication (`看看`, `刚刚`, `高高兴兴`).
enum FillerCleaner {
  private static func compile(
    _ pattern: String,
    options: NSRegularExpression.Options = []
  ) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: options)
  }

  // MARK: - Protected Spans & Floor Guards

  private static let protectedSpanRegex = compile(
    #"「[^「」]*」|『[^『』]*』|“[^“”]*”|"[^"\n]*"|《[^《》]*》|https?://\S+"#
  )

  private static let nonSubstanceRegex = compile(
    #"[\s,.;:!?，。！？；：、…—\-~·]+"#
  )

  private static let realCharacterRegex = compile(
    #"[A-Za-z0-9\u4E00-\u9FFF\u3400-\u4DBF]"#
  )

  private static let shortReplyRegex = compile(
    #"^(?:(?:嗯+|呃+|额+|啊+|唔+)|(?:好的?|行(?:的)?|可以|对(?:的)?|是的?|明白(?:的)?|收到|没问题|知道了?|了解|没啥|没事|没有|不用|不行|不是|不要|不|算了|当然|没错|确实|就是|谢谢|感谢)[啊呀呢吧嘛哦啦哈]?|ok|okay|yes|yeah|yep|sure|no|nope|gotit|thanks|thankyou)$"#
  )

  /// Characters that form real Chinese compound words starting with `额`
  /// (e.g. `额度`, `额外`, `额头`, `额定`, `额满`, `额数`).
  private static let eCompoundSuffixGuard = #"(?!(?:度|外|头|角|定|满|数|骨|手|叶|济|尔|娘|间|际|纹|饰|发|面))"#

  /// Exclamation/interjection starters that follow a genuine exclamatory `啊`
  /// (e.g. `啊，太好了`, `啊，原来如此`, `啊，真的吗`).
  private static let aExclamationGuard = #"(?!(?:太|好|原|真|天|不|对|行|是|哈|呀|哇|哦|哎|唉|妈|救|糟|完|快|别|什|怎|为|难怪|居然|竟然|幸好|还好))"#

  /// Discourse connectors and hesitation lead-ins after which `额` or `啊` before a pause
  /// is a spoken filler drawl rather than a noun suffix (`金额`, `名额`, `余额`) or natural
  /// agreement particle (`对啊`, `是啊`, `好啊`).
  private static let discourseBridgePrefix =
    #"(?:然后|就是|但是|不过|所以|因为|其实|另外|还有|而且|那么|反正|总之|我觉得|我想|我说|觉得|这个|那个|这里|那里|现在|今天|明天|刚才|刚刚|比如|例如|我们|你们|他们)"#

  // MARK: - Rule F1: Leading Hesitation Fillers

  private static let pureLeadingHeadWithPause =
    #"(?:(?:呃+|额+|嗯+|唔+|(?<![A-Za-z0-9_-])(?:uh+|um+|erm+)(?![A-Za-z0-9_-]))[，、。., \t]+|啊+[，、, \t]+"# + aExclamationGuard + #")"#

  /// Bare leading pure hesitation without trailing comma (common in Qwen3-ASR output:
  /// `嗯我想说`, `呃我觉得`, `额明天开会`), while preserving `额` compounds (`额度`, `额外`).
  private static let pureLeadingHeadBare =
    #"(?:呃+(?!逆)|(?<!哼)嗯+(?!哼)|唔+|额+"# + eCompoundSuffixGuard + #")"#

  private static let discourseLeadingHead =
    #"(?:那个|就是说)[，、,]+[ \t]*"#

  private static let chainedLeadingFiller =
    #"(?:"# + pureLeadingHeadWithPause + #"|"# + pureLeadingHeadBare + #"|(?:那个|就是说|就是)[，、,]+[ \t]*)"#

  /// Group 1: boundary prefix (`^` or sentence terminator + horizontal space).
  /// Group 2: leading filler run including its trailing pause.
  private static let leadingFillerRegex = compile(
    #"(^|[。！？.!?\n][ \t]*)((?:"# + pureLeadingHeadWithPause + #"|"# + pureLeadingHeadBare + #"|"# + discourseLeadingHead + #")(?:"# + chainedLeadingFiller + #")*)"#,
    options: .caseInsensitive
  )

  // MARK: - Rule F2: Mid-Sentence Fillers

  private static let midPureChineseFillerRegex = compile(
    #"([，、,；;])[ \t]*(?:呃+|额+|嗯+|啊+|唔+)[ \t]*([，、,；;])"#
  )

  /// Left-comma Chinese hesitation without a closing comma (`这个方案，呃我觉得`, `这个，额明天`).
  private static let midChineseLeftCommaRegex = compile(
    #"([，、,；;])[ \t]*(?:呃+(?!逆)|(?<!哼)嗯+(?!哼)|唔+|额+"# + eCompoundSuffixGuard + #"|啊+"# + aExclamationGuard + #")[ \t]*(?=[A-Za-z0-9\u4E00-\u9FFF\u3400-\u4DBF])"#
  )

  /// Right-comma pure hesitation (`这个方案呃，我觉得`, `我觉得嗯，可以`).
  private static let midPureRightCommaRegex = compile(
    #"(?<=[\u4E00-\u9FFF\u3400-\u4DBFA-Za-z0-9])[ \t]*(?:呃+(?!逆)|(?<!哼)嗯+(?!哼)|唔+)[ \t]*([，、,；;])"#
  )

  /// Right-comma discourse drawl `额，` / `啊，` after safe discourse bridges
  /// (`然后啊，我们`, `我觉得啊，这样`, `但是额，这个`). Never touches `金额，`, `名额，`, `对啊，`, `是啊，`.
  private static let midDiscourseBridgeRightCommaRegex = compile(
    #"("# + discourseBridgePrefix + #")[ \t]*(?:额+"# + eCompoundSuffixGuard + #"|啊+)[ \t]*([，、,；;])"#
  )

  /// Bare mid-sentence `呃` / `嗯` with no surrounding commas (`我觉得呃这个方案`, `然后嗯明天`).
  private static let midBarePureFillerRegex = compile(
    #"(?<=[\u4E00-\u9FFF\u3400-\u4DBFA-Za-z0-9])[ \t]*(?:呃+(?!逆)|(?<!哼)嗯+(?!哼))[ \t]*(?=[\u4E00-\u9FFF\u3400-\u4DBFA-Za-z0-9])"#
  )

  /// Bare mid-sentence `额` after safe discourse bridges (`我觉得额这个方案`, `然后额我们明天`),
  /// preserving `额度`/`额外` and noun compounds (`全额退款`, `限额管理`).
  private static let midBareDiscourseERegex = compile(
    #"("# + discourseBridgePrefix + #")[ \t]*额+"# + eCompoundSuffixGuard + #"[ \t]*(?=[\u4E00-\u9FFF\u3400-\u4DBFA-Za-z0-9])"#
  )

  /// Excludes `、` and guards against `这个，那个` / `一个，那个` enumerations.
  private static let midNageFillerRegex = compile(
    #"(?<!这个)(?<!一个)([，,])[ \t]*那个[ \t]*([，,])"#
  )

  /// Requires commas on both sides and guards correlative `不是/要么/反正`.
  private static let midJiushiFillerRegex = compile(
    #"(?<!不是)(?<!要么)(?<!反正)([，,])[ \t]*(?:就是说|就是)[ \t]*([，,])"#
  )

  private static let midEnglishCommaBothRegex = compile(
    #"([，,])[ \t]*(?<![A-Za-z0-9_-])(?:uh+|um+|erm+)(?![A-Za-z0-9_-])[ \t]*([，,])"#,
    options: .caseInsensitive
  )

  private static let midEnglishCommaLeftRegex = compile(
    #"([，,])[ \t]*(?<![A-Za-z0-9_-])(?:uh+|um+|erm+)(?![A-Za-z0-9_-])(?=[ \t]+[A-Za-z0-9\u4E00-\u9FFF\u3400-\u4DBF])"#,
    options: .caseInsensitive
  )

  private static let midEnglishCommaRightRegex = compile(
    #"(?<=[A-Za-z\u4E00-\u9FFF\u3400-\u4DBF])[ \t]+(?<![A-Za-z0-9_-])(?:uh+|um+|erm+)(?![A-Za-z0-9_-])[ \t]*([，,])"#,
    options: .caseInsensitive
  )

  /// `(?<![\d \t])` guarantees `10 um` / `10   um` (micrometers) never matches even via backtracking.
  private static let midEnglishSpaceRegex = compile(
    #"(?<![\d \t])[ \t]+(?<![A-Za-z0-9_-])(?:uh+|um+|erm+)(?![A-Za-z0-9_-])[ \t]+"#,
    options: .caseInsensitive
  )

  // MARK: - Rule F3: Trailing Hesitation Fillers

  private static let trailingFillerRegex = compile(
    #"[，、,][ \t]*(?:呃+|额+|嗯+|啊+|(?<![A-Za-z0-9_-])(?:uh+|um+|erm+)(?![A-Za-z0-9_-]))[ \t]*(?=[。！？.!?]?$)"#,
    options: .caseInsensitive
  )

  /// Bare trailing `呃` / `嗯` without a preceding comma (`今天先到这里呃`, `明天再说嗯。`).
  /// Never strips bare trailing `啊` (`我觉得可以啊`, `对啊`, `好啊`).
  private static let trailingBareFillerRegex = compile(
    #"(?<=[\u4E00-\u9FFF\u3400-\u4DBF])[ \t]*(?:呃+|(?<!哼)嗯+)[ \t]*(?=[。！？.!?]?$)"#
  )

  // MARK: - Rule F4: Mild Consecutive Stutters (Allowlist + Boundary-Gated)

  /// Clause-boundary pause-separated stutters (`我，我觉得` -> `我觉得`).
  /// Boundary-gating protects clause-end objects (`你把文件给我，我觉得可以`).
  /// Group 1: boundary prefix; Group 2: allowlisted word.
  private static let chineseBoundaryStutterRegex = compile(
    #"(^|[，。！？；：、\n,.;:!? \t])(我们|你们|他们|这个|那个|就是|然后|因为|所以|但是|不过|如果|或者|还是|我|你|他|她)(?:[，、 \t]+\2)+(?=[^\s，。！？；：、,.;:!?])"#
  )

  /// Direct doubling of 2-char discourse/function words with continuation
  /// (`我觉得就是就是太慢了` -> `我觉得就是太慢了`), while preserving
  /// standalone / clause-final `就是就是` and Chinese AA/AABB reduplication.
  private static let chineseDirectDoubleStutterRegex = compile(
    #"(这个|那个|就是|然后|因为|所以|但是|不过|如果|或者|还是)\1+(?=[^\s，。！？；：、,.;:!?])"#
  )

  /// English boundary-gated function-word stutters (excludes `that` and `had`).
  /// Group 1: boundary prefix; Group 2: first token (preserves capitalization).
  private static let englishStutterRegex = compile(
    #"(^|[\s,.;:!?，。！？；：])(I|we|you|he|she|it|they|the|a|an|to|in|on|of|for|and|but|this|is|was|are)(?:(?:,[ \t]*|[ \t]+)\2)+(?=[ \t]+[A-Za-z0-9])"#,
    options: .caseInsensitive
  )

  // MARK: - Post-Removal Punctuation & Spacing Repair

  private static let leadingOrphanPunctuationRegex = compile(#"^[，、,；;：:]+[ \t]*"#)
  private static let postNewlineOrphanPunctuationRegex = compile(#"\n[，、,；;：:]+[ \t]*"#)
  private static let repeatedCommaRegex = compile(#"[，、,]{2,}"#)
  private static let sentenceMarkThenCommaRegex = compile(#"([。！？；：.!?])[ \t]*[，、,]+"#)
  private static let commaThenSentenceMarkRegex = compile(#"[，、,]+[ \t]*([。！？；：.!?])"#)
  private static let multiHorizontalSpaceRegex = compile(#"[ \t]{2,}"#)
  private static let spaceBeforePunctuationRegex = compile(#"[ \t]+([,\.!?;:，。！？；：、])"#)

  // MARK: - Public Entry Point

  static func clean(_ text: String) -> String {
    guard !text.isEmpty else {
      return text
    }

    var current = text
    current = removeLeadingFillers(in: current)
    current = removeMidSentenceFillers(in: current)
    current = removeTrailingFillers(in: current)
    current = collapseAllowlistedStutters(in: current)

    guard current != text else {
      return text
    }

    current = repairPunctuationAndSpacing(in: current)

    if shouldRevertToOriginal(cleaned: current) {
      return text
    }
    return current
  }

  // MARK: - Pass Implementations

  private static func removeLeadingFillers(in text: String) -> String {
    let protected = protectedRanges(in: text)
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    let matches = leadingFillerRegex.matches(in: text, range: fullRange)
    guard !matches.isEmpty else {
      return text
    }

    var output = ""
    var cursor = text.startIndex

    for match in matches {
      guard let wholeRange = Range(match.range, in: text),
            let prefixRange = Range(match.range(at: 1), in: text),
            let fillerRange = Range(match.range(at: 2), in: text) else {
        continue
      }

      if overlaps(fillerRange, with: protected) {
        continue
      }

      // Require at least 2 real characters in the sentence following the filler.
      let remainderSlice = sentenceRemainder(from: wholeRange.upperBound, in: text)
      guard realCharacterCount(in: remainderSlice) >= 2 else {
        continue
      }

      output.append(contentsOf: text[cursor..<wholeRange.lowerBound])
      output.append(contentsOf: text[prefixRange])

      let fillerText = text[fillerRange]
      let shouldRecapitalize = startsWithUppercaseASCII(fillerText)
      if shouldRecapitalize, let nextIndex = recapitalizeIfPlainLowercaseWord(at: wholeRange.upperBound, in: text, into: &output) {
        cursor = nextIndex
      } else {
        cursor = wholeRange.upperBound
      }
    }

    output.append(contentsOf: text[cursor...])
    return output
  }

  private static func removeMidSentenceFillers(in text: String) -> String {
    var current = text
    // Bounded fixed-point loop handles adjacent mid-sentence fillers like `，呃，嗯，`.
    for _ in 0..<3 {
      let previous = current
      current = replacingOutsideProtectedSpans(in: current, regex: midPureChineseFillerRegex) { match, source in
        guard let leftRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[leftRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midChineseLeftCommaRegex) { match, source in
        guard let leftRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[leftRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midPureRightCommaRegex) { match, source in
        guard let rightRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[rightRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midDiscourseBridgeRightCommaRegex) { match, source in
        guard let prefixRange = Range(match.range(at: 1), in: source),
              let rightRange = Range(match.range(at: 2), in: source) else { return nil }
        return String(source[prefixRange]) + String(source[rightRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midBarePureFillerRegex) { match, source in
        guard let wholeRange = Range(match.range, in: source) else { return nil }
        let left = source[..<wholeRange.lowerBound].last
        let right = source[wholeRange.upperBound...].first
        return isASCIIAlphanumeric(left) && isASCIIAlphanumeric(right) ? " " : ""
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midBareDiscourseERegex) { match, source in
        guard let prefixRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[prefixRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midNageFillerRegex) { match, source in
        guard let leftRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[leftRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midJiushiFillerRegex) { match, source in
        guard let leftRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[leftRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midEnglishCommaBothRegex) { match, source in
        guard let leftRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[leftRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midEnglishCommaLeftRegex) { match, source in
        guard let leftRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[leftRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midEnglishCommaRightRegex) { match, source in
        guard let rightRange = Range(match.range(at: 1), in: source) else { return nil }
        return String(source[rightRange])
      }
      current = replacingOutsideProtectedSpans(in: current, regex: midEnglishSpaceRegex) { _, _ in
        " "
      }
      if current == previous {
        break
      }
    }
    return current
  }

  private static func removeTrailingFillers(in text: String) -> String {
    var current = replacingOutsideProtectedSpans(in: text, regex: trailingFillerRegex) { _, _ in
      ""
    }
    current = replacingOutsideProtectedSpans(in: current, regex: trailingBareFillerRegex) { _, _ in
      ""
    }
    return current
  }

  private static func isASCIIAlphanumeric(_ character: Character?) -> Bool {
    guard let ascii = character?.asciiValue else {
      return false
    }
    return (48...57).contains(ascii) || (65...90).contains(ascii) || (97...122).contains(ascii)
  }

  private static func collapseAllowlistedStutters(in text: String) -> String {
    var current = replacingOutsideProtectedSpans(
      in: text,
      regex: chineseBoundaryStutterRegex,
      protectedCheckGroup: 2
    ) { match, source in
      guard let prefixRange = Range(match.range(at: 1), in: source),
            let wordRange = Range(match.range(at: 2), in: source) else {
        return nil
      }
      return String(source[prefixRange]) + String(source[wordRange])
    }

    current = replacingOutsideProtectedSpans(in: current, regex: chineseDirectDoubleStutterRegex) { match, source in
      guard let wordRange = Range(match.range(at: 1), in: source) else { return nil }
      return String(source[wordRange])
    }

    current = replacingOutsideProtectedSpans(
      in: current,
      regex: englishStutterRegex,
      protectedCheckGroup: 2
    ) { match, source in
      guard let prefixRange = Range(match.range(at: 1), in: source),
            let wordRange = Range(match.range(at: 2), in: source) else {
        return nil
      }
      return String(source[prefixRange]) + String(source[wordRange])
    }

    return current
  }

  private static func repairPunctuationAndSpacing(in text: String) -> String {
    var current = text
    let hasCJK = CJKScript.containsCJK(current)

    current = replacingOutsideProtectedSpans(in: current, regex: leadingOrphanPunctuationRegex) { _, _ in "" }
    current = replacingOutsideProtectedSpans(in: current, regex: postNewlineOrphanPunctuationRegex) { _, _ in "\n" }
    current = replacingOutsideProtectedSpans(in: current, regex: repeatedCommaRegex) { match, source in
      guard let range = Range(match.range, in: source) else { return nil }
      let matched = source[range]
      return (hasCJK && (matched.contains("，") || matched.contains("、"))) ? "，" : ","
    }
    current = replacingOutsideProtectedSpans(in: current, regex: sentenceMarkThenCommaRegex) { match, source in
      guard let markRange = Range(match.range(at: 1), in: source) else { return nil }
      return String(source[markRange])
    }
    current = replacingOutsideProtectedSpans(in: current, regex: commaThenSentenceMarkRegex) { match, source in
      guard let markRange = Range(match.range(at: 1), in: source) else { return nil }
      return String(source[markRange])
    }
    current = replacingOutsideProtectedSpans(in: current, regex: multiHorizontalSpaceRegex) { _, _ in " " }
    current = replacingOutsideProtectedSpans(in: current, regex: spaceBeforePunctuationRegex) { match, source in
      guard let markRange = Range(match.range(at: 1), in: source) else { return nil }
      return String(source[markRange])
    }
    return current.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Helpers

  private static func shouldRevertToOriginal(cleaned: String) -> Bool {
    let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
    let substance = nonSubstanceRegex
      .stringByReplacingMatches(in: cleaned, range: range, withTemplate: "")
      .lowercased()
    guard !substance.isEmpty else {
      return true
    }
    let substanceRange = NSRange(substance.startIndex..<substance.endIndex, in: substance)
    return shortReplyRegex.firstMatch(in: substance, range: substanceRange) != nil
  }

  private static func protectedRanges(in text: String) -> [Range<String.Index>] {
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return protectedSpanRegex.matches(in: text, range: range).compactMap { Range($0.range, in: text) }
  }

  private static func overlaps(_ target: Range<String.Index>, with ranges: [Range<String.Index>]) -> Bool {
    ranges.contains { $0.overlaps(target) }
  }

  private static func replacingOutsideProtectedSpans(
    in text: String,
    regex: NSRegularExpression,
    protectedCheckGroup: Int = 0,
    transform: (NSTextCheckingResult, String) -> String?
  ) -> String {
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    let matches = regex.matches(in: text, range: fullRange)
    guard !matches.isEmpty else {
      return text
    }

    let protected = protectedRanges(in: text)
    var output = ""
    var cursor = text.startIndex
    var didChange = false

    for match in matches {
      guard let wholeRange = Range(match.range, in: text) else {
        continue
      }
      let checkNSRange = protectedCheckGroup == 0 ? match.range : match.range(at: protectedCheckGroup)
      guard let checkRange = Range(checkNSRange, in: text) else {
        continue
      }
      let overlapSpan = checkRange.lowerBound..<wholeRange.upperBound
      guard !overlaps(overlapSpan, with: protected),
            let replacement = transform(match, text) else {
        continue
      }

      output.append(contentsOf: text[cursor..<wholeRange.lowerBound])
      output.append(replacement)
      cursor = wholeRange.upperBound
      didChange = true
    }

    guard didChange else {
      return text
    }
    output.append(contentsOf: text[cursor...])
    return output
  }

  private static func sentenceRemainder(from start: String.Index, in text: String) -> Substring {
    let terminators = Set<Character>("。！？.!?\n")
    var cursor = start
    while cursor < text.endIndex, !terminators.contains(text[cursor]) {
      cursor = text.index(after: cursor)
    }
    return text[start..<cursor]
  }

  private static func realCharacterCount(in substring: Substring) -> Int {
    let text = String(substring)
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return realCharacterRegex.numberOfMatches(in: text, range: range)
  }

  private static func startsWithUppercaseASCII(_ substring: Substring) -> Bool {
    guard let first = substring.first, let ascii = first.asciiValue else {
      return false
    }
    return (65...90).contains(ascii)
  }

  /// Recapitalizes the word starting at `index` when an uppercase English filler
  /// (`"Um, "`) was removed before a plain lowercase English word (`"we"` -> `"We"`),
  /// while leaving camelCase brands like `macOS`, `iOS`, `xAI` untouched.
  private static func recapitalizeIfPlainLowercaseWord(
    at index: String.Index,
    in text: String,
    into output: inout String
  ) -> String.Index? {
    guard index < text.endIndex else {
      return nil
    }
    let firstChar = text[index]
    guard let ascii = firstChar.asciiValue, (97...122).contains(ascii) else {
      return nil
    }

    var wordEnd = text.index(after: index)
    while wordEnd < text.endIndex {
      let char = text[wordEnd]
      guard let value = char.asciiValue,
            (65...90).contains(value) || (97...122).contains(value) else {
        break
      }
      // Preserve camelCase tokens like `macOS`, `iOS`, `xAI`.
      if (65...90).contains(value) {
        return nil
      }
      wordEnd = text.index(after: wordEnd)
    }

    output.append(String(firstChar).uppercased())
    return text.index(after: index)
  }
}
