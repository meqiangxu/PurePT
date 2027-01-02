import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 631: Batch Operation Log Trailing Newline")
struct Issue631BatchLogTrailingNewlineTests {
  private static let hashA = String(repeating: "a", count: 40)
  private static let hashB = String(repeating: "b", count: 40)

  private static func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue631-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: "Primary",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: EngineKind.transmission.defaultRPCPath,
      useHTTPS: false,
      username: "admin",
      password: "secret",
      engine: .transmission
    )
  }

  private static func makeRecord(
    profile: ServerProfile,
    hash: String,
    now: Date
  ) -> BatchOperationRecord {
    BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [BatchOperationItem(torrentID: TorrentID(hash), status: .requested)]
    )
  }

  @Test("Missing final LF on valid record is repaired before appending next delta")
  func missingFinalLFRepairedBeforeNextAppend() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let record = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    let itemID = record.items[0].id
    let deltaURL: URL
    do {
      let store = FileBatchOperationLogStore(fileURL: fileURL)
      deltaURL = store.deltaFileURL
      try store.recordIntent(record, now: now)
    }

    var deltaData = try Data(contentsOf: deltaURL)
    #expect(deltaData.last == 0x0A)
    deltaData.removeLast()
    #expect(deltaData.last != 0x0A)
    try deltaData.write(to: deltaURL)

    let reopened = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopened.loadError == nil)
    #expect(reopened.loadAll().count == 1)
    #expect(reopened.loadAll().first?.items.first?.status == .requested)

    try reopened.updateItemStatuses(
      recordID: record.id,
      updates: [itemID: BatchOperationItemUpdate(status: .confirmed)],
      now: now.addingTimeInterval(1)
    )

    let updatedData = try Data(contentsOf: deltaURL)
    #expect(updatedData.last == 0x0A)
    let nonEmptyLines = updatedData.split(separator: 0x0A, omittingEmptySubsequences: false)
    #expect(nonEmptyLines.count == 3)
    #expect(nonEmptyLines[0].isEmpty == false)
    #expect(nonEmptyLines[1].isEmpty == false)
    #expect(nonEmptyLines[2].isEmpty)

    let reopenedAgain = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopenedAgain.loadError == nil)
    #expect(reopenedAgain.loadAll().count == 1)
    #expect(reopenedAgain.loadAll().first?.items.first?.status == .confirmed)
  }

  @Test("Malformed final record without LF stays fail-closed on load and write")
  func malformedFinalRecordWithoutLFRemainsFailClosed() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let record = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    let deltaURL: URL
    do {
      let store = FileBatchOperationLogStore(fileURL: fileURL)
      deltaURL = store.deltaFileURL
      try store.recordIntent(record, now: now)
    }

    var deltaData = try Data(contentsOf: deltaURL)
    // Remove trailing LF and closing brace to model a genuinely truncated JSON object.
    deltaData.removeLast(2)
    try deltaData.write(to: deltaURL)

    let reopened = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopened.loadError != nil)
    #expect(reopened.loadAll().isEmpty)

    let nextRecord = Self.makeRecord(
      profile: profile,
      hash: Self.hashB,
      now: now.addingTimeInterval(1)
    )
    #expect(throws: BatchOperationLogError.self) {
      try reopened.recordIntent(nextRecord, now: now.addingTimeInterval(1))
    }
  }

  @Test("Compaction repairs missing LF before capturing trailing delta offset")
  func compactionRepairsMissingLFBeforeCapturingOffset() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let record = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    let itemID = record.items[0].id
    let deltaURL: URL
    do {
      let store = FileBatchOperationLogStore(fileURL: fileURL)
      deltaURL = store.deltaFileURL
      try store.recordIntent(record, now: now)
    }

    var deltaData = try Data(contentsOf: deltaURL)
    #expect(deltaData.last == 0x0A)
    deltaData.removeLast()
    try deltaData.write(to: deltaURL)

    let reopened = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopened.loadError == nil)

    final class HookBox: @unchecked Sendable {
      var error: (any Error)?
    }
    let hookBox = HookBox()
    reopened.beforeCompactionCommitForTesting = {
      do {
        try reopened.updateItemStatuses(
          recordID: record.id,
          updates: [itemID: BatchOperationItemUpdate(status: .confirmed)],
          now: now.addingTimeInterval(1)
        )
      } catch {
        hookBox.error = error
      }
    }

    let compacted = try reopened.compactNow()
    reopened.beforeCompactionCommitForTesting = nil

    #expect(compacted)
    #expect(hookBox.error == nil)

    let trailingData = try Data(contentsOf: deltaURL)
    #expect(!trailingData.isEmpty)
    #expect(trailingData.first != 0x0A)
    #expect(trailingData.last == 0x0A)

    let reopenedAfter = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopenedAfter.loadError == nil)
    #expect(reopenedAfter.loadAll().count == 1)
    #expect(reopenedAfter.loadAll().first?.items.first?.status == .confirmed)
  }

  @Test("clearAll resets missing trailing LF state before subsequent appends")
  func clearAllResetsMissingTrailingLFState() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let firstRecord = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    let deltaURL: URL
    do {
      let store = FileBatchOperationLogStore(fileURL: fileURL)
      deltaURL = store.deltaFileURL
      try store.recordIntent(firstRecord, now: now)
    }

    var deltaData = try Data(contentsOf: deltaURL)
    deltaData.removeLast()
    try deltaData.write(to: deltaURL)

    let reopened = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopened.loadError == nil)
    try reopened.clearAll()
    #expect(!FileManager.default.fileExists(atPath: deltaURL.path))

    let nextRecord = Self.makeRecord(
      profile: profile,
      hash: Self.hashB,
      now: now.addingTimeInterval(1)
    )
    try reopened.recordIntent(nextRecord, now: now.addingTimeInterval(1))

    let freshDeltaData = try Data(contentsOf: deltaURL)
    #expect(!freshDeltaData.isEmpty)
    #expect(freshDeltaData.first != 0x0A)
    #expect(freshDeltaData.last == 0x0A)

    let reopenedAfter = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopenedAfter.loadError == nil)
    #expect(reopenedAfter.loadAll().count == 1)
    #expect(reopenedAfter.loadAll().first?.id == nextRecord.id)
  }

  @Test("Failed delta unlink during clearAll preserves trailing LF repair")
  func failedClearDeltaRemovalPreservesTrailingLFRepair() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let firstRecord = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    let deltaURL: URL
    do {
      let store = FileBatchOperationLogStore(fileURL: fileURL)
      deltaURL = store.deltaFileURL
      try store.recordIntent(firstRecord, now: now)
    }

    var deltaData = try Data(contentsOf: deltaURL)
    deltaData.removeLast()
    try deltaData.write(to: deltaURL)

    let reopened = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopened.loadError == nil)
    reopened.beforeClearDeltaRemovalForTesting = {
      throw BatchOperationLogError.writeFailed("Simulated delta unlink failure")
    }
    try reopened.clearAll()
    reopened.beforeClearDeltaRemovalForTesting = nil
    #expect(FileManager.default.fileExists(atPath: deltaURL.path))

    let releaseCompaction = DispatchSemaphore(value: 0)
    reopened.beforeCompactionCommitForTesting = {
      releaseCompaction.wait()
    }
    defer {
      releaseCompaction.signal()
      reopened.waitForPendingCompaction()
      reopened.beforeCompactionCommitForTesting = nil
    }

    let nextRecord = Self.makeRecord(
      profile: profile,
      hash: Self.hashB,
      now: now.addingTimeInterval(1)
    )
    try reopened.recordIntent(nextRecord, now: now.addingTimeInterval(1))

    let updatedData = try Data(contentsOf: deltaURL)
    #expect(updatedData.last == 0x0A)
    let lines = updatedData.split(separator: 0x0A, omittingEmptySubsequences: false)
    #expect(lines.count == 3)
    #expect(lines[0].isEmpty == false)
    #expect(lines[1].isEmpty == false)
    #expect(lines[2].isEmpty)

    releaseCompaction.signal()
    reopened.waitForPendingCompaction()
    reopened.beforeCompactionCommitForTesting = nil

    let reopenedAfter = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopenedAfter.loadError == nil)
    #expect(reopenedAfter.loadAll().count == 1)
    #expect(reopenedAfter.loadAll().first?.id == nextRecord.id)
  }
}
