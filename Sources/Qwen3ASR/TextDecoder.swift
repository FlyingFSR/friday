// Derived from soniqo/speech-swift Sources/Qwen3ASR/QuantizedTextDecoder.swift and
// Sources/MLXCommon/{PreQuantizedEmbedding,SDPA,QuantizedMLP}.swift, commit cbcdfc6,
// Apache 2.0.
// Friday changes: plain structs built from checkpoint tensors with strict
// shape checks; embedding/LM head accept quantized or float weights; dimensions
// come from config.json. Architecture is unchanged: Qwen3 decoder with GQA,
// per-head q/k RMSNorm, split-half RoPE (MRoPE reduces to 1-D RoPE because audio
// and text positions are identical on all three axes), SwiGLU MLP, tied LM head.

import Foundation
import MLX
import MLXNN

struct RMSNormW {
    let weight: MLXArray
    let eps: Float
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        MLXFast.rmsNorm(x, weight: weight, eps: eps)
    }
}

/// Token embedding; quantized tables are dequantized row by row on lookup.
struct EmbeddingW {
    let weight: MLXArray
    let scales: MLXArray?
    let biases: MLXArray?
    let groupSize: Int
    let bits: Int

    func lookup(_ ids: MLXArray) -> MLXArray {
        let shape = ids.shape
        let flat = ids.flattened()
        let rows: MLXArray
        if let scales {
            rows = dequantized(weight[flat], scales: scales[flat], biases: biases?[flat],
                               groupSize: groupSize, bits: bits)
        } else {
            rows = weight[flat]
        }
        return rows.reshaped(shape + [-1])
    }

    /// Tied LM head: x @ E^T.
    func asLinear(_ x: MLXArray) -> MLXArray {
        if let scales {
            return quantizedMM(x, weight, scales: scales, biases: biases, transpose: true,
                               groupSize: groupSize, bits: bits)
        }
        return matmul(x, weight.T)
    }
}

/// Step-preallocated KV cache for one decoder layer. Grows in `step`-token chunks
/// and writes new tokens via slice updates instead of reallocating and copying the
/// full history on every decode step.
struct KVCache {
    static let defaultStep = 256

    let step: Int
    private(set) var keys: MLXArray?
    private(set) var values: MLXArray?
    private(set) var offset: Int = 0

    init(step: Int = KVCache.defaultStep) {
        precondition(step > 0, "KVCache step must be positive")
        self.step = step
    }

    /// Allocated capacity along the sequence dimension (axis 2).
    var capacity: Int {
        keys?.dim(2) ?? 0
    }

    /// Returns the new total capacity required when appending `added` tokens at
    /// `currentOffset` with `currentCapacity` allocated, or `nil` if the current
    /// allocation is already large enough.
    static func nextCapacity(
        currentOffset: Int,
        currentCapacity: Int,
        added: Int,
        step: Int = defaultStep
    ) -> Int? {
        precondition(step > 0 && added >= 0 && currentOffset >= 0 && currentCapacity >= 0)
        let required = currentOffset + added
        guard currentCapacity == 0 || required > currentCapacity else {
            return nil
        }
        let chunkCount = max(1, (step + added - 1) / step)
        return currentOffset + chunkCount * step
    }

    /// Appends `[B, numKVHeads, L, headDim]` keys/values and returns the valid
    /// `[B, numKVHeads, 0 ..< offset, headDim]` slices for attention.
    mutating func update(keys newKeys: MLXArray, values newValues: MLXArray) -> (MLXArray, MLXArray) {
        let previous = offset
        let added = newKeys.dim(2)
        precondition(added > 0, "KVCache.update requires non-empty sequence")

        if let targetCapacity = Self.nextCapacity(
            currentOffset: previous,
            currentCapacity: capacity,
            added: added,
            step: step
        ) {
            let (batch, numKVHeads, headDim) = (newKeys.dim(0), newKeys.dim(1), newKeys.dim(3))
            let growth = targetCapacity - previous
            let kChunk = MLXArray.zeros([batch, numKVHeads, growth, headDim], dtype: newKeys.dtype)
            let vChunk = MLXArray.zeros([batch, numKVHeads, growth, headDim], dtype: newValues.dtype)
            if let existingK = keys, let existingV = values, previous > 0 {
                let liveK = previous == existingK.dim(2)
                    ? existingK : existingK[0..., 0..., 0 ..< previous, 0...]
                let liveV = previous == existingV.dim(2)
                    ? existingV : existingV[0..., 0..., 0 ..< previous, 0...]
                keys = concatenated([liveK, kChunk], axis: 2)
                values = concatenated([liveV, vChunk], axis: 2)
            } else {
                keys = kChunk
                values = vChunk
            }
        }

        offset = previous + added
        keys![0..., 0..., previous ..< offset, 0...] = newKeys
        values![0..., 0..., previous ..< offset, 0...] = newValues
        return (
            keys![0..., 0..., 0 ..< offset, 0...],
            values![0..., 0..., 0 ..< offset, 0...]
        )
    }

    /// Underlying cache buffers that callers must evaluate alongside the step's
    /// output so MLX does not accumulate an unbounded lazy slice-update graph.
    var stateArrays: [MLXArray] {
        guard let keys, let values else { return [] }
        return [keys, values]
    }
}

struct DecoderLayer {
    let q, k, v, o, gate, up, down: LinearW
    let qNorm, kNorm, inputNorm, postNorm: RMSNormW
    let numHeads, numKVHeads, headDim: Int
    let ropeTheta: Float

    func callAsFunction(_ x: MLXArray, cache: inout KVCache) -> MLXArray {
        let (B, L) = (x.dim(0), x.dim(1))
        let h = inputNorm(x)
        var qh = qNorm(q(h).reshaped(B, L, numHeads, headDim)).transposed(0, 2, 1, 3)
        var kh = kNorm(k(h).reshaped(B, L, numKVHeads, headDim)).transposed(0, 2, 1, 3)
        let vh = v(h).reshaped(B, L, numKVHeads, headDim).transposed(0, 2, 1, 3)
        let offset = cache.offset
        qh = MLXFast.RoPE(qh, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1, offset: offset)
        kh = MLXFast.RoPE(kh, dimensions: headDim, traditional: false, base: ropeTheta, scale: 1, offset: offset)
        let (cachedK, cachedV) = cache.update(keys: kh, values: vh)
        // Prefill (L > 1) is causal; a single decode step attends to everything cached.
        let a = MLXFast.scaledDotProductAttention(
            queries: qh, keys: cachedK, values: cachedV, scale: 1 / sqrt(Float(headDim)),
            mask: L > 1 ? .causal : .none)
        let y = x + o(a.transposed(0, 2, 1, 3).reshaped(B, L, numHeads * headDim))
        let m = postNorm(y)
        return y + down(silu(gate(m)) * up(m))
    }
}

public final class TextDecoder {
    let config: TextDecoderConfig
    let embed: EmbeddingW
    let layers: [DecoderLayer]
    let norm: RMSNormW
    let lmHead: LinearW?  // nil when tied to the embedding

    init(config c: TextDecoderConfig, weights w: WeightStore) throws {
        config = c
        let p = "model"
        if w.has("\(p).embed_tokens.scales") {
            let (wt, s, b, gs, bits) = try w.quantized("\(p).embed_tokens", rows: c.vocabSize, cols: c.hiddenSize)
            embed = EmbeddingW(weight: wt, scales: s, biases: b, groupSize: gs, bits: bits)
        } else {
            embed = EmbeddingW(weight: try w.float("\(p).embed_tokens.weight", [c.vocabSize, c.hiddenSize]),
                               scales: nil, biases: nil, groupSize: 0, bits: 0)
        }
        func rms(_ n: String, _ dim: Int) throws -> RMSNormW {
            RMSNormW(weight: try w.float("\(n).weight", [dim]), eps: c.rmsNormEps)
        }
        let qDim = c.numHeads * c.headDim, kvDim = c.numKVHeads * c.headDim
        layers = try (0 ..< c.numLayers).map { i in
            let lp = "\(p).layers.\(i)"
            return DecoderLayer(
                q: try w.linear("\(lp).self_attn.q_proj", inDim: c.hiddenSize, outDim: qDim, bias: false),
                k: try w.linear("\(lp).self_attn.k_proj", inDim: c.hiddenSize, outDim: kvDim, bias: false),
                v: try w.linear("\(lp).self_attn.v_proj", inDim: c.hiddenSize, outDim: kvDim, bias: false),
                o: try w.linear("\(lp).self_attn.o_proj", inDim: qDim, outDim: c.hiddenSize, bias: false),
                gate: try w.linear("\(lp).mlp.gate_proj", inDim: c.hiddenSize, outDim: c.intermediateSize, bias: false),
                up: try w.linear("\(lp).mlp.up_proj", inDim: c.hiddenSize, outDim: c.intermediateSize, bias: false),
                down: try w.linear("\(lp).mlp.down_proj", inDim: c.intermediateSize, outDim: c.hiddenSize, bias: false),
                qNorm: try rms("\(lp).self_attn.q_norm", c.headDim),
                kNorm: try rms("\(lp).self_attn.k_norm", c.headDim),
                inputNorm: try rms("\(lp).input_layernorm", c.hiddenSize),
                postNorm: try rms("\(lp).post_attention_layernorm", c.hiddenSize),
                numHeads: c.numHeads, numKVHeads: c.numKVHeads, headDim: c.headDim,
                ropeTheta: c.ropeTheta)
        }
        norm = try rms("\(p).norm", c.hiddenSize)
        if w.has("lm_head.weight") {
            lmHead = try w.linear("lm_head", inDim: c.hiddenSize, outDim: c.vocabSize, bias: false)
        } else if c.tieWordEmbeddings {
            lmHead = nil
        } else {
            throw Qwen3ASRError.badWeights("lm_head.weight missing and embeddings are not tied")
        }
    }

    /// Runs the decoder on input embeddings [1, L, hidden] and returns logits of the last position.
    func forward(_ embeds: MLXArray, cache: inout [KVCache]) -> MLXArray {
        var h = embeds
        for i in layers.indices {
            h = layers[i](h, cache: &cache[i])
        }
        let last = norm(h[0..., (h.dim(1) - 1)..., 0...])
        return lmHead.map { $0(last) } ?? embed.asLinear(last)
    }
}
