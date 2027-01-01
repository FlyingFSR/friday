import CryptoKit
import Foundation

struct ModelDownloadProgress: Equatable, Sendable {
  let tier: ModelTier
  let fileName: String
  let fileIndex: Int
  let totalFiles: Int
  let bytesCompleted: Int64
  let totalBytes: Int64

  var fractionCompleted: Double {
    guard totalBytes > 0 else {
      return 0
    }
    return min(1, max(0, Double(bytesCompleted) / Double(totalBytes)))
  }

  var formattedProgress: String {
    let completed = ByteCountFormatter.string(fromByteCount: bytesCompleted, countStyle: .file)
    let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    return "\(completed) / \(total)"
  }
}

protocol ModelDownloadSession {
  func download(from url: URL) async throws -> (URL, URLResponse)
  func download(
    from url: URL,
    onBytesWritten: (@Sendable (Int64) -> Void)?
  ) async throws -> (URL, URLResponse)
}

extension ModelDownloadSession {
  func download(
    from url: URL,
    onBytesWritten: (@Sendable (Int64) -> Void)?
  ) async throws -> (URL, URLResponse) {
    try await download(from: url)
  }
}

extension URLSession: ModelDownloadSession {
  func download(from url: URL) async throws -> (URL, URLResponse) {
    try await download(from: url, delegate: nil)
  }

  func download(
    from url: URL,
    onBytesWritten: (@Sendable (Int64) -> Void)?
  ) async throws -> (URL, URLResponse) {
    let delegate = StreamingURLDownloadDelegate(onBytesWritten: onBytesWritten)
    let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
    let task = session.downloadTask(with: url)

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.start(task: task, session: session, continuation: continuation)
      }
    } onCancel: {
      task.cancel()
    }
  }
}

/// Bridges `URLSessionDownloadDelegate` byte-level progress and cancellation to Swift concurrency.
private final class StreamingURLDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private let onBytesWritten: (@Sendable (Int64) -> Void)?
  private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
  private var stagedTempURL: URL?
  private var session: URLSession?

  init(onBytesWritten: (@Sendable (Int64) -> Void)?) {
    self.onBytesWritten = onBytesWritten
  }

  func start(
    task: URLSessionDownloadTask,
    session: URLSession,
    continuation: CheckedContinuation<(URL, URLResponse), Error>
  ) {
    lock.lock()
    self.session = session
    self.continuation = continuation
    lock.unlock()
    task.resume()
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    onBytesWritten?(totalBytesWritten)
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    // Move immediately before URLSession deletes `location` upon returning from this callback.
    let staged = FileManager.default.temporaryDirectory
      .appendingPathComponent("friday-dl-\(UUID().uuidString).tmp")
    do {
      try FileManager.default.moveItem(at: location, to: staged)
      lock.lock()
      stagedTempURL = staged
      lock.unlock()
    } catch {
      finish(with: .failure(error))
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    if let error {
      cleanupStagedFile()
      if (error as NSError).domain == NSURLErrorDomain,
         (error as NSError).code == NSURLErrorCancelled {
        finish(with: .failure(CancellationError()))
      } else {
        finish(with: .failure(error))
      }
      return
    }

    lock.lock()
    let fileURL = stagedTempURL
    stagedTempURL = nil
    lock.unlock()

    guard let fileURL, let response = task.response else {
      finish(with: .failure(FridayError.modelDownloadFailed("incomplete download response")))
      return
    }
    finish(with: .success((fileURL, response)))
  }

  private func cleanupStagedFile() {
    lock.lock()
    let url = stagedTempURL
    stagedTempURL = nil
    lock.unlock()
    if let url {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private func finish(with result: Result<(URL, URLResponse), Error>) {
    lock.lock()
    let cont = continuation
    continuation = nil
    let activeSession = session
    session = nil
    lock.unlock()

    activeSession?.finishTasksAndInvalidate()
    cont?.resume(with: result)
  }
}

/// Installs models as a directory of files (`models/<tier>/`), each pinned by SHA-256.
actor ModelManager {
  private let settingsStore: any SettingsStoreControlling
  private let modelsDirectory: URL
  private let fileManager: FileManager
  private let modelCatalog: [ModelTier: ModelDescriptor]
  private let downloadSession: any ModelDownloadSession
  private let resourceRootURL: URL?
  // Tiers whose files were all verified during this launch. Hashing the 2.2 GB
  // weights costs about a second, and `ensureModelInstalled` runs on every
  // transcription; the checksum guards installs, not the hot path.
  private var verifiedTiers: Set<ModelTier> = []

  init(
    settingsStore: any SettingsStoreControlling,
    modelsDirectory: URL? = nil,
    fileManager: FileManager = .default,
    modelCatalog: [ModelTier: ModelDescriptor] = ModelCatalog.all,
    downloadSession: any ModelDownloadSession = URLSession.shared,
    resourceRootURL: URL? = Bundle.main.resourceURL
  ) {
    self.settingsStore = settingsStore
    self.fileManager = fileManager
    self.modelCatalog = modelCatalog
    self.downloadSession = downloadSession
    self.resourceRootURL = resourceRootURL

    if let modelsDirectory {
      self.modelsDirectory = modelsDirectory
    } else {
      let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      self.modelsDirectory = appSupport
        .appendingPathComponent("Friday", isDirectory: true)
        .appendingPathComponent("models", isDirectory: true)
    }
  }

  func descriptor(for tier: ModelTier) throws -> ModelDescriptor {
    guard let descriptor = modelCatalog[tier] else {
      throw FridayError.modelNotFound
    }
    return descriptor
  }

  /// Returns the model directory once every file in it matches its pinned checksum, copying
  /// from the app bundle or downloading whatever is missing or wrong.
  func ensureModelInstalled(_ tier: ModelTier) async throws -> URL {
    try await ensureModelInstalled(tier, onProgress: nil)
  }

  func ensureModelInstalled(
    _ tier: ModelTier,
    onProgress: (@Sendable (ModelDownloadProgress) -> Void)?
  ) async throws -> URL {
    let descriptor = try descriptor(for: tier)
    guard !descriptor.files.isEmpty, descriptor.files.allSatisfy({ isValidHash($0.sha256) }) else {
      throw FridayError.modelChecksumUnavailable(tier.rawValue)
    }

    let directory = modelDirectoryURL(for: tier)
    let totalBytes = descriptor.files.reduce(Int64(0)) { $0 + $1.sizeBytes }
    let totalFiles = descriptor.files.count

    if verifiedTiers.contains(tier), allFilesPresent(descriptor, in: directory) {
      if let last = descriptor.files.last {
        onProgress?(ModelDownloadProgress(
          tier: tier,
          fileName: last.name,
          fileIndex: totalFiles,
          totalFiles: totalFiles,
          bytesCompleted: totalBytes,
          totalBytes: totalBytes
        ))
      }
      return directory
    }
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

    var completedPriorBytes: Int64 = 0
    for (index, file) in descriptor.files.enumerated() {
      try Task.checkCancellation()
      let fileIndex = index + 1
      let destination = directory.appendingPathComponent(file.name)

      onProgress?(ModelDownloadProgress(
        tier: tier,
        fileName: file.name,
        fileIndex: fileIndex,
        totalFiles: totalFiles,
        bytesCompleted: completedPriorBytes,
        totalBytes: totalBytes
      ))

      if fileManager.fileExists(atPath: destination.path) {
        do {
          try verify(destination, against: file)
          completedPriorBytes += file.sizeBytes
          onProgress?(ModelDownloadProgress(
            tier: tier,
            fileName: file.name,
            fileIndex: fileIndex,
            totalFiles: totalFiles,
            bytesCompleted: completedPriorBytes,
            totalBytes: totalBytes
          ))
          continue
        } catch is CancellationError {
          // Never delete an existing valid model file when verification is cancelled.
          throw CancellationError()
        } catch {
          try? fileManager.removeItem(at: destination)
        }
      }

      if try copyBundledFileIfAvailable(tier, file: file, to: destination) {
        completedPriorBytes += file.sizeBytes
        onProgress?(ModelDownloadProgress(
          tier: tier,
          fileName: file.name,
          fileIndex: fileIndex,
          totalFiles: totalFiles,
          bytesCompleted: completedPriorBytes,
          totalBytes: totalBytes
        ))
        continue
      }

      let baseCompleted = completedPriorBytes
      try await download(file, from: descriptor.baseURL, to: destination) { fileBytes in
        let clampedFileBytes = min(file.sizeBytes, max(0, fileBytes))
        onProgress?(ModelDownloadProgress(
          tier: tier,
          fileName: file.name,
          fileIndex: fileIndex,
          totalFiles: totalFiles,
          bytesCompleted: min(totalBytes, baseCompleted + clampedFileBytes),
          totalBytes: totalBytes
        ))
      }
      completedPriorBytes += file.sizeBytes
      onProgress?(ModelDownloadProgress(
        tier: tier,
        fileName: file.name,
        fileIndex: fileIndex,
        totalFiles: totalFiles,
        bytesCompleted: min(totalBytes, completedPriorBytes),
        totalBytes: totalBytes
      ))
    }

    verifiedTiers.insert(tier)
    try await syncInstalledModelsWithSettings()
    return directory
  }

  func isInstalled(_ tier: ModelTier) -> Bool {
    if let descriptor = modelCatalog[tier] {
      return allFilesPresent(descriptor, in: modelDirectoryURL(for: tier))
    }
    return fileManager.fileExists(atPath: legacyWhisperFileURL(for: tier).path)
  }

  func installedModels() async -> [ModelTier] {
    ModelTier.allCases.filter(isInstalled)
  }

  func modelDirectoryURL(for tier: ModelTier) -> URL {
    modelsDirectory.appendingPathComponent(tier.rawValue, isDirectory: true)
  }

  /// Where Friday 0.4 kept a Whisper model (one ggml file).
  func legacyWhisperFileURL(for tier: ModelTier) -> URL {
    modelsDirectory.appendingPathComponent("ggml-\(tier.rawValue).bin")
  }

  /// Removes a catalog model's directory, or a Friday 0.4 Whisper file for retired tiers.
  func removeModel(_ tier: ModelTier) async throws -> Bool {
    verifiedTiers.remove(tier)
    let target = modelCatalog[tier] != nil ? modelDirectoryURL(for: tier) : legacyWhisperFileURL(for: tier)
    guard fileManager.fileExists(atPath: target.path) else {
      return false
    }

    try fileManager.removeItem(at: target)
    try await syncInstalledModelsWithSettings()
    return true
  }

  private func download(
    _ file: ModelFile,
    from baseURL: String,
    to destination: URL,
    onBytesWritten: (@Sendable (Int64) -> Void)?
  ) async throws {
    guard let sourceURL = URL(string: baseURL)?.appendingPathComponent(file.name) else {
      throw FridayError.modelNotFound
    }

    let (downloadedURL, response): (URL, URLResponse)
    do {
      (downloadedURL, response) = try await downloadSession.download(
        from: sourceURL,
        onBytesWritten: onBytesWritten
      )
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw FridayError.modelDownloadFailed("\(file.name): \(error.localizedDescription)")
    }
    defer {
      try? fileManager.removeItem(at: downloadedURL)
    }

    try Task.checkCancellation()

    guard let httpResponse = response as? HTTPURLResponse else {
      throw FridayError.modelDownloadFailed("\(file.name): unexpected response type")
    }
    guard (200...299).contains(httpResponse.statusCode) else {
      throw FridayError.modelDownloadFailed("\(file.name): HTTP \(httpResponse.statusCode)")
    }

    do {
      try verify(downloadedURL, against: file)
    } catch {
      throw FridayError.modelDownloadFailed("\(file.name): checksum mismatch")
    }

    if fileManager.fileExists(atPath: destination.path) {
      try fileManager.removeItem(at: destination)
    }
    try fileManager.moveItem(at: downloadedURL, to: destination)
  }

  private func copyBundledFileIfAvailable(
    _ tier: ModelTier,
    file: ModelFile,
    to destination: URL
  ) throws -> Bool {
    guard let resourceRootURL else {
      return false
    }

    let bundled = resourceRootURL
      .appendingPathComponent("models", isDirectory: true)
      .appendingPathComponent(tier.rawValue, isDirectory: true)
      .appendingPathComponent(file.name)
    guard fileManager.fileExists(atPath: bundled.path) else {
      return false
    }

    try fileManager.copyItem(at: bundled, to: destination)
    do {
      try verify(destination, against: file)
    } catch is CancellationError {
      try? fileManager.removeItem(at: destination)
      throw CancellationError()
    } catch {
      try? fileManager.removeItem(at: destination)
      throw error
    }
    return true
  }

  private func syncInstalledModelsWithSettings() async throws {
    let installed = ModelTier.allCases.filter(isInstalled)
    _ = await settingsStore.update { settings in
      settings.installedModels = installed
    }
  }

  private func allFilesPresent(_ descriptor: ModelDescriptor, in directory: URL) -> Bool {
    descriptor.files.allSatisfy {
      fileManager.fileExists(atPath: directory.appendingPathComponent($0.name).path)
    }
  }

  private func isValidHash(_ value: String) -> Bool {
    let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
    return value.count == 64 && value.rangeOfCharacter(from: allowed.inverted) == nil
  }

  /// Size first (cheap, catches truncated downloads), then SHA-256.
  private func verify(_ fileURL: URL, against file: ModelFile) throws {
    let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
    let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
    guard size == file.sizeBytes, try sha256(of: fileURL) == file.sha256.lowercased() else {
      throw FridayError.modelDownloadFailed("\(file.name): checksum mismatch")
    }
  }

  private func sha256(of fileURL: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer {
      try? handle.close()
    }

    var hasher = SHA256()
    while true {
      try Task.checkCancellation()
      let data = try handle.read(upToCount: 4_194_304) ?? Data()
      if data.isEmpty {
        break
      }
      hasher.update(data: data)
    }

    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }
}
