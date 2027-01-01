import Foundation
import Testing
@testable import FridayMac

struct ModelManagerSecurityTests {
  @Test
  func checksumMismatchFailsInstallAndLeavesNoFileBehind() async throws {
    let env = try SecurityTestEnvironment()
    defer { env.tearDown() }

    let session = FileServingDownloadSession(root: env.root, files: ["weights.safetensors": Data("tampered".utf8)])
    let manager = env.makeManager(
      files: [ModelFile(name: "weights.safetensors", sizeBytes: 8, sha256: String(repeating: "0", count: 64))],
      session: session
    )

    await #expect(throws: Error.self) {
      try await manager.ensureModelInstalled(.qwen3ASR)
    }

    let destination = env.modelsDirectory
      .appendingPathComponent(ModelTier.qwen3ASR.rawValue)
      .appendingPathComponent("weights.safetensors")
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(await manager.isInstalled(.qwen3ASR) == false)
  }

  @Test
  func downloadsEveryFileFromPinnedBaseAndVerifiesIt() async throws {
    let env = try SecurityTestEnvironment()
    defer { env.tearDown() }

    let config = Data("{\"a\":1}".utf8)
    let weights = Data("weights".utf8)
    let session = FileServingDownloadSession(
      root: env.root,
      files: ["config.json": config, "weights.safetensors": weights]
    )
    let manager = env.makeManager(
      files: [
        ModelFile(name: "config.json", sizeBytes: Int64(config.count), sha256: sha256Hex(config)),
        ModelFile(name: "weights.safetensors", sizeBytes: Int64(weights.count), sha256: sha256Hex(weights)),
      ],
      session: session
    )

    let directory = try await manager.ensureModelInstalled(.qwen3ASR)

    #expect(try Data(contentsOf: directory.appendingPathComponent("config.json")) == config)
    #expect(try Data(contentsOf: directory.appendingPathComponent("weights.safetensors")) == weights)
    #expect(session.requested.map(\.absoluteString).sorted() == [
      "https://example.com/pinned/config.json",
      "https://example.com/pinned/weights.safetensors",
    ])
  }

  @Test
  func invalidPinnedHashIsRejectedBeforeDownload() async throws {
    let env = try SecurityTestEnvironment()
    defer { env.tearDown() }

    let manager = env.makeManager(
      files: [ModelFile(name: "weights.safetensors", sizeBytes: 1, sha256: "UNVERIFIED")],
      session: FileServingDownloadSession(root: env.root, files: [:])
    )

    do {
      _ = try await manager.ensureModelInstalled(.qwen3ASR)
      Issue.record("Expected model checksum validation error.")
    } catch let error as FridayError {
      switch error {
      case .modelChecksumUnavailable(let model):
        #expect(model == ModelTier.qwen3ASR.rawValue)
      default:
        Issue.record("Unexpected error: \(error.localizedDescription)")
      }
    } catch {
      Issue.record("Unexpected error: \(error.localizedDescription)")
    }
  }

  @Test
  func downloadReportsCumulativeByteProgressAndSupportsCancellation() async throws {
    let env = try SecurityTestEnvironment()
    defer { env.tearDown() }

    let config = Data(repeating: 0x41, count: 100)
    let weights = Data(repeating: 0x42, count: 400)
    let session = ProgressReportingDownloadSession(
      root: env.root,
      files: ["config.json": config, "weights.safetensors": weights]
    )
    let manager = env.makeManager(
      files: [
        ModelFile(name: "config.json", sizeBytes: Int64(config.count), sha256: sha256Hex(config)),
        ModelFile(name: "weights.safetensors", sizeBytes: Int64(weights.count), sha256: sha256Hex(weights)),
      ],
      session: session
    )

    let collector = ProgressCollector()
    _ = try await manager.ensureModelInstalled(.qwen3ASR) { progress in
      collector.record(progress)
    }

    let events = collector.snapshot()
    #expect(!events.isEmpty)
    #expect(events.last?.bytesCompleted == 500)
    #expect(events.last?.totalBytes == 500)
    #expect(events.last?.fractionCompleted == 1.0)
    #expect(events.contains(where: { $0.fileName == "weights.safetensors" && $0.bytesCompleted == 300 }))

    // Verify cooperative cancellation stops before finishing a blocked download.
    let cancelEnv = try SecurityTestEnvironment()
    defer { cancelEnv.tearDown() }
    let slowSession = CancellableSlowDownloadSession()
    let cancelManager = cancelEnv.makeManager(
      files: [ModelFile(name: "weights.safetensors", sizeBytes: 400, sha256: sha256Hex(weights))],
      session: slowSession
    )

    let task = Task {
      try await cancelManager.ensureModelInstalled(.qwen3ASR, onProgress: nil)
    }
    try await Task.sleep(nanoseconds: 50_000_000)
    task.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  @Test
  func cancellingDuringVerificationPreservesExistingValidModelFile() async throws {
    let env = try SecurityTestEnvironment()
    defer { env.tearDown() }

    let validBytes = Data(repeating: 0x55, count: 1024)
    let modelDir = env.modelsDirectory.appendingPathComponent(ModelTier.qwen3ASR.rawValue, isDirectory: true)
    try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
    let existingFile = modelDir.appendingPathComponent("weights.safetensors")
    try validBytes.write(to: existingFile)

    let manager = env.makeManager(
      files: [ModelFile(name: "weights.safetensors", sizeBytes: Int64(validBytes.count), sha256: sha256Hex(validBytes))],
      session: FileServingDownloadSession(root: env.root, files: [:])
    )

    let cancelledTask = Task {
      try await Task.sleep(nanoseconds: 50_000_000)
      return try await manager.ensureModelInstalled(.qwen3ASR, onProgress: nil)
    }
    cancelledTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }

    // Valid existing file must still be intact on disk.
    #expect(FileManager.default.fileExists(atPath: existingFile.path))
    #expect(try Data(contentsOf: existingFile) == validBytes)
  }
}

private struct SecurityTestEnvironment {
  let root: URL
  let modelsDirectory: URL

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("friday-model-test-\(UUID().uuidString)", isDirectory: true)
    modelsDirectory = root.appendingPathComponent("models", isDirectory: true)
    try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
  }

  func makeManager(files: [ModelFile], session: any ModelDownloadSession) -> ModelManager {
    ModelManager(
      settingsStore: MockSettingsStoreForModelManager(),
      modelsDirectory: modelsDirectory,
      fileManager: .default,
      modelCatalog: [.qwen3ASR: ModelDescriptor(
        id: .qwen3ASR, displayName: "Qwen3-ASR 1.7B", approxSizeMB: 1, quality: "accurate",
        baseURL: "https://example.com/pinned", files: files
      )],
      downloadSession: session,
      resourceRootURL: nil
    )
  }

  func tearDown() {
    try? FileManager.default.removeItem(at: root)
  }
}

/// Serves each requested file name from memory by writing it to a fresh temporary file, the way
/// URLSession hands over a finished download.
private final class FileServingDownloadSession: ModelDownloadSession, @unchecked Sendable {
  let root: URL
  let files: [String: Data]
  private(set) var requested: [URL] = []

  init(root: URL, files: [String: Data]) {
    self.root = root
    self.files = files
  }

  func download(from url: URL) async throws -> (URL, URLResponse) {
    requested.append(url)
    guard let data = files[url.lastPathComponent] else {
      throw FridayError.modelDownloadFailed("not served: \(url.lastPathComponent)")
    }
    let temp = root.appendingPathComponent(UUID().uuidString)
    try data.write(to: temp)
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    return (temp, response)
  }
}

private final class ProgressCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [ModelDownloadProgress] = []

  func record(_ progress: ModelDownloadProgress) {
    lock.lock()
    events.append(progress)
    lock.unlock()
  }

  func snapshot() -> [ModelDownloadProgress] {
    lock.lock()
    defer { lock.unlock() }
    return events
  }
}

private final class ProgressReportingDownloadSession: ModelDownloadSession, @unchecked Sendable {
  let root: URL
  let files: [String: Data]

  init(root: URL, files: [String: Data]) {
    self.root = root
    self.files = files
  }

  func download(from url: URL) async throws -> (URL, URLResponse) {
    try await download(from: url, onBytesWritten: nil)
  }

  func download(
    from url: URL,
    onBytesWritten: (@Sendable (Int64) -> Void)?
  ) async throws -> (URL, URLResponse) {
    guard let data = files[url.lastPathComponent] else {
      throw FridayError.modelDownloadFailed("not served: \(url.lastPathComponent)")
    }
    let half = Int64(data.count / 2)
    onBytesWritten?(half)
    onBytesWritten?(Int64(data.count))
    let temp = root.appendingPathComponent(UUID().uuidString)
    try data.write(to: temp)
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    return (temp, response)
  }
}

private final class CancellableSlowDownloadSession: ModelDownloadSession, @unchecked Sendable {
  func download(from url: URL) async throws -> (URL, URLResponse) {
    try await download(from: url, onBytesWritten: nil)
  }

  func download(
    from url: URL,
    onBytesWritten: (@Sendable (Int64) -> Void)?
  ) async throws -> (URL, URLResponse) {
    try await Task.sleep(nanoseconds: 5_000_000_000)
    throw FridayError.modelDownloadFailed("should have been cancelled")
  }
}

private final class MockSettingsStoreForModelManager: SettingsStoreControlling {
  var current = FridaySettings.default

  func load() async -> FridaySettings {
    current
  }

  func update(_ mutate: (inout FridaySettings) -> Void) async -> FridaySettings {
    mutate(&current)
    return current
  }
}
