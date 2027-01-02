import Foundation
import Observation

/// Input source accepted by the reusable mobile import flow (manual sheet and Share Extension).
public enum MobileImportInput: Equatable, Sendable {
  /// Local `.torrent` file URL. Set `cleanupTemporaryFile` when stored in a temporary inbox.
  case torrentFile(URL, cleanupTemporaryFile: Bool = false)
  /// Raw `.torrent` file bytes with an optional display name and temporary file URL to delete.
  case torrentData(Data, sourceName: String? = nil, temporaryFileURL: URL? = nil)
  /// Pasted or shared `magnet:` URI string.
  case magnetURI(String)
}

/// Safe cleanup utility scoped strictly to files inside the system temporary directory.
public enum MobileImportTempFileCleaner: Sendable {
  /// Copies a `.torrent` file (including security-scoped URLs) into a unique temporary file.
  public static func copyToTemporaryFile(
    from sourceURL: URL,
    maxBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) throws -> URL {
    let data = try readTorrentData(from: sourceURL, maxBytes: maxBytes)
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePTImports", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let destURL = tempDir.appendingPathComponent("\(UUID().uuidString).torrent")
    try data.write(to: destURL, options: .atomic)
    return destURL
  }

  /// Reads a security-scoped attachment while the provider URL is still valid.
  public static func readTorrentData(from sourceURL: URL, maxBytes: Int) throws -> Data {
    let safeMaxBytes = max(0, maxBytes)
    let didAccess = sourceURL.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        sourceURL.stopAccessingSecurityScopedResource()
      }
    }

    if let fileSize = try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      fileSize > safeMaxBytes
    {
      throw TorrentFileParser.ParseError.fileTooLarge(maxBytes: safeMaxBytes)
    }

    let data: Data
    do {
      let handle = try FileHandle(forReadingFrom: sourceURL)
      defer { try? handle.close() }
      let readLimit = safeMaxBytes < Int.max ? safeMaxBytes + 1 : Int.max
      data = try handle.read(upToCount: readLimit) ?? Data()
    } catch {
      throw TorrentFileParser.ParseError.unreadableFile(error.localizedDescription)
    }

    guard data.count <= safeMaxBytes else {
      throw TorrentFileParser.ParseError.fileTooLarge(maxBytes: safeMaxBytes)
    }
    return data
  }

  /// Returns `true` when `url` resolves strictly inside `FileManager.default.temporaryDirectory`.
  public static func isTemporaryURL(_ url: URL) -> Bool {
    guard url.isFileURL else { return false }
    let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL
      .resolvingSymlinksInPath()
    let candidate = url.standardizedFileURL.resolvingSymlinksInPath()
    let tempPrefix = tempRoot.path.hasSuffix("/") ? tempRoot.path : tempRoot.path + "/"
    return candidate.path.hasPrefix(tempPrefix)
  }

  /// Idempotently removes any supplied URLs that reside inside the temporary directory.
  @discardableResult
  public static func removeTemporaryFiles(_ urls: [URL]) -> Int {
    let fm = FileManager.default
    var removedCount = 0
    for url in Set(urls) where isTemporaryURL(url) {
      if fm.fileExists(atPath: url.path) {
        if (try? fm.removeItem(at: url)) != nil {
          removedCount += 1
        }
      }
    }
    return removedCount
  }
}

/// Precomputed non-padding file metadata prepared once per `.torrent` source.
public struct MobileImportPayloadIndex: Equatable, Sendable {
  /// Non-padding files in original metadata order.
  public let payloadFiles: [TorrentParsedFile]
  /// Valid file indices belonging to `payloadFiles`.
  public let payloadIndices: Set<Int>
  /// Non-negative byte length lookup keyed by payload file index.
  public let fileLengthsByIndex: [Int: Int64]
  /// Saturating sum of bytes across all payload files.
  public let totalBytes: Int64
  /// Number of BEP 47 padding files excluded from `payloadFiles`.
  public let paddingExcludedCount: Int

  /// Builds a payload index from parsed torrent files in a single pass.
  public init(files: [TorrentParsedFile]) {
    var payload: [TorrentParsedFile] = []
    var indices = Set<Int>()
    var lengths: [Int: Int64] = [:]
    var total: Int64 = 0
    var paddingCount = 0
    payload.reserveCapacity(files.count)
    indices.reserveCapacity(files.count)
    lengths.reserveCapacity(files.count)
    for file in files {
      if file.isPadding {
        paddingCount += 1
        continue
      }
      let length = max(0, file.length)
      payload.append(file)
      indices.insert(file.index)
      lengths[file.index] = length
      total = total.saturatingAdding(length)
    }
    self.payloadFiles = payload
    self.payloadIndices = indices
    self.fileLengthsByIndex = lengths
    self.totalBytes = total
    self.paddingExcludedCount = paddingCount
  }

  /// Computes selected payload file count and saturating byte total for `selection`.
  public func totals(for selection: MobileImportFileSelection) -> (count: Int, bytes: Int64) {
    if selection.baseWanted.isEmpty && selection.toggledIndices.isEmpty {
      return (0, 0)
    }
    var count = 0
    var bytes: Int64 = 0
    if selection.toggledIndices.isEmpty {
      for index in selection.baseWanted {
        guard let length = fileLengthsByIndex[index] else { continue }
        count += 1
        bytes = bytes.saturatingAdding(length)
      }
      return (count, bytes)
    }
    for index in selection.baseWanted where !selection.toggledIndices.contains(index) {
      guard let length = fileLengthsByIndex[index] else { continue }
      count += 1
      bytes = bytes.saturatingAdding(length)
    }
    for index in selection.toggledIndices where !selection.baseWanted.contains(index) {
      guard let length = fileLengthsByIndex[index] else { continue }
      count += 1
      bytes = bytes.saturatingAdding(length)
    }
    return (count, bytes)
  }
}

/// Per-file wanted state and download priority selection for a `.torrent` import.
public struct MobileImportFileSelection: Equatable, Sendable {
  fileprivate var baseWanted: Set<Int>
  fileprivate var toggledIndices: Set<Int>
  /// Explicit priorities assigned per file index (omitted entries default to `.normal`).
  public private(set) var priorities: [Int: TorrentFilePriority]

  /// Indices of files currently selected for download.
  public var wantedIndices: Set<Int> {
    if toggledIndices.isEmpty {
      return baseWanted
    }
    return baseWanted.symmetricDifference(toggledIndices)
  }

  /// Creates a selection with all non-padding files wanted at `.normal` priority.
  public init(files: [TorrentParsedFile]) {
    self.baseWanted = Set(files.filter { !$0.isPadding }.map(\.index))
    self.toggledIndices = []
    self.priorities = [:]
  }

  /// Creates an explicit selection state.
  public init(wantedIndices: Set<Int>, priorities: [Int: TorrentFilePriority] = [:]) {
    self.baseWanted = wantedIndices
    self.toggledIndices = []
    self.priorities = priorities
  }

  fileprivate init(
    baseWanted: Set<Int>,
    toggledIndices: Set<Int>,
    priorities: [Int: TorrentFilePriority]
  ) {
    self.baseWanted = baseWanted
    self.toggledIndices = toggledIndices
    self.priorities = priorities
  }

  /// Compares two selections by their logical wanted set and explicit priorities.
  public static func == (lhs: MobileImportFileSelection, rhs: MobileImportFileSelection) -> Bool {
    if lhs.priorities != rhs.priorities {
      return false
    }
    if lhs.toggledIndices.isEmpty && rhs.toggledIndices.isEmpty {
      return lhs.baseWanted == rhs.baseWanted
    }
    if lhs.baseWanted == rhs.baseWanted {
      return lhs.toggledIndices == rhs.toggledIndices
    }
    return lhs.wantedIndices == rhs.wantedIndices
  }

  /// Empty selection state used when file metadata is unavailable (such as magnets).
  public static let empty = MobileImportFileSelection(wantedIndices: [], priorities: [:])

  /// Returns whether the file at `index` is selected for download.
  public func isWanted(_ index: Int) -> Bool {
    baseWanted.contains(index) != toggledIndices.contains(index)
  }

  /// Updates whether the file at `index` is wanted in O(1) without copying `baseWanted`.
  public mutating func setWanted(_ wanted: Bool, for index: Int) {
    if wanted == baseWanted.contains(index) {
      toggledIndices.remove(index)
    } else {
      toggledIndices.insert(index)
    }
  }

  /// Updates whether all supplied file indices are wanted.
  public mutating func setWanted(_ wanted: Bool, for indices: some Sequence<Int>) {
    for index in indices {
      setWanted(wanted, for: index)
    }
  }

  /// Selects all non-padding files in `files`.
  public mutating func selectAll(files: [TorrentParsedFile]) {
    baseWanted = Set(files.filter { !$0.isPadding }.map(\.index))
    toggledIndices = []
  }

  /// Selects all precomputed payload file indices without rescanning file metadata.
  public mutating func selectAll(payloadIndices: Set<Int>) {
    baseWanted = payloadIndices
    toggledIndices = []
  }

  /// Deselects every file.
  public mutating func deselectAll() {
    baseWanted = []
    toggledIndices = []
  }

  /// Returns the priority for `index`, defaulting to `.normal`.
  public func priority(for index: Int) -> TorrentFilePriority {
    priorities[index] ?? .normal
  }

  /// Assigns `priority` to `index` (removing explicit storage for `.normal`).
  public mutating func setPriority(_ priority: TorrentFilePriority, for index: Int) {
    if priority == .normal {
      priorities.removeValue(forKey: index)
    } else {
      priorities[index] = priority
    }
  }

  /// Sorted file indices excluded from download across `allFiles`.
  public func unwantedIndices(allFiles: [TorrentParsedFile]) -> [Int] {
    allFiles.compactMap { file in
      isWanted(file.index) ? nil : file.index
    }.sorted()
  }

  /// Wanted non-padding file indices grouped by non-default priority (`.high`, `.low`).
  public func nonDefaultPriorities(allFiles: [TorrentParsedFile]) -> [TorrentFilePriority: [Int]] {
    var grouped: [TorrentFilePriority: [Int]] = [:]
    for file in allFiles where !file.isPadding && isWanted(file.index) {
      let level = priority(for: file.index)
      if level != .normal {
        grouped[level, default: []].append(file.index)
      }
    }
    for (level, indices) in grouped {
      grouped[level] = indices.sorted()
    }
    return grouped
  }

  /// True when at least one non-padding file is selected.
  public func hasSelectedPayloadFile(allFiles: [TorrentParsedFile]) -> Bool {
    allFiles.contains { !$0.isPadding && isWanted($0.index) }
  }

  /// True when at least one non-padding file is deselected.
  public func isPartialSelection(allFiles: [TorrentParsedFile]) -> Bool {
    allFiles.contains { !$0.isPadding && !isWanted($0.index) }
  }

  /// Number of selected non-padding files.
  public func selectedFileCount(allFiles: [TorrentParsedFile]) -> Int {
    allFiles.reduce(0) { count, file in
      count + (!file.isPadding && isWanted(file.index) ? 1 : 0)
    }
  }

  /// Saturating sum of bytes for selected non-padding files.
  public func selectedBytes(allFiles: [TorrentParsedFile]) -> Int64 {
    allFiles.reduce(0) { total, file in
      guard !file.isPadding && isWanted(file.index) else { return total }
      return total.saturatingAdding(max(0, file.length))
    }
  }

  /// Returns a selection filtered to non-padding files and priorities supported by the target.
  public func compatible(
    with files: [TorrentParsedFile],
    supportedPriorities: [TorrentFilePriority]
  ) -> MobileImportFileSelection {
    let payloadIndices = Set(files.filter { !$0.isPadding }.map(\.index))
    return compatible(
      with: payloadIndices,
      supportedPriorities: Set(supportedPriorities)
    )
  }

  /// Returns a selection filtered to precomputed payload indices and target-supported priorities.
  public func compatible(
    with payloadIndices: Set<Int>,
    supportedPriorities: Set<TorrentFilePriority>
  ) -> MobileImportFileSelection {
    let filteredBase = baseWanted.intersection(payloadIndices)
    let filteredToggled = toggledIndices.filter { payloadIndices.contains($0) }
    var filteredPriorities: [Int: TorrentFilePriority] = [:]
    for (index, priority) in priorities
    where payloadIndices.contains(index) && priority != .normal
      && supportedPriorities.contains(priority)
    {
      filteredPriorities[index] = priority
    }
    return MobileImportFileSelection(
      baseWanted: filteredBase,
      toggledIndices: filteredToggled,
      priorities: filteredPriorities
    )
  }
}

/// Summary of an existing remote transfer matching the imported infohash.
public struct ExistingTorrentMatch: Equatable, Sendable {
  /// Canonical identifier of the existing remote transfer.
  public let id: TorrentID
  /// Passkey-redacted display name of the existing transfer.
  public let redactedName: String
  /// Localized status label of the existing transfer.
  public let statusLabel: String
  /// Human-readable explanation of why submitting again would duplicate this transfer.
  public let explanation: String

  /// Creates an `ExistingTorrentMatch`.
  public init(id: TorrentID, redactedName: String, statusLabel: String, explanation: String) {
    self.id = id
    self.redactedName = redactedName
    self.statusLabel = statusLabel
    self.explanation = explanation
  }
}

/// Typed, redacted errors emitted during mobile import validation or submission.
public enum MobileImportValidationError: LocalizedError, Equatable, Sendable {
  /// No file or magnet link was supplied.
  case emptyInput
  /// Input is not a valid `.torrent` file or `magnet:` URI.
  case unsupportedInput(String)
  /// Magnet URI is malformed or missing a supported infohash.
  case invalidMagnetURI(String)
  /// `.torrent` file could not be read or failed bencode validation.
  case invalidTorrentFile(String)
  /// User deselected every payload file in a `.torrent` import.
  case noFilesSelected
  /// Manual destination directory contained invalid control characters.
  case invalidDestinationDirectory
  /// No active server profile is configured or credentials are unavailable.
  case serverUnavailable(String)
  /// PT Safe Mode blocked starting the transfer immediately on an unverified daemon.
  case ptSafeModeBlocked(String)
  /// Another submission for the same transfer is already in progress.
  case duplicateSubmissionInFlight
  /// Requested category is not supported by the target backend engine.
  case unsupportedCategory(String)
  /// Requested category does not exist on the target server.
  case unavailableCategory(String)
  /// Selected labels cannot be applied safely to the current server.
  case labelsUnavailable(String)
  /// Active server profile or epoch changed while preparing or submitting.
  case serverChanged
  /// Daemon rejected or failed to add the transfer.
  case submissionFailed(String)
  /// Torrent was added paused, but applying custom file priorities failed.
  case partialPriorityFailure(name: String, detail: String)
  /// Import was cancelled before RPC dispatch.
  case cancelled

  /// Localized, redacted description suitable for UI presentation.
  public var errorDescription: String? {
    switch self {
    case .emptyInput:
      return L10n.string("Select a .torrent file or paste a magnet: link to continue.")
    case .unsupportedInput(let detail),
      .invalidMagnetURI(let detail),
      .invalidTorrentFile(let detail),
      .serverUnavailable(let detail),
      .labelsUnavailable(let detail),
      .ptSafeModeBlocked(let detail),
      .submissionFailed(let detail):
      return detail
    case .noFilesSelected:
      return L10n.string("Select at least one file before adding this torrent.")
    case .invalidDestinationDirectory:
      return L10n.string("The remote destination path contains invalid characters.")
    case .duplicateSubmissionInFlight:
      return L10n.string("This transfer is already being submitted. Please wait.")
    case .unsupportedCategory(let category):
      return L10n.format(
        "Category \"%@\" cannot be applied because this server does not support categories.",
        SensitiveTextRedactor.redactSensitiveText(category)
      )
    case .unavailableCategory(let category):
      return L10n.format(
        "Category \"%@\" is not available on this server. Choose an existing category or clear it.",
        SensitiveTextRedactor.redactSensitiveText(category)
      )
    case .serverChanged:
      return L10n.string("The active server changed before the transfer was added. Try again.")
    case .partialPriorityFailure(let name, let detail):
      return L10n.format(
        "%@ was added paused because file priorities could not be applied: %@",
        name,
        detail
      )
    case .cancelled:
      return L10n.string("Import cancelled.")
    }
  }
}

/// Validated source metadata prepared for preview and submission.
public struct MobileImportPreparedSource: Equatable, Sendable {
  /// Safety-check source enum passed to `MobileSafetyGuard.prepareImport`.
  public let source: SafetyImportSource
  /// Parsed `.torrent` metadata when importing a `.torrent` file.
  public let metadata: TorrentFileMetadata?
  /// Normalized magnet URI when importing a `magnet:` link.
  public let magnetURI: String?
  /// Lowercase hexadecimal infohash when available.
  public let infoHash: String?
  /// Redacted display title safe for UI and cross-process surfaces.
  public let displayName: String
  /// Registered temporary file URLs to delete upon completion or cancellation.
  public let temporaryFileURLs: [URL]
  /// Whether individual file selection is available prior to submission.
  public let supportsFileSelection: Bool
  /// Whether individual file priorities can be applied prior to start.
  public let supportsFilePriorities: Bool
  /// Explanation shown when magnet metadata is unavailable before adding.
  public let magnetPendingMetadataNotice: String?
  /// Number of BEP 47 padding files excluded by default from selection.
  public let paddingExcludedCount: Int
  /// Precomputed non-padding file metadata prepared once per `.torrent` source.
  public let payloadIndex: MobileImportPayloadIndex?

  var hybridInfoHashV2: String? {
    metadata?.hybridInfoHashV2
      ?? magnetURI.flatMap {
        MagnetLinkParser.parseIdentities($0)?.hybridInfoHashV2
      }
  }

  /// Stable deduplication key for preventing concurrent duplicate submissions.
  public var submissionKey: String {
    if let infoHash, !infoHash.isEmpty {
      return "hash:\(infoHash.lowercased())"
    }
    if let magnetURI {
      return "magnet:\(magnetURI)"
    }
    return "title:\(displayName)"
  }

  /// Creates a `MobileImportPreparedSource`.
  public init(
    source: SafetyImportSource,
    metadata: TorrentFileMetadata?,
    magnetURI: String?,
    infoHash: String?,
    displayName: String,
    temporaryFileURLs: [URL],
    supportsFileSelection: Bool,
    supportsFilePriorities: Bool,
    magnetPendingMetadataNotice: String?,
    paddingExcludedCount: Int,
    payloadIndex: MobileImportPayloadIndex? = nil
  ) {
    self.source = source
    self.metadata = metadata
    self.magnetURI = magnetURI
    self.infoHash = infoHash
    self.displayName = displayName
    self.temporaryFileURLs = temporaryFileURLs
    self.supportsFileSelection = supportsFileSelection
    self.supportsFilePriorities = supportsFilePriorities
    self.magnetPendingMetadataNotice = magnetPendingMetadataNotice
    self.paddingExcludedCount = paddingExcludedCount
    self.payloadIndex =
      payloadIndex
      ?? (supportsFileSelection ? metadata.map { MobileImportPayloadIndex(files: $0.files) } : nil)
  }

  /// Returns a copy with `displayName` re-redacted for `secrets` without re-parsing metadata.
  public func redacted(
    secrets: [String],
    temporaryFileURLs: [URL]? = nil
  ) -> MobileImportPreparedSource {
    let safeDisplayName: String
    if let metadata {
      let safeTitle = SafetyRedactor.sharedTitle(metadata.name, secrets: secrets)
      safeDisplayName = safeTitle.isEmpty ? L10n.string("Untitled Torrent") : safeTitle
    } else if let magnetURI, let parsed = MagnetLinkParser.parse(magnetURI) {
      let rawTitle = parsed.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let safeTitle = SafetyRedactor.sharedTitle(rawTitle, secrets: secrets)
      safeDisplayName = safeTitle.isEmpty ? L10n.string("Magnet Transfer") : safeTitle
    } else {
      safeDisplayName = SafetyRedactor.sharedTitle(displayName, secrets: secrets)
    }
    return MobileImportPreparedSource(
      source: source,
      metadata: metadata,
      magnetURI: magnetURI,
      infoHash: infoHash,
      displayName: safeDisplayName,
      temporaryFileURLs: temporaryFileURLs ?? self.temporaryFileURLs,
      supportsFileSelection: supportsFileSelection,
      supportsFilePriorities: supportsFilePriorities,
      magnetPendingMetadataNotice: magnetPendingMetadataNotice,
      paddingExcludedCount: paddingExcludedCount,
      payloadIndex: payloadIndex
    )
  }
}

/// Complete, redacted preview snapshot reviewed before adding a remote transfer.
public struct MobileImportPreview: Equatable, Sendable {
  /// Validated `.torrent` or `magnet:` source details.
  public let prepared: MobileImportPreparedSource
  /// Fresh PT Safe Mode and H&R preflight report from `MobileSafetyGuard`.
  public let safetyReport: ImportSafetyReport
  /// Normalized remote destination directory, or `nil` to use the daemon default.
  public fileprivate(set) var destinationDir: String?
  /// Suggested remote directories merged from daemon default, presets, and active tasks.
  public let directorySuggestions: [DownloadDirectorySuggestion]
  /// Matching task already present on the server, if detected during preview.
  public let existingTaskMatch: ExistingTorrentMatch?
  /// Whether the user requested immediate start after adding.
  public let startImmediately: Bool
  /// Per-file wanted state and priority selection (for `.torrent` imports).
  public let fileSelection: MobileImportFileSelection
  /// Cached number of selected non-padding files.
  public let selectedFileCount: Int
  /// Cached saturating sum of bytes for selected non-padding files.
  public let selectedBytes: Int64
  /// File download priorities supported by the target backend engine.
  public let supportedFilePriorities: [TorrentFilePriority]

  /// True when at least one non-padding file is selected.
  public var hasSelectedPayloadFile: Bool {
    selectedFileCount > 0
  }
  /// Explanation of backend or source capability limitations, if any.
  public let capabilitiesNotice: String?
  /// Automatic rule preview evaluating categories, labels, and presets for this import.
  public fileprivate(set) var autoClassification: MobileAutoCategoryPreview
  /// Selected category override or resolved automatic category (`nil` means uncategorized).
  public let selectedCategory: String?
  /// Selected label overrides or resolved automatic labels.
  public let selectedLabels: [String]
  /// True when the user explicitly overrode the category before submitting.
  public let isCategoryOverridden: Bool
  /// True when the user explicitly overrode the labels before submitting.
  public let isLabelsOverridden: Bool
  /// True when the user explicitly overrode the destination directory before submitting.
  public let isDestinationOverridden: Bool
  /// True when the destination came from an explicit override or a rule's directory preset.
  public fileprivate(set) var isDestinationExplicitOrPreset: Bool

  fileprivate let binding: BackendProfileBinding

  fileprivate init(
    binding: BackendProfileBinding,
    prepared: MobileImportPreparedSource,
    safetyReport: ImportSafetyReport,
    destinationDir: String?,
    directorySuggestions: [DownloadDirectorySuggestion],
    existingTaskMatch: ExistingTorrentMatch?,
    startImmediately: Bool,
    fileSelection: MobileImportFileSelection,
    selectedFileCount: Int? = nil,
    selectedBytes: Int64? = nil,
    supportedFilePriorities: [TorrentFilePriority] = TorrentFilePriority.allCases,
    capabilitiesNotice: String?,
    autoClassification: MobileAutoCategoryPreview = .none,
    selectedCategory: String? = nil,
    selectedLabels: [String] = [],
    isCategoryOverridden: Bool = false,
    isLabelsOverridden: Bool = false,
    isDestinationOverridden: Bool = false,
    isDestinationExplicitOrPreset: Bool = false
  ) {
    self.binding = binding
    self.prepared = prepared
    self.safetyReport = safetyReport
    self.destinationDir = destinationDir
    self.directorySuggestions = directorySuggestions
    self.existingTaskMatch = existingTaskMatch
    self.startImmediately = startImmediately
    self.fileSelection = fileSelection
    if let selectedFileCount, let selectedBytes {
      self.selectedFileCount = selectedFileCount
      self.selectedBytes = selectedBytes
    } else if let payloadIndex = prepared.payloadIndex {
      let totals = payloadIndex.totals(for: fileSelection)
      self.selectedFileCount = totals.count
      self.selectedBytes = totals.bytes
    } else if let files = prepared.metadata?.files {
      self.selectedFileCount = fileSelection.selectedFileCount(allFiles: files)
      self.selectedBytes = fileSelection.selectedBytes(allFiles: files)
    } else {
      self.selectedFileCount = 0
      self.selectedBytes = 0
    }
    self.supportedFilePriorities = supportedFilePriorities
    self.capabilitiesNotice = capabilitiesNotice
    self.autoClassification = autoClassification
    self.selectedCategory = selectedCategory
    self.selectedLabels = selectedLabels
    self.isCategoryOverridden = isCategoryOverridden
    self.isLabelsOverridden = isLabelsOverridden
    self.isDestinationOverridden = isDestinationOverridden
    self.isDestinationExplicitOrPreset = isDestinationExplicitOrPreset
  }

  /// qBittorrent chooses the path according to its category and management settings.
  public var usesCategoryRouting: Bool {
    selectedCategory != nil && !isDestinationExplicitOrPreset
  }

  fileprivate var defaultDirectory: String? {
    directorySuggestions.first { $0.source == .daemonDefault }?.path
  }

  /// Returns a copy with an updated remote destination directory.
  public func withDestinationDir(_ raw: String?) -> MobileImportPreview {
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
    return MobileImportPreview(
      binding: binding,
      prepared: prepared,
      safetyReport: safetyReport,
      destinationDir: normalized,
      directorySuggestions: directorySuggestions,
      existingTaskMatch: existingTaskMatch,
      startImmediately: startImmediately,
      fileSelection: fileSelection,
      selectedFileCount: selectedFileCount,
      selectedBytes: selectedBytes,
      supportedFilePriorities: supportedFilePriorities,
      capabilitiesNotice: capabilitiesNotice,
      autoClassification: autoClassification,
      selectedCategory: selectedCategory,
      selectedLabels: selectedLabels,
      isCategoryOverridden: isCategoryOverridden,
      isLabelsOverridden: isLabelsOverridden,
      isDestinationOverridden: true,
      isDestinationExplicitOrPreset: normalized != nil
    )
  }

  /// Returns a copy with an updated start state.
  public func withStartImmediately(_ start: Bool) -> MobileImportPreview {
    MobileImportPreview(
      binding: binding,
      prepared: prepared,
      safetyReport: safetyReport,
      destinationDir: destinationDir,
      directorySuggestions: directorySuggestions,
      existingTaskMatch: existingTaskMatch,
      startImmediately: start,
      fileSelection: fileSelection,
      selectedFileCount: selectedFileCount,
      selectedBytes: selectedBytes,
      supportedFilePriorities: supportedFilePriorities,
      capabilitiesNotice: capabilitiesNotice,
      autoClassification: autoClassification,
      selectedCategory: selectedCategory,
      selectedLabels: selectedLabels,
      isCategoryOverridden: isCategoryOverridden,
      isLabelsOverridden: isLabelsOverridden,
      isDestinationOverridden: isDestinationOverridden,
      isDestinationExplicitOrPreset: isDestinationExplicitOrPreset
    )
  }

  /// Returns a copy with an updated file selection and recomputed totals.
  public func withFileSelection(_ selection: MobileImportFileSelection) -> MobileImportPreview {
    MobileImportPreview(
      binding: binding,
      prepared: prepared,
      safetyReport: safetyReport,
      destinationDir: destinationDir,
      directorySuggestions: directorySuggestions,
      existingTaskMatch: existingTaskMatch,
      startImmediately: startImmediately,
      fileSelection: selection,
      supportedFilePriorities: supportedFilePriorities,
      capabilitiesNotice: capabilitiesNotice,
      autoClassification: autoClassification,
      selectedCategory: selectedCategory,
      selectedLabels: selectedLabels,
      isCategoryOverridden: isCategoryOverridden,
      isLabelsOverridden: isLabelsOverridden,
      isDestinationOverridden: isDestinationOverridden,
      isDestinationExplicitOrPreset: isDestinationExplicitOrPreset
    )
  }

  /// Returns a copy with an updated file selection and precomputed cached totals.
  public func withFileSelection(
    _ selection: MobileImportFileSelection,
    selectedFileCount: Int,
    selectedBytes: Int64
  ) -> MobileImportPreview {
    MobileImportPreview(
      binding: binding,
      prepared: prepared,
      safetyReport: safetyReport,
      destinationDir: destinationDir,
      directorySuggestions: directorySuggestions,
      existingTaskMatch: existingTaskMatch,
      startImmediately: startImmediately,
      fileSelection: selection,
      selectedFileCount: selectedFileCount,
      selectedBytes: selectedBytes,
      supportedFilePriorities: supportedFilePriorities,
      capabilitiesNotice: capabilitiesNotice,
      autoClassification: autoClassification,
      selectedCategory: selectedCategory,
      selectedLabels: selectedLabels,
      isCategoryOverridden: isCategoryOverridden,
      isLabelsOverridden: isLabelsOverridden,
      isDestinationOverridden: isDestinationOverridden,
      isDestinationExplicitOrPreset: isDestinationExplicitOrPreset
    )
  }

  /// Returns a copy with an overridden category choice (`nil` clears to uncategorized).
  public func withCategory(_ raw: String?) -> MobileImportPreview {
    let category = TorrentCategoryUtility.normalizeName(raw)
    return MobileImportPreview(
      binding: binding,
      prepared: prepared,
      safetyReport: safetyReport,
      destinationDir: isDestinationExplicitOrPreset || isDestinationOverridden
        ? destinationDir : (category == nil ? defaultDirectory : nil),
      directorySuggestions: directorySuggestions,
      existingTaskMatch: existingTaskMatch,
      startImmediately: startImmediately,
      fileSelection: fileSelection,
      selectedFileCount: selectedFileCount,
      selectedBytes: selectedBytes,
      supportedFilePriorities: supportedFilePriorities,
      capabilitiesNotice: capabilitiesNotice,
      autoClassification: autoClassification,
      selectedCategory: category,
      selectedLabels: selectedLabels,
      isCategoryOverridden: true,
      isLabelsOverridden: isLabelsOverridden,
      isDestinationOverridden: isDestinationOverridden,
      isDestinationExplicitOrPreset: isDestinationExplicitOrPreset
    )
  }

  /// Returns a copy with overridden normalized labels.
  public func withLabels(_ raw: [String]) -> MobileImportPreview {
    MobileImportPreview(
      binding: binding,
      prepared: prepared,
      safetyReport: safetyReport,
      destinationDir: destinationDir,
      directorySuggestions: directorySuggestions,
      existingTaskMatch: existingTaskMatch,
      startImmediately: startImmediately,
      fileSelection: fileSelection,
      selectedFileCount: selectedFileCount,
      selectedBytes: selectedBytes,
      supportedFilePriorities: supportedFilePriorities,
      capabilitiesNotice: capabilitiesNotice,
      autoClassification: autoClassification,
      selectedCategory: selectedCategory,
      selectedLabels: TorrentLabelUtility.normalizeList(raw),
      isCategoryOverridden: isCategoryOverridden,
      isLabelsOverridden: true,
      isDestinationOverridden: isDestinationOverridden,
      isDestinationExplicitOrPreset: isDestinationExplicitOrPreset
    )
  }
}

/// Terminal outcome of submitting an import preview to a remote backend.
public enum MobileImportSubmissionOutcome: Equatable, Sendable {
  /// Transfer was added successfully (with an optional non-fatal warning).
  case added(result: AddTorrentResult, warningMessage: String?)
  /// Transfer already existed on the server; no duplicate was created and existing state kept.
  case duplicate(existing: AddTorrentResult, explanation: String)
  /// Connection was lost or timed out during submission; user should refresh before retrying.
  case uncertainAfterConnectionLoss(infoHash: String?, explanation: String)
  /// The daemon accepted the upload request but did not establish which transfer was created.
  case unconfirmedUpload
  /// Submission was cancelled before RPC dispatch.
  case cancelled
}

/// Stateless, cross-platform validation and submission helpers for manual and Share imports.
public enum MobileTorrentImporter: Sendable {
  /// Redacts server-provided paths and names for presentation without changing RPC values.
  public static func displayText(_ value: String, secrets: [String]) -> String {
    let title = SafetyRedactor.sharedTitle(value, secrets: secrets)
    return title.isEmpty && !value.isEmpty ? "REDACTED" : title
  }

  /// Parses and validates a raw `.torrent` file, data buffer, or `magnet:` URI.
  public static func parseInput(
    _ input: MobileImportInput,
    secrets: [String] = [],
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) throws(MobileImportValidationError) -> MobileImportPreparedSource {
    let safeMaxBytes = max(0, maxTorrentBytes)
    switch input {
    case .torrentFile(let url, let cleanupTemporaryFile):
      let tempURLs = cleanupTemporaryFile ? [url] : []
      guard url.isFileURL else {
        MobileImportTempFileCleaner.removeTemporaryFiles(tempURLs)
        throw .unsupportedInput(
          L10n.string("Only local .torrent files and magnet: links are supported.")
        )
      }
      do {
        let metadata = try TorrentFileParser.parse(
          url: url,
          maxBytes: safeMaxBytes,
          requirePayload: true
        )
        return try makePreparedTorrent(
          metadata: metadata, temporaryFileURLs: tempURLs, secrets: secrets)
      } catch {
        MobileImportTempFileCleaner.removeTemporaryFiles(tempURLs)
        let message = SafetyRedactor.redactError(error, secrets: secrets)
        throw .invalidTorrentFile(message)
      }

    case .torrentData(let data, let sourceName, let temporaryFileURL):
      let tempURLs = temporaryFileURL.map { [$0] } ?? []
      guard !data.isEmpty else {
        MobileImportTempFileCleaner.removeTemporaryFiles(tempURLs)
        throw .emptyInput
      }
      let fallbackURL = sourceName.flatMap { name -> URL? in
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed)
      }
      do {
        let metadata = try TorrentFileParser.parse(
          data: data,
          sourceURL: fallbackURL,
          maxBytes: safeMaxBytes,
          requirePayload: true
        )
        return try makePreparedTorrent(
          metadata: metadata, temporaryFileURLs: tempURLs, secrets: secrets)
      } catch {
        MobileImportTempFileCleaner.removeTemporaryFiles(tempURLs)
        let message = SafetyRedactor.redactError(error, secrets: secrets)
        throw .invalidTorrentFile(message)
      }

    case .magnetURI(let rawURI):
      let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw .emptyInput
      }
      guard !trimmed.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" })
      else {
        throw .invalidMagnetURI(
          L10n.string("Magnet link contains invalid line breaks or control characters.")
        )
      }
      guard trimmed.lowercased().hasPrefix("magnet:?") else {
        throw .unsupportedInput(
          L10n.string("Enter a valid magnet: link starting with magnet:? or pick a .torrent file.")
        )
      }
      guard let parsed = MagnetLinkParser.parse(trimmed) else {
        throw .invalidMagnetURI(
          L10n.string("This magnet: link is missing a valid BitTorrent infohash (btih or btmh).")
        )
      }
      let rawTitle = parsed.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let safeTitle = SafetyRedactor.sharedTitle(rawTitle, secrets: secrets)
      let notice = L10n.string(
        "Magnet metadata is unavailable until the server fetches it. "
          + "File selection and priorities cannot be configured before adding."
      )
      return MobileImportPreparedSource(
        source: .magnetURI(trimmed),
        metadata: nil,
        magnetURI: trimmed,
        infoHash: parsed.infoHash.lowercased(),
        displayName: safeTitle.isEmpty ? L10n.string("Magnet Transfer") : safeTitle,
        temporaryFileURLs: [],
        supportsFileSelection: false,
        supportsFilePriorities: false,
        magnetPendingMetadataNotice: notice,
        paddingExcludedCount: 0
      )
    }
  }

  /// Validates and normalizes an optional manual destination directory path.
  public static func validateDestinationDir(
    _ raw: String?
  ) throws(MobileImportValidationError) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard let normalized = DownloadDirectoryCatalog.normalizePath(trimmed) else {
      throw .invalidDestinationDirectory
    }
    return normalized
  }

  /// Prepares a redacted preview with PT safety evaluation, directory suggestions, and duplicate
  /// detection.
  public static func preparePreview(
    input: MobileImportInput,
    destinationDir: String? = nil,
    startImmediately: Bool = true,
    entryPoint: SafetyEntryPoint = .manualImport,
    using backend: any TorrentBackend,
    safetyGuard: MobileSafetyGuard,
    timeout: TimeInterval = 10,
    now: Date = Date(),
    autoCategoryRules: [MobileAutoCategoryRule] = [],
    enableAutoClassification: Bool = false
  ) async throws -> MobileImportPreview {
    let snapshot = await backend.profileSnapshot
    let prepared = try parseInput(input, secrets: [snapshot.profile.password])
    return try await buildPreview(
      prepared: prepared,
      snapshot: snapshot,
      destinationDir: destinationDir,
      startImmediately: startImmediately,
      entryPoint: entryPoint,
      using: backend,
      safetyGuard: safetyGuard,
      timeout: timeout,
      now: now,
      autoCategoryRules: autoCategoryRules,
      enableAutoClassification: enableAutoClassification
    )
  }

  /// Prepares a redacted preview from pre-validated source metadata without re-parsing it.
  public static func preparePreview(
    prepared: MobileImportPreparedSource,
    destinationDir: String? = nil,
    startImmediately: Bool = true,
    entryPoint: SafetyEntryPoint = .manualImport,
    using backend: any TorrentBackend,
    safetyGuard: MobileSafetyGuard,
    timeout: TimeInterval = 10,
    now: Date = Date(),
    autoCategoryRules: [MobileAutoCategoryRule] = [],
    enableAutoClassification: Bool = false
  ) async throws -> MobileImportPreview {
    let snapshot = await backend.profileSnapshot
    let secrets = [snapshot.profile.password]
    try validatePreparedSource(prepared, secrets: secrets)
    let redactedPrepared = prepared.redacted(secrets: secrets)
    return try await buildPreview(
      prepared: redactedPrepared,
      snapshot: snapshot,
      destinationDir: destinationDir,
      startImmediately: startImmediately,
      entryPoint: entryPoint,
      using: backend,
      safetyGuard: safetyGuard,
      timeout: timeout,
      now: now,
      autoCategoryRules: autoCategoryRules,
      enableAutoClassification: enableAutoClassification
    )
  }

  private static func buildPreview(
    prepared: MobileImportPreparedSource,
    snapshot: BackendProfileSnapshot,
    destinationDir: String?,
    startImmediately: Bool,
    entryPoint: SafetyEntryPoint,
    using backend: any TorrentBackend,
    safetyGuard: MobileSafetyGuard,
    timeout: TimeInterval,
    now: Date,
    autoCategoryRules: [MobileAutoCategoryRule],
    enableAutoClassification: Bool
  ) async throws -> MobileImportPreview {
    let profile = snapshot.profile
    let secrets = [profile.password]
    let normalizedDir = try validateDestinationDir(destinationDir)
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: profile.id,
      expectedEpoch: snapshot.epoch
    )

    let safetyReport = await BackendProfileBinding.$current.withValue(binding) {
      await safetyGuard.prepareImport(
        source: prepared.source,
        entryPoint: entryPoint,
        startPaused: !startImmediately,
        destinationDir: normalizedDir,
        using: backend,
        timeout: timeout,
        now: now
      )

    }
    var sessionDownloadDir: String?
    var supportsLabels = true
    var matchedTorrent: Torrent?
    var existingTorrents: [Torrent] = []
    var availableCategories: [TorrentCategory]?
    do {
      try await BackendProfileBinding.withBinding(binding) {
        if let session = try? await backend.getSession(timeout: timeout) {
          sessionDownloadDir = session.downloadDir
          supportsLabels = backend.engineKind != .transmission || session.supportsLabels
        }
        if backend.capabilities.supportsCategories {
          availableCategories = try? await backend.getCategories()
        }
        (existingTorrents, matchedTorrent) = try await inventory(matching: prepared, using: backend)
      }
    } catch {
      // Best-effort enrichment only; safety report already captures disconnected states.
    }

    try Task.checkCancellation()
    guard await backend.profileSnapshot == snapshot else {
      throw MobileImportValidationError.serverChanged
    }
    let suggestions = DownloadDirectoryCatalog.buildSuggestions(
      sessionDownloadDir: sessionDownloadDir,
      savedPresets: profile.downloadDirPresets,
      torrents: existingTorrents
    )
    let existingMatch = matchedTorrent.map { existingMatchSummary($0, secrets: secrets) }
    let fileSelection: MobileImportFileSelection
    let initialSelectedCount: Int
    let initialSelectedBytes: Int64
    if let payloadIndex = prepared.payloadIndex, prepared.supportsFileSelection {
      fileSelection = MobileImportFileSelection(
        wantedIndices: payloadIndex.payloadIndices,
        priorities: [:]
      )
      initialSelectedCount = payloadIndex.payloadFiles.count
      initialSelectedBytes = payloadIndex.totalBytes
    } else if let metadata = prepared.metadata, prepared.supportsFileSelection {
      fileSelection = MobileImportFileSelection(files: metadata.files)
      initialSelectedCount = fileSelection.selectedFileCount(allFiles: metadata.files)
      initialSelectedBytes = fileSelection.selectedBytes(allFiles: metadata.files)
    } else {
      fileSelection = .empty
      initialSelectedCount = 0
      initialSelectedBytes = 0
    }

    let autoClassification: MobileAutoCategoryPreview
    if enableAutoClassification {
      // Match source metadata only. Redaction masks and display fallbacks are not keywords.
      let trackerHosts: [String]
      let torrentName: String
      if let metadata = prepared.metadata {
        torrentName = metadata.name
        trackerHosts = ImportRoutingResolver.extractTrackerHosts(from: metadata)
      } else if let magnetURI = prepared.magnetURI {
        torrentName =
          MagnetLinkParser.parseIdentities(magnetURI, useHashAsFallbackName: false)?.name ?? ""
        trackerHosts = ImportRoutingResolver.extractTrackerHosts(fromSource: magnetURI)
      } else {
        torrentName = ""
        trackerHosts = []
      }
      let filePaths = prepared.metadata?.files.map(\.relativePath) ?? []
      autoClassification = MobileAutoCategoryResolver.resolve(
        trackerHosts: trackerHosts,
        torrentName: torrentName,
        filePaths: filePaths,
        serverProfile: profile,
        capabilities: backend.capabilities,
        sessionDownloadDir: sessionDownloadDir,
        availableCategories: availableCategories,
        rules: autoCategoryRules, supportsLabels: supportsLabels
      )
    } else {
      autoClassification = MobileAutoCategoryPreview(
        winningRuleID: nil,
        winningRuleName: nil,
        shadowedRuleNames: [],
        resolvedCategory: nil,
        resolvedLabels: [],
        resolvedDirectoryPreset: nil,
        categoryStatus: .noRuleMatched,
        presetStatus: .serverDefault,
        availableCategories: (availableCategories ?? []).sorted {
          $0.name.localizedStandardCompare($1.name) == .orderedAscending
        },
        categoriesLoaded: availableCategories != nil,
        notices: [], supportsLabels: supportsLabels
      )
    }

    let hasExplicitOrPresetDir =
      normalizedDir != nil || autoClassification.resolvedDirectoryPreset != nil
    let effectiveDestination =
      normalizedDir
      ?? autoClassification.resolvedDirectoryPreset
      ?? (autoClassification.resolvedCategory == nil
        ? sessionDownloadDir.flatMap(DownloadDirectoryCatalog.normalizePath) : nil)
    let capabilitiesNotice = buildCapabilitiesNotice(
      prepared: prepared,
      engine: backend.engineKind,
      capabilities: backend.capabilities
    )

    return MobileImportPreview(
      binding: binding,
      prepared: prepared,
      safetyReport: safetyReport,
      destinationDir: effectiveDestination,
      directorySuggestions: suggestions,
      existingTaskMatch: existingMatch,
      startImmediately: startImmediately,
      fileSelection: fileSelection,
      selectedFileCount: initialSelectedCount,
      selectedBytes: initialSelectedBytes,
      supportedFilePriorities: backend.capabilities.supportedFilePriorities,
      capabilitiesNotice: capabilitiesNotice,
      autoClassification: autoClassification,
      selectedCategory: autoClassification.resolvedCategory,
      selectedLabels: autoClassification.resolvedLabels,
      isCategoryOverridden: false,
      isLabelsOverridden: false,
      isDestinationOverridden: normalizedDir != nil,
      isDestinationExplicitOrPreset: hasExplicitOrPresetDir
    )
  }

  /// Executes a validated import while enforcing PT Safe Mode, file selection, priorities, and
  /// start-state semantics without silently starting unselected files.
  public static func submit(
    preview: MobileImportPreview,
    entryPoint: SafetyEntryPoint = .manualImport,
    using backend: any TorrentBackend,
    safetyGuard: MobileSafetyGuard,
    timeout: TimeInterval = 10,
    now: Date = Date(),
    authorizeStart: @escaping TorrentAddCheck = { true }
  ) async throws(MobileImportValidationError) -> MobileImportSubmissionOutcome {
    if Task.isCancelled {
      return .cancelled
    }

    let normalizedDir = try validateDestinationDir(preview.destinationDir)
    let selectedCategory = TorrentCategoryUtility.normalizeName(preview.selectedCategory)
    let selectedLabels = TorrentLabelUtility.normalizeList(preview.selectedLabels)
    if let selectedCategory, !backend.capabilities.supportsCategories {
      throw .unsupportedCategory(selectedCategory)
    }
    if let metadata = preview.prepared.metadata, preview.prepared.supportsFileSelection {
      guard preview.fileSelection.hasSelectedPayloadFile(allFiles: metadata.files) else {
        throw .noFilesSelected
      }
      let supported = Set(backend.capabilities.supportedFilePriorities)
      let requestedPriorities = preview.fileSelection.nonDefaultPriorities(allFiles: metadata.files)
      for level in requestedPriorities.keys where !supported.contains(level) {
        throw .submissionFailed(
          L10n.format(
            "%@ does not support %@ file priority.",
            backend.engineKind.displayName,
            level.label
          )
        )
      }
    }

    let snapshot = await backend.profileSnapshot
    let profile = snapshot.profile
    let secrets = [profile.password]
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: profile.id,
      expectedEpoch: snapshot.epoch
    )

    guard binding == preview.binding else { throw .serverChanged }
    let confirmedSession = await backend.sessionSyncState
    let canSubmit: TorrentAddCheck = {
      if Task.isCancelled { return false }
      let current = await backend.profileSnapshot
      guard current == snapshot else { return false }
      if preview.startImmediately { return await authorizeStart() }
      return true
    }

    let existing: Torrent?
    do {
      existing = try await BackendProfileBinding.withBinding(binding) {
        try await inventory(matching: preview.prepared, using: backend).match
      }
    } catch is CancellationError {
      return .cancelled
    } catch TransmissionRPCError.profileChanged {
      throw .serverChanged
    } catch {
      // A failed inventory read is not evidence that an HTTP 200 add will create a new task.
      throw .submissionFailed(SafetyRedactor.redactError(error, secrets: secrets))
    }
    if Task.isCancelled { return .cancelled }
    guard await backend.profileSnapshot == snapshot,
      await backend.sessionSyncState == confirmedSession
    else { throw .serverChanged }
    if let allowed = BackendProfileBinding.submissionAllowed, !(await allowed()) {
      throw .serverChanged
    }
    if let existing {
      let safeResult = sanitizedResult(
        AddTorrentResult(
          id: existing.id,
          transmissionID: existing.transmissionID ?? 0,
          name: existing.name,
          hashString: existing.hashString,
          isDuplicate: true
        ),
        fallbackTitle: preview.prepared.displayName,
        secrets: secrets
      )
      return .duplicate(
        existing: safeResult,
        explanation: L10n.format(
          "%@ is already on this server. No duplicate was added and existing settings were "
            + "left unchanged.",
          safeResult.name
        )
      )
    }

    if let selectedCategory {
      do {
        let liveCategories = try await BackendProfileBinding.withBinding(binding) {
          try await backend.getCategories()
        }
        if Task.isCancelled { return .cancelled }
        guard await backend.profileSnapshot == snapshot,
          await backend.sessionSyncState == confirmedSession
        else { throw MobileImportValidationError.serverChanged }
        guard liveCategories.contains(where: { $0.name == selectedCategory }) else {
          throw MobileImportValidationError.unavailableCategory(
            displayText(selectedCategory, secrets: secrets))
        }
      } catch let validationError as MobileImportValidationError {
        throw validationError
      } catch is CancellationError {
        return .cancelled
      } catch TransmissionRPCError.profileChanged {
        throw .serverChanged
      } catch {
        throw .submissionFailed(SafetyRedactor.redactError(error, secrets: secrets))
      }
    }

    // Check Transmission RPC version before sending labels on add (v16 silently drops them).
    var addLabels = selectedLabels
    var pendingLabels: [String] = []
    if backend.engineKind == .transmission && !selectedLabels.isEmpty {
      let verifiedSession = try? await BackendProfileBinding.withBinding(binding) {
        try await backend.getSession(timeout: timeout)
      }
      if Task.isCancelled { return .cancelled }
      guard await backend.profileSnapshot == snapshot,
        await backend.sessionSyncState == confirmedSession
      else { throw .serverChanged }
      guard let verifiedSession else {
        throw .labelsUnavailable(
          L10n.string("Could not verify label support. Retry or clear the labels."))
      }
      guard verifiedSession.supportsLabels else {
        throw .labelsUnavailable(L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)"))
      }
      if !verifiedSession.supportsLabelsOnAdd {
        addLabels = []
        pendingLabels = selectedLabels
      }
    }

    // Check discovery flags last. Inventory and category/label reads can outlive a
    // change to the daemon's safety settings without any session rotation.
    let freshSafety = await BackendProfileBinding.$current.withValue(binding) {
      await safetyGuard.prepareImport(
        source: preview.prepared.source,
        entryPoint: entryPoint,
        startPaused: !preview.startImmediately,
        destinationDir: normalizedDir,
        using: backend,
        timeout: timeout,
        now: now
      )
    }
    guard await backend.profileSnapshot == snapshot,
      await backend.sessionSyncState == confirmedSession
    else { throw .serverChanged }
    if safetyGuard.ptSafeModeEnabled && preview.startImmediately && !freshSafety.canProceed {
      throw .ptSafeModeBlocked(
        freshSafety.blockReason
          ?? L10n.string(
            "PT Safe Mode could not be verified on the server. Start paused instead or "
              + "enforce PT Safe Mode first."
          )
      )
    }

    if Task.isCancelled {
      return .cancelled
    }

    // When a category is chosen without an explicit directory or rule preset, omit savepath so
    // qBittorrent routes to the category's configured savePath instead of forcing autoTMM=false.
    let effectiveUploadDir: String? =
      (selectedCategory != nil && !preview.isDestinationExplicitOrPreset) ? nil : normalizedDir

    let safetyMessage = L10n.string(
      "PT Safe Mode could not be verified on the server. Start paused instead or "
        + "enforce PT Safe Mode first."
    )
    if preview.startImmediately, !(await authorizeStart()) {
      throw .ptSafeModeBlocked(safetyMessage)
    }
    let observation = NetworkErrorObservation.Box()
    do {
      return try await NetworkErrorObservation.$current.withValue(observation) {
        try await withConfirmedSession(confirmedSession, binding: binding) {
          if let metadata = preview.prepared.metadata {
            let unwanted =
              preview.prepared.supportsFileSelection
              ? preview.fileSelection.unwantedIndices(allFiles: metadata.files)
              : []
            var nonDefaultPriorities =
              preview.prepared.supportsFilePriorities
              ? preview.fileSelection.nonDefaultPriorities(allFiles: metadata.files)
              : [:]
            // Transmission versions differ on whether empty entries occupy file indices.
            let mapAfterAdd =
              backend.engineKind == .transmission && metadata.files.contains { $0.length == 0 }
              && (!unwanted.isEmpty || !nonDefaultPriorities.isEmpty)
            let needsSetup =
              mapAfterAdd || !nonDefaultPriorities.isEmpty
              || (backend.engineKind == .qbittorrent
                && preview.fileSelection.isPartialSelection(allFiles: metadata.files))
            let addPaused = needsSetup || !preview.startImmediately

            let rawResult: AddTorrentResult
            if needsSetup, let qb = backend as? QBittorrentBackend {
              guard
                let verified = try await qb.addForMobileSetup(
                  metadata: metadata,
                  downloadDir: effectiveUploadDir,
                  labels: addLabels,
                  category: selectedCategory,
                  unwanted: unwanted,
                  canSubmit: canSubmit
                )
              else { return .unconfirmedUpload }
              rawResult = verified
            } else if let selectedCategory, backend.capabilities.supportsCategories {
              rawResult = try await backend.addTorrent(
                metainfoBase64: metadata.metainfoBase64,
                downloadDir: effectiveUploadDir,
                paused: addPaused,
                labels: addLabels,
                category: selectedCategory,
                autoManaged: effectiveUploadDir != nil ? false : nil,
                filesUnwanted: mapAfterAdd ? [] : unwanted,
                canSubmit: canSubmit
              )
            } else {
              rawResult = try await backend.addTorrent(
                metainfoBase64: metadata.metainfoBase64,
                downloadDir: effectiveUploadDir,
                paused: addPaused,
                labels: addLabels,
                filesUnwanted: mapAfterAdd ? [] : unwanted,
                canSubmit: canSubmit
              )
            }
            var result = sanitizedResult(
              rawResult,
              fallbackTitle: preview.prepared.displayName,
              secrets: secrets
            )

            if result.isDuplicate {
              return .duplicate(
                existing: result,
                explanation: L10n.format(
                  "%@ is already on this server. No duplicate was added and existing settings were "
                    + "left unchanged.",
                  result.name
                )
              )
            }

            var labelWarning: String?
            if !pendingLabels.isEmpty {
              do {
                try await backend.setTorrentLabels(ids: [result.id], labels: pendingLabels)
              } catch {
                let detail = SafetyRedactor.redactError(error, secrets: secrets)
                labelWarning = L10n.format(
                  "Added, but failed to assign labels: %@",
                  detail
                )
              }
            }

            if mapAfterAdd {
              do {
                let mapping = try await transmissionFileIndices(
                  metadata: metadata, id: result.id, backend: backend)
                let excluded = unwanted.compactMap { mapping[$0] }
                if !excluded.isEmpty {
                  try await backend.setFilesWanted(
                    torrentID: result.id, fileIndices: excluded, wanted: false)
                }
                nonDefaultPriorities = nonDefaultPriorities.mapValues { indices in
                  indices.compactMap { mapping[$0] }
                }
              } catch {
                return .added(
                  result: result,
                  warningMessage: L10n.format(
                    "%@ was added paused because selective file setup failed: %@",
                    result.name, SafetyRedactor.redactError(error, secrets: secrets)))
              }
            }
            if needsSetup {
              do {
                for priority in [TorrentFilePriority.high, .low] {
                  if let indices = nonDefaultPriorities[priority], !indices.isEmpty {
                    if let qb = backend as? QBittorrentBackend {
                      let target = try await qb.setParsedFilesPriority(
                        torrentID: result.id,
                        metadata: metadata,
                        fileIndices: indices,
                        priority: priority
                      )
                      if target != result.id {
                        result = AddTorrentResult(
                          id: target, transmissionID: result.transmissionID,
                          name: result.name, hashString: target.rawValue, isDuplicate: false)
                      }
                    } else {
                      try await backend.setFilesPriority(
                        torrentID: result.id,
                        fileIndices: indices,
                        priority: priority
                      )
                    }
                  }
                }
              } catch {
                let detail = SafetyRedactor.redactError(error, secrets: secrets)
                // Return .added (paused) with warning instead of throwing .failed so callers
                // refresh Transfers and never invite the user to resubmit an already-added task.
                return .added(
                  result: result,
                  warningMessage: L10n.format(
                    "%@ was added paused because file priorities could not be applied: %@",
                    result.name,
                    detail
                  )
                )
              }

              if preview.startImmediately {
                do {
                  // Discovery flags can change without a session rotation during file setup.
                  let pausedWarning = L10n.string(
                    "Transfer added paused. Verify PT Safe Mode before starting it.")
                  if safetyGuard.ptSafeModeEnabled {
                    let verification = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
                      using: backend, enforceIfUnsafe: false, timeout: timeout)
                    guard verification.assessment.isVerified else {
                      return .added(result: result, warningMessage: pausedWarning)
                    }
                  }
                  guard await authorizeStart() else {
                    return .added(result: result, warningMessage: pausedWarning)
                  }
                  try Task.checkCancellation()
                  // Both transports can suspend or retry after startTorrents is called.
                  let parentCheck = BackendProfileBinding.submissionAllowed
                  let check: TorrentAddCheck = {
                    if let parentCheck, !(await parentCheck()) { return false }
                    return await canSubmit()
                  }
                  do {
                    try await BackendProfileBinding.$submissionAllowed.withValue(check) {
                      try await backend.startTorrents(ids: [result.id])
                    }
                  } catch TransmissionRPCError.profileChanged {
                    if !(await authorizeStart()) {
                      return .added(result: result, warningMessage: pausedWarning)
                    }
                    throw TransmissionRPCError.profileChanged
                  }
                } catch is URLError, TransmissionRPCError.networkError, is CancellationError {
                  return .added(
                    result: result,
                    warningMessage: L10n.string(
                      "Transfer added. It may already be running. "
                        + "Refresh Transfers to check its status."
                    )
                  )
                } catch {
                  let detail = SafetyRedactor.redactError(error, secrets: secrets)
                  return .added(
                    result: result,
                    warningMessage: L10n.format(
                      "Added paused with your selected files and priorities, "
                        + "but starting failed: %@",
                      detail
                    )
                  )
                }
              }
            }

            let warning: String? =
              labelWarning
              ?? ((preview.fileSelection.isPartialSelection(allFiles: metadata.files)
                && !preview.startImmediately)
                ? L10n.string("Added paused with your selected files and priorities.")
                : nil)
            return .added(result: result, warningMessage: warning)
          } else if let magnetURI = preview.prepared.magnetURI {
            let rawResult: AddTorrentResult
            if let selectedCategory, backend.capabilities.supportsCategories {
              rawResult = try await backend.addTorrent(
                filenameOrMagnet: magnetURI,
                downloadDir: effectiveUploadDir,
                paused: !preview.startImmediately,
                labels: addLabels,
                category: selectedCategory,
                autoManaged: effectiveUploadDir != nil ? false : nil,
                canSubmit: canSubmit
              )
            } else {
              rawResult = try await backend.addTorrent(
                filenameOrMagnet: magnetURI,
                downloadDir: effectiveUploadDir,
                paused: !preview.startImmediately,
                labels: addLabels,
                canSubmit: canSubmit
              )
            }
            let result = sanitizedResult(
              rawResult,
              fallbackTitle: preview.prepared.displayName,
              secrets: secrets
            )
            if result.isDuplicate {
              return .duplicate(
                existing: result,
                explanation: L10n.format(
                  "%@ is already on this server. No duplicate was added and existing settings were "
                    + "left unchanged.",
                  result.name
                )
              )
            }
            var labelWarning: String?
            if !pendingLabels.isEmpty {
              do {
                try await backend.setTorrentLabels(ids: [result.id], labels: pendingLabels)
              } catch {
                let detail = SafetyRedactor.redactError(error, secrets: secrets)
                labelWarning = L10n.format(
                  "Added, but failed to assign labels: %@",
                  detail
                )
              }
            }
            let warning =
              labelWarning
              ?? (!preview.startImmediately
                ? L10n.string(
                  "Magnet added paused. Metadata will download once you resume the transfer."
                )
                : L10n.string(
                  "Magnet added. File list will appear after the server fetches metadata."
                ))
            return .added(result: result, warningMessage: warning)
          } else {
            throw MobileImportValidationError.emptyInput
          }
        }
      }
    } catch let validationError as MobileImportValidationError {
      throw validationError
    } catch let rpcError as TransmissionRPCError {
      if case .profileChanged = rpcError {
        throw .serverChanged
      }
      if case .addedTorrentFileSelectionFailed(let rawName, let detail) = rpcError {
        let safeTitle = SafetyRedactor.sharedTitle(rawName, secrets: secrets)
        let display = safeTitle.isEmpty ? preview.prepared.displayName : safeTitle
        let safeDetail = SafetyRedactor.redactText(detail, secrets: secrets)
        let fallbackID =
          preview.prepared.infoHash.flatMap { TorrentID(validating: $0) }
          ?? .fallback(transmissionID: 0)
        // Torrent already exists paused on the server; report .added with warning so callers
        // refresh Transfers and do not prompt "Try Again" for an already-created task.
        return .added(
          result: AddTorrentResult(
            id: fallbackID,
            transmissionID: 0,
            name: display,
            hashString: preview.prepared.infoHash ?? "",
            isDuplicate: false
          ),
          warningMessage: L10n.format(
            "%@ was added paused because selective file setup failed: %@",
            display,
            safeDetail
          )
        )
      }
      if isUncertainConnectionLoss(rpcError, recordedURLErrorCode: observation.lastURLErrorCode) {
        let message = SafetyRedactor.redactError(rpcError, secrets: secrets)
        return .uncertainAfterConnectionLoss(
          infoHash: preview.prepared.infoHash,
          explanation: L10n.format(
            "Connection was lost during submission (%@). The server may have already added this "
              + "transfer. Refresh Transfers before retrying to avoid duplicates.",
            message
          )
        )
      }
      throw .submissionFailed(SafetyRedactor.redactError(rpcError, secrets: secrets))
    } catch is CancellationError {
      // Both transports use CancellationError when the last pre-dispatch check vetoes an add.
      if !Task.isCancelled, preview.startImmediately, !(await authorizeStart()) {
        throw .ptSafeModeBlocked(safetyMessage)
      }
      return .cancelled
    } catch let urlError as URLError {
      if urlError.code == .cancelled {
        return .cancelled
      }
      if isUncertainURLError(urlError.code) {
        let message = SafetyRedactor.redactError(urlError, secrets: secrets)
        return .uncertainAfterConnectionLoss(
          infoHash: preview.prepared.infoHash,
          explanation: L10n.format(
            "Connection was lost during submission (%@). The server may have already added this "
              + "transfer. Refresh Transfers before retrying to avoid duplicates.",
            message
          )
        )
      }
      throw .submissionFailed(SafetyRedactor.redactError(urlError, secrets: secrets))
    } catch {
      throw .submissionFailed(SafetyRedactor.redactError(error, secrets: secrets))
    }
  }

  // MARK: - Private Helpers

  private static func transmissionFileIndices(
    metadata: TorrentFileMetadata, id: TorrentID, backend: any TorrentBackend
  ) async throws -> [Int: Int] {
    let files = try await backend.getTorrentFileLists(ids: [id])[id] ?? []
    let parsed =
      files.count == metadata.files.count
      ? metadata.files : metadata.files.filter { $0.length > 0 }
    guard !files.isEmpty, files.count == parsed.count,
      zip(files, parsed).allSatisfy({ file, entry in
        file.length == entry.length
          && (file.name == entry.relativePath
            || file.name == metadata.name + "/" + entry.relativePath)
      })
    else {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Could not parse torrent metadata to map file selections."))
    }
    return Dictionary(
      uniqueKeysWithValues: parsed.enumerated().map { ($0.element.index, $0.offset) })
  }

  private static func withConfirmedSession<T: Sendable>(
    _ session: BackendSessionSyncState, binding: BackendProfileBinding,
    operation: () async throws -> T
  ) async throws -> T {
    try await BackendProfileBinding.withBinding(binding) {
      try await BackendProfileBinding.$confirmedSession.withValue(session, operation: operation)
    }
  }

  static func validatePreparedTorrentMetadata(_ metadata: TorrentFileMetadata) throws {
    guard let pieceLength = metadata.pieceLength, pieceLength > 0,
      let hash = metadata.infoHash, hash.count == 64 || metadata.pieceCount > 0
    else { throw TorrentFileParser.ParseError.invalidBencode }
  }

  static func validatePreparedSource(
    _ prepared: MobileImportPreparedSource,
    secrets: [String] = []
  ) throws(MobileImportValidationError) {
    if let metadata = prepared.metadata {
      do {
        try validatePreparedTorrentMetadata(metadata)
      } catch {
        throw .invalidTorrentFile(SafetyRedactor.redactError(error, secrets: secrets))
      }
      return
    }
    if let magnetURI = prepared.magnetURI {
      let trimmed = magnetURI.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw .emptyInput
      }
      guard !trimmed.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" })
      else {
        throw .invalidMagnetURI(
          L10n.string("Magnet link contains invalid line breaks or control characters.")
        )
      }
      guard trimmed.lowercased().hasPrefix("magnet:?") else {
        throw .unsupportedInput(
          L10n.string("Enter a valid magnet: link starting with magnet:? or pick a .torrent file.")
        )
      }
      guard MagnetLinkParser.parse(trimmed) != nil else {
        throw .invalidMagnetURI(
          L10n.string("This magnet: link is missing a valid BitTorrent infohash (btih or btmh).")
        )
      }
      return
    }
    throw .emptyInput
  }

  private static func makePreparedTorrent(
    metadata: TorrentFileMetadata,
    temporaryFileURLs: [URL],
    secrets: [String]
  ) throws -> MobileImportPreparedSource {
    try validatePreparedTorrentMetadata(metadata)
    let safeTitle = SafetyRedactor.sharedTitle(metadata.name, secrets: secrets)
    let hasFiles = metadata.hasKnownFileLayout && !metadata.files.isEmpty
    let payloadIndex = hasFiles ? MobileImportPayloadIndex(files: metadata.files) : nil
    let paddingCount =
      payloadIndex?.paddingExcludedCount ?? metadata.files.filter(\.isPadding).count
    return MobileImportPreparedSource(
      source: .torrentFile(metadata),
      metadata: metadata,
      magnetURI: nil,
      infoHash: metadata.infoHash?.lowercased(),
      displayName: safeTitle.isEmpty ? L10n.string("Untitled Torrent") : safeTitle,
      temporaryFileURLs: temporaryFileURLs,
      supportsFileSelection: hasFiles,
      supportsFilePriorities: hasFiles,
      magnetPendingMetadataNotice: nil,
      paddingExcludedCount: paddingCount,
      payloadIndex: payloadIndex
    )
  }

  private static func existingMatchSummary(_ match: Torrent, secrets: [String])
    -> ExistingTorrentMatch
  {
    let safeName = SafetyRedactor.sharedTitle(match.name, secrets: secrets)
    let display = safeName.isEmpty ? L10n.string("Untitled Torrent") : safeName
    let statusLabel = match.telemetry.status ? match.status.label : L10n.string("Present")
    let explanation = L10n.format(
      "Already on this server (%@). Submitting again will not duplicate it or change its settings.",
      statusLabel
    )
    return ExistingTorrentMatch(
      id: match.id,
      redactedName: display,
      statusLabel: statusLabel,
      explanation: explanation
    )
  }

  private static func sanitizedResult(
    _ result: AddTorrentResult,
    fallbackTitle: String,
    secrets: [String]
  ) -> AddTorrentResult {
    let safeName = SafetyRedactor.sharedTitle(result.name, secrets: secrets)
    let display = safeName.isEmpty ? fallbackTitle : safeName
    return AddTorrentResult(
      id: result.id,
      transmissionID: result.transmissionID,
      name: display,
      hashString: result.hashString,
      isDuplicate: result.isDuplicate
    )
  }

  private static func inventory(
    matching source: MobileImportPreparedSource,
    using backend: any TorrentBackend
  ) async throws -> (torrents: [Torrent], match: Torrent?) {
    guard let infoHash = source.infoHash else { return ([], nil) }
    let alternate = source.hybridInfoHashV2
    if let qb = backend as? QBittorrentBackend {
      return try await qb.importInventory(matching: infoHash, alternate: alternate)
    }
    let torrents = try await backend.getTorrents(
      ids: nil,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    let hashes = [infoHash, alternate].compactMap { $0 }
    let match = torrents.first {
      hashes.contains($0.id.rawValue.lowercased()) || hashes.contains($0.hashString.lowercased())
    }
    return (torrents, match)
  }

  private static func buildCapabilitiesNotice(
    prepared: MobileImportPreparedSource,
    engine: EngineKind,
    capabilities: BackendCapabilities
  ) -> String? {
    if let magnetNotice = prepared.magnetPendingMetadataNotice {
      return magnetNotice
    }
    if !prepared.supportsFileSelection {
      return L10n.string(
        "File layout metadata is incomplete. Selective download is unavailable for this file."
      )
    }
    var notes: [String] = []
    if engine == .qbittorrent {
      notes.append(
        L10n.string(
          "qBittorrent applies file selection and priorities while paused before starting."
        )
      )
    }
    if !capabilities.supportedFilePriorities.contains(.low) {
      notes.append(
        L10n.string("Low file priority is not supported by this server.")
      )
    }
    if !capabilities.supportsFullPTSafeModeVerification {
      notes.append(
        L10n.string("This server cannot enforce PT Safe Mode automatically.")
      )
    }
    return notes.isEmpty ? nil : notes.joined(separator: " ")
  }

  private static func isUncertainConnectionLoss(
    _ error: TransmissionRPCError,
    recordedURLErrorCode: Int?
  ) -> Bool {
    guard case .networkError = error else { return false }
    if let recordedURLErrorCode {
      return isUncertainURLError(URLError.Code(rawValue: recordedURLErrorCode))
    }
    return false
  }

  private static func isUncertainURLError(_ code: URLError.Code) -> Bool {
    switch code {
    case .timedOut, .networkConnectionLost, .cannotLoadFromNetwork, .internationalRoamingOff,
      .dataNotAllowed, .notConnectedToInternet:
      return true
    default:
      return false
    }
  }
}

/// Observable coordinator managing a single manual or Share Extension import session.
@MainActor
@Observable
public final class MobileTorrentImportCoordinator {
  /// Lifecycle state of the import coordinator.
  public enum State: Equatable, Sendable {
    /// Waiting for user input (file picker or magnet link).
    case idle
    /// Parsing input and fetching preview / safety checks.
    case preparing
    /// Validated preview ready for editing destination, files, priorities, and start state.
    case preview(MobileImportPreview)
    /// Actively submitting the transfer to the remote server.
    case submitting(MobileImportPreview)
    /// Submission completed with an outcome (added, duplicate, uncertain, or cancelled).
    case completed(MobileImportSubmissionOutcome)
    /// Validation or submission failed with a redacted user-facing error.
    case failed(MobileImportValidationError)
  }

  /// Monotonic revision incremented when a preview's file selection is initialized or updated.
  public private(set) var fileSelectionRevision: UInt64 = 0

  /// Current import state.
  public private(set) var state: State = .idle
  /// Most recent recoverable validation or duplicate-tap error while keeping the preview intact.
  public private(set) var lastError: MobileImportValidationError?
  /// True while a prepare or submit operation is actively running.
  public var isBusy: Bool {
    switch state {
    case .preparing, .submitting: return true
    case .idle, .preview, .completed, .failed: return false
    }
  }

  private let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  private let safetyGuardProvider: @MainActor () -> MobileSafetyGuard
  private let profileIsCurrent: @MainActor @Sendable (ServerProfile) -> Bool
  private let autoCategoryRulesProvider: @MainActor () -> [MobileAutoCategoryRule]
  private let enableAutoClassificationProvider: @MainActor () -> Bool
  private let entryPoint: SafetyEntryPoint
  private var trackedTempFiles: [URL] = []
  // One main-actor reservation spans every window, including paused post-add setup.
  private static var submissions: Set<String> = []
  private var previewBackend: (any TorrentBackend)?
  private var previewProfile: ServerProfile?
  private var cancelOperation: (() -> Void)?
  private var activeOperationTask: Task<Void, Never>?
  private var generation: UInt64 = 0

  /// Creates a reusable import coordinator for manual or Share Extension flows.
  public init(
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend,
    safetyGuardProvider: @escaping @MainActor () -> MobileSafetyGuard,
    entryPoint: SafetyEntryPoint = .manualImport,
    profileIsCurrent: @escaping @MainActor @Sendable (ServerProfile) -> Bool = { _ in true },
    autoCategoryRulesProvider: @escaping @MainActor () -> [MobileAutoCategoryRule] = { [] },
    enableAutoClassificationProvider: @escaping @MainActor () -> Bool = { false }
  ) {
    self.profileIsCurrent = profileIsCurrent
    self.backendFactory = backendFactory
    self.safetyGuardProvider = safetyGuardProvider
    self.autoCategoryRulesProvider = autoCategoryRulesProvider
    self.enableAutoClassificationProvider = enableAutoClassificationProvider
    self.entryPoint = entryPoint
  }

  /// Whether the current import can still target this profile after a server or access change.
  public func isDestinationCurrent(_ profile: ServerProfile) -> Bool {
    profileIsCurrent(profile)
  }

  /// Validates input, checks PT Safe Mode, detects duplicates, and enters `.preview`.
  public func prepare(
    input: MobileImportInput,
    profile: ServerProfile,
    destinationDir: String? = nil,
    startImmediately: Bool = true,
    fileSelection: MobileImportFileSelection? = nil
  ) async {
    var newTempURLs: [URL] = []
    switch input {
    case .torrentFile(let url, let cleanup):
      if cleanup { newTempURLs.append(url) }
    case .torrentData(_, _, let tempURL):
      if let tempURL { newTempURLs.append(tempURL) }
    case .magnetURI:
      break
    }
    await runPrepare(
      newTempURLs: newTempURLs,
      profile: profile,
      startImmediately: startImmediately,
      fileSelection: fileSelection
    ) { [entryPoint] backend, safetyGuard, autoRules, enableAutoClassification in
      try await MobileTorrentImporter.preparePreview(
        input: input,
        destinationDir: destinationDir,
        startImmediately: startImmediately,
        entryPoint: entryPoint,
        using: backend,
        safetyGuard: safetyGuard,
        autoCategoryRules: autoRules,
        enableAutoClassification: enableAutoClassification
      )
    }
  }

  /// Prepares a preview from pre-validated source metadata without re-parsing it.
  public func prepare(
    prepared: MobileImportPreparedSource,
    profile: ServerProfile,
    destinationDir: String? = nil,
    startImmediately: Bool = true,
    fileSelection: MobileImportFileSelection? = nil
  ) async {
    await runPrepare(
      newTempURLs: prepared.temporaryFileURLs,
      profile: profile,
      startImmediately: startImmediately,
      fileSelection: fileSelection
    ) { [entryPoint] backend, safetyGuard, autoRules, enableAutoClassification in
      try await MobileTorrentImporter.preparePreview(
        prepared: prepared,
        destinationDir: destinationDir,
        startImmediately: startImmediately,
        entryPoint: entryPoint,
        using: backend,
        safetyGuard: safetyGuard,
        autoCategoryRules: autoRules,
        enableAutoClassification: enableAutoClassification
      )
    }
  }

  private func runPrepare(
    newTempURLs: [URL],
    profile: ServerProfile,
    startImmediately: Bool,
    fileSelection: MobileImportFileSelection?,
    buildPreview:
      @escaping @MainActor (
        any TorrentBackend,
        MobileSafetyGuard,
        [MobileAutoCategoryRule],
        Bool
      ) async throws -> MobileImportPreview
  ) async {
    if case .submitting = state { return }
    cancelOperation?()
    previewBackend = nil
    previewProfile = nil
    let previousTempFiles = trackedTempFiles
    generation &+= 1
    let currentGen = generation
    lastError = nil
    state = .preparing

    trackedTempFiles = newTempURLs
    MobileImportTempFileCleaner.removeTemporaryFiles(
      previousTempFiles.filter { !newTempURLs.contains($0) }
    )

    let backend = backendFactory(profile)
    let safetyGuard = safetyGuardProvider()
    let autoRules = autoCategoryRulesProvider()
    let enableAutoClassification = enableAutoClassificationProvider()

    do {
      let preview = try await runOperation(profile: profile) {
        try await buildPreview(backend, safetyGuard, autoRules, enableAutoClassification)
      }
      guard currentGen == generation else { return }
      previewBackend = backend
      previewProfile = profile
      var adjustedPreview = preview
      if let fileSelection,
        adjustedPreview.prepared.supportsFileSelection,
        let payloadIndex = adjustedPreview.prepared.payloadIndex
      {
        adjustedPreview = adjustedPreview.withFileSelection(
          fileSelection.compatible(
            with: payloadIndex.payloadIndices,
            supportedPriorities: Set(adjustedPreview.supportedFilePriorities)
          )
        )
      }
      // Default to paused when PT Safe Mode cannot be verified and policy is enabled.
      if safetyGuard.ptSafeModeEnabled && !adjustedPreview.safetyReport.ptSafeAssessment.isVerified
        && adjustedPreview.startImmediately
      {
        adjustedPreview = adjustedPreview.withStartImmediately(false)
      }
      fileSelectionRevision &+= 1
      state = .preview(adjustedPreview)
    } catch let error as MobileImportValidationError {
      guard currentGen == generation else { return }
      cleanupTrackedFiles()
      state = .failed(error)
    } catch {
      guard currentGen == generation else { return }
      cleanupTrackedFiles()
      state = .failed(
        .submissionFailed(SafetyRedactor.redactError(error, secrets: [profile.password]))
      )
    }
  }

  /// Reconcile presets without losing manual edits, file choices or the bound backend.
  public func refreshDirectoryPresets(_ presets: [String]) {
    guard case .preview(var preview) = state, var profile = previewProfile else { return }
    let requested: String
    switch preview.autoClassification.presetStatus {
    case .matchedPreset(let path), .missingPreset(let path, _): requested = path
    case .serverDefault, .manualEntry: return
    }
    profile.downloadDirPresets = presets
    let defaultDir = preview.defaultDirectory
    preview.autoClassification.resolvePreset(requested, profile: profile, defaultDir: defaultDir)
    if !preview.isDestinationOverridden {
      let preset = preview.autoClassification.resolvedDirectoryPreset
      preview.isDestinationExplicitOrPreset = preset != nil
      preview.destinationDir = preset ?? (preview.selectedCategory == nil ? defaultDir : nil)
    }
    state = .preview(preview)
  }

  /// Updates the remote destination directory on the active preview.
  public func updateDestinationDir(_ path: String?) {
    guard case .preview(let preview) = state else { return }
    lastError = nil
    state = .preview(preview.withDestinationDir(path))
  }

  /// Updates whether the active preview should start immediately after adding.
  public func updateStartImmediately(_ start: Bool) {
    guard case .preview(let preview) = state else { return }
    lastError = nil
    state = .preview(preview.withStartImmediately(start))
  }

  /// Updates the file selection and priorities on the active preview.
  public func updateFileSelection(_ selection: MobileImportFileSelection) {
    guard case .preview(let preview) = state else { return }
    lastError = nil
    fileSelectionRevision &+= 1
    state = .preview(preview.withFileSelection(selection))
  }

  /// Updates the file selection and precomputed cached totals on the active preview.
  public func updateFileSelection(
    _ selection: MobileImportFileSelection,
    selectedFileCount: Int,
    selectedBytes: Int64
  ) {
    guard case .preview(let preview) = state else { return }
    lastError = nil
    fileSelectionRevision &+= 1
    state = .preview(
      preview.withFileSelection(
        selection,
        selectedFileCount: selectedFileCount,
        selectedBytes: selectedBytes
      )
    )
  }

  /// Overrides the category choice on the active preview before submitting.
  public func updateCategory(_ rawCategory: String?) {
    guard case .preview(let preview) = state else { return }
    lastError = nil
    state = .preview(preview.withCategory(rawCategory))
  }

  /// Overrides the normalized labels on the active preview before submitting.
  public func updateLabels(_ rawLabels: [String]) {
    guard case .preview(let preview) = state else { return }
    lastError = nil
    state = .preview(preview.withLabels(rawLabels))
  }

  func setLastError(_ error: MobileImportValidationError?) {
    lastError = error
  }

  /// Submits the active preview while guarding against duplicate in-flight submissions.
  @discardableResult
  public func submit(profile: ServerProfile) async -> MobileImportSubmissionOutcome? {
    guard case .preview(let preview) = state else {
      if case .submitting = state {
        lastError = .duplicateSubmissionInFlight
      }
      return nil
    }
    guard let backend = previewBackend, profile == previewProfile else {
      cleanupTrackedFiles()
      lastError = .serverChanged
      state = .failed(.serverChanged)
      return nil
    }
    var keys = ["\(profile.id):\(preview.prepared.submissionKey)"]
    if let alternate = preview.prepared.hybridInfoHashV2 {
      keys.append("\(profile.id):hash:\(alternate)")
    }
    guard Self.submissions.isDisjoint(with: keys) else {
      lastError = .duplicateSubmissionInFlight
      return nil
    }
    Self.submissions.formUnion(keys)
    defer { Self.submissions.subtract(keys) }
    generation &+= 1
    let currentGen = generation
    lastError = nil
    state = .submitting(preview)
    let safetyGuard = safetyGuardProvider()

    do {
      let outcome = try await runOperation(profile: profile) { [self, entryPoint] in
        try await MobileTorrentImporter.submit(
          preview: preview,
          entryPoint: entryPoint,
          using: backend,
          safetyGuard: safetyGuard,
          authorizeStart: { [weak self] in
            if safetyGuard.ptSafeModeEnabled { return true }
            return await self?.safetyGuardProvider().ptSafeModeEnabled == false
          }
        )
      }
      guard currentGen == generation else { return nil }
      cleanupTrackedFiles()
      lastError = nil
      state = .completed(outcome)
      return outcome
    } catch {
      guard currentGen == generation else { return nil }
      let error = (error as? MobileImportValidationError) ?? .cancelled
      // Keep the preview intact for recoverable validation errors such as empty file selection or
      // PT Safe Mode block so the user can fix the selection or switch to Start Paused.
      switch error {
      case .noFilesSelected, .invalidDestinationDirectory, .ptSafeModeBlocked,
        .unsupportedCategory, .unavailableCategory, .labelsUnavailable:
        lastError = error
        state = .preview(preview)
      default:
        cleanupTrackedFiles()
        lastError = error
        state = .failed(error)
      }
      return nil
    }
  }

  private func runOperation<T: Sendable>(
    profile: ServerProfile,
    _ operation: @escaping @MainActor () async throws -> T
  ) async throws -> T {
    let token = generation
    let parentCheck = BackendProfileBinding.submissionAllowed
    let check: TorrentAddCheck = { [profileIsCurrent] in
      if let parentCheck, !(await parentCheck()) { return false }
      return await profileIsCurrent(profile)
    }
    let task = Task {
      try Task.checkCancellation()
      guard await check() else { throw MobileImportValidationError.serverChanged }
      return try await BackendProfileBinding.$submissionAllowed.withValue(check) {
        try await operation()
      }
    }
    cancelOperation = { task.cancel() }
    defer {
      if generation == token { cancelOperation = nil }
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }

  /// Cancels the active import flow and deletes all tracked temporary import files.
  public func cancel() {
    generation &+= 1
    cancelOperation?()
    cancelOperation = nil
    previewBackend = nil
    previewProfile = nil
    activeOperationTask?.cancel()
    activeOperationTask = nil
    lastError = nil
    cleanupTrackedFiles()
    state = .idle
  }

  /// Registers a UI-owned task so `cancel()` cancels it immediately.
  public func trackTask(_ task: Task<Void, Never>?) {
    activeOperationTask = task
  }

  /// Clears errors or completed state and cleans up any remaining temporary files.
  public func reset() {
    cancel()
  }

  /// Deletes all tracked temporary import files idempotently.
  public func cleanupTrackedFiles() {
    guard !trackedTempFiles.isEmpty else { return }
    let urls = trackedTempFiles
    trackedTempFiles = []
    MobileImportTempFileCleaner.removeTemporaryFiles(urls)
  }
}
