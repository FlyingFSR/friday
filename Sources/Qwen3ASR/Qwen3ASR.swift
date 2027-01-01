// Derived from soniqo/speech-swift Sources/Qwen3ASR/Qwen3ASR.swift (non-streaming
// single-input path), commit cbcdfc6, Apache 2.0.
// Friday changes, so the outer workflow matches Alibaba's qwen-asr 0.0.6:
// - loads only from a local directory (no Hugging Face download, no global
//   Metal wired-memory / cache-limit changes, no memory warnings);
// - prompt follows the official chat template; "<asr_text>" is appended only
//   when a language is forced (the original always appended it);
// - removed the automatic no-repeat-3-gram constraint on >15 s audio, sampling,
//   repetition penalty and the batched decoders; decoding is plain greedy and
//   stops on either end token (151643 / 151645);
// - audio is split only above 1200 s, chunks under 0.5 s are padded with silence;
// - token budget is the official 512, raised to 8 tokens per second of audio for
//   dictation longer than 64 s (Friday-specific; Chinese measured ~2.5 tokens/s);
// - output gets the official clean-up (collapse pathological repeats, parse
//   "language X<asr_text>").
// Parity with mlx-qwen3-asr and the official workflow is documented in
// docs/qwen3-asr-swift-port-2026-10.md.

import Foundation
import MLX

public struct TranscriptionOutput: Sendable {
    public var text: String
    public var language: String
    /// Why each chunk stopped: "eos", "length", or "repetition".
    public var finishReasons: [String]

    public init(text: String, language: String, finishReasons: [String]) {
        self.text = text
        self.language = language
        self.finishReasons = finishReasons
    }
}

/// Detects pathological repetition loops during autoregressive decoding so long
/// recordings stop cleanly instead of burning the entire token budget.
enum RepetitionGuard {
    static let defaultMaxPatternLength = 12
    static let defaultThreshold = 20

    /// Returns the repeated pattern length (`1 ... maxPatternLength`) when the tail of
    /// `tokens` consists of `threshold` consecutive identical copies of that pattern.
    static func detectTailRepeat(
        _ tokens: [Int],
        maxPatternLength: Int = defaultMaxPatternLength,
        threshold: Int = defaultThreshold
    ) -> Int? {
        guard threshold >= 2, maxPatternLength >= 1 else { return nil }
        let count = tokens.count
        guard count >= threshold else { return nil }

        let maxK = min(maxPatternLength, count / threshold)
        for k in 1 ... maxK {
            let patternStart = count - k
            var matched = true
            outer: for rep in 1 ..< threshold {
                let compareStart = count - (rep + 1) * k
                for j in 0 ..< k {
                    if tokens[compareStart + j] != tokens[patternStart + j] {
                        matched = false
                        break outer
                    }
                }
            }
            if matched {
                return k
            }
        }
        return nil
    }
}

/// Not thread-safe: call from one task at a time (Friday wraps it in an actor).
public final class Qwen3ASRModel {
    public let config: Qwen3ASRConfig
    public let tokenizer: Qwen3Tokenizer
    let encoder: AudioEncoder
    let decoder: TextDecoder
    let imStart: Int, imEnd: Int, endOfText: Int
    let eosIds: Set<Int>

    /// Releases cached Metal intermediate buffers back to the OS. Exposed so host
    /// targets that depend on `Qwen3ASR` (without directly importing `MLX`) can clear
    /// GPU cache after unloading the model under memory pressure.
    public static func clearMemoryCache() {
        Memory.clearCache()
    }

    public init(directory: URL, dtype: DType = .float16) throws {
        config = try Qwen3ASRConfig.load(from: directory)
        tokenizer = try Qwen3Tokenizer(directory: directory)
        let weights = try WeightStore(directory: directory, quant: config.quantization, dtype: dtype)
        encoder = try AudioEncoder(config: config.audio, weights: weights)
        decoder = try TextDecoder(config: config.text, weights: weights)
        try weights.checkAllUsed()
        // Materialize every weight and static mel constant now, on the loading thread:
        // an unevaluated MLX graph cannot be evaluated later from a different thread.
        eval(weights.consumedArrays + [
            encoder.positions,
            MelSpectrogram.windowArray,
            MelSpectrogram.filterbankArray,
        ])
        weights.release()

        let tok = tokenizer
        func special(_ t: String) throws -> Int {
            guard let id = tok.tokenId(t) else { throw Qwen3ASRError.badTokenizer("no \(t)") }
            return id
        }
        imStart = try special("<|im_start|>")
        imEnd = try special("<|im_end|>")
        endOfText = try special("<|endoftext|>")
        eosIds = [endOfText, imEnd]
        guard try special("<|audio_pad|>") == config.audioTokenId,
              try special("<|audio_start|>") == config.audioStartTokenId,
              try special("<|audio_end|>") == config.audioEndTokenId
        else { throw Qwen3ASRError.badTokenizer("audio token ids disagree with config.json") }
    }

    /// Maximum character budget for sanitized hot-word context so oversized user
    /// vocabularies cannot bloat decoder prefill.
    public static let maxContextCharacters = 2000

    private static let forbiddenContextTokens = [
        "<|im_start|>",
        "<|im_end|>",
        "<|endoftext|>",
        "<asr_text>",
        "<|audio_pad|>",
        "<|audio_start|>",
        "<|audio_end|>",
    ]

    /// Strips chat-template / ASR control markers and control characters from user-supplied
    /// hot-word context before inserting it into the system prompt.
    public static func sanitizeContext(_ context: String) -> String {
        guard !context.isEmpty else { return "" }

        var cleaned = context
        // Loop until fixed point so nested markers like "<|<|im_end|>im_start|>" cannot survive.
        while true {
            let before = cleaned
            for token in forbiddenContextTokens {
                cleaned = cleaned.replacingOccurrences(of: token, with: " ", options: [.caseInsensitive])
            }
            if cleaned == before { break }
        }

        var scalars = String.UnicodeScalarView()
        var previousWasSpace = true
        for scalar in cleaned.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousWasSpace {
                    scalars.append(" ")
                    previousWasSpace = true
                }
            } else {
                scalars.append(scalar)
                previousWasSpace = false
            }
        }

        let trimmed = String(scalars).trimmingCharacters(in: .whitespaces)
        if trimmed.count <= maxContextCharacters {
            return trimmed
        }
        return String(trimmed.prefix(maxContextCharacters)).trimmingCharacters(in: .whitespaces)
    }

    /// Prompt token ids split around the audio placeholder span so decoding does
    /// not wastefully look up dummy `<|audio_pad|>` embeddings.
    func promptParts(language: String?, context: String) -> (prefix: [Int], suffix: [Int]) {
        let safeContext = Self.sanitizeContext(context)
        let nl = tokenizer.encode("\n")
        var prefix = [imStart] + tokenizer.encode("system\n")
        if !safeContext.isEmpty { prefix += tokenizer.encode(safeContext) }
        prefix += [imEnd] + nl
        prefix += [imStart] + tokenizer.encode("user\n") + [config.audioStartTokenId]

        var suffix = [config.audioEndTokenId, imEnd] + nl
        suffix += [imStart] + tokenizer.encode("assistant\n")
        if let language, !language.isEmpty { suffix += tokenizer.encode("language \(language)<asr_text>") }
        return (prefix, suffix)
    }

    /// Prompt token ids, with `nAudio` audio placeholders.
    public func promptTokens(nAudio: Int, language: String?, context: String) -> [Int] {
        let (prefix, suffix) = promptParts(language: language, context: context)
        return prefix + Array(repeating: config.audioTokenId, count: nAudio) + suffix
    }

    /// Aggregates chunk results while honoring cooperative cancellation before each chunk.
    static func runChunks(
        _ chunks: [[Float]],
        shouldCancel: () -> Bool,
        processChunk: ([Float]) throws -> (text: String, language: String?, reason: String)
    ) throws -> TranscriptionOutput {
        if shouldCancel() { throw CancellationError() }
        var texts: [String] = []
        var languages: [String] = []
        var reasons: [String] = []
        for chunk in chunks {
            if shouldCancel() { throw CancellationError() }
            let r = try processChunk(chunk)
            texts.append(r.text)
            if let l = r.language, !l.isEmpty, l != languages.last { languages.append(l) }
            reasons.append(r.reason)
        }
        return TranscriptionOutput(
            text: texts.joined(), language: languages.joined(separator: ","), finishReasons: reasons)
    }

    /// 16 kHz mono float samples in [-1, 1]. `language` is the full English name
    /// ("Chinese"), as in the official template; nil lets the model detect it.
    /// `shouldCancel` is checked before mel/encoder, before prefill, per chunk, and
    /// before every decoding step.
    public func transcribe(
        _ audio: [Float], language: String?, context: String = "",
        shouldCancel: () -> Bool = { false }
    ) throws -> TranscriptionOutput {
        defer { Memory.clearCache() }
        if shouldCancel() { throw CancellationError() }
        return try Self.runChunks(OfficialChunker.split(audio), shouldCancel: shouldCancel) { chunk in
            try transcribeChunk(chunk, language: language, context: context, shouldCancel: shouldCancel)
        }
    }

    func transcribeChunk(
        _ audio: [Float], language: String?, context: String, shouldCancel: () -> Bool
    ) throws -> (text: String, language: String?, reason: String) {
        if shouldCancel() { throw CancellationError() }
        let mel = try MelSpectrogram.compute(audio)
        if shouldCancel() { throw CancellationError() }
        let audioEmbeds = encoder(mel)  // [nAudio, hidden]
        // Evaluate encoder output before decoder prefill so encoder intermediates can
        // be reclaimed rather than fusing encoder + 28-layer prefill into one peak graph.
        eval(audioEmbeds)
        if audio.count > MelSpectrogram.sampleRate * 15 {
            Memory.clearCache()
        }
        if shouldCancel() { throw CancellationError() }

        let (prefix, suffix) = promptParts(language: language, context: context)
        let prefixEmbeds = decoder.embed.lookup(MLXArray(prefix.map { Int32($0) }).expandedDimensions(axis: 0))
        let suffixEmbeds = decoder.embed.lookup(MLXArray(suffix.map { Int32($0) }).expandedDimensions(axis: 0))
        let embeds = concatenated([
            prefixEmbeds,
            audioEmbeds.asType(prefixEmbeds.dtype).expandedDimensions(axis: 0),
            suffixEmbeds,
        ], axis: 1)

        let seconds = Double(audio.count) / Double(MelSpectrogram.sampleRate)
        let maxNew = max(512, Int(ceil(seconds * 8)))
        var cache = (0 ..< decoder.layers.count).map { _ in KVCache() }

        if shouldCancel() { throw CancellationError() }
        let prefillLogits = decoder.forward(embeds, cache: &cache)
        var currentToken = argMax(prefillLogits, axis: -1).asType(.int32)
        asyncEval([currentToken] + cache.flatMap(\.stateArrays))

        var generated: [Int] = []
        generated.reserveCapacity(min(maxNew, 512))
        var reason = "length"

        while true {
            if shouldCancel() {
                eval(currentToken)
                throw CancellationError()
            }

            // Overlap CPU graph build + GPU submission for step t+1 while step t finishes.
            // Include all KVCache buffers in asyncEval so MLX materializes slice updates
            // each step instead of accumulating an unbounded lazy graph.
            var upcomingToken: MLXArray? = nil
            if generated.count + 1 < maxNew {
                let nextEmbed = decoder.embed.lookup(currentToken.reshaped(1, 1))
                let logits = decoder.forward(nextEmbed, cache: &cache)
                let upcoming = argMax(logits, axis: -1).asType(.int32)
                asyncEval([upcoming] + cache.flatMap(\.stateArrays))
                upcomingToken = upcoming
            }

            let token = Int(currentToken.item(Int32.self))
            generated.append(token)

            if eosIds.contains(token) {
                reason = "eos"
                generated.removeLast()
                if let upcomingToken { eval(upcomingToken) }
                break
            }
            if generated.count >= maxNew {
                if let upcomingToken { eval(upcomingToken) }
                break
            }
            if let repeatPatternLen = RepetitionGuard.detectTailRepeat(generated) {
                reason = "repetition"
                // Collapse the repeated tail down to 1 copy (matching OutputParser.fixRepetitions).
                let redundantTokens = (RepetitionGuard.defaultThreshold - 1) * repeatPatternLen
                if redundantTokens > 0, generated.count > redundantTokens {
                    generated.removeLast(redundantTokens)
                }
                if let upcomingToken { eval(upcomingToken) }
                break
            }

            guard let upcomingToken else { break }
            currentToken = upcomingToken
        }

        let (lang, text) = OutputParser.parse(tokenizer.decode(generated), forcedLanguage: language)
        return (text, lang, reason)
    }
}
