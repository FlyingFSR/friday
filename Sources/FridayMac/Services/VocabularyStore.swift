import Foundation

actor VocabularyStore {
  nonisolated let fileURL: URL
  private let directoryURL: URL
  private let fileManager: FileManager
  private let encoder: JSONEncoder
  private let decoder: JSONDecoder
  private(set) var lastLoadError: String?

  init(
    directoryURL: URL? = nil,
    fileManager: FileManager = .default
  ) {
    self.fileManager = fileManager
    if let directoryURL {
      self.directoryURL = directoryURL
    } else {
      let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      self.directoryURL = appSupport.appendingPathComponent("Friday", isDirectory: true)
    }
    self.fileURL = self.directoryURL.appendingPathComponent("vocabulary.json")
    self.encoder = JSONEncoder()
    self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    self.decoder = JSONDecoder()
  }

  /// Loads `vocabulary.json`. When the file is absent (a new install, or an upgrade from a
  /// version before 0.5.4) it seeds the clean default (`enableAIAndDevTerms: true`,
  /// `entries: []`): the maintainer's old hardcoded rewrites are not carried over to anyone.
  func load() async -> VocabularyConfiguration {
    do {
      try ensureDirectory()
      if fileManager.fileExists(atPath: fileURL.path) {
        let data = try Data(contentsOf: fileURL)
        let decoded = try decoder.decode(VocabularyConfiguration.self, from: data)
        lastLoadError = nil
        return decoded
      }

      let initial = VocabularyConfiguration.cleanDefault
      try persist(initial)
      lastLoadError = nil
      return initial
    } catch {
      // Never overwrite a user-edited file that currently has a JSON syntax error.
      lastLoadError = "vocabulary.json could not be parsed (\(error.localizedDescription)). Fix the file and click Reload from Disk."
      return VocabularyConfiguration.cleanDefault
    }
  }

  func save(_ configuration: VocabularyConfiguration) async {
    do {
      try ensureDirectory()
      try persist(configuration)
      lastLoadError = nil
    } catch {
      lastLoadError = "Failed to save vocabulary.json: \(error.localizedDescription)"
    }
  }

  /// Refuses to overwrite `vocabulary.json` if the on-disk file currently fails to parse,
  /// preventing Settings UI actions from wiping a user's hand-edited custom vocabulary.
  func update(_ mutate: (inout VocabularyConfiguration) -> Void) async -> VocabularyConfiguration {
    var current = await load()
    guard lastLoadError == nil else {
      return current
    }
    mutate(&current)
    await save(current)
    return current
  }

  private func ensureDirectory() throws {
    try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
  }

  private func persist(_ configuration: VocabularyConfiguration) throws {
    let data = try encoder.encode(configuration)
    try data.write(to: fileURL, options: [.atomic])
  }
}

actor InMemoryVocabularyStore: VocabularyStoreControlling {
  nonisolated let fileURL: URL
  private var configuration: VocabularyConfiguration
  var lastLoadError: String? { nil }

  init(
    initial: VocabularyConfiguration = .cleanDefault,
    fileURL: URL = FileManager.default.temporaryDirectory.appendingPathComponent("friday-test-vocabulary.json")
  ) {
    self.configuration = initial
    self.fileURL = fileURL
  }

  func load() async -> VocabularyConfiguration {
    configuration
  }

  func save(_ configuration: VocabularyConfiguration) async {
    self.configuration = configuration
  }

  func update(_ mutate: (inout VocabularyConfiguration) -> Void) async -> VocabularyConfiguration {
    mutate(&configuration)
    return configuration
  }
}
