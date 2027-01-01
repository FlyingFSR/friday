import Foundation

enum AudioInput: Sendable {
  case samples([Float], sampleRate: Int)
  case wavFile(URL)
}

struct TranscriptionRequest: Sendable {
  let audio: AudioInput
  let model: ModelTier
  let language: String
  /// Optional hot-word context string assembled from `VocabularyStore`.
  /// When nil, `TranscriptionService` falls back to `TranscriptionService.hotWords`.
  let hotWords: String?

  init(
    audio: AudioInput,
    model: ModelTier,
    language: String,
    hotWords: String? = nil
  ) {
    self.audio = audio
    self.model = model
    self.language = language
    self.hotWords = hotWords
  }

  init(
    wavPath: String,
    model: ModelTier,
    language: String,
    hotWords: String? = nil
  ) {
    self.init(
      audio: .wavFile(URL(fileURLWithPath: wavPath)),
      model: model,
      language: language,
      hotWords: hotWords
    )
  }
}

enum DetectedLanguage: String, Codable {
  case zh
  case en
  case mixed
  case unknown
}

struct TranscriptionResult {
  let text: String
  let detectedLanguage: DetectedLanguage
  let durationMs: Int
  let artifactPaths: [String]
  let diagnostics: [String]

  init(
    text: String,
    detectedLanguage: DetectedLanguage,
    durationMs: Int,
    artifactPaths: [String] = [],
    diagnostics: [String] = []
  ) {
    self.text = text
    self.detectedLanguage = detectedLanguage
    self.durationMs = durationMs
    self.artifactPaths = artifactPaths
    self.diagnostics = diagnostics
  }
}

struct TranscriptionFailure: Error {
  let reason: String
  let artifactPaths: [String]
  let diagnostics: [String]

  init(
    reason: String,
    artifactPaths: [String] = [],
    diagnostics: [String] = []
  ) {
    self.reason = reason
    self.artifactPaths = artifactPaths
    self.diagnostics = diagnostics
  }
}
