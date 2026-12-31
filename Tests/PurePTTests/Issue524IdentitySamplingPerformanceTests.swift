import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor Issue524AsyncSignal {
  private var isSignaled = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func signal() {
    guard !isSignaled else { return }
    isSignaled = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait() async {
    if isSignaled {
      return
    }
    await withCheckedContinuation { continuation in
      if isSignaled {
        continuation.resume()
      } else {
        waiters.append(continuation)
      }
    }
  }
}

private final class Issue524MockTransport: RPCTransport, @unchecked Sendable {
  struct ResponseConfig: Sendable {
    var sessionVersion: String = "4.0.6"
    var downloadDir: String = "/downloads"
    var torrentCount: Int
    var fullTorrentsJSON: String
    var deltaTorrentsJSON: String = "[]"
    var removedIDsJSON: String = "[]"
    var sessionID: String = "sess-524"
  }

  private let lock = NSLock()
  private var config: ResponseConfig

  init(config: ResponseConfig) {
    self.config = config
  }

  func update(_ transform: (inout ResponseConfig) -> Void) {
    lock.withLock {
      transform(&config)
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let body = request.httpBody else {
      throw URLError(.badURL)
    }
    let jsonObject = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let method = jsonObject?["method"] as? String ?? ""
    let snapshot = lock.withLock { config }

    let responseJSON: String
    switch method {
    case "session-get":
      responseJSON = """
        {"result":"success","arguments":{
          "version":"\(snapshot.sessionVersion)",
          "dht-enabled":false,
          "pex-enabled":false,
          "lpd-enabled":false,
          "download-dir":"\(snapshot.downloadDir)"
        }}
        """
    case "session-stats":
      responseJSON = """
        {"result":"success","arguments":{
          "activeTorrentCount":\(snapshot.torrentCount),
          "downloadSpeed":0,
          "pausedTorrentCount":0,
          "torrentCount":\(snapshot.torrentCount),
          "uploadSpeed":0
        }}
        """
    case "torrent-get":
      let args = jsonObject?["arguments"] as? [String: Any]
      let isDelta = args?["ids"] != nil
      let torrentsBody = isDelta ? snapshot.deltaTorrentsJSON : snapshot.fullTorrentsJSON
      let removedBody = isDelta ? snapshot.removedIDsJSON : "[]"
      responseJSON = """
        {"result":"success","arguments":{
          "torrents":\(torrentsBody),
          "removed":\(removedBody)
        }}
        """
    default:
      responseJSON = #"{"result":"success","arguments":{}}"#
    }

    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": snapshot.sessionID]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data(responseJSON.utf8), response)
  }
}

@Suite("Issue #524 Server Identity Sampling Performance & Safety Tests")
@MainActor
struct Issue524IdentitySamplingPerformanceTests {
  private static func makeHash(_ value: Int, prefix: String = "") -> String {
    let hex = String(format: "%040x", value)
    guard !prefix.isEmpty else { return hex }
    return prefix + String(hex.dropFirst(prefix.count))
  }

  private static func makeV2Hash(_ value: Int) -> String {
    String(format: "%064x", value)
  }

  private static func deterministicShuffle<T>(_ items: inout [T], seed: UInt64 = 0x524_BEEF) {
    guard items.count > 1 else { return }
    var state = seed
    for i in stride(from: items.count - 1, through: 1, by: -1) {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let j = Int((state >> 33) % UInt64(i + 1))
      items.swapAt(i, j)
    }
  }

  private static func makeTorrentJSON(
    id: Int,
    hash: String,
    rateDownload: Int64 = 0,
    rateUpload: Int64 = 0,
    labels: [String] = []
  ) -> String {
    let labelsJSON =
      labels.isEmpty
      ? "[]"
      : "[\(labels.map { "\"\($0)\"" }.joined(separator: ","))]"
    return """
      {"id":\(id),"hashString":"\(hash)","name":"T\(id)","status":6,"percentDone":1,\
      "totalSize":1024,"leftUntilDone":0,"rateDownload":\(rateDownload),\
      "rateUpload":\(rateUpload),"uploadRatio":1.0,"uploadedEver":1024,\
      "downloadedEver":1024,"eta":-1,"error":0,"errorString":"",\
      "downloadDir":"/downloads","addedDate":1700000000,"labels":\(labelsJSON)}
      """
  }

  private static func makeProfile(
    id: UUID = UUID(uuidString: "52400000-0000-0000-0000-000000000001") ?? UUID(),
    name: String = "Primary"
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: "lan.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true
    )
  }

  private static func makeSessionConfig(
    version: String = "4.0.6",
    downloadDir: String = "/downloads"
  ) -> SessionConfig {
    SessionConfig(
      version: version,
      downloadDir: downloadDir,
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
  }

  private static func makeTorrent(
    id: TorrentID,
    transmissionID: Int,
    name: String = "Item"
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: transmissionID,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_024,
      downloadedEver: 1_024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      labels: []
    )
  }

  private static func makeFullTorrentsJSON(
    entries: [(id: Int, hash: String)]
  ) -> String {
    var json = "["
    json.reserveCapacity(entries.count * 290 + 2)
    for (offset, entry) in entries.enumerated() {
      if offset > 0 {
        json.append(",")
      }
      json.append(makeTorrentJSON(id: entry.id, hash: entry.hash))
    }
    json.append("]")
    return json
  }

  @Test("Bounded sampler matches full sort across edge cases and non-canonical IDs")
  func boundedSamplerMatchesReferenceSort() {
    #expect(ServerIdentitySnapshot.sampleCanonicalInfoHashes(from: []).isEmpty)
    #expect(
      ServerIdentitySnapshot.sampleCanonicalInfoHashes(
        from: [TorrentID(Self.makeHash(1))],
        limit: 0
      ).isEmpty
    )
    #expect(
      ServerIdentitySnapshot.sampleCanonicalInfoHashes(
        from: [TorrentID(Self.makeHash(1))],
        limit: -5
      ).isEmpty
    )
    // Huge limits must not over-allocate when reserving initial capacity.
    #expect(
      ServerIdentitySnapshot.sampleCanonicalInfoHashes(
        from: [TorrentID(Self.makeHash(2)), TorrentID(Self.makeHash(1))],
        limit: Int.max
      ) == Set([Self.makeHash(1), Self.makeHash(2)])
    )

    let underLimit = (1...10).map { TorrentID(Self.makeHash($0)) }
    #expect(
      ServerIdentitySnapshot.sampleCanonicalInfoHashes(from: underLimit)
        == Set(underLimit.map(\.rawValue))
    )

    let exactLimit = (1...ServerIdentitySnapshot.maxSampleHashes).map {
      TorrentID(Self.makeHash($0))
    }
    #expect(
      ServerIdentitySnapshot.sampleCanonicalInfoHashes(from: exactLimit)
        == Set(exactLimit.map(\.rawValue))
    )

    // Mix valid SHA-1, SHA-256 v2, duplicates, and invalid IDs that sort before "0000...".
    var mixed: [TorrentID] = [
      TorrentID(""),
      TorrentID("000-not-hex"),
      TorrentID("12345"),
      TorrentID.fallback(transmissionID: 1),
      TorrentID("000000000000000000000000000000000000000g"),
      TorrentID(Self.makeV2Hash(5)),
      TorrentID(Self.makeV2Hash(5)),
    ]
    for i in 1...200 {
      let id = TorrentID(Self.makeHash(i * 3))
      mixed.append(id)
      if i % 7 == 0 {
        mixed.append(id)
      }
    }
    let expected = Set(
      mixed
        .filter(\.isCanonicalInfoHash)
        .map(\.rawValue)
        .reduce(into: Set<String>()) { $0.insert($1) }
        .sorted()
        .prefix(ServerIdentitySnapshot.maxSampleHashes)
    )

    var shuffled = mixed
    Self.deterministicShuffle(&shuffled, seed: 0x1234_5678)
    #expect(ServerIdentitySnapshot.sampleCanonicalInfoHashes(from: shuffled) == expected)

    let sorted = mixed.sorted { $0.rawValue < $1.rawValue }
    #expect(ServerIdentitySnapshot.sampleCanonicalInfoHashes(from: sorted) == expected)

    let reversed = sorted.reversed()
    #expect(ServerIdentitySnapshot.sampleCanonicalInfoHashes(from: reversed) == expected)

    // `init` also bounds large raw sets deterministically and leaves small sets untouched.
    let rawLarge = Set((1...150).map { Self.makeHash($0) })
    let snapshotLarge = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 150,
      sampleInfoHashes: rawLarge
    )
    #expect(
      snapshotLarge.sampleInfoHashes
        == Set(rawLarge.sorted().prefix(ServerIdentitySnapshot.maxSampleHashes))
    )

    let rawSmall = Set(["zeta", "alpha", "beta"])
    let snapshotSmall = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 3,
      sampleInfoHashes: rawSmall
    )
    #expect(snapshotSmall.sampleInfoHashes == rawSmall)

    // Both `capture` overloads agree with the bounded sampler.
    let torrents = shuffled.prefix(80).enumerated().map { offset, id in
      Self.makeTorrent(id: id, transmissionID: offset + 1)
    }
    let session = Self.makeSessionConfig()
    let stats = SessionStats(
      activeTorrentCount: torrents.count,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: torrents.count,
      uploadSpeed: 0
    )
    let expectedCapture = ServerIdentitySnapshot.sampleCanonicalInfoHashes(
      from: torrents.map(\.id)
    )
    let capturedTorrents = ServerIdentitySnapshot.capture(
      engine: .transmission,
      session: session,
      stats: stats,
      torrents: torrents
    )
    #expect(capturedTorrents.sampleInfoHashes == expectedCapture)

    let summaries = torrents.map { torrent in
      FleetTorrentSummary(
        id: torrent.id,
        name: torrent.name,
        status: torrent.status,
        percentDone: torrent.percentDone,
        totalSize: torrent.totalSize,
        rateDownload: torrent.rateDownload,
        rateUpload: torrent.rateUpload,
        hasError: false
      )
    }
    let capturedSummaries = ServerIdentitySnapshot.capture(
      engine: .transmission,
      session: session,
      stats: stats,
      summaries: summaries
    )
    #expect(capturedSummaries.sampleInfoHashes == expectedCapture)
  }

  @Test("20k-row refresh samples off main actor once and reuses across speed-only polls")
  func refresh20kRowsSamplesOffMainAndReusesAcrossSpeedUpdates() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue524-20k")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let totalRows = 20_000
    var entries: [(id: Int, hash: String)] = []
    entries.reserveCapacity(totalRows)
    for i in 1...totalRows {
      entries.append((id: i, hash: Self.makeHash(i + 100)))
    }
    Self.deterministicShuffle(&entries, seed: 0x524_2000)

    let initialExpectedSample = Set((101...132).map { Self.makeHash($0) })
    let fullJSON = Self.makeFullTorrentsJSON(entries: entries)
    let transport = Issue524MockTransport(
      config: .init(torrentCount: totalRows, fullTorrentsJSON: fullJSON)
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = Self.makeProfile()
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    // 1) Initial full refresh computes sample off the main thread.
    let ok1 = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(ok1)
    #expect(appState.torrents.count == totalRows)
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.identitySampleReuseCountForTesting == 0)
    #expect(appState.identitySampleLastBuildWasOnMainThreadForTesting == false)
    #expect(
      appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == initialExpectedSample)

    // 2) Repeated speed-only delta updates reuse the cached sample without rebuilding.
    let sampleEntry0 = entries[0]
    let sampleEntry1 = entries[1]
    for tick in 1...5 {
      let rate = Int64(tick * 1_024)
      let row0 = Self.makeTorrentJSON(
        id: sampleEntry0.id,
        hash: sampleEntry0.hash,
        rateDownload: rate
      )
      let row1 = Self.makeTorrentJSON(
        id: sampleEntry1.id,
        hash: sampleEntry1.hash,
        rateUpload: rate
      )
      let deltaJSON = "[\(row0),\(row1)]"
      transport.update { config in
        config.deltaTorrentsJSON = deltaJSON
        config.removedIDsJSON = "[]"
        config.sessionVersion = tick == 5 ? "4.0.7" : "4.0.6"
        config.downloadDir = tick == 5 ? "/mnt/media/" : "/downloads"
      }
      let ok = await appState.performRefresh(
        forceSessionFetch: tick == 5,
        forceFullSync: false,
        isManual: false
      )
      #expect(ok)
    }
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.identitySampleReuseCountForTesting == 5)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.daemonVersion == "4.0.7")
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.downloadDir == "/mnt/media")
    #expect(
      appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == initialExpectedSample
    )

    // 3) Label change on an existing torrent (same ID set) also reuses and updates revision.
    let labelDeltaRow = Self.makeTorrentJSON(
      id: sampleEntry0.id,
      hash: sampleEntry0.hash,
      labels: ["hd"]
    )
    transport.update { config in
      config.deltaTorrentsJSON = "[\(labelDeltaRow)]"
      config.removedIDsJSON = "[]"
    }
    let labelOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: false,
      isManual: false
    )
    #expect(labelOK)
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.identitySampleReuseCountForTesting == 6)

    // Follow-up speed-only delta still reuses after the label delta bumped fleetBrowserRevision.
    let postLabelSpeedRow = Self.makeTorrentJSON(
      id: sampleEntry0.id,
      hash: sampleEntry0.hash,
      rateDownload: 9_999,
      labels: ["hd"]
    )
    transport.update { config in
      config.deltaTorrentsJSON = "[\(postLabelSpeedRow)]"
    }
    let postLabelOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: false,
      isManual: false
    )
    #expect(postLabelOK)
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.identitySampleReuseCountForTesting == 7)

    // Delta with non-existent removedID exercises `case .delta` reuse (non-sparse path).
    let nonSparseRow = Self.makeTorrentJSON(
      id: sampleEntry0.id,
      hash: sampleEntry0.hash,
      rateDownload: 12_345,
      labels: ["hd"]
    )
    transport.update { config in
      config.deltaTorrentsJSON = "[\(nonSparseRow)]"
      config.removedIDsJSON = "[999999]"
    }
    let nonSparseOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: false,
      isManual: false
    )
    #expect(nonSparseOK)
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.identitySampleReuseCountForTesting == 8)

    // 4) Unchanged full refresh also reuses the cached sample.
    // Match current mutated rows for an exact equal full sync.
    var mutatedRowsJSON = "["
    mutatedRowsJSON.reserveCapacity(totalRows * 290 + 2)
    for (offset, entry) in entries.enumerated() {
      if offset > 0 {
        mutatedRowsJSON.append(",")
      }
      if entry.id == sampleEntry0.id {
        mutatedRowsJSON.append(
          Self.makeTorrentJSON(
            id: entry.id,
            hash: entry.hash,
            rateDownload: 12_345,
            labels: ["hd"]
          )
        )
      } else if entry.id == sampleEntry1.id {
        mutatedRowsJSON.append(
          Self.makeTorrentJSON(id: entry.id, hash: entry.hash, rateUpload: 5 * 1_024)
        )
      } else {
        mutatedRowsJSON.append(Self.makeTorrentJSON(id: entry.id, hash: entry.hash))
      }
    }
    mutatedRowsJSON.append("]")
    transport.update { config in
      config.fullTorrentsJSON = mutatedRowsJSON
    }
    let equalFullOK = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(equalFullOK)
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.identitySampleReuseCountForTesting == 9)

    // 5) Adding a smaller hash via structural delta rebuilds off main actor and updates sample.
    let newSmallestHash = Self.makeHash(1)
    let addedJSON =
      "[\(Self.makeTorrentJSON(id: totalRows + 1, hash: newSmallestHash))]"
    transport.update { config in
      config.torrentCount = totalRows + 1
      config.deltaTorrentsJSON = addedJSON
      config.removedIDsJSON = "[]"
    }
    let addOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: false,
      isManual: false
    )
    #expect(addOK)
    #expect(appState.identitySampleRebuildCountForTesting == 2)
    #expect(appState.identitySampleLastBuildWasOnMainThreadForTesting == false)
    var expectedAfterAdd = Set((101...131).map { Self.makeHash($0) })
    expectedAfterAdd.insert(newSmallestHash)
    #expect(
      appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == expectedAfterAdd
    )

    // 6) Removing a sampled hash rebuilds off main actor and promotes the next smallest hash.
    transport.update { config in
      config.torrentCount = totalRows
      config.deltaTorrentsJSON = "[]"
      config.removedIDsJSON = "[\(totalRows + 1)]"
    }
    let removeOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: false,
      isManual: false
    )
    #expect(removeOK)
    #expect(appState.identitySampleRebuildCountForTesting == 3)
    #expect(appState.identitySampleLastBuildWasOnMainThreadForTesting == false)
    #expect(
      appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == initialExpectedSample
    )

    // 7) Clearing or replacing the stored identity externally forces an off-main-actor rebuild.
    appState.serverIdentitiesByProfileID[profile.id] = nil
    transport.update { config in
      config.deltaTorrentsJSON = "[]"
      config.removedIDsJSON = "[]"
    }
    let clearOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: false,
      isManual: false
    )
    #expect(clearOK)
    #expect(appState.identitySampleRebuildCountForTesting == 4)
    #expect(appState.identitySampleLastBuildWasOnMainThreadForTesting == false)
    #expect(
      appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == initialExpectedSample
    )

    appState.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.7",
      downloadDir: "/mnt/media",
      torrentCount: totalRows,
      sampleInfoHashes: [Self.makeHash(999_999)]
    )
    let mismatchOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: false,
      isManual: false
    )
    #expect(mismatchOK)
    #expect(appState.identitySampleRebuildCountForTesting == 5)
    #expect(appState.identitySampleLastBuildWasOnMainThreadForTesting == false)
    #expect(
      appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == initialExpectedSample
    )
  }

  @Test("Empty library refresh clears cached sample without spawning background rebuild")
  func emptyLibraryClearsCachedSample() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue524-empty")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hashA = Self.makeHash(10)
    let transport = Issue524MockTransport(
      config: .init(
        torrentCount: 1,
        fullTorrentsJSON: "[\(Self.makeTorrentJSON(id: 1, hash: hashA))]"
      )
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = Self.makeProfile()
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    let ok1 = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(ok1)
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == [hashA])

    transport.update { config in
      config.torrentCount = 0
      config.fullTorrentsJSON = "[]"
    }
    let ok2 = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(ok2)
    #expect(appState.identitySampleRebuildCountForTesting == 1)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == [])
  }

  @Test("Stale off-main-actor sample rebuild is discarded on profile switch")
  func staleSampleDiscardedOnProfileSwitch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue524-stale-profile")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hashA = Self.makeHash(42)
    let transport = Issue524MockTransport(
      config: .init(
        torrentCount: 1,
        fullTorrentsJSON: "[\(Self.makeTorrentJSON(id: 1, hash: hashA))]"
      )
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profileA = Self.makeProfile(
      id: UUID(uuidString: "52400000-0000-0000-0000-00000000000a") ?? UUID(),
      name: "Profile A"
    )
    let profileB = Self.makeProfile(
      id: UUID(uuidString: "52400000-0000-0000-0000-00000000000b") ?? UUID(),
      name: "Profile B"
    )
    appState.profiles = [profileA, profileB]
    appState.selectedProfileID = profileA.id

    let enteredBuild = Issue524AsyncSignal()
    let releaseBuild = Issue524AsyncSignal()
    appState.identitySampleBuildHookForTesting = {
      await enteredBuild.signal()
      await releaseBuild.wait()
    }

    let refreshTask = Task {
      await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: true
      )
    }

    await enteredBuild.wait()
    appState.selectProfile(profileB.id)
    await releaseBuild.signal()

    let refreshResult = await refreshTask.value
    #expect(!refreshResult)
    #expect(appState.identitySampleStaleDiscardCountForTesting == 1)
    #expect(appState.serverIdentitiesByProfileID[profileA.id] == nil)
    #expect(appState.serverIdentitiesByProfileID[profileB.id] == nil)
    #expect(appState.endpointRecordsByProfileID[profileA.id] == nil)
  }

  @Test("Stale off-main-actor sample rebuild is discarded when superseded by newer refresh")
  func staleSampleDiscardedWhenSupersededByNewerRefresh() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue524-stale-refresh"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let oldHash = Self.makeHash(500)
    let newHash = Self.makeHash(5)
    let transport = Issue524MockTransport(
      config: .init(
        torrentCount: 1,
        fullTorrentsJSON: "[\(Self.makeTorrentJSON(id: 1, hash: oldHash))]"
      )
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = Self.makeProfile()
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    let enteredBuild = Issue524AsyncSignal()
    let releaseBuild = Issue524AsyncSignal()
    appState.identitySampleBuildHookForTesting = {
      await enteredBuild.signal()
      await releaseBuild.wait()
    }

    let staleTask = Task {
      await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: true
      )
    }
    await enteredBuild.wait()

    appState.identitySampleBuildHookForTesting = nil
    transport.update { config in
      config.fullTorrentsJSON = "[\(Self.makeTorrentJSON(id: 2, hash: newHash))]"
    }
    let newerOK = await appState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    #expect(newerOK)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == [newHash])

    await releaseBuild.signal()
    let staleOK = await staleTask.value
    #expect(!staleOK)
    #expect(appState.identitySampleStaleDiscardCountForTesting == 1)
    #expect(appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == [newHash])
  }

  @Test("Stale off-main-actor sample rebuild is discarded after local torrents mutation")
  func staleSampleDiscardedAfterLocalMutation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue524-stale-mutation"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let initialHash = Self.makeHash(100)
    let replacementHash = Self.makeHash(2)
    let transport = Issue524MockTransport(
      config: .init(
        torrentCount: 1,
        fullTorrentsJSON: "[\(Self.makeTorrentJSON(id: 1, hash: initialHash))]"
      )
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = Self.makeProfile()
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    let enteredBuild = Issue524AsyncSignal()
    let releaseBuild = Issue524AsyncSignal()
    appState.identitySampleBuildHookForTesting = {
      await enteredBuild.signal()
      await releaseBuild.wait()
    }

    let refreshTask = Task {
      await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: true
      )
    }
    await enteredBuild.wait()
    appState.torrents = [Self.makeTorrent(id: TorrentID(replacementHash), transmissionID: 99)]
    await releaseBuild.signal()

    let refreshOK = await refreshTask.value
    #expect(refreshOK)
    #expect(appState.identitySampleStaleDiscardCountForTesting == 1)
    #expect(appState.serverIdentitiesByProfileID[profile.id] == nil)

    // Subsequent poll must rebuild from replacementHash instead of reusing the discarded sample.
    appState.identitySampleBuildHookForTesting = nil
    transport.update { config in
      config.fullTorrentsJSON = "[\(Self.makeTorrentJSON(id: 99, hash: replacementHash))]"
    }
    let followUpOK = await appState.performRefresh(
      forceSessionFetch: false,
      forceFullSync: true,
      isManual: true
    )
    #expect(followUpOK)
    #expect(
      appState.serverIdentitiesByProfileID[profile.id]?.sampleInfoHashes == [replacementHash]
    )
  }

  @Test("Cancelled off-main-actor sample rebuild discards result and returns false")
  func cancelledSampleBuildDiscardsResult() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue524-cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hashA = Self.makeHash(77)
    let transport = Issue524MockTransport(
      config: .init(
        torrentCount: 1,
        fullTorrentsJSON: "[\(Self.makeTorrentJSON(id: 1, hash: hashA))]"
      )
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = Self.makeProfile()
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    let enteredBuild = Issue524AsyncSignal()
    let releaseBuild = Issue524AsyncSignal()
    appState.identitySampleBuildHookForTesting = {
      await enteredBuild.signal()
      await releaseBuild.wait()
    }

    let refreshTask = Task {
      await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: true
      )
    }
    await enteredBuild.wait()
    refreshTask.cancel()
    await releaseBuild.signal()

    let refreshOK = await refreshTask.value
    #expect(!refreshOK)
    #expect(appState.identitySampleStaleDiscardCountForTesting == 1)
    #expect(appState.serverIdentitiesByProfileID[profile.id] == nil)
  }

  @Test("Same-server sessionConfigGeneration bump during rebuild uses live config and succeeds")
  func sessionConfigBumpDuringRebuildUsesLiveConfig() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue524-session-bump"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hashA = Self.makeHash(88)
    let transport = Issue524MockTransport(
      config: .init(
        sessionVersion: "4.0.6",
        downloadDir: "/downloads",
        torrentCount: 1,
        fullTorrentsJSON: "[\(Self.makeTorrentJSON(id: 1, hash: hashA))]"
      )
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let profile = Self.makeProfile()
    appState.profiles = [profile]
    appState.selectedProfileID = profile.id

    let enteredBuild = Issue524AsyncSignal()
    let releaseBuild = Issue524AsyncSignal()
    appState.identitySampleBuildHookForTesting = {
      await enteredBuild.signal()
      await releaseBuild.wait()
    }

    let refreshTask = Task {
      await appState.performRefresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: true
      )
    }
    await enteredBuild.wait()
    appState.sessionConfigGeneration += 1
    appState.sessionConfig = Self.makeSessionConfig(
      version: "4.1.0",
      downloadDir: "/mnt/live/"
    )
    await releaseBuild.signal()

    let refreshOK = await refreshTask.value
    #expect(refreshOK)
    #expect(appState.identitySampleStaleDiscardCountForTesting == 0)
    let savedIdentity = appState.serverIdentitiesByProfileID[profile.id]
    #expect(savedIdentity?.sampleInfoHashes == [hashA])
    #expect(savedIdentity?.daemonVersion == "4.1.0")
    #expect(savedIdentity?.downloadDir == "/mnt/live")
    let endpointRecord =
      appState.endpointRecordsByProfileID[profile.id]?[profile.activeEndpoint.id]
    #expect(endpointRecord?.daemonVersion == "4.1.0")
    #expect(endpointRecord?.succeeded == true)
  }
}
