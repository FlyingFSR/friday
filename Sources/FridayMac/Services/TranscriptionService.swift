import Foundation
import Qwen3ASR

final class TranscriptionService {
  private let speechEngine: any SpeechEngineControlling
  private let modelManager: any ModelManaging

  /// Default non-personal hot-word list assembled from the clean Layer 2 vocabulary preset.
  /// Runtime dictation requests pass the live user-configured `VocabularyConfiguration.hotWordsString()`.
  static let hotWords: String = VocabularyConfiguration.cleanDefault.hotWordsString()

  private static func compile(
    _ pattern: String,
    options: NSRegularExpression.Options = []
  ) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: options)
  }

  /// Closing full-width brackets and quotes are valid context in front of a hallucinated tail. A
  /// quoted clause can be the last thing the user actually said, and once joinTranscriptSegments has
  /// removed the segment break the tail sits directly behind the closing mark ("他说「就这样吧」谢谢观看"),
  /// where a plain CJK / sentence-punctuation context would miss it.
  private static let closingCJKPunctuation = #"」』）》〉】”’"#

  private static let chineseOutroPhrases =
    "谢谢观看|謝謝觀看|感谢收看|感謝收看|感谢观看|感謝觀看|谢谢收看|謝謝收看|请订阅|請訂閱"

  /// Whitespace and punctuation mixed into a hallucinated run. Consumed only where it sits
  /// strictly between two characters of that run's script — punctuation on the outside belongs to
  /// the surrounding sentence and has to survive.
  private static let hallucinationInteriorSeparators = "\\s.,!?，。！？、"

  /// Punctuation glued to the end of a run closed the hallucinated sentence, so it goes with the run.
  /// Leading punctuation is deliberately not consumed: there it belongs to the clause in front.
  private static let hallucinationTrailingPunctuation = "，。！？、.!?"

  private static let trailingEnglishOutroRegex = compile(
    #"(?<=[.!?。！？])\s+(?:Thanks for watching)[\s.!?。！？]*$"#,
    options: .caseInsensitive
  )

  private static let trailingEnglishOutroAfterCJKRegex = compile(
    #"(?<=["# + CJKScript.regexCharacterClass + closingCJKPunctuation + #"])\s+(?:Thanks for watching)[\s.!?。！？]*$"#,
    options: .caseInsensitive
  )

  private static let trailingChineseOutroRegex = compile(
    #"(?<=["# + CJKScript.regexCharacterClass + closingCJKPunctuation + #".!?。！？])\s*[，、；：]?\s*(?:(?:"#
      + chineseOutroPhrases + #")[\s，、；：.!?。！？]*)+$"#
  )

  private static let chineseOutroResidueRegex = compile(
    #"(?:"# + chineseOutroPhrases + #")|[\s，、；：.!?。！？]"#
  )

  private static let koreanRunRegex = makeScriptRunRegex(
    scriptClass: "\\u1100-\\u11FF\\u3130-\\u318F\\uAC00-\\uD7AF"
  )

  private static let japaneseRunRegex = makeScriptRunRegex(
    scriptClass: "\\u3040-\\u309F\\u30A0-\\u30FF"
  )

  private static func makeScriptRunRegex(scriptClass: String) -> NSRegularExpression {
    let pattern = "\\s*[\(scriptClass)](?:[\(hallucinationInteriorSeparators)]*[\(scriptClass)])*"
      + "[\(hallucinationTrailingPunctuation)]*\\s*"
    return compile(pattern)
  }

  init(speechEngine: any SpeechEngineControlling, modelManager: any ModelManaging) {
    self.speechEngine = speechEngine
    self.modelManager = modelManager
  }

  func transcribe(request: TranscriptionRequest) async throws -> TranscriptionResult {
    let startedAt = Date()
    let modelDirectory = try await modelManager.ensureModelInstalled(request.model)

    let floatSamples: [Float]
    switch request.audio {
    case let .samples(samples, sampleRate):
      guard sampleRate == 16_000 else {
        throw TranscriptionFailure(reason: "recording is not 16 kHz mono audio")
      }
      guard !samples.isEmpty else {
        throw TranscriptionFailure(reason: "empty audio input")
      }
      floatSamples = samples
    case let .wavFile(url):
      let wavData = try Data(contentsOf: url)
      guard let audio = PCM16Audio(wavData: wavData), audio.sampleRate == 16_000 else {
        throw TranscriptionFailure(reason: "recording is not 16 kHz mono 16-bit PCM")
      }
      floatSamples = audio.floatSamples
    }

    let context = request.hotWords ?? Self.hotWords
    let output = try await speechEngine.transcribe(
      modelDirectory: modelDirectory,
      samples: floatSamples,
      language: Self.engineLanguage(for: request.language),
      context: context
    )
    let diagnostics = output.finishReasons.contains("length")
      ? ["engine stopped at the token limit (finish=\(output.finishReasons.joined(separator: ",")))"]
      : []

    let trimmed = Self.cleanTranscript(output.text)
    guard !trimmed.isEmpty else {
      throw TranscriptionFailure(reason: "empty output", diagnostics: diagnostics)
    }

    let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
    return TranscriptionResult(
      text: trimmed,
      detectedLanguage: LanguageDetector.detect(in: trimmed),
      durationMs: durationMs,
      diagnostics: diagnostics
    )
  }

  /// Qwen3-ASR must be told the language: left to detect it, it translated Chinese inside mixed
  /// dictation into English (docs/qwen3-asr-eval-2026-10.md). "Chinese" still keeps English
  /// sentences in English. Only an explicit English setting selects English.
  static func engineLanguage(for setting: String) -> String {
    switch setting.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "en", "english":
      return "English"
    default:
      return "Chinese"
    }
  }

  /// Collapses stray whitespace and strips trailing video-outro and stray-script
  /// hallucination patterns as a cheap safety net on Qwen3-ASR output.
  static func cleanTranscript(_ text: String) -> String {
    stripTrailingHallucination(
      stripHallucinatedText(
        joinTranscriptSegments(text)
      )
    ).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Collapse every run of whitespace to a single space, except between two CJK characters —
  /// Chinese needs no word separator, and an injected space would survive into the user's
  /// document. (Written for whisper-server's per-segment output; harmless on Qwen3-ASR text.)
  static func joinTranscriptSegments(_ text: String) -> String {
    var output = ""
    var pendingWhitespace = false

    for character in text {
      if character.isWhitespace {
        pendingWhitespace = !output.isEmpty
        continue
      }
      if pendingWhitespace {
        if let previous = output.last, !isCJKJoinable(previous) || !isCJKJoinable(character) {
          output.append(" ")
        }
        pendingWhitespace = false
      }
      output.append(character)
    }

    return output
  }

  /// Full-width punctuation that carries its own spacing, so a segment break next to it needs no
  /// space. A superset of the clause-ending set PostProcessService works with: brackets, quotes,
  /// ellipsis, dash and interpunct are included here because a segment can break at any of them,
  /// and an injected space there survives every downstream cleanup mode.
  private static let cjkJoinablePunctuation = Set("，。！？；：、「」『』（）《》〈〉【】…—·“”‘’")

  /// Characters that need no space around them when segments are rejoined.
  private static func isCJKJoinable(_ character: Character) -> Bool {
    CJKScript.isCJK(character) || cjkJoinablePunctuation.contains(character)
  }

  /// Strip trailing video-outro hallucination tails (such as "Thanks for watching"
  /// or Chinese "谢谢观看") from silence at the end of audio. Ordinary bilingual
  /// closings ("Thank you", "you", "Bye", "Bye bye") are deliberately preserved.
  static func stripTrailingHallucination(_ text: String) -> String {
    let result = trailingEnglishOutroRegex.stringByReplacingMatches(
      in: text,
      range: NSRange(text.startIndex..., in: text),
      withTemplate: ""
    )
    let withoutEnglishTail = stripShortEnglishHallucinationTailAfterCJK(result)
    return stripTrailingChineseHallucination(withoutEnglishTail)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func stripShortEnglishHallucinationTailAfterCJK(_ text: String) -> String {
    trailingEnglishOutroAfterCJKRegex.stringByReplacingMatches(
      in: text,
      range: NSRange(text.startIndex..., in: text),
      withTemplate: ""
    )
  }

  /// Strip Chinese video-outro phrases hallucinated from trailing silence
  /// (both Simplified and Traditional, since a mis-configured run can flip script).
  /// Gated like the English variants: the tail must follow sentence-ending
  /// punctuation or another CJK character, so it never fires on a standalone
  /// phrase. A bare "谢谢" and "谢谢大家" are deliberately absent: both are
  /// ordinary ways to close a message.
  private static func stripTrailingChineseHallucination(_ text: String) -> String {
    guard let match = trailingChineseOutroRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let matchRange = Range(match.range, in: text) else {
      return text
    }

    // Never let stripping reduce the text to nothing but outro phrases: text
    // that is only "谢谢观看" (repeated or not) is what the user actually said.
    let remainder = String(text[..<matchRange.lowerBound])
    let residue = chineseOutroResidueRegex.stringByReplacingMatches(
      in: remainder,
      range: NSRange(remainder.startIndex..., in: remainder),
      withTemplate: ""
    )
    guard !residue.isEmpty else {
      return text
    }
    return remainder
  }

  /// Remove Korean/Japanese-only runs that are hallucination artifacts.
  /// Kept until empirical Qwen3-ASR acoustic evaluation confirms they can be retired.
  static func stripHallucinatedText(_ text: String) -> String {
    let withoutKorean = stripScriptRuns(text, regex: koreanRunRegex)
    return stripScriptRuns(withoutKorean, regex: japaneseRunRegex)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Remove every run matched by `regex`, along with the whitespace hugging it, and rejoin the
  /// surviving fragments the way joinTranscriptSegments would: no space between two CJK-joinable
  /// characters, a single space otherwise. A run at either end leaves nothing behind — the caller's
  /// trim handles the edge.
  private static func stripScriptRuns(_ text: String, regex: NSRegularExpression) -> String {
    var result = text
    let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
    for match in matches.reversed() {
      guard let range = Range(match.range, in: result) else { continue }
      let previous = result[..<range.lowerBound].last
      let next = result[range.upperBound...].first
      result.replaceSubrange(range, with: joinerReplacing(previous: previous, next: next))
    }
    return result
  }

  private static func joinerReplacing(previous: Character?, next: Character?) -> String {
    guard let previous, let next else {
      return ""
    }
    return isCJKJoinable(previous) && isCJKJoinable(next) ? "" : " "
  }
}
