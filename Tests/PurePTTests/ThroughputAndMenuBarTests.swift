import AppKit
import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class FakeThroughputClock: @unchecked Sendable {
  private let lock = NSLock()
  private var currentDate: Date

  init(_ startDate: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
    self.currentDate = startDate
  }

  func now() -> Date {
    lock.withLock { currentDate }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock {
      currentDate = currentDate.addingTimeInterval(seconds)
    }
  }
}

private final class ThroughputMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var uploadSpeed: Int64
  private var downloadSpeed: Int64
  private var torrentsJSON: String
  private var lastKnownTorrentIDs: Set<Int>
  private var shouldFail: Bool = false

  init(uploadSpeed: Int64 = 0, downloadSpeed: Int64 = 0, torrentsJSON: String = "[]") {
    self.uploadSpeed = uploadSpeed
    self.downloadSpeed = downloadSpeed
    self.torrentsJSON = torrentsJSON
    self.lastKnownTorrentIDs = Set(
      Self.parseTorrentsArray(torrentsJSON).compactMap { $0["id"] as? Int })
  }

  private static func parseTorrentsArray(_ json: String) -> [[String: Any]] {
    let data = Data(json.utf8)
    return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  func configure(
    uploadSpeed: Int64? = nil,
    downloadSpeed: Int64? = nil,
    torrentsJSON: String? = nil,
    shouldFail: Bool? = nil
  ) {
    lock.withLock {
      if let uploadSpeed { self.uploadSpeed = uploadSpeed }
      if let downloadSpeed { self.downloadSpeed = downloadSpeed }
      if let torrentsJSON { self.torrentsJSON = torrentsJSON }
      if let shouldFail { self.shouldFail = shouldFail }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let (up, down, torrentsStr, removedIDs, failNow) = lock.withLock {
      () -> (Int64, Int64, String, [Int], Bool) in
      var removed: [Int] = []
      if method == "torrent-get", !shouldFail {
        let currentIDs = Set(Self.parseTorrentsArray(torrentsJSON).compactMap { $0["id"] as? Int })
        if let idsString = arguments["ids"] as? String, idsString == "recently-active" {
          removed = Array(lastKnownTorrentIDs.subtracting(currentIDs)).sorted()
        }
        lastKnownTorrentIDs = currentIDs
      }
      return (uploadSpeed, downloadSpeed, torrentsJSON, removed, shouldFail)
    }

    if failNow {
      throw URLError(.cannotConnectToHost)
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "session-stats":
      let torrentCount = Self.parseTorrentsArray(torrentsStr).count
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 1,
            "downloadSpeed": \(down),
            "pausedTorrentCount": 0,
            "torrentCount": \(torrentCount),
            "uploadSpeed": \(up),
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 0,
              "sessionCount": 1,
              "secondsActive": 60
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 0,
              "sessionCount": 1,
              "secondsActive": 60
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)
    case "torrent-get":
      if !removedIDs.isEmpty {
        let removedJSON = removedIDs.map(String.init).joined(separator: ",")
        let args = #"{"torrents":\#(torrentsStr),"removed":[\#(removedJSON)]}"#
        let json = Data(#"{"result":"success","arguments":\#(args)}"#.utf8)
        return (json, okResponse)
      }
      let json = Data(#"{"result":"success","arguments":{"torrents":\#(torrentsStr)}}"#.utf8)
      return (json, okResponse)
    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/Volumes/PT/Media",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("Throughput History and Menu Bar Tests")
struct ThroughputAndMenuBarTests {
  private static func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: "throughput")
  }

  private static func hasVisibleAlphaPixels(in image: NSImage) -> Bool {
    guard let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first else {
      return false
    }
    for y in 0..<rep.pixelsHigh {
      for x in 0..<rep.pixelsWide {
        if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.05 {
          return true
        }
      }
    }
    return false
  }

  // MARK: - ThroughputRingBuffer

  @Test("Ring buffer handles empty state, negative clamping, and minimum capacity")
  func testRingBufferBasicsAndClamping() {
    var buffer = ThroughputRingBuffer()
    #expect(buffer.capacity == 60)
    #expect(buffer.isEmpty)
    #expect(!buffer.isFull)
    #expect(buffer.count == 0)
    #expect(buffer.latest == nil)
    #expect(buffer.samples.isEmpty)
    #expect(buffer.peakUploadSpeed == 0)
    #expect(buffer.peakDownloadSpeed == 0)
    #expect(buffer.peakCombinedSpeed == 0)

    buffer.append(uploadSpeed: -500, downloadSpeed: -1)
    #expect(buffer.count == 1)
    #expect(!buffer.isEmpty)
    #expect(buffer.latest?.uploadSpeed == 0)
    #expect(buffer.latest?.downloadSpeed == 0)

    var minBuffer = ThroughputRingBuffer(capacity: 0)
    #expect(minBuffer.capacity == 1)
    minBuffer.append(uploadSpeed: 100, downloadSpeed: 200)
    minBuffer.append(uploadSpeed: 300, downloadSpeed: 400)
    #expect(minBuffer.isFull)
    #expect(minBuffer.count == 1)
    #expect(minBuffer.samples.map(\.uploadSpeed) == [300])
  }

  @Test("Ring buffer evicts oldest samples at capacity 60 and recomputes windowed peaks")
  func testRingBufferEvictionAndPeaks() {
    var buffer = ThroughputRingBuffer(capacity: 60)
    let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

    // First 10 samples include high spikes that should later be evicted.
    for index in 1...10 {
      buffer.append(
        timestamp: baseDate.addingTimeInterval(Double(index)),
        uploadSpeed: Int64(index) * 1_000_000,
        downloadSpeed: Int64(index) * 2_000_000
      )
    }

    // Remaining 65 samples have lower steady speeds (total 75 appended -> 1..15 evicted).
    for index in 11...75 {
      buffer.append(
        timestamp: baseDate.addingTimeInterval(Double(index)),
        uploadSpeed: Int64(index) * 1_000,
        downloadSpeed: Int64(index) * 2_000
      )
    }

    #expect(buffer.isFull)
    #expect(buffer.count == 60)

    let retained = buffer.samples
    #expect(retained.count == 60)
    #expect(retained.first?.uploadSpeed == 16_000)
    #expect(retained.last?.uploadSpeed == 75_000)
    #expect(buffer.latest?.id == retained.last?.id)

    // Verify strictly monotonic IDs.
    let ids = retained.map(\.id)
    #expect(ids == Array(16...75).map(UInt64.init))

    // Evicted spikes (10M / 20M) must no longer affect windowed peaks.
    #expect(buffer.peakUploadSpeed == 75_000)
    #expect(buffer.peakDownloadSpeed == 150_000)
    #expect(buffer.peakCombinedSpeed == 150_000)

    let lastIDBeforeReset = buffer.latest?.id ?? 0
    buffer.reset()
    #expect(buffer.isEmpty)
    #expect(buffer.samples.isEmpty)
    #expect(buffer.peakCombinedSpeed == 0)

    buffer.append(uploadSpeed: 500, downloadSpeed: 600)
    #expect((buffer.latest?.id ?? 0) > lastIDBeforeReset)
  }

  @Test("Ring buffer replaceLatest and throttled record keep count unchanged inside window")
  func testRingBufferReplaceLatestAndRecord() {
    var buffer = ThroughputRingBuffer(capacity: 5)
    let start = Date(timeIntervalSince1970: 1_750_000_000)

    // Calling replaceLatest on an empty buffer appends the initial sample.
    buffer.replaceLatest(timestamp: start, uploadSpeed: 100, downloadSpeed: 200)
    #expect(buffer.count == 1)
    #expect(buffer.latest?.uploadSpeed == 100)

    // Recording within minInterval overwrites the latest sample instead of appending.
    buffer.record(
      at: start.addingTimeInterval(0.2),
      uploadSpeed: 900,
      downloadSpeed: 1_200,
      minInterval: 0.75
    )
    #expect(buffer.count == 1)
    #expect(buffer.latest?.uploadSpeed == 900)
    #expect(buffer.latest?.downloadSpeed == 1_200)
    #expect(buffer.peakUploadSpeed == 900)

    // Recording at or after minInterval appends a new sample.
    buffer.record(
      at: start.addingTimeInterval(0.75),
      uploadSpeed: 300,
      downloadSpeed: 400,
      minInterval: 0.75
    )
    #expect(buffer.count == 2)
    #expect(buffer.samples.map(\.uploadSpeed) == [900, 300])
  }

  // MARK: - SparklineSeriesBuilder

  @Test("Sparkline series builder handles empty, single-sample, partial, and full buffers")
  func testSparklineSeriesBuilder() {
    let emptyPoints = SparklineSeriesBuilder.points(from: [], capacity: 60, metric: .upload)
    #expect(
      emptyPoints == [
        SparklinePoint(slot: 0, bytesPerSecond: 0),
        SparklinePoint(slot: 59, bytesPerSecond: 0),
      ]
    )

    let singleSample = [
      ThroughputSample(id: 1, timestamp: Date(), uploadSpeed: 4_096, downloadSpeed: 8_192)
    ]
    let singlePoints = SparklineSeriesBuilder.points(
      from: singleSample,
      capacity: 60,
      metric: .download
    )
    #expect(
      singlePoints == [
        SparklinePoint(slot: 58, bytesPerSecond: 8_192),
        SparklinePoint(slot: 59, bytesPerSecond: 8_192),
      ]
    )

    var buffer = ThroughputRingBuffer(capacity: 60)
    for idx in 1...5 {
      buffer.append(uploadSpeed: Int64(idx * 100), downloadSpeed: Int64(idx * 200))
    }
    let partial = SparklineSeriesBuilder.points(
      from: buffer.samples,
      capacity: 60,
      metric: .upload
    )
    #expect(partial.count == 5)
    #expect(partial.map(\.slot) == [55, 56, 57, 58, 59])
    #expect(partial.map(\.bytesPerSecond) == [100, 200, 300, 400, 500])

    for idx in 6...65 {
      buffer.append(uploadSpeed: Int64(idx * 100), downloadSpeed: Int64(idx * 200))
    }
    let full = SparklineSeriesBuilder.points(
      from: buffer.samples,
      capacity: 60,
      metric: .upload
    )
    #expect(full.count == 60)
    #expect(full.first?.slot == 0)
    #expect(full.last?.slot == 59)
    #expect(full.first?.bytesPerSecond == 600)
    #expect(full.last?.bytesPerSecond == 6_500)

    #expect(SparklineSeriesBuilder.xDomain(capacity: 60) == 0...59)
    #expect(SparklineSeriesBuilder.xDomain(capacity: 1) == 0...1)
    #expect(SparklineSeriesBuilder.yAxisUpperBound(peakBytesPerSecond: 0) == 1.0)
    #expect(SparklineSeriesBuilder.yAxisUpperBound(peakBytesPerSecond: -50) == 1.0)
    #expect(SparklineSeriesBuilder.yAxisUpperBound(peakBytesPerSecond: 1_000) == 1_150.0)
  }

  // MARK: - Formatters & MenuBarStatusImageRenderer

  @Test("Menu bar speed formatters keep fixed width across B/s through 100+ GB/s")
  func testMenuBarSpeedFormatting() {
    let gb: Int64 = 1_024 * 1_024 * 1_024
    let mb: Int64 = 1_024 * 1_024

    #expect(Formatters.menuBarSpeed(-100) == "0 B/s")
    #expect(Formatters.menuBarSpeed(0) == "0 B/s")
    #expect(Formatters.menuBarSpeed(512) == "512 B/s")
    #expect(Formatters.menuBarSpeed(10 * gb) == "10.0 GB/s")
    #expect(Formatters.menuBarSpeed(125 * gb) == "125 GB/s")

    let testSpeeds: [Int64] = [
      0,
      999,
      1_536,
      99 * 1_024,
      100 * mb - 1_000,
      250 * mb,
      9 * gb,
      10 * gb,
      99 * gb,
      250 * gb,
      999 * gb,
    ]
    for speed in testSpeeds {
      let compact = Formatters.menuBarSpeed(speed)
      #expect(compact.count <= 9)

      let fixed = Formatters.fixedWidthSpeed(speed)
      #expect(fixed.count == 9)

      let inline = MenuBarStatusImageRenderer.inlineMonospacedString(
        uploadSpeed: speed,
        downloadSpeed: speed
      )
      #expect(inline.count == 24)
    }
  }

  @Test("Menu bar collapse, symbol priority, and accessibility summary rules")
  func testMenuBarStateLogic() {
    #expect(
      MenuBarStatusImageRenderer.shouldCollapseToIconOnly(
        mode: .iconOnlyWhenIdle,
        isConnected: true,
        uploadSpeed: 0,
        downloadSpeed: 0
      )
    )
    #expect(
      MenuBarStatusImageRenderer.shouldCollapseToIconOnly(
        mode: .iconOnlyWhenIdle,
        isConnected: false,
        uploadSpeed: 100,
        downloadSpeed: 100
      )
    )
    #expect(
      !MenuBarStatusImageRenderer.shouldCollapseToIconOnly(
        mode: .iconOnlyWhenIdle,
        isConnected: true,
        uploadSpeed: 1,
        downloadSpeed: 0
      )
    )
    #expect(
      !MenuBarStatusImageRenderer.shouldCollapseToIconOnly(
        mode: .compactStacked,
        isConnected: true,
        uploadSpeed: 0,
        downloadSpeed: 0
      )
    )

    #expect(
      MenuBarStatusImageRenderer.symbolName(
        isConnected: false,
        isPTSafe: false,
        isTurtleModeEnabled: true
      ) == "bolt.horizontal.circle"
    )
    #expect(
      MenuBarStatusImageRenderer.symbolName(
        isConnected: true,
        isPTSafe: false,
        isTurtleModeEnabled: true
      ) == "exclamationmark.shield.fill"
    )
    #expect(
      MenuBarStatusImageRenderer.symbolName(
        isConnected: true,
        isPTSafe: true,
        isTurtleModeEnabled: true
      ) == "tortoise.fill"
    )
    #expect(
      MenuBarStatusImageRenderer.symbolName(
        isConnected: true,
        isPTSafe: true,
        isTurtleModeEnabled: false
      ) == "arrow.up.arrow.down.circle.fill"
    )

    let offlineSummary = MenuBarStatusImageRenderer.accessibilitySummary(
      isConnected: false,
      uploadSpeed: 100,
      downloadSpeed: 200,
      isPTSafe: true,
      isTurtleModeEnabled: false
    )
    #expect(offlineSummary == "PurePT Offline")

    let warningTurtleSummary = MenuBarStatusImageRenderer.accessibilitySummary(
      isConnected: true,
      uploadSpeed: 1_024,
      downloadSpeed: 2_048,
      isPTSafe: false,
      isTurtleModeEnabled: true
    )
    #expect(warningTurtleSummary.contains("PT Warning"))
    #expect(warningTurtleSummary.contains("Turtle Mode"))
  }

  @MainActor
  @Test("Renderer produces fixed-width Retina template images with cache hit and miss")
  func testMenuBarImageRendering() {
    let stackedIdle = MenuBarRenderSpec(
      mode: .compactStacked,
      isConnected: true,
      uploadSpeed: 0,
      downloadSpeed: 0,
      isPTSafe: true,
      isTurtleModeEnabled: false,
      backingScale: 2.0
    )
    let stackedFast = MenuBarRenderSpec(
      mode: .compactStacked,
      isConnected: true,
      uploadSpeed: 125_000_000,
      downloadSpeed: 980_000_000,
      isPTSafe: true,
      isTurtleModeEnabled: false,
      backingScale: 2.0
    )

    let imageIdle1 = MenuBarStatusImageRenderer.renderImage(for: stackedIdle)
    let imageIdle2 = MenuBarStatusImageRenderer.renderImage(for: stackedIdle)
    let imageFast = MenuBarStatusImageRenderer.renderImage(for: stackedFast)

    // Cache hit returns identical NSImage reference; changed speed misses cache.
    #expect(imageIdle1 === imageIdle2)
    #expect(imageIdle1 !== imageFast)

    // Zero-jitter fixed dimensions and template flag.
    #expect(imageIdle1.size == MenuBarStatusImageRenderer.compactStackedSize)
    #expect(imageFast.size == MenuBarStatusImageRenderer.compactStackedSize)
    #expect(imageIdle1.isTemplate)
    #expect(imageFast.isTemplate)

    let rep = imageFast.representations.compactMap { $0 as? NSBitmapImageRep }.first
    #expect(rep != nil)
    #expect(rep?.pixelsWide == Int(MenuBarStatusImageRenderer.compactStackedSize.width * 2))
    #expect(rep?.pixelsHigh == Int(MenuBarStatusImageRenderer.compactStackedSize.height * 2))
    #expect(Self.hasVisibleAlphaPixels(in: imageFast))

    // Inline monospaced keeps constant width across speeds and respects backing scale.
    let inlineSlow = MenuBarRenderSpec(
      mode: .inlineMonospaced,
      isConnected: true,
      uploadSpeed: 0,
      downloadSpeed: 0,
      isPTSafe: true,
      isTurtleModeEnabled: false,
      backingScale: 3.0
    )
    let inlineFast = MenuBarRenderSpec(
      mode: .inlineMonospaced,
      isConnected: true,
      uploadSpeed: 500_000_000_000,
      downloadSpeed: 250_000_000,
      isPTSafe: true,
      isTurtleModeEnabled: true,
      backingScale: 3.0
    )
    let inlineImageSlow = MenuBarStatusImageRenderer.renderImage(for: inlineSlow)
    let inlineImageFast = MenuBarStatusImageRenderer.renderImage(for: inlineFast)

    #expect(inlineImageSlow.size == MenuBarStatusImageRenderer.inlineMonospacedSize)
    #expect(inlineImageFast.size == MenuBarStatusImageRenderer.inlineMonospacedSize)
    #expect(inlineImageFast.isTemplate)

    let inlineRep = inlineImageFast.representations.compactMap { $0 as? NSBitmapImageRep }.first
    #expect(
      inlineRep?.pixelsWide == Int(MenuBarStatusImageRenderer.inlineMonospacedSize.width * 3)
    )
    #expect(
      inlineRep?.pixelsHigh == Int(MenuBarStatusImageRenderer.inlineMonospacedSize.height * 3)
    )
    #expect(Self.hasVisibleAlphaPixels(in: inlineImageFast))

    // Non-square SF Symbols (e.g. tortoise.fill) preserve aspect ratio and fixed canvas size.
    let wideRect = MenuBarStatusImageRenderer.fittedSymbolRect(
      symbolSize: NSSize(width: 24, height: 12),
      boxSize: 14,
      canvasHeight: 18
    )
    #expect(wideRect != nil)
    #expect(wideRect?.width == 14)
    #expect(wideRect?.height == 7)
    #expect(wideRect?.origin.x == 1)
    #expect(wideRect?.origin.y == 5.5)

    let tallRect = MenuBarStatusImageRenderer.fittedSymbolRect(
      symbolSize: NSSize(width: 10, height: 20),
      boxSize: 14,
      canvasHeight: 18
    )
    #expect(tallRect != nil)
    #expect(tallRect?.width == 7)
    #expect(tallRect?.height == 14)
    #expect(tallRect?.origin.x == 4.5)
    #expect(tallRect?.origin.y == 2)

    #expect(
      MenuBarStatusImageRenderer.fittedSymbolRect(
        symbolSize: .zero,
        boxSize: 14,
        canvasHeight: 18
      ) == nil
    )

    let turtleSpec = MenuBarRenderSpec(
      mode: .compactStacked,
      isConnected: true,
      uploadSpeed: 2_048,
      downloadSpeed: 4_096,
      isPTSafe: true,
      isTurtleModeEnabled: true,
      backingScale: 2.0
    )
    let turtleImage = MenuBarStatusImageRenderer.renderImage(for: turtleSpec)
    #expect(turtleImage.size == MenuBarStatusImageRenderer.compactStackedSize)
    #expect(turtleImage.isTemplate)
    #expect(Self.hasVisibleAlphaPixels(in: turtleImage))
  }

  // MARK: - AppState Integration & Persistence

  @MainActor
  @Test("AppState persists menu bar display mode and sidebar sparkline preference")
  func testAppStatePreferencesPersistence() throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = ThroughputMockTransport()
    let state1 = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(state1.menuBarDisplayMode == .compactStacked)
    #expect(state1.isSidebarSparklineExpanded)

    state1.menuBarDisplayMode = .inlineMonospaced
    state1.isSidebarSparklineExpanded = false

    let state2 = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(state2.menuBarDisplayMode == .inlineMonospaced)
    #expect(!state2.isSidebarSparklineExpanded)
  }

  @MainActor
  @Test("AppState records global and inspected histories and resets on switch or removal")
  func testAppStateThroughputHistoryLifecycle() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let twoTorrentsJSON = """
      [
        {
          "id": 1,
          "name": "Alpha.Ubuntu.ISO",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000000000,
          "leftUntilDone": 0,
          "rateDownload": 100,
          "rateUpload": 50000,
          "uploadRatio": 2.0,
          "uploadedEver": 2000000000,
          "downloadedEver": 1000000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/PT",
          "addedDate": 1733000000,
          "trackerStats": [],
          "labels": []
        },
        {
          "id": 2,
          "name": "Beta.Debian.ISO",
          "status": 4,
          "percentDone": 0.5,
          "totalSize": 2000000000,
          "leftUntilDone": 1000000000,
          "rateDownload": 900000,
          "rateUpload": 20000,
          "uploadRatio": 0.2,
          "uploadedEver": 200000000,
          "downloadedEver": 1000000000,
          "eta": 120,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/PT",
          "addedDate": 1733000100,
          "trackerStats": [],
          "labels": []
        }
      ]
      """

    let clock = FakeThroughputClock()
    let transport = ThroughputMockTransport(
      uploadSpeed: 70_000,
      downloadSpeed: 900_100,
      torrentsJSON: twoTorrentsJSON
    )
    let profileA = ServerProfile(name: "Server A", host: "127.0.0.1", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "127.0.0.1", port: 9092)
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    await state.refresh(forceSessionFetch: true)
    #expect(state.globalThroughputHistory.count == 1)
    #expect(state.globalThroughputHistory.latest?.uploadSpeed == 70_000)
    #expect(state.globalThroughputHistory.latest?.downloadSpeed == 900_100)
    #expect(state.inspectedTorrentThroughputHistory.isEmpty)

    // Selecting torrent 1 seeds 1 baseline sample.
    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    state.selectSingleTorrent(id1)
    #expect(state.inspectedTorrentHistoryID == id1)
    #expect(state.inspectedTorrentThroughputHistory.count == 1)
    #expect(state.inspectedTorrentThroughputHistory.latest?.uploadSpeed == 50_000)

    clock.advance(by: 1.5)
    await state.refresh()
    #expect(state.globalThroughputHistory.count == 2)
    #expect(state.inspectedTorrentThroughputHistory.count == 2)

    // Switching selection to torrent 2 resets and seeds torrent 2.
    state.selectSingleTorrent(id2)
    #expect(state.inspectedTorrentHistoryID == id2)
    #expect(state.inspectedTorrentThroughputHistory.count == 1)
    #expect(state.inspectedTorrentThroughputHistory.latest?.downloadSpeed == 900_000)

    // Multi-select clears inspected torrent history.
    state.selectedTorrentIDs = [id1, id2]
    #expect(state.inspectedTorrentHistoryID == nil)
    #expect(state.inspectedTorrentThroughputHistory.isEmpty)

    // Select torrent 2 again, then remove it from daemon snapshot -> clears on refresh.
    state.selectSingleTorrent(id2)
    #expect(state.inspectedTorrentHistoryID == id2)
    transport.configure(
      uploadSpeed: 50_000,
      downloadSpeed: 0,
      torrentsJSON: """
        [
          {
            "id": 1,
            "name": "Alpha.Ubuntu.ISO",
            "status": 6,
            "percentDone": 1.0,
            "totalSize": 1000000000,
            "leftUntilDone": 0,
            "rateDownload": 0,
            "rateUpload": 50000,
            "uploadRatio": 2.0,
            "uploadedEver": 2000000000,
            "downloadedEver": 1000000000,
            "eta": -1,
            "error": 0,
            "errorString": "",
            "downloadDir": "/Volumes/PT",
            "addedDate": 1733000000,
            "trackerStats": [],
            "labels": []
          }
        ]
        """
    )
    clock.advance(by: 1.5)
    await state.refresh()
    #expect(state.inspectedTorrentHistoryID == nil)
    #expect(state.inspectedTorrentThroughputHistory.isEmpty)

    // Transient disconnect preserves global samples without injecting bogus zeros.
    let countBeforeDisconnect = state.globalThroughputHistory.count
    transport.configure(shouldFail: true)
    clock.advance(by: 1.5)
    await state.refresh()
    #expect(!state.connectionState.isConnected)
    #expect(state.globalThroughputHistory.count == countBeforeDisconnect)

    // Reconnect and cap at 60 samples across many refreshes.
    transport.configure(uploadSpeed: 80_000, downloadSpeed: 120_000, shouldFail: false)
    for _ in 0..<65 {
      clock.advance(by: 1.5)
      await state.refresh()
    }
    #expect(state.globalThroughputHistory.count == 60)

    // Metadata-only update preserves connection state and throughput histories.
    state.selectSingleTorrent(TorrentID.fallback(transmissionID: 1))
    #expect(!state.inspectedTorrentThroughputHistory.isEmpty)
    var modifiedProfileA = profileA
    modifiedProfileA.name = "Server A Updated"
    state.updateProfile(modifiedProfileA)
    #expect(state.connectionState.isConnected)
    #expect(!state.globalThroughputHistory.isEmpty)
    #expect(!state.inspectedTorrentThroughputHistory.isEmpty)

    // Endpoint change clears connection state and histories.
    modifiedProfileA.port = 9099
    state.updateProfile(modifiedProfileA)
    #expect(state.globalThroughputHistory.isEmpty)
    #expect(state.inspectedTorrentThroughputHistory.isEmpty)

    // Switching profiles clears histories as well.
    clock.advance(by: 1.5)
    await state.refresh(forceSessionFetch: true)
    #expect(!state.globalThroughputHistory.isEmpty)
    state.selectProfile(profileB.id)
    #expect(state.globalThroughputHistory.isEmpty)
    #expect(state.inspectedTorrentThroughputHistory.isEmpty)
    #expect(state.inspectedTorrentHistoryID == nil)
  }

  @MainActor
  @Test("AppState throttles burst refreshes within half pollingInterval")
  func testAppStateThrottlesBurstRefreshes() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let clock = FakeThroughputClock()
    let transport = ThroughputMockTransport(
      uploadSpeed: 10_000,
      downloadSpeed: 20_000,
      torrentsJSON: """
        [
          {
            "id": 7,
            "name": "Burst.Check",
            "status": 6,
            "percentDone": 1.0,
            "totalSize": 1000000000,
            "leftUntilDone": 0,
            "rateDownload": 5000,
            "rateUpload": 8000,
            "uploadRatio": 1.0,
            "uploadedEver": 1000000000,
            "downloadedEver": 1000000000,
            "eta": -1,
            "error": 0,
            "errorString": "",
            "downloadDir": "/Volumes/PT",
            "addedDate": 1733000000,
            "trackerStats": [],
            "labels": []
          }
        ]
        """
    )
    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )
    state.pollingInterval = 2.0

    await state.refresh(forceSessionFetch: true)
    state.selectSingleTorrent(TorrentID.fallback(transmissionID: 7))
    #expect(state.globalThroughputHistory.count == 1)
    #expect(state.inspectedTorrentThroughputHistory.count == 1)

    // A follow-up refresh 0.2s later (< 0.5 * 2.0s) overwrites the latest sample instead of
    // squeezing the sparkline X-axis.
    clock.advance(by: 0.2)
    transport.configure(
      uploadSpeed: 99_000,
      downloadSpeed: 150_000,
      torrentsJSON: """
        [
          {
            "id": 7,
            "name": "Burst.Check",
            "status": 6,
            "percentDone": 1.0,
            "totalSize": 1000000000,
            "leftUntilDone": 0,
            "rateDownload": 45000,
            "rateUpload": 75000,
            "uploadRatio": 1.0,
            "uploadedEver": 1000000000,
            "downloadedEver": 1000000000,
            "eta": -1,
            "error": 0,
            "errorString": "",
            "downloadDir": "/Volumes/PT",
            "addedDate": 1733000000,
            "trackerStats": [],
            "labels": []
          }
        ]
        """
    )
    await state.refresh()
    #expect(state.globalThroughputHistory.count == 1)
    #expect(state.globalThroughputHistory.latest?.uploadSpeed == 99_000)
    #expect(state.globalThroughputHistory.latest?.downloadSpeed == 150_000)
    #expect(state.inspectedTorrentThroughputHistory.count == 1)
    #expect(state.inspectedTorrentThroughputHistory.latest?.uploadSpeed == 75_000)
    #expect(state.inspectedTorrentThroughputHistory.latest?.downloadSpeed == 45_000)
  }
}
