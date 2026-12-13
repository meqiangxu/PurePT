import CryptoKit
import Darwin
import Foundation

enum TorrentBencodeValue: Equatable, Sendable {
  case integer(Int64)
  case bytes(Data)
  case string(String)
  case list([TorrentBencodeValue])
  case dictionary([String: TorrentBencodeValue])
  case preencoded(Data)

  func encoded() -> Data {
    var output = Data()
    appendEncoded(to: &output)
    return output
  }

  private func appendEncoded(to output: inout Data) {
    switch self {
    case .integer(let value):
      output.append(UInt8(ascii: "i"))
      output.append(contentsOf: String(value).utf8)
      output.append(UInt8(ascii: "e"))

    case .bytes(let data):
      output.append(contentsOf: String(data.count).utf8)
      output.append(UInt8(ascii: ":"))
      output.append(data)

    case .string(let text):
      let utf8 = Data(text.utf8)
      output.append(contentsOf: String(utf8.count).utf8)
      output.append(UInt8(ascii: ":"))
      output.append(utf8)

    case .list(let items):
      output.append(UInt8(ascii: "l"))
      for item in items {
        item.appendEncoded(to: &output)
      }
      output.append(UInt8(ascii: "e"))

    case .dictionary(let dict):
      output.append(UInt8(ascii: "d"))
      let sortedEntries = dict.sorted { lhs, rhs in
        lhs.key.utf8.lexicographicallyPrecedes(rhs.key.utf8)
      }
      for (key, value) in sortedEntries {
        TorrentBencodeValue.string(key).appendEncoded(to: &output)
        value.appendEncoded(to: &output)
      }
      output.append(UInt8(ascii: "e"))

    case .preencoded(let data):
      output.append(data)
    }
  }
}

enum TorrentPieceSizeOption: Int, Hashable, CaseIterable, Identifiable, Sendable {
  case auto = 0
  case kib16 = 16_384
  case kib32 = 32_768
  case kib64 = 65_536
  case kib128 = 131_072
  case kib256 = 262_144
  case kib512 = 524_288
  case mib1 = 1_048_576
  case mib2 = 2_097_152
  case mib4 = 4_194_304
  case mib8 = 8_388_608
  case mib16 = 16_777_216
  case mib32 = 33_554_432

  var id: Int { rawValue }

  var explicitBytes: Int? {
    self == .auto ? nil : rawValue
  }

  var displayLabel: String {
    switch self {
    case .auto:
      return L10n.string("Auto")
    case .kib16:
      return "16 KiB"
    case .kib32:
      return "32 KiB"
    case .kib64:
      return "64 KiB"
    case .kib128:
      return "128 KiB"
    case .kib256:
      return "256 KiB"
    case .kib512:
      return "512 KiB"
    case .mib1:
      return "1 MiB"
    case .mib2:
      return "2 MiB"
    case .mib4:
      return "4 MiB"
    case .mib8:
      return "8 MiB"
    case .mib16:
      return "16 MiB"
    case .mib32:
      return "32 MiB"
    }
  }

  static func recommendedPieceLength(forTotalSize totalSize: Int64) -> Int {
    let kib: Int64 = 1024
    let mib: Int64 = 1024 * kib
    let gib: Int64 = 1024 * mib

    if totalSize < mib {
      return 16_384
    } else if totalSize < 16 * mib {
      return 32_768
    } else if totalSize < 64 * mib {
      return 65_536
    } else if totalSize < 128 * mib {
      return 131_072
    } else if totalSize < 256 * mib {
      return 262_144
    } else if totalSize < 512 * mib {
      return 524_288
    } else if totalSize < gib {
      return 1_048_576
    } else if totalSize < 2 * gib {
      return 2_097_152
    } else if totalSize < 8 * gib {
      return 4_194_304
    } else if totalSize < 16 * gib {
      return 8_388_608
    } else {
      return 16_777_216
    }
  }

  static func isValidPowerOfTwoPieceLength(_ bytes: Int) -> Bool {
    bytes >= 16_384 && bytes <= 67_108_864 && (bytes & (bytes - 1)) == 0
  }

  func resolvedPieceLength(forTotalSize totalSize: Int64) -> Int {
    explicitBytes ?? Self.recommendedPieceLength(forTotalSize: totalSize)
  }
}

struct TorrentSourceEntry: Equatable, Sendable {
  let url: URL
  let relativePathComponents: [String]
  let sizeBytes: Int64
}

struct TorrentSourceInventory: Equatable, Sendable {
  let rootURL: URL
  let name: String
  let isDirectory: Bool
  let entries: [TorrentSourceEntry]
  let totalSize: Int64
  let skippedItemCount: Int

  func pieceCount(forPieceLength pieceLength: Int) -> Int {
    guard totalSize > 0, pieceLength > 0 else { return 0 }
    let pieceLength64 = Int64(pieceLength)
    let count64 = (totalSize - 1) / pieceLength64 + 1
    return Int(min(count64, Int64(Int.max)))
  }
}

struct TorrentCreationOptions: Equatable, Sendable {
  let inventory: TorrentSourceInventory
  let announceURL: String?
  let pieceSizeOption: TorrentPieceSizeOption
  let isPrivate: Bool
  let sourceTag: String?
  let comment: String?
  let createdBy: String
  let creationDate: Date

  init(
    inventory: TorrentSourceInventory,
    announceURL: String? = nil,
    pieceSizeOption: TorrentPieceSizeOption = .auto,
    isPrivate: Bool = true,
    sourceTag: String? = nil,
    comment: String? = nil,
    createdBy: String = "PurePT/\(AppVersionProvider.shortVersion())",
    creationDate: Date = Date()
  ) {
    self.inventory = inventory
    self.announceURL = announceURL
    self.pieceSizeOption = pieceSizeOption
    self.isPrivate = isPrivate
    self.sourceTag = sourceTag
    self.comment = comment
    self.createdBy = createdBy
    self.creationDate = creationDate
  }
}

struct TorrentCreationProgress: Equatable, Sendable {
  let completedPieces: Int
  let totalPieces: Int
  let hashedBytes: Int64
  let totalBytes: Int64
  let fractionCompleted: Double

  init(
    completedPieces: Int,
    totalPieces: Int,
    hashedBytes: Int64,
    totalBytes: Int64
  ) {
    self.completedPieces = max(0, completedPieces)
    self.totalPieces = max(0, totalPieces)
    self.hashedBytes = max(0, hashedBytes)
    self.totalBytes = max(0, totalBytes)
    if totalBytes > 0 {
      let raw = Double(self.hashedBytes) / Double(totalBytes)
      self.fractionCompleted = raw.isFinite ? min(1.0, max(0.0, raw)) : 0.0
    } else {
      self.fractionCompleted = 0.0
    }
  }
}

struct TorrentCreationResult: Equatable, Sendable {
  let torrentData: Data
  let infoHash: String
  let name: String
  let totalSize: Int64
  let fileCount: Int
  let pieceLength: Int
  let pieceCount: Int
  let isPrivate: Bool
  let sourceTag: String?
  let redactedAnnounceURL: String?

  var metainfoBase64: String {
    torrentData.base64EncodedString()
  }
}

enum TorrentCreationError: LocalizedError, Equatable, Sendable {
  case sourceNotFound
  case unsupportedSourceType
  case emptySource
  case emptyPayload
  case invalidPieceLength
  case tooManyPieces(count: Int, maxCount: Int)
  case invalidAnnounceURL(String)
  case fileModifiedDuringHashing(String)
  case ioError(String)
  case cancelled

  var errorDescription: String? {
    switch self {
    case .sourceNotFound:
      return L10n.string("The selected source file or folder could not be found.")
    case .unsupportedSourceType:
      return L10n.string(
        "Only regular files and folders can be used to create a torrent."
      )
    case .emptySource:
      return L10n.string("The selected folder does not contain any regular files.")
    case .emptyPayload:
      return L10n.string("Cannot create a torrent from an empty (0-byte) payload.")
    case .invalidPieceLength:
      return L10n.string("Piece size must be a power of two between 16 KiB and 64 MiB.")
    case .tooManyPieces(let count, let maxCount):
      return L10n.format(
        "Torrent would require %lld pieces, exceeding the maximum of %lld. "
          + "Choose a larger piece size.",
        Int64(count),
        Int64(maxCount)
      )
    case .invalidAnnounceURL(let reason):
      return L10n.format(
        "Invalid announce URL: %@",
        SensitiveTextRedactor.redactSensitiveText(reason)
      )
    case .fileModifiedDuringHashing(let name):
      return L10n.format(
        "File changed while hashing: %@",
        SensitiveTextRedactor.redactSensitiveText(name)
      )
    case .ioError(let detail):
      return L10n.format(
        "Could not create .torrent file: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .cancelled:
      return L10n.string("Torrent creation was cancelled.")
    }
  }
}

private final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  func setTrue() {
    lock.withLock { value = true }
  }

  var isTrue: Bool {
    lock.withLock { value }
  }
}

enum TorrentCreator: Sendable {
  static let maxPieceCount = 100_000
  private static let hashChunkSize = 262_144  // 256 KiB
  private static let hashingQueue = DispatchQueue(
    label: "com.purept.torrent-creator.hash",
    qos: .userInitiated
  )

  static func scanSource(
    at url: URL,
    excludeHiddenFiles: Bool = true
  ) async throws -> TorrentSourceInventory {
    try Task.checkCancellation()
    let didAccess = url.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        url.stopAccessingSecurityScopedResource()
      }
    }

    let standardized = url.standardizedFileURL
    var statInfo = stat()
    guard lstat(standardized.path, &statInfo) == 0 else {
      throw TorrentCreationError.sourceNotFound
    }

    let fileType = statInfo.st_mode & S_IFMT
    if fileType == S_IFLNK || (fileType != S_IFREG && fileType != S_IFDIR) {
      throw TorrentCreationError.unsupportedSourceType
    }

    let rootName = standardized.lastPathComponent
    guard !rootName.isEmpty, rootName != "/" else {
      throw TorrentCreationError.unsupportedSourceType
    }

    if fileType == S_IFREG {
      let size = max(Int64(0), Int64(statInfo.st_size))
      guard size > 0 else {
        throw TorrentCreationError.emptyPayload
      }
      let entry = TorrentSourceEntry(
        url: standardized,
        relativePathComponents: [rootName],
        sizeBytes: size
      )
      return TorrentSourceInventory(
        rootURL: standardized,
        name: rootName,
        isDirectory: false,
        entries: [entry],
        totalSize: size,
        skippedItemCount: 0
      )
    }

    var entries: [TorrentSourceEntry] = []
    var totalSize: Int64 = 0
    var skippedCount = 0

    try scanDirectory(
      standardized,
      relativePrefix: [],
      excludeHiddenFiles: excludeHiddenFiles,
      entries: &entries,
      totalSize: &totalSize,
      skippedCount: &skippedCount
    )

    guard !entries.isEmpty else {
      throw TorrentCreationError.emptySource
    }
    guard totalSize > 0 else {
      throw TorrentCreationError.emptyPayload
    }

    entries.sort { lhs, rhs in
      comparePathComponents(lhs.relativePathComponents, rhs.relativePathComponents)
    }

    return TorrentSourceInventory(
      rootURL: standardized,
      name: rootName,
      isDirectory: true,
      entries: entries,
      totalSize: totalSize,
      skippedItemCount: skippedCount
    )
  }

  static func createTorrent(
    options: TorrentCreationOptions,
    progressHandler: (@Sendable (TorrentCreationProgress) -> Void)? = nil
  ) async throws -> TorrentCreationResult {
    try Task.checkCancellation()

    let inventory = options.inventory
    guard !inventory.entries.isEmpty else {
      throw TorrentCreationError.emptySource
    }
    guard inventory.totalSize > 0 else {
      throw TorrentCreationError.emptyPayload
    }

    let pieceLength = options.pieceSizeOption.resolvedPieceLength(
      forTotalSize: inventory.totalSize
    )
    guard TorrentPieceSizeOption.isValidPowerOfTwoPieceLength(pieceLength) else {
      throw TorrentCreationError.invalidPieceLength
    }

    let validatedAnnounce: String?
    if let rawAnnounce = options.announceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawAnnounce.isEmpty
    {
      switch TrackerURLValidator.normalizeAndValidate(rawAnnounce) {
      case .success(let normalized):
        validatedAnnounce = normalized
      case .failure(let error):
        let reason = error.errorDescription ?? error.localizedDescription
        throw TorrentCreationError.invalidAnnounceURL(reason)
      }
    } else {
      validatedAnnounce = nil
    }

    let count64 = (inventory.totalSize - 1) / Int64(pieceLength) + 1
    if count64 > Int64(Self.maxPieceCount) {
      let clampedCount = Int(min(count64, Int64(Int.max)))
      throw TorrentCreationError.tooManyPieces(count: clampedCount, maxCount: Self.maxPieceCount)
    }
    let expectedPieceCount = Int(count64)
    guard expectedPieceCount > 0 else {
      throw TorrentCreationError.emptyPayload
    }
    let pieceBytesCapacity = expectedPieceCount.multipliedReportingOverflow(by: 20)
    guard !pieceBytesCapacity.overflow else {
      throw TorrentCreationError.tooManyPieces(
        count: expectedPieceCount,
        maxCount: Self.maxPieceCount
      )
    }

    let cancelFlag = LockedFlag()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        hashingQueue.async {
          do {
            let result = try createTorrentSync(
              options: options,
              inventory: inventory,
              pieceLength: pieceLength,
              expectedPieceCount: expectedPieceCount,
              pieceBytesCapacity: pieceBytesCapacity.partialValue,
              validatedAnnounce: validatedAnnounce,
              cancelFlag: cancelFlag,
              progressHandler: progressHandler
            )
            continuation.resume(returning: result)
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
    } onCancel: {
      cancelFlag.setTrue()
    }
  }

  private static func createTorrentSync(
    options: TorrentCreationOptions,
    inventory: TorrentSourceInventory,
    pieceLength: Int,
    expectedPieceCount: Int,
    pieceBytesCapacity: Int,
    validatedAnnounce: String?,
    cancelFlag: LockedFlag,
    progressHandler: (@Sendable (TorrentCreationProgress) -> Void)?
  ) throws -> TorrentCreationResult {
    if cancelFlag.isTrue {
      throw CancellationError()
    }

    let didAccessRoot = inventory.rootURL.startAccessingSecurityScopedResource()
    defer {
      if didAccessRoot {
        inventory.rootURL.stopAccessingSecurityScopedResource()
      }
    }

    var piecesData = Data()
    piecesData.reserveCapacity(pieceBytesCapacity)

    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: hashChunkSize, alignment: 16)
    defer { buffer.deallocate() }
    guard let baseAddress = buffer.baseAddress else {
      throw TorrentCreationError.ioError("Failed to allocate hashing buffer")
    }

    var hasher = Insecure.SHA1()
    var currentPieceBytes = 0
    var completedPieces = 0
    var hashedBytes: Int64 = 0
    var lastProgressReportTime = ContinuousClock.now

    progressHandler?(
      TorrentCreationProgress(
        completedPieces: 0,
        totalPieces: expectedPieceCount,
        hashedBytes: 0,
        totalBytes: inventory.totalSize
      )
    )

    for entry in inventory.entries {
      if cancelFlag.isTrue {
        throw CancellationError()
      }
      try autoreleasepool {
        let fd = Darwin.open(entry.url.path, O_RDONLY)
        guard fd >= 0 else {
          let message = String(cString: strerror(errno))
          throw TorrentCreationError.ioError(message)
        }
        defer { Darwin.close(fd) }

        var entryReadBytes: Int64 = 0
        while true {
          if cancelFlag.isTrue {
            throw CancellationError()
          }
          let bytesRead = Darwin.read(fd, baseAddress, hashChunkSize)
          if bytesRead < 0 {
            if errno == EINTR {
              continue
            }
            let message = String(cString: strerror(errno))
            throw TorrentCreationError.ioError(message)
          }
          if bytesRead == 0 {
            break
          }

          entryReadBytes = entryReadBytes.saturatingAdding(Int64(bytesRead))
          if entryReadBytes > entry.sizeBytes {
            throw TorrentCreationError.fileModifiedDuringHashing(
              entry.relativePathComponents.joined(separator: "/")
            )
          }

          var offset = 0
          while offset < bytesRead {
            let remainingInPiece = pieceLength - currentPieceBytes
            let takeCount = min(remainingInPiece, bytesRead - offset)
            let slice = UnsafeRawBufferPointer(
              start: baseAddress.advanced(by: offset),
              count: takeCount
            )
            hasher.update(bufferPointer: slice)
            currentPieceBytes += takeCount
            offset += takeCount
            hashedBytes = hashedBytes.saturatingAdding(Int64(takeCount))

            if currentPieceBytes == pieceLength {
              piecesData.append(contentsOf: hasher.finalize())
              hasher = Insecure.SHA1()
              currentPieceBytes = 0
              completedPieces += 1
            }
          }

          let now = ContinuousClock.now
          if now - lastProgressReportTime >= .milliseconds(100) {
            lastProgressReportTime = now
            progressHandler?(
              TorrentCreationProgress(
                completedPieces: completedPieces,
                totalPieces: expectedPieceCount,
                hashedBytes: hashedBytes,
                totalBytes: inventory.totalSize
              )
            )
          }
        }

        if entryReadBytes != entry.sizeBytes {
          throw TorrentCreationError.fileModifiedDuringHashing(
            entry.relativePathComponents.joined(separator: "/")
          )
        }
      }
    }

    if currentPieceBytes > 0 {
      piecesData.append(contentsOf: hasher.finalize())
      completedPieces += 1
    }

    guard hashedBytes == inventory.totalSize,
      piecesData.count == pieceBytesCapacity
    else {
      throw TorrentCreationError.fileModifiedDuringHashing(inventory.name)
    }

    progressHandler?(
      TorrentCreationProgress(
        completedPieces: expectedPieceCount,
        totalPieces: expectedPieceCount,
        hashedBytes: inventory.totalSize,
        totalBytes: inventory.totalSize
      )
    )

    var infoDict: [String: TorrentBencodeValue] = [
      "name": .string(inventory.name),
      "piece length": .integer(Int64(pieceLength)),
      "pieces": .bytes(piecesData),
    ]

    if inventory.isDirectory {
      let fileDicts: [TorrentBencodeValue] = inventory.entries.map { entry in
        .dictionary([
          "length": .integer(entry.sizeBytes),
          "path": .list(entry.relativePathComponents.map { .string($0) }),
        ])
      }
      infoDict["files"] = .list(fileDicts)
    } else {
      infoDict["length"] = .integer(inventory.totalSize)
    }

    if options.isPrivate {
      infoDict["private"] = .integer(1)
    }

    let trimmedSourceTag = options.sourceTag?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedSourceTag =
      (trimmedSourceTag?.isEmpty == false) ? trimmedSourceTag : nil
    if let normalizedSourceTag {
      infoDict["source"] = .string(normalizedSourceTag)
    }

    let encodedInfo = TorrentBencodeValue.dictionary(infoDict).encoded()
    let infoDigest = Insecure.SHA1.hash(data: encodedInfo)
    let infoHash = infoDigest.map { String(format: "%02x", $0) }.joined()

    var rootDict: [String: TorrentBencodeValue] = [
      "creation date": .integer(Int64(options.creationDate.timeIntervalSince1970)),
      "info": .preencoded(encodedInfo),
    ]

    let trimmedCreatedBy = options.createdBy.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedCreatedBy.isEmpty {
      rootDict["created by"] = .string(trimmedCreatedBy)
    }

    if let validatedAnnounce {
      rootDict["announce"] = .string(validatedAnnounce)
    }

    if let comment = options.comment?.trimmingCharacters(in: .whitespacesAndNewlines),
      !comment.isEmpty
    {
      rootDict["comment"] = .string(comment)
    }

    let torrentData = TorrentBencodeValue.dictionary(rootDict).encoded()
    let redactedAnnounce = validatedAnnounce.map { SensitiveTextRedactor.redactTrackerURL($0) }

    return TorrentCreationResult(
      torrentData: torrentData,
      infoHash: infoHash,
      name: inventory.name,
      totalSize: inventory.totalSize,
      fileCount: inventory.entries.count,
      pieceLength: pieceLength,
      pieceCount: expectedPieceCount,
      isPrivate: options.isPrivate,
      sourceTag: normalizedSourceTag,
      redactedAnnounceURL: redactedAnnounce
    )
  }

  static func writeTorrent(_ result: TorrentCreationResult, to destinationURL: URL) throws {
    let didAccess = destinationURL.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        destinationURL.stopAccessingSecurityScopedResource()
      }
    }

    do {
      try result.torrentData.write(to: destinationURL, options: .atomic)
    } catch {
      throw TorrentCreationError.ioError(error.localizedDescription)
    }
  }

  static func writeTorrentAsync(
    _ result: TorrentCreationResult,
    to destinationURL: URL
  ) async throws {
    try await withCheckedThrowingContinuation { continuation in
      hashingQueue.async {
        do {
          try writeTorrent(result, to: destinationURL)
          continuation.resume()
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  private static let maxDirectoryDepth = 64

  private static func scanDirectory(
    _ directoryURL: URL,
    relativePrefix: [String],
    depth: Int = 0,
    excludeHiddenFiles: Bool,
    entries: inout [TorrentSourceEntry],
    totalSize: inout Int64,
    skippedCount: inout Int
  ) throws {
    try Task.checkCancellation()
    guard depth < maxDirectoryDepth else {
      skippedCount += 1
      return
    }

    let childURLs: [URL]
    do {
      childURLs = try FileManager.default.contentsOfDirectory(
        at: directoryURL,
        includingPropertiesForKeys: nil,
        options: []
      )
    } catch {
      throw TorrentCreationError.ioError(error.localizedDescription)
    }

    for childURL in childURLs {
      try Task.checkCancellation()
      let itemName = childURL.lastPathComponent
      guard !itemName.isEmpty, itemName != ".", itemName != ".." else { continue }

      if excludeHiddenFiles && shouldExcludeHiddenItem(named: itemName) {
        skippedCount += 1
        continue
      }

      var statInfo = stat()
      guard lstat(childURL.path, &statInfo) == 0 else {
        skippedCount += 1
        continue
      }

      let fileType = statInfo.st_mode & S_IFMT
      if fileType == S_IFLNK {
        skippedCount += 1
        continue
      }

      let childRelative = relativePrefix + [itemName]
      if fileType == S_IFDIR {
        try scanDirectory(
          childURL,
          relativePrefix: childRelative,
          depth: depth + 1,
          excludeHiddenFiles: excludeHiddenFiles,
          entries: &entries,
          totalSize: &totalSize,
          skippedCount: &skippedCount
        )
      } else if fileType == S_IFREG {
        let size = max(Int64(0), Int64(statInfo.st_size))
        totalSize = totalSize.saturatingAdding(size)
        entries.append(
          TorrentSourceEntry(
            url: childURL,
            relativePathComponents: childRelative,
            sizeBytes: size
          )
        )
      } else {
        skippedCount += 1
      }
    }
  }

  private static func shouldExcludeHiddenItem(named name: String) -> Bool {
    if name.hasPrefix(".") || name.hasPrefix("._") {
      return true
    }
    if name.caseInsensitiveCompare("Thumbs.db") == .orderedSame {
      return true
    }
    return false
  }

  private static func comparePathComponents(_ lhs: [String], _ rhs: [String]) -> Bool {
    for (left, right) in zip(lhs, rhs) where left != right {
      return left.utf8.lexicographicallyPrecedes(right.utf8)
    }
    return lhs.count < rhs.count
  }
}
