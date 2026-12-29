import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue427RPCTransport: RPCTransport, @unchecked Sendable {
  struct RecordedAdd: Equatable, Sendable {
    let host: String
    let port: Int?
    let downloadDir: String?
    let labels: [String]
  }

  private let lock = NSLock()
  private var adds: [RecordedAdd] = []
  private var calls: [(host: String, method: String)] = []
  private var ptSafeByHost: [String: Bool]
  private var refuseEnforcementHosts: Set<String>
  private var failAddError: Error?
  private var addGate: AsyncStream<Void>?
  private var addArrival: AsyncStream<Void>.Continuation?

  init(
    ptSafeByHost: [String: Bool] = [:],
    refuseEnforcementHosts: Set<String> = []
  ) {
    self.ptSafeByHost = ptSafeByHost
    self.refuseEnforcementHosts = refuseEnforcementHosts
  }

  var recordedAdds: [RecordedAdd] {
    lock.withLock { adds }
  }

  func callMethods(forHost host: String) -> [String] {
    lock.withLock { calls.filter { $0.host == host }.map(\.method) }
  }

  func reset() {
    lock.withLock {
      adds.removeAll()
      calls.removeAll()
    }
  }

  func setAddError(_ error: Error?) {
    lock.withLock { failAddError = error }
  }

  func setPTSafe(_ safe: Bool, forHost host: String) {
    lock.withLock { ptSafeByHost[host] = safe }
  }

  func installAddGate() -> (
    entered: AsyncStream<Void>,
    release: AsyncStream<Void>.Continuation
  ) {
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    lock.withLock {
      addArrival = entered.continuation
      addGate = release.stream
    }
    return (entered.stream, release.continuation)
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = request.url ?? URL(fileURLWithPath: "/transmission/rpc")
    let host = url.host ?? ""
    var method = ""
    var args: [String: Any] = [:]
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      method = json["method"] as? String ?? ""
      args = json["arguments"] as? [String: Any] ?? [:]
    }

    let (arrival, gate, errorToThrow):
      (AsyncStream<Void>.Continuation?, AsyncStream<Void>?, Error?) = lock.withLock {
        calls.append((host: host, method: method))
        if method == "torrent-add" {
          if let failAddError {
            return (nil, nil, failAddError)
          }
          adds.append(
            RecordedAdd(
              host: host,
              port: url.port,
              downloadDir: args["download-dir"] as? String,
              labels: args["labels"] as? [String] ?? []
            )
          )
          let pair = (addArrival, addGate)
          addArrival = nil
          addGate = nil
          return (pair.0, pair.1, nil)
        }
        return (nil, nil, nil)
      }

    if let errorToThrow {
      throw errorToThrow
    }
    if let gate {
      arrival?.yield()
      arrival?.finish()
      for await _ in gate {}
    }

    let isSafe = lock.withLock { ptSafeByHost[host] ?? true }
    let refuses = lock.withLock { refuseEnforcementHosts.contains(host) }

    let responseJSON: String
    switch method {
    case "session-get":
      let unsafeFlag = isSafe ? "false" : "true"
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "download-dir": "/data/default",
            "dht-enabled": \(unsafeFlag),
            "pex-enabled": false,
            "lpd-enabled": false,
            "encryption": "required",
            "utp-enabled": true,
            "peer-port": 51413
          }
        }
        """
    case "session-set":
      if !refuses {
        lock.withLock { ptSafeByHost[host] = true }
      }
      responseJSON = #"{ "result": "success", "arguments": {} }"#
    case "torrent-get":
      responseJSON = #"{ "result": "success", "arguments": { "torrents": [] } }"#
    case "torrent-add":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": 10,
              "hashString": "0123456789abcdef0123456789abcdef01234567",
              "name": "HeldWatchRelease"
            }
          }
        }
        """
    default:
      responseJSON = #"{ "result": "success", "arguments": {} }"#
    }

    let response =
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "sid-test"]
      ) ?? HTTPURLResponse()
    return (Data(responseJSON.utf8), response)
  }
}

private final class Issue427TrashBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [URL] = []

  func record(_ url: URL) {
    lock.withLock { items.append(url) }
  }

  var urls: [URL] {
    lock.withLock { items }
  }
}

@MainActor
@Suite("Issue #427 Held Watch Folder Imports")
struct Issue427HeldWatchFolderImportsTests {
  private static func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue427-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func bencodeString(_ value: String) -> Data {
    let utf8 = Data(value.utf8)
    return Data("\(utf8.count):".utf8) + utf8
  }

  private static func makeTempTorrentFile(
    in dir: URL,
    name: String,
    announce: String,
    announceList: [String] = []
  ) throws -> URL {
    var info = Data("d".utf8)
    info.append(bencodeString("length"))
    info.append(Data("i1024e".utf8))
    info.append(bencodeString("name"))
    info.append(bencodeString(name))
    info.append(bencodeString("piece length"))
    info.append(Data("i16384e".utf8))
    info.append(bencodeString("pieces"))
    info.append(Data("20:".utf8))
    info.append(Data(repeating: 0x2A, count: 20))
    info.append(Data("e".utf8))
    var root = Data("d".utf8)
    root.append(bencodeString("announce"))
    root.append(bencodeString(announce))
    if !announceList.isEmpty {
      root.append(bencodeString("announce-list"))
      root.append(Data("l".utf8))
      for tracker in announceList {
        root.append(Data("l".utf8))
        root.append(bencodeString(tracker))
        root.append(Data("e".utf8))
      }
      root.append(Data("e".utf8))
    }
    root.append(bencodeString("info"))
    root.append(info)
    root.append(Data("e".utf8))
    let fileURL = dir.appendingPathComponent("\(name).torrent")
    try root.write(to: fileURL)
    return fileURL
  }

  private static func makeAppState(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    defaults: UserDefaults,
    rpc: Issue427RPCTransport,
    trash: Issue427TrashBox
  ) -> AppState {
    let state = AppState(
      profiles: profiles,
      selectedProfileID: selectedProfileID,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      trashFileHandler: { url in trash.record(url) }
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(
      downloadDir: "/data/default",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      peerPort: 51413,
      utpEnabled: true,
      encryption: .required
    )
    return state
  }

  @Test("Repairing a missing preset lets explicit retry import the untouched file once")
  func repairMissingPresetAndRetryWithoutTouchingFile() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-missing-preset")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try Self.makeTempTorrentFile(
      in: dir,
      name: "PresetRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let originalSignature = try #require(WatchFolderMonitor.statRegularFileSignature(at: file))

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    let siteB = TrackerProfile(
      displayName: "Site B",
      hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
      serverID: serverB.id,
      downloadDirectoryPreset: "/data/site-b",
      labels: ["SiteB"],
      unattendedRoutingEnabled: true
    )
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()

    // Remove the preset so routing holds on missing preset.
    var serverBWithoutPreset = serverB
    serverBWithoutPreset.downloadDirPresets = []
    state.profiles = [serverA, serverBWithoutPreset]

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])

    #expect(state.pendingWatchImports.isEmpty)
    #expect(state.heldWatchImports.count == 1)
    let held = try #require(state.heldWatchImports.first)
    #expect(held.signature == originalSignature)
    #expect(held.hold.reason == .unavailableDestination(path: "/data/site-b"))
    #expect(held.displayReason == held.hold.reason.localizedDescription)
    #expect(rpc.recordedAdds.isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))

    // Repair the preset without touching the .torrent file on disk.
    state.profiles = [serverA, serverB]
    #expect(state.heldWatchImports.count == 1)
    #expect(WatchFolderMonitor.statRegularFileSignature(at: file) == originalSignature)

    await state.retryHeldWatchImport(id: held.id)

    #expect(state.heldWatchImports.isEmpty)
    #expect(
      rpc.recordedAdds == [
        .init(
          host: "b.example.org",
          port: 9092,
          downloadDir: "/data/site-b",
          labels: ["SiteB"]
        )
      ]
    )
    #expect(trash.urls == [file.standardizedFileURL])
  }

  @Test("Conflicting tracker matches stay held without duplicate entries or repeated notices")
  func conflictingTrackerMatchesAvoidRepeatedNoticesAndRetryAfterResolution() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-conflict")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try Self.makeTempTorrentFile(
      in: dir,
      name: "ConflictRelease",
      announce: "https://tracker.one.example/announce",
      announceList: [
        "https://tracker.one.example/announce",
        "https://tracker.two.example/announce",
      ]
    )
    let serverA = ServerProfile(
      name: "Server A",
      host: "a.example.org",
      port: 9091,
      downloadDirPresets: ["/data/a"]
    )
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    let profile1 = TrackerProfile(
      displayName: "Profile 1",
      hostRules: [TrackerHostRule(host: "tracker.one.example")],
      serverID: serverA.id,
      downloadDirectoryPreset: "/data/a",
      labels: ["P1"],
      unattendedRoutingEnabled: true
    )
    let profile2 = TrackerProfile(
      displayName: "Profile 2",
      hostRules: [TrackerHostRule(host: "tracker.two.example")],
      serverID: serverB.id,
      downloadDirectoryPreset: "/data/b",
      labels: ["P2"],
      unattendedRoutingEnabled: true
    )
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: profile1, labelsText: "P1")
    ).get()
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: profile2, labelsText: "P2")
    ).get()

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])
    #expect(state.heldWatchImports.count == 1)
    let held = try #require(state.heldWatchImports.first)
    if case .conflictingProfiles = held.hold.reason {
      // Expected.
    } else {
      Issue.record("Expected conflictingProfiles hold, got \(held.hold.reason)")
    }
    #expect(state.actionNotice?.style == .warning)

    // Clear notice and replay identical discovery + retry while still conflicted: no repeat notice.
    state.actionNotice = nil
    await state.handleWatchFolderDiscovered([file])
    await state.retryHeldWatchImport(id: held.id)
    #expect(state.actionNotice == nil)
    #expect(state.heldWatchImports.count == 1)
    #expect(state.heldWatchImports[0].id == held.id)
    #expect(rpc.recordedAdds.isEmpty)
    #expect(trash.urls.isEmpty)

    // Resolve conflict by removing Profile 1 and retrying explicitly.
    #expect(state.removeTrackerProfile(id: profile1.id))
    #expect(profile2.unattendedRoutingEnabled)
    await state.retryHeldWatchImport(id: held.id)

    #expect(state.heldWatchImports.isEmpty)
    #expect(
      rpc.recordedAdds == [
        .init(host: "b.example.org", port: 9092, downloadDir: "/data/b", labels: ["P2"])
      ]
    )
    #expect(trash.urls == [file.standardizedFileURL])
  }

  @Test("Monitor restart on the same auto-add folder retains held imports")
  func monitorRestartRetainsHeldImportsAndModeOrFolderChangeClears() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-restart")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir1 = try Self.makeTempDir()
    let dir2 = try Self.makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dir1)
      try? FileManager.default.removeItem(at: dir2)
    }

    let file = try Self.makeTempTorrentFile(
      in: dir1,
      name: "RestartRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(
        from: TrackerProfile(
          displayName: "Site B",
          hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
          serverID: serverB.id,
          downloadDirectoryPreset: "/data/site-b",
          unattendedRoutingEnabled: true
        ),
        labelsText: ""
      )
    ).get()

    var serverBMissing = serverB
    serverBMissing.downloadDirPresets = []
    state.profiles = [serverA, serverBMissing]

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir1.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])
    let heldID = try #require(state.heldWatchImports.first?.id)

    // Restarting monitor on the same auto-add folder must preserve held entries.
    state.reconcileWatchFolderMonitor(forceRestart: true)
    #expect(state.heldWatchImports.map(\.id) == [heldID])

    // Changing folder path clears held entries from the old folder.
    state.watchFolderSettings.folderPath = dir2.path
    #expect(state.heldWatchImports.isEmpty)

    // Re-add on dir2 and verify switching import mode to openAddSheet clears held entries.
    let file2 = try Self.makeTempTorrentFile(
      in: dir2,
      name: "ModeSwitchRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    await state.handleWatchFolderDiscovered([file2])
    #expect(state.heldWatchImports.count == 1)
    state.watchFolderSettings.importMode = .openAddSheet
    #expect(state.heldWatchImports.isEmpty)
  }

  @Test("Concurrent explicit retries submit a held torrent at most once")
  func concurrentRetriesDoNotDuplicateSubmission() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-concurrent")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try Self.makeTempTorrentFile(
      in: dir,
      name: "RaceRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(
        from: TrackerProfile(
          displayName: "Site B",
          hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
          serverID: serverB.id,
          downloadDirectoryPreset: "/data/site-b",
          unattendedRoutingEnabled: true
        ),
        labelsText: ""
      )
    ).get()

    var serverBMissing = serverB
    serverBMissing.downloadDirPresets = []
    state.profiles = [serverA, serverBMissing]
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])
    let heldID = try #require(state.heldWatchImports.first?.id)

    state.profiles = [serverA, serverB]
    let gate = rpc.installAddGate()
    let firstRetry = Task { await state.retryHeldWatchImport(id: heldID) }

    var enteredIterator = gate.entered.makeAsyncIterator()
    await enteredIterator.next()

    // Second retry while first is in flight must return immediately without submitting.
    await state.retryHeldWatchImport(id: heldID)
    #expect(rpc.recordedAdds.count == 1)
    #expect(trash.urls.isEmpty)

    gate.release.finish()
    _ = await firstRetry.value

    #expect(rpc.recordedAdds.count == 1)
    #expect(state.heldWatchImports.isEmpty)
    #expect(trash.urls == [file.standardizedFileURL])
  }

  @Test("Failed RPC retry retains held entry without trashing and clears on later retry")
  func failedRetryRetainsHeldEntryWithoutTrashing() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-failed-retry")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try Self.makeTempTorrentFile(
      in: dir,
      name: "FailRetryRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(
        from: TrackerProfile(
          displayName: "Site B",
          hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
          serverID: serverB.id,
          downloadDirectoryPreset: "/data/site-b",
          unattendedRoutingEnabled: true
        ),
        labelsText: ""
      )
    ).get()

    var serverBMissing = serverB
    serverBMissing.downloadDirPresets = []
    state.profiles = [serverA, serverBMissing]
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])
    let heldID = try #require(state.heldWatchImports.first?.id)

    state.profiles = [serverA, serverB]
    rpc.setAddError(TransmissionRPCError.httpError(statusCode: 500, message: "Server busy"))
    await state.retryHeldWatchImport(id: heldID)

    #expect(state.heldWatchImports.count == 1)
    #expect(state.heldWatchImports[0].failureMessage?.isEmpty == false)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))

    // Second retry with the same error does not emit a repeated notice.
    state.actionNotice = nil
    await state.retryHeldWatchImport(id: heldID)
    #expect(state.actionNotice == nil)

    // Subsequent retry succeeds and trashes only after success.
    rpc.setAddError(nil)
    await state.retryHeldWatchImport(id: heldID)
    #expect(state.heldWatchImports.isEmpty)
    #expect(rpc.recordedAdds.count == 1)
    #expect(trash.urls == [file.standardizedFileURL])
  }

  @Test("Modified or deleted file aborts retry and dismiss preserves file on disk")
  func modifiedDeletedAndDismissBehavior() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-stale-file")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileMissing = try Self.makeTempTorrentFile(
      in: dir,
      name: "MissingRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let fileModified = try Self.makeTempTorrentFile(
      in: dir,
      name: "ModifiedRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let fileDismissed = try Self.makeTempTorrentFile(
      in: dir,
      name: "DismissedRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(
        from: TrackerProfile(
          displayName: "Site B",
          hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
          serverID: serverB.id,
          downloadDirectoryPreset: "/data/site-b",
          unattendedRoutingEnabled: true
        ),
        labelsText: ""
      )
    ).get()

    var serverBMissing = serverB
    serverBMissing.downloadDirPresets = []
    state.profiles = [serverA, serverBMissing]

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([fileMissing, fileModified, fileDismissed])
    #expect(state.heldWatchImports.count == 3)

    let missingID = try #require(
      state.heldWatchImports.first { $0.url.lastPathComponent == "MissingRelease.torrent" }?.id
    )
    let modifiedID = try #require(
      state.heldWatchImports.first { $0.url.lastPathComponent == "ModifiedRelease.torrent" }?.id
    )
    let dismissedID = try #require(
      state.heldWatchImports.first { $0.url.lastPathComponent == "DismissedRelease.torrent" }?.id
    )

    try FileManager.default.removeItem(at: fileMissing)
    await state.retryHeldWatchImport(id: missingID)
    #expect(!state.heldWatchImports.contains { $0.id == missingID })

    let replacement = try Self.makeTempTorrentFile(
      in: dir,
      name: "ModifiedReleaseOther",
      announce: "https://tracker.siteb.example/announce"
    )
    try Data(contentsOf: replacement).write(to: fileModified)
    await state.retryHeldWatchImport(id: modifiedID)
    #expect(!state.heldWatchImports.contains { $0.id == modifiedID })
    #expect(FileManager.default.fileExists(atPath: fileModified.path))

    state.dismissHeldWatchImport(id: dismissedID)
    #expect(!state.heldWatchImports.contains { $0.id == dismissedID })
    #expect(FileManager.default.fileExists(atPath: fileDismissed.path))

    #expect(rpc.recordedAdds.isEmpty)
    #expect(trash.urls.isEmpty)
  }

  @Test("Switching server preserves held entry without redirecting; editing endpoint discards it")
  func serverSwitchAndEndpointEditBehavior() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-server-binding")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try Self.makeTempTorrentFile(
      in: dir,
      name: "BoundRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(
        from: TrackerProfile(
          displayName: "Site B",
          hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
          serverID: serverB.id,
          downloadDirectoryPreset: "/data/site-b",
          unattendedRoutingEnabled: true
        ),
        labelsText: ""
      )
    ).get()

    var serverBMissing = serverB
    serverBMissing.downloadDirPresets = []
    state.profiles = [serverA, serverBMissing]

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])
    let heldID = try #require(state.heldWatchImports.first?.id)

    // Selecting Server B without changing Server A keeps the held entry and blocks retry.
    state.selectedProfileID = serverB.id
    state.connectionState = .connected
    #expect(state.heldWatchImports.map(\.id) == [heldID])
    await state.retryHeldWatchImport(id: heldID)
    #expect(state.heldWatchImports.map(\.id) == [heldID])
    #expect(rpc.recordedAdds.isEmpty)

    // Changing Server A's port discards the held entry bound to the old endpoint.
    var movedServerA = serverA
    movedServerA.port = 9999
    state.profiles = [movedServerA, serverB]
    #expect(state.heldWatchImports.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))
  }

  @Test("Retry All enforces an unsafe fallback daemon at most once across held entries")
  func retryAllAvoidsDoubleFallbackEnforcement() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-retry-all")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file1 = try Self.makeTempTorrentFile(
      in: dir,
      name: "FallbackHeld1",
      announce: "https://tracker.fallback.example/announce"
    )
    let file2 = try Self.makeTempTorrentFile(
      in: dir,
      name: "FallbackHeld2",
      announce: "https://tracker.fallback.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let rpc = Issue427RPCTransport(
      ptSafeByHost: [serverA.host: false],
      refuseEnforcementHosts: [serverA.host]
    )
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    // Hold both entries initially via unreadable tracker profiles.
    state.trackerProfilesUnreadable = true
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file1, file2])
    #expect(state.heldWatchImports.count == 2)

    // Clear unreadable state so retry reaches fallback PT Safe Mode enforcement.
    state.trackerProfilesUnreadable = false
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    await state.retryAllHeldWatchImports()
    let setCalls = rpc.callMethods(forHost: serverA.host).filter { $0 == "session-set" }
    #expect(setCalls.count == 1)
    #expect(rpc.recordedAdds.isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(state.heldWatchImports.count == 2)
    #expect(state.heldWatchImports.allSatisfy { $0.failureMessage != nil })
  }

  @Test("New held Watch Folder strings are localized across en, es, and zh-Hans")
  func localizationCoverage() throws {
    let catalog = try #require(L10n.cachedCatalog())
    let keys = [
      "Held watch folder imports (%lld)",
      "PT Safe Mode must be verified before retrying.",
      "Switch back to the originating server to retry this held watch folder import.",
      "Watch folder file changed since it was held: %@",
      "Watch folder file is no longer available: %@",
    ]
    for key in keys {
      let en = try #require(catalog.localizedString(forKey: key, locale: "en"))
      let es = try #require(catalog.localizedString(forKey: key, locale: "es"))
      let zh = try #require(catalog.localizedString(forKey: key, locale: "zh-Hans"))
      #expect(!en.isEmpty)
      #expect(!es.isEmpty)
      #expect(!zh.isEmpty)
      let enSpecs = StringCatalog.formatSpecifiers(in: en)
      #expect(StringCatalog.formatSpecifiers(in: es) == enSpecs)
      #expect(StringCatalog.formatSpecifiers(in: zh) == enSpecs)
    }
  }

  @Test("Held retry redacts secrets from non-Transmission errors and avoids duplicate notices")
  func failedRetryRedactsSensitiveErrorDetails() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-redaction")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try Self.makeTempTorrentFile(
      in: dir,
      name: "SecretErrRelease",
      announce: "https://tracker.siteb.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(
        from: TrackerProfile(
          displayName: "Site B",
          hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
          serverID: serverB.id,
          downloadDirectoryPreset: "/data/site-b",
          unattendedRoutingEnabled: true
        ),
        labelsText: ""
      )
    ).get()

    var serverBMissing = serverB
    serverBMissing.downloadDirPresets = []
    state.profiles = [serverA, serverBMissing]
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])
    let heldID = try #require(state.heldWatchImports.first?.id)

    state.profiles = [serverA, serverB]
    let secretError1 = NSError(
      domain: "Issue427Test",
      code: 42,
      userInfo: [
        NSLocalizedDescriptionKey:
          "Failed https://tracker.example/announce?passkey=SUPERSECRET123 Cookie: QBT_SID_8080=tok1"
      ]
    )
    rpc.setAddError(secretError1)
    await state.retryHeldWatchImport(id: heldID)

    let held = try #require(state.heldWatchImports.first)
    let stored = try #require(held.failureMessage)
    #expect(!stored.contains("SUPERSECRET123"))
    #expect(!stored.contains("tok1"))
    #expect(!held.displayReason.contains("SUPERSECRET123"))
    #expect(!held.displayReason.contains("tok1"))
    #expect(trash.urls.isEmpty)

    // Differing only in redacted secret values must not emit a duplicate notice.
    state.actionNotice = nil
    let secretError2 = NSError(
      domain: "Issue427Test",
      code: 42,
      userInfo: [
        NSLocalizedDescriptionKey:
          "Failed https://tracker.example/announce?passkey=OTHERSECRET456 Cookie: QBT_SID_8080=tok2"
      ]
    )
    rpc.setAddError(secretError2)
    await state.retryHeldWatchImport(id: heldID)
    #expect(state.actionNotice == nil)
  }

  @Test("Switching servers mid-retryAll stops the loop without spamming notices")
  func switchingServersMidRetryAllStopsBatch() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue427-retryall-switch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = try Self.makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let file1 = try Self.makeTempTorrentFile(
      in: dir,
      name: "BatchHeld1",
      announce: "https://tracker.siteb.example/announce"
    )
    let file2 = try Self.makeTempTorrentFile(
      in: dir,
      name: "BatchHeld2",
      announce: "https://tracker.siteb.example/announce"
    )
    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"]
    )
    let rpc = Issue427RPCTransport()
    let trash = Issue427TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    defer { state.stopWatchFolderMonitor() }

    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(
        from: TrackerProfile(
          displayName: "Site B",
          hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
          serverID: serverB.id,
          downloadDirectoryPreset: "/data/site-b",
          unattendedRoutingEnabled: true
        ),
        labelsText: ""
      )
    ).get()

    var serverBMissing = serverB
    serverBMissing.downloadDirPresets = []
    state.profiles = [serverA, serverBMissing]
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file1, file2])
    #expect(state.heldWatchImports.count == 2)

    state.profiles = [serverA, serverB]
    state.actionNotice = nil
    let gate = rpc.installAddGate()
    let batchTask = Task { await state.retryAllHeldWatchImports() }

    var enteredIterator = gate.entered.makeAsyncIterator()
    await enteredIterator.next()

    // Switch to Server B while item 1 is in flight.
    state.selectedProfileID = serverB.id
    state.connectionState = .connected
    state.actionNotice = nil

    gate.release.finish()
    await batchTask.value

    // Loop must abort before item 2 and emit no switch-server notice spam.
    #expect(rpc.recordedAdds.count == 1)
    #expect(state.heldWatchImports.count == 2)
    #expect(state.actionNotice == nil)
    #expect(trash.urls.isEmpty)
  }
}
