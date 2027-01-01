import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
  let uid: String
  let name: String

  var id: String { uid }
}

struct RecordingResult: Sendable {
  let samples: [Float]
  let sampleRate: Int
  let duration: TimeInterval
  /// Optional temp file URL (nil for in-memory AVAudioEngine capture; retained for legacy tests).
  let fileURL: URL?

  init(
    samples: [Float],
    sampleRate: Int = 16_000,
    duration: TimeInterval,
    fileURL: URL? = nil
  ) {
    self.samples = samples
    self.sampleRate = sampleRate
    self.duration = duration
    self.fileURL = fileURL
  }

  init(fileURL: URL, duration: TimeInterval) {
    self.samples = []
    self.sampleRate = 16_000
    self.duration = duration
    self.fileURL = fileURL
  }
}

/// CoreAudio input-device discovery and persistent UID resolution.
enum AudioInputDeviceProvider {
  static func availableInputDevices() -> [AudioInputDevice] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )

    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &dataSize
    ) == noErr, dataSize > 0 else {
      return []
    }

    let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &dataSize,
      &deviceIDs
    ) == noErr else {
      return []
    }

    var results: [AudioInputDevice] = []
    for deviceID in deviceIDs {
      guard inputChannelCount(for: deviceID) > 0,
            let uid = stringProperty(kAudioDevicePropertyDeviceUID, for: deviceID),
            !uid.isEmpty,
            let name = stringProperty(kAudioObjectPropertyName, for: deviceID),
            !name.isEmpty else {
        continue
      }
      results.append(AudioInputDevice(uid: uid, name: name))
    }

    return results.sorted { lhs, rhs in
      let ordered = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
      if ordered == .orderedSame {
        return lhs.uid < rhs.uid
      }
      return ordered == .orderedAscending
    }
  }

  static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )

    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &dataSize
    ) == noErr, dataSize > 0 else {
      return nil
    }

    let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &dataSize,
      &deviceIDs
    ) == noErr else {
      return nil
    }

    for deviceID in deviceIDs {
      if inputChannelCount(for: deviceID) > 0,
         stringProperty(kAudioDevicePropertyDeviceUID, for: deviceID) == uid {
        return deviceID
      }
    }
    return nil
  }

  private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain
    )

    var dataSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
          dataSize > 0 else {
      return 0
    }

    let rawPointer = UnsafeMutableRawPointer.allocate(
      byteCount: Int(dataSize),
      alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawPointer.deallocate() }

    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPointer) == noErr else {
      return 0
    }

    let bufferListPtr = rawPointer.assumingMemoryBound(to: AudioBufferList.self)
    let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
    return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
  }

  private static func stringProperty(_ selector: AudioObjectPropertySelector, for deviceID: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var value: Unmanaged<CFString>?
    var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
      AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, pointer)
    }
    guard status == noErr, let value else {
      return nil
    }
    return value.takeRetainedValue() as String
  }
}

/// On-demand in-memory audio capture backed by `AVAudioEngine` (Mode A).
///
/// - Never holds the microphone open while idle (zero persistent orange privacy dot,
///   zero idle Bluetooth HFP lock).
/// - Starts/stops `AVAudioEngine` off `@MainActor` on a dedicated serial queue with
///   session-token cancellation guards so fast key taps never leak hardware.
/// - Resamples live to 16 kHz mono Float32 in RAM (no temporary WAV disk round-trip)
///   and recovers from mid-session `AVAudioEngineConfigurationChange` events.
final class AudioCaptureService: NSObject, @unchecked Sendable {
  static let targetSampleRate: Int = 16_000
  /// Safety cap (~320 s at 16 kHz) slightly above controller's 300 s hard stop.
  static let maxCapturedSamples: Int = 16_000 * 320
  private static let levelThrottleInterval: TimeInterval = 0.06
  private static let maxConfigurationRestartsPerSession = 2

  private let audioQueue = DispatchQueue(label: "Friday.AudioCaptureService", qos: .userInitiated)
  private let stateLock = NSLock()

  private var isArmed = false
  private var selectedInputDeviceUID: String?
  private var activeSessionID: UUID?
  private var sessionStartDate: Date?
  private var retiredSessionOrder: [UUID] = []
  private var retiredSessionSet: Set<UUID> = []
  private var sampleBuffer: [Float] = []
  private var lastLevelEmitUptime: TimeInterval = 0
  private var legacySessionID: UUID?

  // Accessed exclusively on `audioQueue`.
  private var engine: AVAudioEngine?
  private var configChangeObserver: NSObjectProtocol?
  private var configRestartCount = 0

  private let targetFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32,
    sampleRate: Double(targetSampleRate),
    channels: 1,
    interleaved: false
  )!

  var onLevelUpdate: ((Float) -> Void)?
  var onDiagnostic: ((String) -> Void)?
  var onSessionFailure: ((UUID, String) -> Void)?

  var isContinuousCaptureRunning: Bool {
    withStateLock { isArmed }
  }

  func setSelectedInputDeviceUID(_ uid: String?) {
    withStateLock {
      let trimmed = uid?.trimmingCharacters(in: .whitespacesAndNewlines)
      selectedInputDeviceUID = (trimmed?.isEmpty == false) ? trimmed : nil
    }
  }

  func availableInputDevices() -> [AudioInputDevice] {
    AudioInputDeviceProvider.availableInputDevices()
  }

  func startContinuousCapture() throws {
    withStateLock {
      isArmed = true
    }
  }

  func stopContinuousCapture() {
    let activeID = withStateLock { () -> UUID? in
      isArmed = false
      let current = activeSessionID
      if let current {
        retireSessionLocked(current)
      }
      return current
    }
    _ = activeID

    audioQueue.sync {
      teardownEngineOnAudioQueue()
    }
    emitLevel(0)
  }

  /// Starts an in-memory 16 kHz capture session off `@MainActor`.
  /// If `endSession(id:)` or `cancelSession(id:)` retires `id` before `AVAudioEngine.start()`
  /// completes (e.g. a fast tap while Bluetooth HFP is negotiating), hardware is released
  /// immediately without throwing or leaking the microphone.
  func startSession(id: UUID) async throws {
    let prep = withStateLock { () -> (armed: Bool, retired: Bool, hasActive: Bool) in
      guard isArmed else {
        return (false, false, false)
      }
      if retiredSessionSet.contains(id) {
        return (true, true, false)
      }
      if let activeSessionID, activeSessionID != id {
        return (true, false, true)
      }
      activeSessionID = id
      sessionStartDate = Date()
      sampleBuffer.removeAll(keepingCapacity: true)
      sampleBuffer.reserveCapacity(Self.targetSampleRate * 10)
      lastLevelEmitUptime = 0
      return (true, false, false)
    }

    guard prep.armed else {
      throw FridayError.recordingNotActive
    }
    if prep.retired {
      return
    }
    if prep.hasActive {
      throw FridayError.recordingAlreadyActive
    }

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      audioQueue.async { [weak self] in
        guard let self else {
          continuation.resume()
          return
        }
        do {
          try self.startEngineOnAudioQueue(for: id)
          continuation.resume()
        } catch {
          self.teardownEngineOnAudioQueue()
          self.withStateLock {
            if self.activeSessionID == id {
              self.activeSessionID = nil
              self.sessionStartDate = nil
              self.sampleBuffer.removeAll(keepingCapacity: false)
            }
          }
          continuation.resume(throwing: error)
        }
      }
    }
  }

  /// Marks `id` as ending immediately so an in-flight `startSession(id:)` aborts
  /// without keeping the microphone open.
  func markSessionEnding(id: UUID) {
    withStateLock {
      retireSessionLocked(id)
    }
  }

  /// Stops capture for `id` immediately and returns captured 16 kHz mono Float32 samples.
  func endSession(id: UUID) async throws -> RecordingResult {
    let startedAt = withStateLock { () -> Date? in
      retireSessionLocked(id)
      guard activeSessionID == id else {
        return nil
      }
      return sessionStartDate
    }

    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RecordingResult, Error>) in
      audioQueue.async { [weak self] in
        guard let self else {
          continuation.resume(throwing: FridayError.recordingNotActive)
          return
        }

        self.teardownEngineOnAudioQueue()

        let snapshot = self.withStateLock { () -> (samples: [Float], startDate: Date?) in
          let captured: [Float]
          let start = self.sessionStartDate ?? startedAt
          if self.activeSessionID == id {
            captured = self.sampleBuffer
            self.activeSessionID = nil
            self.sessionStartDate = nil
            self.sampleBuffer.removeAll(keepingCapacity: false)
          } else {
            captured = []
          }
          return (captured, start)
        }

        self.emitLevel(0)

        let wallDuration = snapshot.startDate.map { max(0, Date().timeIntervalSince($0)) } ?? 0
        let sampleDuration = Double(snapshot.samples.count) / Double(Self.targetSampleRate)
        let effectiveDuration = max(wallDuration, sampleDuration)

        continuation.resume(
          returning: RecordingResult(
            samples: snapshot.samples,
            sampleRate: Self.targetSampleRate,
            duration: effectiveDuration,
            fileURL: nil
          )
        )
      }
    }
  }

  func cancelSession(id: UUID?) {
    let targetID = withStateLock { () -> UUID? in
      let resolved = id ?? activeSessionID
      if let resolved {
        retireSessionLocked(resolved)
      }
      if resolved == nil || activeSessionID == resolved {
        activeSessionID = nil
        sessionStartDate = nil
        sampleBuffer.removeAll(keepingCapacity: false)
      }
      return resolved
    }
    _ = targetID

    audioQueue.async { [weak self] in
      self?.teardownEngineOnAudioQueue()
      self?.emitLevel(0)
    }
  }

  // MARK: - Synchronous Compatibility Wrappers

  func beginSession() throws {
    let id = UUID()
    let prep = withStateLock { () -> (armed: Bool, hasActive: Bool) in
      guard isArmed else { return (false, false) }
      guard activeSessionID == nil else { return (true, true) }
      legacySessionID = id
      activeSessionID = id
      sessionStartDate = Date()
      sampleBuffer.removeAll(keepingCapacity: true)
      lastLevelEmitUptime = 0
      return (true, false)
    }

    guard prep.armed else {
      throw FridayError.recordingNotActive
    }
    guard !prep.hasActive else {
      throw FridayError.recordingAlreadyActive
    }

    do {
      try audioQueue.sync {
        try startEngineOnAudioQueue(for: id)
      }
    } catch {
      withStateLock {
        if activeSessionID == id {
          activeSessionID = nil
          legacySessionID = nil
          sessionStartDate = nil
          sampleBuffer.removeAll(keepingCapacity: false)
        }
      }
      throw error
    }
  }

  func endSession() throws -> RecordingResult {
    let id = withStateLock { () -> UUID? in
      let current = legacySessionID ?? activeSessionID
      if let current {
        retireSessionLocked(current)
      }
      return current
    }

    guard let id else {
      throw FridayError.recordingNotActive
    }

    let snapshot = audioQueue.sync { () -> (samples: [Float], startDate: Date?) in
      teardownEngineOnAudioQueue()
      return withStateLock {
        let samples = (activeSessionID == id) ? sampleBuffer : []
        let start = sessionStartDate
        if activeSessionID == id {
          activeSessionID = nil
          legacySessionID = nil
          sessionStartDate = nil
          sampleBuffer.removeAll(keepingCapacity: false)
        }
        return (samples, start)
      }
    }

    emitLevel(0)
    let wallDuration = snapshot.startDate.map { max(0, Date().timeIntervalSince($0)) } ?? 0
    let sampleDuration = Double(snapshot.samples.count) / Double(Self.targetSampleRate)
    return RecordingResult(
      samples: snapshot.samples,
      sampleRate: Self.targetSampleRate,
      duration: max(wallDuration, sampleDuration),
      fileURL: nil
    )
  }

  func cancelSession() {
    cancelSession(id: nil)
  }

  deinit {
    stopContinuousCapture()
  }

  // MARK: - AVAudioEngine Internals (audioQueue only)

  private func startEngineOnAudioQueue(for sessionID: UUID) throws {
    guard isSessionStillActive(sessionID) else {
      return
    }

    teardownEngineOnAudioQueue()
    configRestartCount = 0
    try buildAndStartEngineOnAudioQueue(for: sessionID)
  }

  private func buildAndStartEngineOnAudioQueue(for sessionID: UUID) throws {
    guard isSessionStillActive(sessionID) else {
      return
    }

    let engine = AVAudioEngine()
    let inputNode = engine.inputNode

    let preferredUID = withStateLock { selectedInputDeviceUID }
    if let preferredUID {
      if let deviceID = AudioInputDeviceProvider.audioDeviceID(forUID: preferredUID) {
        if let audioUnit = inputNode.audioUnit {
          var mutableDeviceID = deviceID
          let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
          )
          if status != noErr {
            emitDiagnostic("Failed to bind input device \(preferredUID) (OSStatus=\(status)); using system default")
          }
        }
      } else {
        emitDiagnostic("Selected input device \(preferredUID) unavailable; falling back to system default")
      }
    }

    let inputFormat = inputNode.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
      throw FridayError.recordingNotActive
    }

    let needsConversion = !(inputFormat.sampleRate == Double(Self.targetSampleRate) &&
      inputFormat.channelCount == 1 &&
      inputFormat.commonFormat == .pcmFormatFloat32)

    let converter: AVAudioConverter?
    if needsConversion {
      guard let created = AVAudioConverter(from: inputFormat, to: targetFormat) else {
        throw FridayError.recordingNotActive
      }
      converter = created
    } else {
      converter = nil
    }

    inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
      self?.handleTapBuffer(buffer, converter: converter, sessionID: sessionID)
    }

    configChangeObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: nil
    ) { [weak self] _ in
      self?.audioQueue.async { [weak self] in
        self?.handleConfigurationChangeOnAudioQueue(for: sessionID)
      }
    }

    self.engine = engine
    engine.prepare()
    try engine.start()

    // Re-check after `engine.start()` in case key-up/cancel arrived during Bluetooth HFP setup.
    if !isSessionStillActive(sessionID) {
      teardownEngineOnAudioQueue()
    }
  }

  private func handleConfigurationChangeOnAudioQueue(for sessionID: UUID) {
    guard isSessionStillActive(sessionID) else {
      return
    }
    guard configRestartCount < Self.maxConfigurationRestartsPerSession else {
      emitDiagnostic("Audio configuration changed repeatedly; stopping recovery for current session")
      return
    }
    configRestartCount += 1
    emitDiagnostic("Audio input configuration changed mid-recording; rebuilding capture graph (\(configRestartCount)/\(Self.maxConfigurationRestartsPerSession))")
    teardownEngineOnAudioQueue()
    do {
      try buildAndStartEngineOnAudioQueue(for: sessionID)
    } catch {
      teardownEngineOnAudioQueue()
      withStateLock {
        retireSessionLocked(sessionID)
        if activeSessionID == sessionID {
          activeSessionID = nil
          sessionStartDate = nil
          sampleBuffer.removeAll(keepingCapacity: false)
        }
      }
      emitLevel(0)
      let message = "Audio input interrupted: \(error.localizedDescription)"
      emitDiagnostic(message)
      let failureCallback = onSessionFailure
      DispatchQueue.main.async {
        failureCallback?(sessionID, message)
      }
    }
  }

  private func teardownEngineOnAudioQueue() {
    if let observer = configChangeObserver {
      NotificationCenter.default.removeObserver(observer)
      configChangeObserver = nil
    }
    if let engine {
      engine.inputNode.removeTap(onBus: 0)
      if engine.isRunning {
        engine.stop()
      }
      engine.reset()
      self.engine = nil
    }
  }

  private func handleTapBuffer(
    _ buffer: AVAudioPCMBuffer,
    converter: AVAudioConverter?,
    sessionID: UUID
  ) {
    guard buffer.frameLength > 0 else {
      return
    }

    let convertedSamples: [Float]
    if let converter {
      let ratio = Double(Self.targetSampleRate) / max(1.0, buffer.format.sampleRate)
      let capacity = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32)
      guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
        return
      }
      var conversionError: NSError?
      var supplied = false
      let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
        if supplied {
          outStatus.pointee = .noDataNow
          return nil
        }
        supplied = true
        outStatus.pointee = .haveData
        return buffer
      }
      guard status != .error,
            conversionError == nil,
            outputBuffer.frameLength > 0,
            let channelData = outputBuffer.floatChannelData?[0] else {
        return
      }
      convertedSamples = Array(UnsafeBufferPointer(start: channelData, count: Int(outputBuffer.frameLength)))
    } else if let channelData = buffer.floatChannelData?[0] {
      convertedSamples = Array(UnsafeBufferPointer(start: channelData, count: Int(buffer.frameLength)))
    } else {
      return
    }

    guard !convertedSamples.isEmpty else {
      return
    }

    let now = ProcessInfo.processInfo.systemUptime
    let shouldEmitLevel = withStateLock { () -> Bool in
      guard activeSessionID == sessionID, !retiredSessionSet.contains(sessionID) else {
        return false
      }
      let remainingCapacity = Self.maxCapturedSamples - sampleBuffer.count
      if remainingCapacity > 0 {
        if convertedSamples.count <= remainingCapacity {
          sampleBuffer.append(contentsOf: convertedSamples)
        } else {
          sampleBuffer.append(contentsOf: convertedSamples.prefix(remainingCapacity))
        }
      }
      if now - lastLevelEmitUptime >= Self.levelThrottleInterval {
        lastLevelEmitUptime = now
        return true
      }
      return false
    }

    if shouldEmitLevel {
      let level = Self.normalizedLevel(fromSamples: convertedSamples)
      emitLevel(level)
    }
  }

  // MARK: - Helpers

  private func isSessionStillActive(_ id: UUID) -> Bool {
    withStateLock {
      isArmed && activeSessionID == id && !retiredSessionSet.contains(id)
    }
  }

  private func retireSessionLocked(_ id: UUID) {
    if retiredSessionSet.insert(id).inserted {
      retiredSessionOrder.append(id)
      if retiredSessionOrder.count > 32 {
        let oldest = retiredSessionOrder.removeFirst()
        retiredSessionSet.remove(oldest)
      }
    }
  }

  private func withStateLock<T>(_ body: () -> T) -> T {
    stateLock.lock()
    defer { stateLock.unlock() }
    return body()
  }

  private func emitLevel(_ level: Float) {
    let callback = onLevelUpdate
    DispatchQueue.main.async {
      callback?(level)
    }
  }

  private func emitDiagnostic(_ message: String) {
    let callback = onDiagnostic
    DispatchQueue.main.async {
      callback?(message)
    }
  }

  /// Matches the -60...0 dBFS scale expected by `HUDWaveformShaper`.
  static func normalizedLevel(fromSamples samples: [Float]) -> Float {
    guard !samples.isEmpty else {
      return 0
    }
    var sumSquares: Double = 0
    for sample in samples {
      sumSquares += Double(sample) * Double(sample)
    }
    let rms = sqrt(sumSquares / Double(samples.count))
    guard rms > 0 else {
      return 0
    }
    let decibels = Float(20.0 * log10(rms))
    return normalizedLevel(fromDecibels: decibels)
  }

  static func normalizedLevel(fromDecibels decibels: Float) -> Float {
    if decibels <= -80 {
      return 0
    }
    let floorDb: Float = -60
    let clamped = max(floorDb, decibels)
    let normalized = (clamped - floorDb) / abs(floorDb)
    return max(0, min(1, normalized))
  }
}
