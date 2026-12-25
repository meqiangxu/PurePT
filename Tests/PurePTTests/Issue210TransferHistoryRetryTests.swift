import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #210 Transfer History Write Retry")
struct Issue210TransferHistoryRetryTests {
  private static func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue-210-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private static func makeAnalytics(
    uploadedBytes: Int64,
    downloadedBytes: Int64
  ) -> SeedingAnalyticsSnapshot {
    SeedingAnalyticsSnapshot(
      cumulative: UsageSummaryMetrics(
        uploadedBytes: uploadedBytes,
        downloadedBytes: downloadedBytes,
        secondsActive: 3600
      ),
      currentSession: nil,
      liveUploadSpeed: 0,
      liveDownloadSpeed: 0,
      totalTorrentCount: 1,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: downloadedBytes,
      totalLoadedSizeBytes: downloadedBytes,
      totalLoadedUploadedBytes: uploadedBytes,
      totalLoadedDownloadedBytes: downloadedBytes,
      trackerBreakdown: []
    )
  }

  private static func makeDate(_ iso: String) throws -> Date {
    let formatter = ISO8601DateFormatter()
    return try #require(formatter.date(from: iso))
  }

  private static func realWriteArchive(
    _ archive: TransferHistoryArchive,
    to fileURL: URL
  ) -> Bool {
    do {
      let directory = fileURL.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(archive)
      try data.write(to: fileURL, options: [.atomic])
      return true
    } catch {
      return false
    }
  }

  @Test("Failed write stays dirty and succeeds on next flush without new record")
  func failedWriteRetriesOnFlush() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let blockerURL = tempDir.appendingPathComponent("parent", isDirectory: false)
    try Data("block".utf8).write(to: blockerURL)
    let fileURL = blockerURL.appendingPathComponent("history.json", isDirectory: false)

    let serverID = UUID()
    let timestamp = try Self.makeDate("2026-01-10T10:05:00Z")

    let store = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 1_000, downloadedBytes: 500),
      for: serverID,
      at: timestamp
    )
    store.flush()

    #expect(store.history(for: serverID).hourlySnapshots.count == 1)
    #expect(!FileManager.default.fileExists(atPath: fileURL.path))

    try FileManager.default.removeItem(at: blockerURL)
    try FileManager.default.createDirectory(at: blockerURL, withIntermediateDirectories: true)

    store.flush()

    let reloaded = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    let history = reloaded.history(for: serverID)
    #expect(history.hourlySnapshots.count == 1)
    #expect(history.hourlySnapshots.first?.uploadedBytes == 1_000)
    #expect(history.hourlySnapshots.first?.downloadedBytes == 500)
  }

  @Test("Failed removal stays dirty and persists deletion on next flush")
  func failedRemovalRetriesOnFlush() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let subDir = tempDir.appendingPathComponent("sub", isDirectory: true)
    let savedSubDir = tempDir.appendingPathComponent("sub-saved", isDirectory: true)
    let fileURL = subDir.appendingPathComponent("history.json", isDirectory: false)

    let serverID = UUID()
    let timestamp = try Self.makeDate("2026-01-10T11:05:00Z")

    let store = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 2_000, downloadedBytes: 1_000),
      for: serverID,
      at: timestamp
    )
    store.flush()

    let initialReload = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    #expect(initialReload.history(for: serverID).hourlySnapshots.count == 1)

    // Move directory aside and block path with a regular file.
    try FileManager.default.moveItem(at: subDir, to: savedSubDir)
    try Data("block".utf8).write(to: subDir)

    store.removeHistory(for: serverID)
    store.flush()
    #expect(store.history(for: serverID) == .empty)

    // Restore original directory containing the stale history file.
    try FileManager.default.removeItem(at: subDir)
    try FileManager.default.moveItem(at: savedSubDir, to: subDir)

    store.flush()

    let reloaded = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    #expect(reloaded.history(for: serverID) == .empty)
  }

  @Test("Newer mutation during successful in-flight write is persisted on next flush")
  func mutationDuringSuccessfulInFlightWriteIsPersisted() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("history.json", isDirectory: false)
    let serverID = UUID()
    let t0 = try Self.makeDate("2026-01-10T12:00:00Z")
    let t1 = try Self.makeDate("2026-01-10T12:00:10Z")

    let firstWriteEntered = DispatchSemaphore(value: 0)
    let releaseFirstWrite = DispatchSemaphore(value: 0)
    let state = LockedCounter()

    let store = FileTransferHistoryStore(
      fileURL: fileURL,
      minPersistInterval: 60,
      archiveWriter: { archive, url in
        let attempt = state.increment()
        if attempt == 1 {
          firstWriteEntered.signal()
          _ = releaseFirstWrite.wait(timeout: .now() + .seconds(5))
        }
        return Self.realWriteArchive(archive, to: url)
      }
    )

    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 1_000, downloadedBytes: 100),
      for: serverID,
      at: t0
    )
    #expect(firstWriteEntered.wait(timeout: .now() + .seconds(5)) == .success)

    // Within minPersistInterval, so this only bumps mutationVersion in memory.
    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 2_500, downloadedBytes: 250),
      for: serverID,
      at: t1
    )

    releaseFirstWrite.signal()
    store.flush()

    #expect(state.value == 2)
    let reloaded = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    let snap = try #require(reloaded.history(for: serverID).hourlySnapshots.first)
    #expect(snap.uploadedBytes == 2_500)
    #expect(snap.downloadedBytes == 250)
  }

  @Test("Newer mutation during failed in-flight write is persisted on next flush")
  func mutationDuringFailedInFlightWriteIsPersisted() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("history.json", isDirectory: false)
    let serverID = UUID()
    let t0 = try Self.makeDate("2026-01-10T13:00:00Z")
    let t1 = try Self.makeDate("2026-01-10T13:00:10Z")

    let firstWriteEntered = DispatchSemaphore(value: 0)
    let releaseFirstWrite = DispatchSemaphore(value: 0)
    let state = LockedCounter()

    let store = FileTransferHistoryStore(
      fileURL: fileURL,
      minPersistInterval: 60,
      archiveWriter: { archive, url in
        let attempt = state.increment()
        if attempt == 1 {
          firstWriteEntered.signal()
          _ = releaseFirstWrite.wait(timeout: .now() + .seconds(5))
          return false
        }
        return Self.realWriteArchive(archive, to: url)
      }
    )

    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 1_000, downloadedBytes: 100),
      for: serverID,
      at: t0
    )
    #expect(firstWriteEntered.wait(timeout: .now() + .seconds(5)) == .success)

    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 3_000, downloadedBytes: 300),
      for: serverID,
      at: t1
    )

    releaseFirstWrite.signal()
    store.flush()

    #expect(state.value == 2)
    let reloaded = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    let snap = try #require(reloaded.history(for: serverID).hourlySnapshots.first)
    #expect(snap.uploadedBytes == 3_000)
    #expect(snap.downloadedBytes == 300)
  }

  @Test("A dirty flush restarts the record throttle even when it fails", arguments: [true, false])
  func dirtyFlushThrottlesNextRecord(flushSucceeds: Bool) throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("history.json")
    let serverID = UUID()
    let start = try Self.makeDate("2026-01-10T14:00:00Z")
    let attempts = LockedCounter()
    let store = FileTransferHistoryStore(
      fileURL: fileURL,
      minPersistInterval: 60,
      nowProvider: { start.addingTimeInterval(59) },
      archiveWriter: { archive, url in
        let attempt = attempts.increment()
        if attempt == 2 && !flushSucceeds { return false }
        // Keep the next attempt dirty so a premature automatic write cannot hide behind flush().
        if attempt == 3 { return false }
        return Self.realWriteArchive(archive, to: url)
      }
    )

    func record(_ uploaded: Int64, atSecond second: TimeInterval) {
      store.record(
        analytics: Self.makeAnalytics(uploadedBytes: uploaded, downloadedBytes: 100),
        for: serverID,
        at: start.addingTimeInterval(second)
      )
    }

    record(1_000, atSecond: 0)
    store.flush()
    record(2_000, atSecond: 55)
    store.flush()
    #expect(attempts.value == 2)

    // The initial record's interval has elapsed, but the dirty flush was one second ago.
    record(3_000, atSecond: 60)
    store.flush()
    #expect(attempts.value == 3)

    store.flush()
    #expect(attempts.value == 4)
    let reloaded = FileTransferHistoryStore(fileURL: fileURL)
    #expect(reloaded.history(for: serverID).hourlySnapshots.first?.uploadedBytes == 3_000)
  }

  @Test("Record calls stay throttled after write failure until minPersistInterval elapses")
  func recordCallsRemainThrottledAfterFailure() throws {
    let tempDir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("history.json", isDirectory: false)
    let serverID = UUID()
    let t0 = try Self.makeDate("2026-01-10T14:00:00Z")
    let t10 = try Self.makeDate("2026-01-10T14:00:10Z")
    let t20 = try Self.makeDate("2026-01-10T14:00:20Z")
    let t60 = try Self.makeDate("2026-01-10T14:01:00Z")

    let firstAttemptDone = DispatchSemaphore(value: 0)
    let secondAttemptDone = DispatchSemaphore(value: 0)
    let gate = LockedWriteGate()

    let store = FileTransferHistoryStore(
      fileURL: fileURL,
      minPersistInterval: 60,
      archiveWriter: { archive, url in
        let attempt = gate.recordAttempt()
        if gate.shouldFail {
          if attempt == 1 {
            firstAttemptDone.signal()
          } else if attempt == 2 {
            secondAttemptDone.signal()
          }
          return false
        }
        return Self.realWriteArchive(archive, to: url)
      }
    )

    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 1_000, downloadedBytes: 100),
      for: serverID,
      at: t0
    )
    #expect(firstAttemptDone.wait(timeout: .now() + .seconds(5)) == .success)
    #expect(gate.attempts == 1)

    // Still inside minPersistInterval; must not trigger a retry storm.
    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 1_200, downloadedBytes: 120),
      for: serverID,
      at: t10
    )
    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 1_400, downloadedBytes: 140),
      for: serverID,
      at: t20
    )
    #expect(gate.attempts == 1)

    // After interval elapses, next changed record retries.
    store.record(
      analytics: Self.makeAnalytics(uploadedBytes: 1_600, downloadedBytes: 160),
      for: serverID,
      at: t60
    )
    #expect(secondAttemptDone.wait(timeout: .now() + .seconds(5)) == .success)
    #expect(gate.attempts == 2)

    gate.allowSuccess()
    store.flush()
    #expect(gate.attempts == 3)

    // Calling flush again after success must not perform redundant writes.
    store.flush()
    #expect(gate.attempts == 3)

    let reloaded = FileTransferHistoryStore(fileURL: fileURL, minPersistInterval: 60)
    let snap = try #require(reloaded.history(for: serverID).hourlySnapshots.first)
    #expect(snap.uploadedBytes == 1_600)
    #expect(snap.downloadedBytes == 160)
  }
}

private final class LockedCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int {
    lock.withLock { count }
  }

  func increment() -> Int {
    lock.withLock {
      count += 1
      return count
    }
  }
}

private final class LockedWriteGate: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  private var failing = true

  var attempts: Int {
    lock.withLock { count }
  }

  var shouldFail: Bool {
    lock.withLock { failing }
  }

  func recordAttempt() -> Int {
    lock.withLock {
      count += 1
      return count
    }
  }

  func allowSuccess() {
    lock.withLock {
      failing = false
    }
  }
}
