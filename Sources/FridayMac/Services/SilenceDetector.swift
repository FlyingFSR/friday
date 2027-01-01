import Foundation

struct SilenceMetrics: Equatable, Sendable {
  let peak: Float
  let maxFrameRMS: Float
  let isPureSilence: Bool
}

/// Conservative whole-utterance silence gate.
///
/// Only blocks recordings that are effectively digital/hardware silence across the
/// entire capture (e.g. holding the key without speaking or a muted mic), avoiding
/// wasted GPU inference without ever trimming soft speech onsets.
enum SilenceDetector {
  /// About -50 dBFS peak.
  static let defaultPeakThreshold: Float = 0.003
  /// About -56 dBFS max 20 ms frame RMS.
  static let defaultMaxFrameRMSThreshold: Float = 0.0015
  /// 20 ms analysis window (320 samples at 16 kHz).
  static let frameDurationSeconds: Double = 0.020

  static func analyze(
    samples: [Float],
    sampleRate: Int = 16_000,
    peakThreshold: Float = defaultPeakThreshold,
    maxFrameRMSThreshold: Float = defaultMaxFrameRMSThreshold
  ) -> SilenceMetrics {
    guard !samples.isEmpty, sampleRate > 0 else {
      return SilenceMetrics(peak: 0, maxFrameRMS: 0, isPureSilence: true)
    }

    let frameSize = max(1, Int((Double(sampleRate) * frameDurationSeconds).rounded()))
    var peak: Float = 0
    var maxFrameRMS: Float = 0

    var index = 0
    let count = samples.count
    while index < count {
      let end = min(count, index + frameSize)
      var sumSquares: Double = 0
      for cursor in index..<end {
        let value = samples[cursor]
        let magnitude = abs(value)
        if magnitude > peak {
          peak = magnitude
        }
        sumSquares += Double(value) * Double(value)
      }
      let frameLength = end - index
      let rms = Float(sqrt(sumSquares / Double(frameLength)))
      if rms > maxFrameRMS {
        maxFrameRMS = rms
      }
      index = end
    }

    let isPureSilence = peak < peakThreshold && maxFrameRMS < maxFrameRMSThreshold
    return SilenceMetrics(peak: peak, maxFrameRMS: maxFrameRMS, isPureSilence: isPureSilence)
  }
}
