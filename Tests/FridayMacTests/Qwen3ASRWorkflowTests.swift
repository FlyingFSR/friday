import Foundation
import Testing
@testable import FridayMac
@testable import Qwen3ASR

/// The parts of the engine that run without the GPU or the 2.2 GB weights: chunking,
/// output parsing, repetition early-stop guard, cancellation checkpoints, KV-cache
/// chunk sizing, mel window/padding parity, and SpeechEngine idle memory-pressure handling.
struct Qwen3ASRWorkflowTests {
  @Test
  func dictationLengthAudioIsOneChunk() {
    let audio = [Float](repeating: 0.1, count: 16_000 * 90)
    let chunks = OfficialChunker.split(audio)
    #expect(chunks.count == 1)
    #expect(chunks[0].count == audio.count)
  }

  @Test
  func audioUnderHalfASecondIsPaddedWithSilence() {
    let chunks = OfficialChunker.split([Float](repeating: 0.5, count: 3_000))
    #expect(chunks.count == 1)
    #expect(chunks[0].count == 8_000)
    #expect(chunks[0][2_999] == 0.5)
    #expect(chunks[0][3_000] == 0)
  }

  @Test
  func longAudioSplitsAtTheQuietSpotAndLosesNothing() {
    // 3 s of tone with a quiet stretch around 1.1 s; chunks of at most ~1 s.
    var audio = (0 ..< 48_000).map { Float(sin(Double($0) * 0.05)) * 0.5 }
    for i in 17_000 ..< 18_500 { audio[i] = 0.001 }
    let chunks = OfficialChunker.split(audio, maxChunkSec: 1, searchExpandSec: 0.2)
    #expect(chunks.count >= 3)
    #expect(Array(chunks.joined()) == audio)
    let firstCut = chunks[0].count
    #expect(firstCut >= 17_000 && firstCut < 18_500)
  }

  @Test
  func forcedLanguageOutputIsTheTranscript() {
    let (lang, text) = OutputParser.parse("  今天用 Claude 写代码。 ", forcedLanguage: "Chinese")
    #expect(lang == "Chinese")
    #expect(text == "今天用 Claude 写代码。")
  }

  @Test
  func detectedLanguageIsParsedFromTheModelPrefix() {
    let (lang, text) = OutputParser.parse("language English<asr_text>Hello there.", forcedLanguage: nil)
    #expect(lang == "English")
    #expect(text == "Hello there.")
    #expect(OutputParser.parse("language None<asr_text>", forcedLanguage: nil) == ("", ""))
  }

  @Test
  func pathologicalRepeatsCollapse() {
    #expect(OutputParser.fixRepetitions(String(repeating: "哈", count: 30)) == "哈")
    #expect(OutputParser.fixRepetitions("好的" + String(repeating: "对", count: 5)) == "好的对对对对对")
    #expect(OutputParser.fixRepetitions("开头" + String(repeating: "你好", count: 25) + "结尾") == "开头你好结尾")
  }

  // MARK: - In-loop RepetitionGuard

  @Test
  func repetitionGuardTriggersAtTwentyConsecutiveSingleTokenRepeats() {
    let prefix = [10, 20, 30]
    let nineteen = prefix + Array(repeating: 99, count: 19)
    let twenty = prefix + Array(repeating: 99, count: 20)

    #expect(RepetitionGuard.detectTailRepeat(nineteen) == nil)
    #expect(RepetitionGuard.detectTailRepeat(twenty) == 1)
  }

  @Test
  func repetitionGuardDetectsMultiTokenPatternsUpToTwelveTokens() {
    for patternLen in [2, 5, 12] {
      let pattern = Array(100 ..< (100 + patternLen))
      let prefix = [1, 2, 3]
      let nineteen = prefix + Array(repeating: pattern, count: 19).flatMap { $0 }
      let twenty = prefix + Array(repeating: pattern, count: 20).flatMap { $0 }

      #expect(RepetitionGuard.detectTailRepeat(nineteen) == nil)
      #expect(RepetitionGuard.detectTailRepeat(twenty) == patternLen)
    }
  }

  @Test
  func repetitionGuardIgnoresPatternsLongerThanTwelveTokensAndNormalSpeech() {
    let longPattern = Array(200 ..< 213)  // 13 tokens
    let repeatedLong = Array(repeating: longPattern, count: 20).flatMap { $0 }
    #expect(RepetitionGuard.detectTailRepeat(repeatedLong) == nil)

    let normalSpeech = [1, 2, 3, 4, 5, 4, 5, 4, 5, 6, 7, 8, 9, 10]
    #expect(RepetitionGuard.detectTailRepeat(normalSpeech) == nil)
  }

  @Test
  func repetitionGuardTrimmingLeavesSingleCopy() {
    let prefix = [10, 20]
    let pattern = [42, 43, 44]
    var generated = prefix + Array(repeating: pattern, count: 20).flatMap { $0 }

    let detected = RepetitionGuard.detectTailRepeat(generated)
    #expect(detected == 3)
    if let len = detected {
      generated.removeLast((RepetitionGuard.defaultThreshold - 1) * len)
    }
    #expect(generated == prefix + pattern)
  }

  // MARK: - Cancellation checkpoints

  @Test
  func runChunksThrowsImmediatelyWhenAlreadyCancelled() {
    var processedChunks = 0
    #expect(throws: CancellationError.self) {
      _ = try Qwen3ASRModel.runChunks([[0.1], [0.2]], shouldCancel: { true }) { _ in
        processedChunks += 1
        return ("ok", "Chinese", "eos")
      }
    }
    #expect(processedChunks == 0)
  }

  @Test
  func runChunksStopsBetweenChunksWhenCancelledMidRun() {
    var cancelled = false
    var processedChunks = 0
    #expect(throws: CancellationError.self) {
      _ = try Qwen3ASRModel.runChunks([[0.1], [0.2], [0.3]], shouldCancel: { cancelled }) { _ in
        processedChunks += 1
        cancelled = true
        return ("chunk1", "Chinese", "eos")
      }
    }
    #expect(processedChunks == 1)
  }

  @Test
  func runChunksAggregatesTextLanguagesAndFinishReasons() throws {
    let results: [(String, String?, String)] = [
      ("第一段", "Chinese", "eos"),
      ("第二段", "Chinese", "repetition"),
      ("third", "English", "length"),
    ]
    var idx = 0
    let output = try Qwen3ASRModel.runChunks([[0.1], [0.2], [0.3]], shouldCancel: { false }) { _ in
      defer { idx += 1 }
      return results[idx]
    }
    #expect(output.text == "第一段第二段third")
    #expect(output.language == "Chinese,English")
    #expect(output.finishReasons == ["eos", "repetition", "length"])
  }

  // MARK: - KVCache chunk preallocation sizing

  @Test
  func kvCacheSizingAllocatesInFixedStepChunks() {
    // Empty cache with 500-token prefill -> rounds up to 2 * 256 = 512.
    #expect(KVCache.nextCapacity(currentOffset: 0, currentCapacity: 0, added: 500, step: 256) == 512)
    // Exact step multiple on first prefill -> 256.
    #expect(KVCache.nextCapacity(currentOffset: 0, currentCapacity: 0, added: 256, step: 256) == 256)
    // Decode steps 500 -> 512 require zero reallocations.
    for offset in 500 ..< 512 {
      #expect(KVCache.nextCapacity(currentOffset: offset, currentCapacity: 512, added: 1, step: 256) == nil)
    }
    // Crossing boundary at 512 -> grows by one 256-token chunk to 768.
    #expect(KVCache.nextCapacity(currentOffset: 512, currentCapacity: 512, added: 1, step: 256) == 768)
    // Multi-token append overflowing partial buffer -> live offset (500) + 1 chunk (256) = 756.
    #expect(KVCache.nextCapacity(currentOffset: 500, currentCapacity: 512, added: 30, step: 256) == 756)
    // Multi-chunk append (600 tokens) -> 500 + 3 * 256 = 1268.
    #expect(KVCache.nextCapacity(currentOffset: 500, currentCapacity: 512, added: 600, step: 256) == 1268)
  }

  // MARK: - MelSpectrogram cached window & reflect padding parity

  @Test
  func melSpectrogramCachedHannWindowMatchesReferenceFormula() {
    #expect(MelSpectrogram.hannWindow.count == MelSpectrogram.nFFT)
    #expect(MelSpectrogram.hannWindow[0] == 0)
    #expect(MelSpectrogram.hannWindow[MelSpectrogram.nFFT / 2] == 1)
    for i in 0 ..< MelSpectrogram.nFFT {
      let expected = Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(MelSpectrogram.nFFT)))
      #expect(MelSpectrogram.hannWindow[i] == expected)
    }
  }

  @Test
  func melSpectrogramReflectPadMatchesReferenceLoop() {
    let audio: [Float] = [1, 2, 3, 4, 5]
    #expect(MelSpectrogram.reflectPad(audio, pad: 2) == [3, 2, 1, 2, 3, 4, 5, 4, 3])

    let longAudio = (0 ..< 1_000).map { Float($0) * 0.001 }
    let pad = MelSpectrogram.nFFT / 2
    var expected = [Float](repeating: 0, count: longAudio.count + 2 * pad)
    for i in 0 ..< pad { expected[i] = longAudio[pad - i] }
    for i in 0 ..< longAudio.count { expected[pad + i] = longAudio[i] }
    for i in 0 ..< pad { expected[pad + longAudio.count + i] = longAudio[longAudio.count - 2 - i] }
    #expect(MelSpectrogram.reflectPad(longAudio, pad: pad) == expected)
  }

  // MARK: - SpeechEngine idle memory pressure & cancellation

  @Test
  func speechEngineMemoryPressureAndCancellationBehaveSafelyWithoutModel() async {
    let engine = SpeechEngine(enableMemoryPressureHandling: true)
    #expect(await engine.isLoaded == false)

    await engine.handleCriticalMemoryPressure()
    #expect(await engine.isLoaded == false)

    let cancelledTask = Task {
      try? await Task.sleep(nanoseconds: 50_000_000)
      return try await engine.transcribe(
        samples: [Float](repeating: 0, count: 1600),
        language: "Chinese",
        context: ""
      )
    }
    cancelledTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }
  }

  @Test
  func speechEngineLoadAndAtomicTranscribeHonorCooperativeCancellation() async {
    let engine = SpeechEngine(enableMemoryPressureHandling: false)
    let bogusDirectory = URL(fileURLWithPath: "/nonexistent/friday-model-\(UUID().uuidString)")

    let cancelledLoad = Task {
      try? await Task.sleep(nanoseconds: 50_000_000)
      try await engine.load(modelDirectory: bogusDirectory)
    }
    cancelledLoad.cancel()
    await #expect(throws: CancellationError.self) {
      try await cancelledLoad.value
    }

    let cancelledAtomic = Task {
      try? await Task.sleep(nanoseconds: 50_000_000)
      return try await engine.transcribe(
        modelDirectory: bogusDirectory,
        samples: [Float](repeating: 0, count: 1600),
        language: "Chinese",
        context: ""
      )
    }
    cancelledAtomic.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledAtomic.value
    }
  }

  @Test
  func transcriptionServiceUsesSingleAtomicSpeechEngineCall() async throws {
    let modelURL = URL(fileURLWithPath: "/tmp/mock-qwen3-model")
    let mockEngine = AtomicRecordingSpeechEngine()
    let mockModelManager = StaticModelManager(directory: modelURL)
    let service = TranscriptionService(speechEngine: mockEngine, modelManager: mockModelManager)

    let wavURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("friday-atomic-test-\(UUID().uuidString).wav")
    try makeMinimalPCM16Wav(sampleRate: 16_000, sampleCount: 160).write(to: wavURL)
    defer { try? FileManager.default.removeItem(at: wavURL) }

    let result = try await service.transcribe(
      request: TranscriptionRequest(wavPath: wavURL.path, model: .qwen3ASR, language: "auto")
    )

    #expect(result.text == "atomic ok")
    #expect(await mockEngine.separateLoadCalls == 0)
    #expect(await mockEngine.separateTranscribeCalls == 0)
    #expect(await mockEngine.atomicTranscribeCalls == 1)
    #expect(await mockEngine.lastModelDirectory == modelURL)
  }

  private func makeMinimalPCM16Wav(sampleRate: UInt32, sampleCount: Int) -> Data {
    let dataSize = UInt32(sampleCount * 2)
    let riffSize = 36 + dataSize
    let byteRate = sampleRate * 2
    var data = Data()
    func appendLE(_ value: UInt32) {
      var le = value.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    func appendLE(_ value: UInt16) {
      var le = value.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: "RIFF".utf8)
    appendLE(riffSize)
    data.append(contentsOf: "WAVE".utf8)
    data.append(contentsOf: "fmt ".utf8)
    appendLE(UInt32(16))
    appendLE(UInt16(1))
    appendLE(UInt16(1))
    appendLE(sampleRate)
    appendLE(byteRate)
    appendLE(UInt16(2))
    appendLE(UInt16(16))
    data.append(contentsOf: "data".utf8)
    appendLE(dataSize)
    data.append(Data(count: Int(dataSize)))
    return data
  }
}

private actor AtomicRecordingSpeechEngine: SpeechEngineControlling {
  private(set) var separateLoadCalls = 0
  private(set) var separateTranscribeCalls = 0
  private(set) var atomicTranscribeCalls = 0
  private(set) var lastModelDirectory: URL?

  var isLoaded: Bool { true }

  func load(modelDirectory: URL) async throws {
    separateLoadCalls += 1
  }

  func transcribe(samples: [Float], language: String, context: String) async throws -> TranscriptionOutput {
    separateTranscribeCalls += 1
    return TranscriptionOutput(text: "separate", language: language, finishReasons: ["eos"])
  }

  func transcribe(
    modelDirectory: URL,
    samples: [Float],
    language: String,
    context: String
  ) async throws -> TranscriptionOutput {
    atomicTranscribeCalls += 1
    lastModelDirectory = modelDirectory
    return TranscriptionOutput(text: "atomic ok", language: language, finishReasons: ["eos"])
  }
}

private final class StaticModelManager: ModelManaging {
  let directory: URL

  init(directory: URL) {
    self.directory = directory
  }

  func ensureModelInstalled(_ tier: ModelTier) async throws -> URL {
    directory
  }

  func installedModels() async -> [ModelTier] {
    [.qwen3ASR]
  }

  func removeModel(_ tier: ModelTier) async throws -> Bool {
    false
  }
}
