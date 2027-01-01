import Foundation
import Testing
@testable import FridayMac

struct AudioCaptureSessionTests {
  @Test
  func startStopArmsCaptureWithoutLiveSampling() throws {
    let service = AudioCaptureService()

    #expect(service.isContinuousCaptureRunning == false)
    try service.startContinuousCapture()
    #expect(service.isContinuousCaptureRunning == true)

    service.stopContinuousCapture()
    #expect(service.isContinuousCaptureRunning == false)
  }

  @Test
  func cancelSessionWhenIdleIsSafeNoOpAndKeepsArmedState() throws {
    let service = AudioCaptureService()
    try service.startContinuousCapture()

    service.cancelSession()
    #expect(service.isContinuousCaptureRunning == true)

    service.stopContinuousCapture()
    #expect(service.isContinuousCaptureRunning == false)
  }

  @Test
  func preRetiredSessionTokenSkipsAudioEngineStartAndEndsCleanly() async throws {
    let service = AudioCaptureService()
    try service.startContinuousCapture()
    defer { service.stopContinuousCapture() }

    let sessionID = UUID()
    // Simulate key-up arriving before AVAudioEngine start begins (e.g. ultra-fast tap).
    service.markSessionEnding(id: sessionID)
    try await service.startSession(id: sessionID)
    let result = try await service.endSession(id: sessionID)

    #expect(result.samples.isEmpty)
    #expect(result.sampleRate == 16_000)
    #expect(result.fileURL == nil)
  }

  @Test
  func levelCalibrationMatchesHUDWaveformFloorAndCeiling() {
    #expect(AudioCaptureService.normalizedLevel(fromSamples: []) == 0)
    #expect(AudioCaptureService.normalizedLevel(fromSamples: [Float](repeating: 0, count: 320)) == 0)
    #expect(AudioCaptureService.normalizedLevel(fromDecibels: -85) == 0)
    #expect(AudioCaptureService.normalizedLevel(fromDecibels: -60) == 0)
    #expect(abs(AudioCaptureService.normalizedLevel(fromDecibels: -30) - 0.5) < 0.001)
    #expect(AudioCaptureService.normalizedLevel(fromDecibels: 0) == 1)
    // Loud 0.5 amplitude sine wave sits around -6 dBFS -> ~0.9 on the -60...0 scale.
    let sine = (0..<320).map { Float(sin(Double($0) * 0.2)) * 0.5 }
    let level = AudioCaptureService.normalizedLevel(fromSamples: sine)
    #expect(level > 0.8 && level < 0.95)
  }

  @Test
  func silenceDetectorFlagsPureSilenceAndAllowsSoftSpeech() {
    #expect(SilenceDetector.analyze(samples: []).isPureSilence == true)
    #expect(SilenceDetector.analyze(samples: [Float](repeating: 0, count: 16_000)).isPureSilence == true)

    // Sub-threshold tiny floor hiss (~-65 dBFS) counts as pure silence.
    let whisperQuietNoise = (0..<16_000).map { Float($0 % 2 == 0 ? 0.0005 : -0.0005) }
    let silentMetrics = SilenceDetector.analyze(samples: whisperQuietNoise)
    #expect(silentMetrics.isPureSilence == true)

    // Soft speech burst (~-34 dBFS, amplitude 0.02) in one 40 ms window must NOT be blocked.
    var softSpeech = [Float](repeating: 0, count: 16_000)
    for index in 4_000..<4_640 {
      softSpeech[index] = Float(sin(Double(index) * 0.15)) * 0.02
    }
    let speechMetrics = SilenceDetector.analyze(samples: softSpeech)
    #expect(speechMetrics.isPureSilence == false)
    #expect(speechMetrics.peak > 0.015)
    #expect(speechMetrics.maxFrameRMS > 0.01)
  }

  @Test
  func acousticFixturesCheckAgainstSilenceGate() throws {
    let fixtureRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Fixtures/Acoustic", isDirectory: true)

    // Verify all acoustic noise fixtures decode cleanly and produce finite metrics.
    for name in ["office_hum.wav", "cafe_babble_low.wav", "keyboard_near.wav"] {
      let url = fixtureRoot.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      let data = try Data(contentsOf: url)
      let audio = try #require(PCM16Audio(wavData: data))
      let metrics = SilenceDetector.analyze(samples: audio.floatSamples, sampleRate: audio.sampleRate)
      #expect(metrics.peak.isFinite)
      #expect(metrics.maxFrameRMS.isFinite)
    }
  }
}
