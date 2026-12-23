import Foundation
import PurePTCore
import Testing

@Suite("Issue #170 Widget Snapshot Freshness Tests")
struct Issue170WidgetFreshnessTests {
  @Test("WidgetStatusSnapshot sanitizes stale-after intervals to 60s...86400s")
  func testSanitizedStaleAfterInterval() {
    #expect(
      WidgetStatusSnapshot.sanitizedStaleAfterInterval(.nan)
        == WidgetStatusSnapshot.defaultStaleAfterSeconds
    )
    #expect(
      WidgetStatusSnapshot.sanitizedStaleAfterInterval(.infinity)
        == WidgetStatusSnapshot.defaultStaleAfterSeconds
    )
    #expect(
      WidgetStatusSnapshot.sanitizedStaleAfterInterval(-10)
        == WidgetStatusSnapshot.minimumStaleAfterSeconds
    )
    #expect(
      WidgetStatusSnapshot.sanitizedStaleAfterInterval(999_999)
        == WidgetStatusSnapshot.maximumStaleAfterSeconds
    )
    #expect(WidgetStatusSnapshot.sanitizedStaleAfterInterval(180) == 180)
  }

  @Test("WidgetStatusSnapshot evaluates freshness across boundary, invalid, and skewed dates")
  func testFreshnessAndExpirationBoundaries() throws {
    let base = Date(timeIntervalSince1970: 1_760_000_000)

    func makeSnapshot(updatedAt: Date) -> WidgetStatusSnapshot {
      WidgetStatusSnapshot(
        updatedAt: updatedAt,
        serverID: ServerProfile.defaultLocal.id,
        serverName: "Box",
        engine: .transmission,
        isConnected: true,
        isPTSafe: true,
        unsafeProtocols: [],
        isTurtleModeEnabled: false,
        uploadSpeedBytesPerSecond: 100,
        downloadSpeedBytesPerSecond: 200,
        activeTorrentCount: 1,
        seedingTorrentCount: 1,
        pausedTorrentCount: 0,
        totalTorrentCount: 1,
        errorTorrentCount: 0,
        protectedHitAndRunCount: 0,
        topHitAndRunTimers: [],
        redactedErrorSummary: nil
      )
    }

    let fresh = makeSnapshot(updatedAt: base)
    #expect(fresh.freshness(at: base) == .fresh)
    #expect(fresh.freshness(at: base.addingTimeInterval(299.9)) == .fresh)
    #expect(fresh.freshness(at: base.addingTimeInterval(300.0)) == .stale)
    #expect(fresh.freshness(at: base.addingTimeInterval(86_400)) == .stale)
    #expect(fresh.staleExpirationDate(relativeTo: base) == base.addingTimeInterval(300))
    #expect(fresh.staleExpirationDate(relativeTo: base.addingTimeInterval(300)) == nil)

    // Epoch 0 (such as preview placeholder) is never treated as fresh live data.
    #expect(WidgetStatusSnapshot.placeholder.freshness(at: base) == .stale)
    #expect(
      makeSnapshot(updatedAt: Date(timeIntervalSince1970: 0)).freshness(at: base) == .stale
    )

    // Slight future skew (<= 60s) remains fresh and expires monotonically at updatedAt + stale.
    let slightFuture = makeSnapshot(updatedAt: base.addingTimeInterval(30))
    #expect(slightFuture.freshness(at: base) == .fresh)
    #expect(slightFuture.staleExpirationDate(relativeTo: base) == base.addingTimeInterval(330))
    #expect(slightFuture.freshness(at: base.addingTimeInterval(330)) == .stale)

    // Excessive future skew (> 60s) fails closed to stale.
    let farFuture = makeSnapshot(updatedAt: base.addingTimeInterval(61))
    #expect(farFuture.freshness(at: base) == .stale)
    #expect(farFuture.staleExpirationDate(relativeTo: base) == nil)
    #expect(fresh.freshness(at: base, staleAfter: .nan) == .fresh)
  }

  @Test("WidgetSnapshotStore checks schemaVersion before full decoding and treats missing as nil")
  func testLoadStrictMissingAndIncompatibleFutureSchema() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue170-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let snapshotURL = tempDir.appendingPathComponent("widget.json")
    let store = WidgetSnapshotStore(fileURL: snapshotURL)

    #expect(try store.loadStrict() == nil)

    // Minimal incompatible future-schema payload without any v1 fields must report
    // unsupportedSchemaVersion rather than DecodingError.
    try Data(#"{"schemaVersion": 2, "breakingField": true}"#.utf8).write(to: snapshotURL)
    do {
      _ = try store.loadStrict()
      Issue.record("Expected WidgetSnapshotStoreError.unsupportedSchemaVersion(2)")
    } catch let error as WidgetSnapshotStoreError {
      #expect(error == .unsupportedSchemaVersion(2))
    }

    // Invalid schemaVersion type falls through to decode failure (corrupt).
    try Data(#"{"schemaVersion": "two"}"#.utf8).write(to: snapshotURL)
    do {
      _ = try store.loadStrict()
      Issue.record("Expected DecodingError for non-integer schemaVersion")
    } catch is WidgetSnapshotStoreError {
      Issue.record("Non-integer schemaVersion should not throw unsupportedSchemaVersion")
    } catch {
      // Expected decode failure.
    }
  }
}
