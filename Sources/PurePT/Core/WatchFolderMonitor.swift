import Darwin
import Foundation
import PurePTCore

enum WatchFolderImportMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  case openAddSheet
  case autoAdd

  var id: String { rawValue }

  var label: String {
    switch self {
    case .openAddSheet: return L10n.string("Open Add Torrent Sheet")
    case .autoAdd: return L10n.string("Auto-Add Immediately")
    }
  }
}

struct WatchFolderSettings: Codable, Equatable, Sendable {
  var isEnabled: Bool = false
  var folderPath: String = ""
  var importMode: WatchFolderImportMode = .openAddSheet
  var autoAddDownloadDir: String = ""
  var autoAddPaused: Bool = false
  var moveToTrashAfterImport: Bool = false

  // Older settings only have the shared, explicitly configured directory.
  struct DiscoveredDestination: Codable, Equatable, Sendable {
    let engine: EngineKind
    let endpoint: String
    let path: String
  }

  private(set) var discoveredDestinations: [UUID: DiscoveredDestination]?

  private func discoveredDirectory(for profile: ServerProfile) -> String? {
    guard let destination = discoveredDestinations?[profile.id],
      destination.engine == profile.engine, destination.endpoint == profile.normalizedEndpointKey
    else { return nil }
    return destination.path
  }

  func autoAddDirectory(for profile: ServerProfile) -> String {
    discoveredDirectory(for: profile) ?? autoAddDownloadDir
  }

  mutating func setAutoAddDirectory(
    _ path: String, for profile: ServerProfile, discovered: Bool? = nil
  ) {
    // Typing a subfolder of a discovered path must not publish that path to other servers.
    let scoped = discovered ?? (discoveredDirectory(for: profile) != nil)
    if scoped && !path.isEmpty {
      if discoveredDestinations == nil { discoveredDestinations = [:] }
      discoveredDestinations?[profile.id] = DiscoveredDestination(
        engine: profile.engine, endpoint: profile.normalizedEndpointKey, path: path)
    } else {
      discoveredDestinations?[profile.id] = nil
      autoAddDownloadDir = path
    }
  }

  var trimmedFolderPath: String {
    folderPath.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var resolvedFolderURL: URL? {
    let trimmed = trimmedFolderPath
    guard !trimmed.isEmpty else { return nil }
    let expanded = (trimmed as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
  }

  func trimmedAutoAddDownloadDir(for profile: ServerProfile) -> String? {
    let trimmed = autoAddDirectory(for: profile).trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

enum WatchFolderStatus: Equatable, Sendable {
  case inactive
  case watching(String)
  case unavailable(String)

  var isWatching: Bool {
    if case .watching = self { return true }
    return false
  }
}

final class WatchFolderMonitor: @unchecked Sendable {
  typealias DiscoveryHandler = @Sendable ([ScannedTorrentFile]) -> Void
  typealias StatusHandler = @Sendable (WatchFolderStatus) -> Void
  typealias TorrentParser = @Sendable (URL) throws -> TorrentFileMetadata

  private static let maxTorrentFileSizeBytes: Int64 = 64 * 1024 * 1024

  struct FileSignature: Equatable, Sendable {
    let inode: ino_t
    let size: Int64
    let modificationTime: TimeInterval
    let isSymbolicLink: Bool

    init(
      inode: ino_t,
      size: Int64,
      modificationTime: TimeInterval,
      isSymbolicLink: Bool = false
    ) {
      self.inode = inode
      self.size = size
      self.modificationTime = modificationTime
      self.isSymbolicLink = isSymbolicLink
    }
  }

  private struct PendingParseState {
    var lastSignature: FileSignature
    var unchangedAttempts: Int
    var totalAttempts: Int
  }

  private struct RuntimeState {
    var generation: Int = 0
    var activeDirectoryURL: URL?
    var source: DispatchSourceFileSystemObject?
    var pendingScanWorkItem: DispatchWorkItem?
    var knownSignatures: [String: FileSignature] = [:]
    var pendingParseStates: [String: PendingParseState] = [:]
  }

  private let queue: DispatchQueue
  private let lock = NSLock()
  private var state = RuntimeState()
  private let debounceDelay: TimeInterval
  private let retryDelay: TimeInterval
  private let maxParseRetries: Int
  private var maxTotalParseRetries: Int { max(maxParseRetries * 10, 60) }
  private let parseTorrent: TorrentParser

  init(
    debounceDelay: TimeInterval = 0.25,
    retryDelay: TimeInterval = 0.30,
    maxParseRetries: Int = 15,
    parseTorrent: @escaping TorrentParser = { try TorrentFileParser.parse(url: $0) }
  ) {
    self.queue = DispatchQueue(label: "com.purept.watch-folder-monitor", qos: .utility)
    self.debounceDelay = max(0.01, debounceDelay)
    self.retryDelay = max(0.02, retryDelay)
    self.maxParseRetries = max(0, maxParseRetries)
    self.parseTorrent = parseTorrent
  }

  deinit {
    stop()
  }

  /// Starts watching `directoryURL` asynchronously on the monitor's `.utility` queue so callers
  /// on `@MainActor` never block on `FileManager`, `open()`, or initial directory enumeration.
  func startAsync(
    directoryURL: URL,
    onDiscovered: @escaping DiscoveryHandler,
    onStatusChange: @escaping StatusHandler
  ) {
    let startGeneration = beginStartGeneration()
    queue.async { [weak self] in
      guard let self else { return }
      _ = self.performStart(
        directoryURL: directoryURL,
        expectedGeneration: startGeneration,
        onDiscovered: onDiscovered,
        onStatusChange: onStatusChange
      )
    }
  }

  @discardableResult
  func start(
    directoryURL: URL,
    onDiscovered: @escaping @Sendable ([URL]) -> Void,
    onStatusChange: @escaping StatusHandler
  ) -> WatchFolderStatus {
    let startGeneration = beginStartGeneration()
    return performStart(
      directoryURL: directoryURL,
      expectedGeneration: startGeneration,
      onDiscovered: { onDiscovered($0.map(\.url)) },
      onStatusChange: onStatusChange
    )
  }

  private func beginStartGeneration() -> Int {
    let (sourceToCancel, workItemToCancel, nextGeneration):
      (
        DispatchSourceFileSystemObject?, DispatchWorkItem?, Int
      ) = lock.withLock {
        state.generation += 1
        let source = state.source
        let workItem = state.pendingScanWorkItem
        state.source = nil
        state.pendingScanWorkItem = nil
        state.activeDirectoryURL = nil
        state.knownSignatures = [:]
        state.pendingParseStates = [:]
        return (source, workItem, state.generation)
      }
    workItemToCancel?.cancel()
    sourceToCancel?.cancel()
    return nextGeneration
  }

  @discardableResult
  private func performStart(
    directoryURL: URL,
    expectedGeneration: Int,
    onDiscovered: @escaping DiscoveryHandler,
    onStatusChange: @escaping StatusHandler
  ) -> WatchFolderStatus {
    let isStillCurrent: Bool = lock.withLock { state.generation == expectedGeneration }
    guard isStillCurrent else { return .inactive }

    let standardizedURL = directoryURL.standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: standardizedURL.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      let stillValid: Bool = lock.withLock { state.generation == expectedGeneration }
      guard stillValid else { return .inactive }
      let status = WatchFolderStatus.unavailable(
        L10n.format("Folder does not exist: %@", standardizedURL.path)
      )
      onStatusChange(status)
      return status
    }

    let fileDescriptor = open(standardizedURL.path, O_EVTONLY)
    guard fileDescriptor >= 0 else {
      let stillValid: Bool = lock.withLock { state.generation == expectedGeneration }
      guard stillValid else { return .inactive }
      let reason = String(cString: strerror(errno))
      let status = WatchFolderStatus.unavailable(
        L10n.format("Cannot watch %@: %@", standardizedURL.path, reason)
      )
      onStatusChange(status)
      return status
    }

    let baseline = Self.snapshotTorrentFiles(in: standardizedURL)
    let claimed: Bool = lock.withLock {
      guard state.generation == expectedGeneration else { return false }
      state.activeDirectoryURL = standardizedURL
      state.knownSignatures = baseline
      state.pendingParseStates = [:]
      return true
    }

    guard claimed else {
      close(fileDescriptor)
      return .inactive
    }

    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fileDescriptor,
      eventMask: [.write, .extend, .rename, .delete, .revoke],
      queue: queue
    )

    let generation = expectedGeneration
    source.setCancelHandler {
      close(fileDescriptor)
    }

    source.setEventHandler { [weak self] in
      guard let self else { return }
      let flags = source.data
      if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
        let shouldReport = self.stopIfGenerationMatches(generation)
        if shouldReport {
          onStatusChange(
            .unavailable(
              L10n.format("Watched folder was moved or deleted: %@", standardizedURL.path)
            )
          )
        }
        return
      }
      self.scheduleScan(
        generation: generation,
        delay: self.debounceDelay,
        onDiscovered: onDiscovered
      )
    }

    source.resume()

    let published: Bool = lock.withLock {
      guard state.generation == generation else { return false }
      state.source = source
      return true
    }

    guard published else {
      source.cancel()
      return .inactive
    }

    let watching = WatchFolderStatus.watching(standardizedURL.path)
    onStatusChange(watching)
    return watching
  }

  func stop() {
    let toCancel: (source: DispatchSourceFileSystemObject?, workItem: DispatchWorkItem?) =
      lock.withLock {
        state.generation += 1
        state.activeDirectoryURL = nil
        let existingSource = state.source
        let existingWork = state.pendingScanWorkItem
        state.source = nil
        state.pendingScanWorkItem = nil
        state.knownSignatures = [:]
        state.pendingParseStates = [:]
        return (existingSource, existingWork)
      }
    toCancel.workItem?.cancel()
    toCancel.source?.cancel()
  }

  func triggerManualScanForTesting(onDiscovered: @escaping @Sendable ([URL]) -> Void) {
    let generation: Int? = lock.withLock {
      state.activeDirectoryURL == nil ? nil : state.generation
    }
    guard let generation else { return }
    queue.async { [weak self] in
      self?.performScan(generation: generation) { onDiscovered($0.map(\.url)) }
    }
  }

  private func stopIfGenerationMatches(_ generation: Int) -> Bool {
    let toCancel:
      (
        matched: Bool,
        source: DispatchSourceFileSystemObject?,
        workItem: DispatchWorkItem?
      ) = lock.withLock {
        guard state.generation == generation else {
          return (false, nil, nil)
        }
        state.generation += 1
        state.activeDirectoryURL = nil
        let existingSource = state.source
        let existingWork = state.pendingScanWorkItem
        state.source = nil
        state.pendingScanWorkItem = nil
        state.knownSignatures = [:]
        state.pendingParseStates = [:]
        return (true, existingSource, existingWork)
      }
    toCancel.workItem?.cancel()
    toCancel.source?.cancel()
    return toCancel.matched
  }

  private func scheduleScan(
    generation: Int,
    delay: TimeInterval,
    onDiscovered: @escaping DiscoveryHandler
  ) {
    let workItem = DispatchWorkItem { [weak self] in
      self?.performScan(generation: generation, onDiscovered: onDiscovered)
    }

    let previousWorkItem: DispatchWorkItem? = lock.withLock {
      guard state.generation == generation else { return nil }
      let previous = state.pendingScanWorkItem
      state.pendingScanWorkItem = workItem
      return previous
    }

    previousWorkItem?.cancel()

    let stillCurrent = lock.withLock { state.generation == generation }
    guard stillCurrent else {
      workItem.cancel()
      return
    }
    queue.asyncAfter(deadline: .now() + delay, execute: workItem)
  }

  private func performScan(generation: Int, onDiscovered: @escaping DiscoveryHandler) {
    let directoryURL: URL? = lock.withLock {
      guard state.generation == generation else { return nil }
      return state.activeDirectoryURL
    }
    guard let directoryURL else { return }

    let currentFiles = Self.listTorrentFiles(in: directoryURL)
    let currentPaths = Set(currentFiles.map(\.path))

    let (snapshotKnown, snapshotPending): ([String: FileSignature], [String: PendingParseState]) =
      lock.withLock {
        guard state.generation == generation else { return ([:], [:]) }
        state.knownSignatures = state.knownSignatures.filter { currentPaths.contains($0.key) }
        state.pendingParseStates = state.pendingParseStates.filter { currentPaths.contains($0.key) }
        return (state.knownSignatures, state.pendingParseStates)
      }

    var newlyReady: [ScannedTorrentFile] = []
    var signaturesToRecord: [String: FileSignature] = [:]
    var pendingUpdates: [String: PendingParseState] = [:]
    var pendingToClear: [String] = []
    var needsRetry = false

    for entry in currentFiles {
      if snapshotKnown[entry.path] == entry.signature {
        continue
      }

      let maxBytes = min(
        Int64(TorrentFileParser.maxTorrentFileBytes),
        Self.maxTorrentFileSizeBytes
      )
      if entry.signature.size > maxBytes {
        signaturesToRecord[entry.path] = entry.signature
        pendingToClear.append(entry.path)
        continue
      }

      if entry.signature.size > 0, (try? parseTorrent(entry.url)) != nil {
        let postParseSignature = Self.statRegularFileSignature(at: entry.url) ?? entry.signature
        signaturesToRecord[entry.path] = postParseSignature
        pendingToClear.append(entry.path)
        newlyReady.append(
          ScannedTorrentFile(url: entry.url, path: entry.path, signature: postParseSignature)
        )
      } else {
        let previous = snapshotPending[entry.path]
        let nextUnchanged: Int
        let nextTotal: Int
        if let previous {
          let signatureChanged = entry.signature != previous.lastSignature
          nextUnchanged = signatureChanged ? 0 : (previous.unchangedAttempts + 1)
          nextTotal = previous.totalAttempts + 1
        } else {
          nextUnchanged = 1
          nextTotal = 1
        }
        if nextUnchanged <= maxParseRetries && nextTotal < maxTotalParseRetries {
          pendingUpdates[entry.path] = PendingParseState(
            lastSignature: entry.signature,
            unchangedAttempts: nextUnchanged,
            totalAttempts: nextTotal
          )
          needsRetry = true
        } else {
          signaturesToRecord[entry.path] = entry.signature
          pendingToClear.append(entry.path)
        }
      }
    }

    let isStillActive: Bool = lock.withLock {
      guard state.generation == generation else { return false }
      for (path, signature) in signaturesToRecord {
        state.knownSignatures[path] = signature
      }
      for (path, pendingState) in pendingUpdates {
        state.pendingParseStates[path] = pendingState
      }
      for path in pendingToClear {
        state.pendingParseStates.removeValue(forKey: path)
      }
      return true
    }

    guard isStillActive else { return }

    if !newlyReady.isEmpty {
      let sorted = newlyReady.sorted {
        $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent)
          == .orderedAscending
      }
      onDiscovered(sorted)
    }

    if needsRetry {
      scheduleScan(generation: generation, delay: retryDelay, onDiscovered: onDiscovered)
    }
  }

  struct ScannedTorrentFile: Sendable {
    let url: URL
    let path: String
    let signature: FileSignature
  }

  private static func snapshotTorrentFiles(in directoryURL: URL) -> [String: FileSignature] {
    var result: [String: FileSignature] = [:]
    for entry in listTorrentFiles(in: directoryURL) {
      result[entry.path] = entry.signature
    }
    return result
  }

  static func statRegularFileSignature(at url: URL) -> FileSignature? {
    var linkStatInfo = stat()
    guard lstat(url.path, &linkStatInfo) == 0 else { return nil }
    let linkMode = linkStatInfo.st_mode & S_IFMT
    guard linkMode == S_IFREG || linkMode == S_IFLNK else { return nil }
    let isSymbolicLink = linkMode == S_IFLNK

    var statInfo = stat()
    guard stat(url.path, &statInfo) == 0 else { return nil }
    guard (statInfo.st_mode & S_IFMT) == S_IFREG else { return nil }
    let size = Int64(statInfo.st_size)
    let modTime =
      TimeInterval(statInfo.st_mtimespec.tv_sec)
      + TimeInterval(statInfo.st_mtimespec.tv_nsec) / 1_000_000_000
    return FileSignature(
      inode: statInfo.st_ino,
      size: size,
      modificationTime: modTime,
      isSymbolicLink: isSymbolicLink
    )
  }

  private static func listTorrentFiles(in directoryURL: URL) -> [ScannedTorrentFile] {
    guard
      let urls = try? FileManager.default.contentsOfDirectory(
        at: directoryURL,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
      )
    else {
      return []
    }

    var files: [ScannedTorrentFile] = []
    for url in urls {
      guard url.pathExtension.lowercased() == "torrent",
        !url.lastPathComponent.hasPrefix(".")
      else {
        continue
      }
      guard let signature = statRegularFileSignature(at: url) else {
        continue
      }
      let standardized = url.standardizedFileURL
      files.append(
        ScannedTorrentFile(
          url: standardized,
          path: standardized.path,
          signature: signature
        )
      )
    }
    return files
  }
}
