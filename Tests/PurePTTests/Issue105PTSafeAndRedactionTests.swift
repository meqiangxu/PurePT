import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue105MockTransport: RPCTransport, @unchecked Sendable {
  enum SessionBehavior: Sendable {
    case safe
    case fixableUnsafe
    case refusesEnforcement
    case sessionGetFails
  }

  private let lock = NSLock()
  private var sessionBehavior: SessionBehavior
  private var dhtEnabled: Bool
  private var pexEnabled: Bool
  private var lpdEnabled: Bool
  private var torrentsJSON: String
  private var portTestError: Error?
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []

  init(
    sessionBehavior: SessionBehavior = .safe,
    torrentsJSON: String = "[]",
    portTestError: Error? = nil
  ) {
    self.sessionBehavior = sessionBehavior
    self.torrentsJSON = torrentsJSON
    self.portTestError = portTestError
    switch sessionBehavior {
    case .safe:
      self.dhtEnabled = false
      self.pexEnabled = false
      self.lpdEnabled = false
    case .fixableUnsafe, .refusesEnforcement, .sessionGetFails:
      self.dhtEnabled = true
      self.pexEnabled = true
      self.lpdEnabled = false
    }
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func resetCalls() {
    lock.withLock { recordedCalls.removeAll() }
  }

  func setSessionBehavior(_ behavior: SessionBehavior) {
    lock.withLock { sessionBehavior = behavior }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    let arguments = json["arguments"] as? [String: Any] ?? [:]

    lock.withLock {
      recordedCalls.append((method: method, arguments: arguments))
    }

    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )

    let payload: Data
    switch method {
    case "session-get":
      let behavior = lock.withLock { sessionBehavior }
      if behavior == .sessionGetFails {
        throw URLError(.cannotConnectToHost)
      }
      let (dht, pex, lpd) = lock.withLock { (dhtEnabled, pexEnabled, lpdEnabled) }
      let sessionObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "rpc-version": 17,
          "version": "4.0.5",
          "download-dir": "/Volumes/Storage/PT",
          "dht-enabled": dht,
          "pex-enabled": pex,
          "lpd-enabled": lpd,
          "peer-port": 51413,
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: sessionObj)
    case "session-set":
      let behavior = lock.withLock { sessionBehavior }
      if behavior == .fixableUnsafe {
        lock.withLock {
          dhtEnabled = false
          pexEnabled = false
          lpdEnabled = false
        }
      }
      payload = Data(#"{"result":"success","arguments":{}}"#.utf8)
    case "session-stats":
      let statsObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "uploadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": 0,
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: statsObj)
    case "torrent-get":
      let raw = lock.withLock {
        #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#
      }
      payload = Data(raw.utf8)
    case "torrent-add":
      let addObj: [String: Any] = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 99,
            "name": "Added.Torrent.2026",
            "hashString": "0123456789abcdef0123456789abcdef01234567",
          ]
        ],
      ]
      payload = try JSONSerialization.data(withJSONObject: addObj)
    case "port-test":
      if let err = lock.withLock({ portTestError }) {
        throw err
      }
      payload = Data(#"{"result":"success","arguments":{"port-is-open":true}}"#.utf8)
    default:
      payload = Data(#"{"result":"success","arguments":{}}"#.utf8)
    }

    return (payload, response)
  }
}

@Suite("Issue #105 PT Safe Mode & Redaction")
struct Issue105PTSafeAndRedactionTests {
  private static let pausedTorrentJSON = """
    [
      {
        "id": 10,
        "name": "Paused.PT.Release.2026",
        "status": 0,
        "percentDone": 1.0,
        "totalSize": 1000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 1.5,
        "uploadedEver": 1500000,
        "downloadedEver": 1000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/Storage/PT",
        "addedDate": 1700000000,
        "trackerStats": []
      }
    ]
    """

  @MainActor
  private func makeIsolatedAppState(
    scope: String,
    transport: RPCTransport
  ) throws -> (AppState, UserDefaults, String) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    return (state, defaults, suiteName)
  }

  @Test("startTorrents enforces fixable unsafe daemon before issuing torrent-start")
  @MainActor
  func startTorrentsEnforcesFixableDaemon() async throws {
    let transport = Issue105MockTransport(
      sessionBehavior: .fixableUnsafe,
      torrentsJSON: Self.pausedTorrentJSON
    )
    let (state, defaults, suiteName) = try makeIsolatedAppState(
      scope: "issue105-start-fixable",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    state.ptSafeModeEnabled = true
    await state.refresh(forceSessionFetch: true)
    transport.resetCalls()

    let target = try #require(state.torrents.first)
    await state.startTorrents([target])

    let methods = transport.calls.map(\.method)
    #expect(methods.contains("torrent-start"))
    #expect(!state.pendingActionTorrentIDs.contains(target.id))
  }

  @Test("startTorrents fails closed when daemon refuses enforcement or is offline")
  @MainActor
  func startTorrentsFailsClosed() async throws {
    for behavior in [
      Issue105MockTransport.SessionBehavior.refusesEnforcement,
      Issue105MockTransport.SessionBehavior.sessionGetFails,
    ] {
      let transport = Issue105MockTransport(
        sessionBehavior: .refusesEnforcement,
        torrentsJSON: Self.pausedTorrentJSON
      )
      let (state, defaults, suiteName) = try makeIsolatedAppState(
        scope: "issue105-start-fail-\(behavior)",
        transport: transport
      )
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      state.ptSafeModeEnabled = true
      await state.refresh(forceSessionFetch: false)
      transport.setSessionBehavior(behavior)
      transport.resetCalls()

      let target = try #require(state.torrents.first)
      await state.startTorrents([target])

      let methods = transport.calls.map(\.method)
      #expect(!methods.contains("torrent-start"))
      #expect(state.torrents.first?.status.isPaused == true)
      #expect(!state.pendingActionTorrentIDs.contains(target.id))
      #expect(state.actionNotice?.style == .warning)
    }
  }

  @Test("startTorrents allows unsafe daemon when PT Safe Mode is disabled")
  @MainActor
  func startTorrentsAllowsWhenPTSafeDisabled() async throws {
    let transport = Issue105MockTransport(
      sessionBehavior: .refusesEnforcement,
      torrentsJSON: Self.pausedTorrentJSON
    )
    let (state, defaults, suiteName) = try makeIsolatedAppState(
      scope: "issue105-start-disabled",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    state.ptSafeModeEnabled = false
    await state.refresh(forceSessionFetch: true)
    transport.resetCalls()

    let target = try #require(state.torrents.first)
    await state.startTorrents([target])

    #expect(transport.calls.map(\.method).contains("torrent-start"))
  }

  @Test("startAllTorrents enforces fixable daemon and fails closed on unsafe/unverified")
  @MainActor
  func startAllTorrentsGuard() async throws {
    let fixableTransport = Issue105MockTransport(
      sessionBehavior: .fixableUnsafe,
      torrentsJSON: Self.pausedTorrentJSON
    )
    let (fixableState, d1, s1) = try makeIsolatedAppState(
      scope: "issue105-startall-fixable",
      transport: fixableTransport
    )
    defer { TestUserDefaults.cleanup(defaults: d1, suiteName: s1) }
    fixableState.ptSafeModeEnabled = true
    await fixableState.refresh(forceSessionFetch: true)
    fixableTransport.resetCalls()
    await fixableState.startAllTorrents()
    #expect(fixableTransport.calls.map(\.method).contains("torrent-start"))

    let refusedTransport = Issue105MockTransport(
      sessionBehavior: .refusesEnforcement,
      torrentsJSON: Self.pausedTorrentJSON
    )
    let (refusedState, d2, s2) = try makeIsolatedAppState(
      scope: "issue105-startall-refused",
      transport: refusedTransport
    )
    defer { TestUserDefaults.cleanup(defaults: d2, suiteName: s2) }
    refusedState.ptSafeModeEnabled = true
    await refusedState.refresh(forceSessionFetch: false)
    refusedTransport.resetCalls()
    await refusedState.startAllTorrents()
    #expect(!refusedTransport.calls.map(\.method).contains("torrent-start"))
    #expect(refusedState.pendingActionTorrentIDs.isEmpty)
    #expect(refusedState.actionNotice?.style == .warning)
  }

  @Test("addTorrent fails closed for unpaused adds when unsafe, allows paused adds")
  @MainActor
  func addTorrentPTSafeGuard() async throws {
    let refusedTransport = Issue105MockTransport(sessionBehavior: .refusesEnforcement)
    let (refusedState, d1, s1) = try makeIsolatedAppState(
      scope: "issue105-add-refused",
      transport: refusedTransport
    )
    defer { TestUserDefaults.cleanup(defaults: d1, suiteName: s1) }
    refusedState.ptSafeModeEnabled = true

    do {
      _ = try await refusedState.addTorrent(
        metainfoBase64: "ZDE=",
        downloadDir: "/Volumes/Storage/PT",
        paused: false
      )
      Issue.record("Expected PTSafeModeGuardError")
    } catch let error as PTSafeModeGuardError {
      #expect(error == .blockedAdd(unsafeProtocols: ["DHT", "PEX"]))
    }
    #expect(!refusedTransport.calls.map(\.method).contains("torrent-add"))
    #expect(refusedState.actionNotice?.style == .warning)

    refusedTransport.resetCalls()
    do {
      _ = try await refusedState.addTorrent(
        filenameOrMagnet: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
        downloadDir: "/Volumes/Storage/PT",
        paused: false
      )
      Issue.record("Expected PTSafeModeGuardError")
    } catch is PTSafeModeGuardError {}
    #expect(!refusedTransport.calls.map(\.method).contains("torrent-add"))

    // Paused add is allowed even when unsafe
    refusedTransport.resetCalls()
    let pausedResult = try await refusedState.addTorrent(
      metainfoBase64: "ZDE=",
      downloadDir: "/Volumes/Storage/PT",
      paused: true
    )
    #expect(pausedResult.transmissionID == 99)
    #expect(refusedTransport.calls.map(\.method).contains("torrent-add"))

    // Fixable unsafe daemon succeeds for unpaused add after enforcing
    let fixableTransport = Issue105MockTransport(sessionBehavior: .fixableUnsafe)
    let (fixableState, d2, s2) = try makeIsolatedAppState(
      scope: "issue105-add-fixable",
      transport: fixableTransport
    )
    defer { TestUserDefaults.cleanup(defaults: d2, suiteName: s2) }
    fixableState.ptSafeModeEnabled = true
    let unpausedResult = try await fixableState.addTorrent(
      metainfoBase64: "ZDE=",
      downloadDir: "/Volumes/Storage/PT",
      paused: false
    )
    #expect(unpausedResult.transmissionID == 99)
    let methods = fixableTransport.calls.map(\.method)
    #expect(methods.contains("session-set"))
    #expect(methods.contains("torrent-add"))
  }

  @Test("AddTorrentPTSafePolicy blocks unpaused adds unless PT Safe Mode is verified or off")
  func addTorrentPTSafePolicy() {
    #expect(
      AddTorrentPTSafePolicy.isUnpausedAddBlocked(
        ptSafeModeEnabled: true,
        startPaused: false,
        isPTSafe: false
      )
    )
    #expect(
      AddTorrentPTSafePolicy.isUnpausedAddBlocked(
        ptSafeModeEnabled: true,
        startPaused: false,
        isPTSafe: nil
      )
    )
    #expect(
      !AddTorrentPTSafePolicy.isUnpausedAddBlocked(
        ptSafeModeEnabled: true,
        startPaused: true,
        isPTSafe: false
      )
    )
    #expect(
      !AddTorrentPTSafePolicy.isUnpausedAddBlocked(
        ptSafeModeEnabled: true,
        startPaused: false,
        isPTSafe: true
      )
    )
    #expect(
      !AddTorrentPTSafePolicy.isUnpausedAddBlocked(
        ptSafeModeEnabled: false,
        startPaused: false,
        isPTSafe: false
      )
    )
  }

  @Test("TransmissionRPCError.errorDescription redacts embedded secrets across all cases")
  func rpcErrorRedaction() {
    let secretURL =
      "https://alice:pw123@tracker.example.org/0123456789abcdef0123456789abcdef/announce"
    let cases: [TransmissionRPCError] = [
      .invalidURL(secretURL),
      .invalidArgument("Invalid passkey: 0123456789abcdef0123456789abcdef"),
      .httpError(statusCode: 500, message: "Upstream error from \(secretURL)"),
      .rpcError(result: "Rejected passkey=secret123"),
      .encodingError("Failed encoding token=tokSecret99"),
      .decodingError("Bad JSON {\"passkey\":\"jsonSecret1\"}"),
      .networkError("Could not reach \(secretURL)"),
    ]

    for rpcError in cases {
      let description = rpcError.errorDescription ?? ""
      #expect(!description.contains("pw123"))
      #expect(!description.contains("0123456789abcdef0123456789abcdef"))
      #expect(!description.contains("secret123"))
      #expect(!description.contains("tokSecret99"))
      #expect(!description.contains("jsonSecret1"))
      #expect(description.contains("REDACTED"))
    }
  }

  @Test("AppState.showNotice, portReachability, PortStatusBadge, and search redact secrets")
  @MainActor
  func appStateAndBadgeRedactionSurfaces() async throws {
    let secret = "0123456789abcdef0123456789abcdef"
    let torrentJSON = """
      [
        {
          "id": 1,
          "name": "Tracker.Error.Test",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 1.0,
          "uploadedEver": 1000000,
          "downloadedEver": 1000000,
          "eta": -1,
          "error": 2,
          "errorString": "Tracker failed: https://pt.example.org/\(secret)/announce",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1700000000,
          "trackerStats": []
        }
      ]
      """
    let transport = Issue105MockTransport(
      sessionBehavior: .safe,
      torrentsJSON: torrentJSON,
      portTestError: TransmissionRPCError.networkError(
        "Port check error at https://pt.example.org/announce?passkey=\(secret)"
      )
    )
    let (state, defaults, suiteName) = try makeIsolatedAppState(
      scope: "issue105-redaction-surfaces",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    await state.refresh(forceSessionFetch: true)

    // 1. showNotice redacts centrally
    state.showNotice("Added https://pt.example.org/\(secret)/announce", style: .info)
    #expect(state.actionNotice?.message.contains(secret) == false)
    #expect(state.actionNotice?.message.contains("REDACTED") == true)

    // 2. testPortReachability stores redacted .failed(...)
    await state.testPortReachability()
    if case .failed(let reason) = state.portReachability {
      #expect(!reason.contains(secret))
      #expect(reason.contains("REDACTED"))
    } else {
      Issue.record("Expected .failed portReachability")
    }

    // 3. PortStatusBadge.tooltipText redacts even directly passed raw .failed(...)
    let badge = PortStatusBadge(
      reachability: .failed("Failed for passkey=\(secret)"),
      peerPort: 51413,
      lastTestedAt: nil
    )
    #expect(!badge.tooltipText.contains(secret))
    #expect(badge.tooltipText.contains("REDACTED"))

    // 4. Search matches redacted displayErrorMessage, never raw passkey
    state.searchQuery = secret
    #expect(state.filteredTorrents.isEmpty)
    state.searchQuery = "REDACTED"
    #expect(state.filteredTorrents.count == 1)
  }

  @Test("pauseTorrents and pauseAllTorrents succeed even when daemon is unsafe under PT Safe Mode")
  @MainActor
  func pauseSucceedsUnderUnsafePTSafeMode() async throws {
    let activeTorrentJSON = """
      [
        {
          "id": 11,
          "name": "Active.PT.Release.2026",
          "status": 6,
          "percentDone": 1.0,
          "totalSize": 1000000,
          "leftUntilDone": 0,
          "rateDownload": 0,
          "rateUpload": 0,
          "uploadRatio": 1.5,
          "uploadedEver": 1500000,
          "downloadedEver": 1000000,
          "eta": -1,
          "error": 0,
          "errorString": "",
          "downloadDir": "/Volumes/Storage/PT",
          "addedDate": 1700000000,
          "trackerStats": []
        }
      ]
      """
    let transport = Issue105MockTransport(
      sessionBehavior: .refusesEnforcement,
      torrentsJSON: activeTorrentJSON
    )
    let (state, defaults, suiteName) = try makeIsolatedAppState(
      scope: "issue105-pause-unsafe",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    state.ptSafeModeEnabled = true
    await state.refresh(forceSessionFetch: true)
    transport.resetCalls()

    let target = try #require(state.torrents.first)
    await state.pauseTorrents([target])
    #expect(transport.calls.map(\.method).contains("torrent-stop"))

    transport.resetCalls()
    await state.refresh(forceSessionFetch: false)
    transport.resetCalls()
    await state.pauseAllTorrents()
    #expect(transport.calls.map(\.method).contains("torrent-stop"))
  }
}
