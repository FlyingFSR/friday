import Dispatch
import Foundation
import Qwen3ASR

/// Owns the in-process Qwen3-ASR model. The model is loaded once (about 2.3 GB resident) and
/// kept warm for fast dictation, but automatically unloads while idle if macOS signals critical
/// memory pressure (the next dictation transparently reloads it). The actor serializes access
/// because the model is not thread-safe.
actor SpeechEngine {
  private var model: Qwen3ASRModel?
  private var loadedDirectory: URL?
  private var isTranscribing = false
  private let memoryPressureSource: DispatchSourceMemoryPressure?

  init(enableMemoryPressureHandling: Bool = true) {
    if enableMemoryPressureHandling {
      let source = DispatchSource.makeMemoryPressureSource(
        eventMask: .critical,
        queue: DispatchQueue.global(qos: .utility)
      )
      self.memoryPressureSource = source
      source.setEventHandler { [weak self] in
        guard let self else { return }
        Task {
          await self.handleCriticalMemoryPressure()
        }
      }
      source.resume()
    } else {
      self.memoryPressureSource = nil
    }
  }

  deinit {
    memoryPressureSource?.cancel()
  }

  var isLoaded: Bool { model != nil }

  /// Loads the model from `directory` unless it is already loaded from there, then runs one
  /// second of silence through it so the first real dictation does not pay for kernel setup.
  func load(modelDirectory directory: URL) throws {
    if Task.isCancelled {
      throw CancellationError()
    }
    if model != nil, loadedDirectory == directory {
      return
    }
    model = nil
    loadedDirectory = nil
    do {
      let loaded = try Qwen3ASRModel(directory: directory)
      if Task.isCancelled {
        throw CancellationError()
      }
      _ = try loaded.transcribe([Float](repeating: 0, count: 16_000), language: "Chinese") {
        Task.isCancelled
      }
      model = loaded
      loadedDirectory = directory
    } catch {
      Qwen3ASRModel.clearMemoryCache()
      throw error
    }
  }

  /// Releases the resident model weights and MLX intermediate cache when idle.
  /// Never interrupts an active transcription.
  func handleCriticalMemoryPressure() {
    guard !isTranscribing else { return }
    unloadModel()
  }

  func unloadModel() {
    guard model != nil || loadedDirectory != nil else { return }
    model = nil
    loadedDirectory = nil
    Qwen3ASRModel.clearMemoryCache()
  }

  /// 16 kHz mono samples in [-1, 1). Checks task cancellation before mel/encoder, before prefill,
  /// per chunk, and between decoding steps.
  func transcribe(samples: [Float], language: String, context: String) throws -> TranscriptionOutput {
    if Task.isCancelled {
      throw CancellationError()
    }
    guard let model else {
      throw FridayError.speechEngineNotReady
    }
    isTranscribing = true
    defer { isTranscribing = false }
    return try model.transcribe(samples, language: language, context: context) {
      Task.isCancelled
    }
  }

  /// Atomically ensures `modelDirectory` is loaded and transcribes in a single actor turn, so a
  /// `.critical` memory-pressure event cannot unload the model between load and transcribe.
  func transcribe(
    modelDirectory: URL,
    samples: [Float],
    language: String,
    context: String
  ) throws -> TranscriptionOutput {
    if Task.isCancelled {
      throw CancellationError()
    }
    isTranscribing = true
    defer { isTranscribing = false }
    try load(modelDirectory: modelDirectory)
    guard let model else {
      throw FridayError.speechEngineNotReady
    }
    return try model.transcribe(samples, language: language, context: context) {
      Task.isCancelled
    }
  }
}
