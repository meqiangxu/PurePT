import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 621: Batch Operation Log Clear Safety")
struct Issue621BatchLogClearSafetyTests {
  private static let hashA = String(repeating: "a", count: 40)
  private static let hashB = String(repeating: "b", count: 40)

  private static func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue621-\(UUID().uuidString)")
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

  @Test("Failed snapshot write during clearAll preserves history and delta replay")
  func failedSnapshotWritePreservesHistoryAndReplay() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let store = FileBatchOperationLogStore(fileURL: fileURL)
    let record = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    let itemID = record.items[0].id
    try store.recordIntent(record, now: now)
    try store.updateItemStatuses(
      recordID: record.id,
      updates: [itemID: BatchOperationItemUpdate(status: .failed, failureCategory: .timeout)],
      now: now.addingTimeInterval(1)
    )

    let deltaURL = store.deltaFileURL
    #expect(FileManager.default.fileExists(atPath: deltaURL.path))

    store.beforeClearSnapshotWriteForTesting = {
      throw BatchOperationLogError.writeFailed("Simulated snapshot write failure")
    }
    #expect(throws: BatchOperationLogError.self) {
      try store.clearAll()
    }
    store.beforeClearSnapshotWriteForTesting = nil

    // Both the live delta sidecar and in-memory history must remain intact.
    #expect(FileManager.default.fileExists(atPath: deltaURL.path))
    #expect(store.loadAll().count == 1)
    #expect(store.loadAll().first?.items.first?.status == .failed)

    // Reopening must recover the full record and outcome.
    let reopened = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopened.loadError == nil)
    #expect(reopened.loadAll().count == 1)
    #expect(reopened.loadAll().first?.items.first?.status == .failed)

    // Subsequent status deltas on the recovered record must replay cleanly.
    try reopened.updateItemStatuses(
      recordID: record.id,
      updates: [itemID: BatchOperationItemUpdate(status: .confirmed)],
      now: now.addingTimeInterval(2)
    )
    let reopenedAgain = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopenedAgain.loadError == nil)
    #expect(reopenedAgain.loadAll().count == 1)
    #expect(reopenedAgain.loadAll().first?.items.first?.status == .confirmed)
  }

  @Test("Failed delta removal after snapshot commit keeps cleared log readable")
  func failedDeltaRemovalKeepsClearedLogReadable() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let store = FileBatchOperationLogStore(fileURL: fileURL)
    let record = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    let itemID = record.items[0].id
    try store.recordIntent(record, now: now)
    try store.updateItemStatuses(
      recordID: record.id,
      updates: [itemID: BatchOperationItemUpdate(status: .confirmed)],
      now: now.addingTimeInterval(1)
    )

    let deltaURL = store.deltaFileURL
    store.beforeClearDeltaRemovalForTesting = {
      throw BatchOperationLogError.writeFailed("Simulated delta unlink failure")
    }
    try store.clearAll()
    store.beforeClearDeltaRemovalForTesting = nil

    // Snapshot is committed and old delta still exists until cleanup retries.
    #expect(FileManager.default.fileExists(atPath: deltaURL.path))
    #expect(store.loadAll().isEmpty)
    #expect(store.persistenceMetrics.uncompactedDeltaCount == 2)

    // Reloading uses the snapshot sequence watermark to skip cleared entries.
    let reloaded = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reloaded.loadError == nil)
    #expect(reloaded.loadAll().isEmpty)

    // New intent + outcome after reload replays cleanly with sequence > watermark.
    let secondRecord = Self.makeRecord(
      profile: profile,
      hash: Self.hashB,
      now: now.addingTimeInterval(5)
    )
    let secondItemID = secondRecord.items[0].id
    try reloaded.recordIntent(secondRecord, now: now.addingTimeInterval(5))
    // Wait for the auto-scheduled stale-delta cleanup before appending the next delta
    // so compaction deterministically removes deltaURL instead of taking the trailing branch.
    reloaded.waitForPendingCompaction()
    #expect(!FileManager.default.fileExists(atPath: deltaURL.path))

    try reloaded.updateItemStatuses(
      recordID: secondRecord.id,
      updates: [secondItemID: BatchOperationItemUpdate(status: .confirmed)],
      now: now.addingTimeInterval(6)
    )

    let reloadedAfterNewWrite = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reloadedAfterNewWrite.loadError == nil)
    #expect(reloadedAfterNewWrite.loadAll().count == 1)
    #expect(reloadedAfterNewWrite.loadAll().first?.id == secondRecord.id)
    #expect(reloadedAfterNewWrite.loadAll().first?.items.first?.status == .confirmed)
  }

  @Test("Valid snapshot with corrupt delta removal failure stays fail-closed and unchanged")
  func validSnapshotWithCorruptDeltaRemovalFailurePreservesSnapshot() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let deltaURL = FileBatchOperationLogStore.deltaFileURL(for: fileURL)
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    // Seed a valid compacted snapshot first.
    let seededStore = FileBatchOperationLogStore(fileURL: fileURL)
    let record = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    try seededStore.recordIntent(record, now: now)
    _ = try seededStore.compactNow()
    let originalSnapshotData = try Data(contentsOf: fileURL)

    // Corrupt the delta sidecar and reopen.
    try Data("{corrupt delta".utf8).write(to: deltaURL)
    let store = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(store.loadError != nil)

    store.beforeClearDeltaRemovalForTesting = {
      throw BatchOperationLogError.writeFailed("Simulated delta unlink failure")
    }
    #expect(throws: BatchOperationLogError.self) {
      try store.clearAll()
    }
    store.beforeClearDeltaRemovalForTesting = nil

    #expect(store.loadError != nil)
    #expect(try Data(contentsOf: fileURL) == originalSnapshotData)
    let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    #expect(files.contains { $0.hasPrefix("batch-operation-log-deltas-corrupt-") })
  }

  @Test("Corrupt snapshot with valid delta removal failure stays fail-closed on reload")
  func corruptSnapshotWithValidDeltaRemovalFailureStaysFailClosed() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let profile = Self.makeProfile()
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    // Seed a valid delta sidecar containing a recordIntent entry.
    let seededStore = FileBatchOperationLogStore(fileURL: fileURL)
    let record = Self.makeRecord(profile: profile, hash: Self.hashA, now: now)
    try seededStore.recordIntent(record, now: now)

    // Corrupt the base snapshot while preserving the valid delta sidecar.
    let corruptSnapshot = Data("{not valid json".utf8)
    try corruptSnapshot.write(to: fileURL)

    let store = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(store.loadError != nil)

    store.beforeClearDeltaRemovalForTesting = {
      throw BatchOperationLogError.writeFailed("Simulated delta unlink failure")
    }
    #expect(throws: BatchOperationLogError.self) {
      try store.clearAll()
    }
    store.beforeClearDeltaRemovalForTesting = nil

    #expect(store.loadError != nil)
    #expect(try Data(contentsOf: fileURL) == corruptSnapshot)

    // Reopening must remain fail-closed instead of resurrecting delta entries.
    let reopened = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(reopened.loadError != nil)
    #expect(reopened.loadAll().isEmpty)
  }
}
