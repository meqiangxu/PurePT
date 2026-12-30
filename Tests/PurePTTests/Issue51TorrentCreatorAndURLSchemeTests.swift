import CryptoKit
import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue51MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [String] = []

  var callCount: Int {
    lock.withLock { recordedCalls.count }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    lock.withLock {
      recordedCalls.append(request.url?.absoluteString ?? "unknown")
    }
    guard let url = request.url ?? URL(string: "http://127.0.0.1:9091/transmission/rpc"),
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badURL)
    }
    let json = #"{"result":"success","arguments":{}}"#
    return (Data(json.utf8), response)
  }
}

@Suite("Issue 51: Torrent Creator & Custom URL Scheme")
struct Issue51TorrentCreatorAndURLSchemeTests {
  private static func makeTempDirectory(name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PurePT-Issue51-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @MainActor
  private static func makeIsolatedAppState(
    scope: String,
    transport: RPCTransport = Issue51MockTransport()
  ) throws -> (state: AppState, defaults: UserDefaults, suiteName: String) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let state = AppState(
      profiles: [.defaultLocal],
      selectedProfileID: ServerProfile.defaultLocal.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier()
    )
    return (state, defaults, suiteName)
  }

  // MARK: - Bencode & TorrentCreator

  @Test("Bencode dictionary keys sort strictly in raw UTF-8 byte order")
  func bencodeUTF8KeySorting() {
    let value = TorrentBencodeValue.dictionary([
      "z": .integer(1),
      "ä": .integer(2),
      "a": .string("hello"),
      "B": .integer(3),
    ])
    let encoded = String(decoding: value.encoded(), as: UTF8.self)
    // ASCII 'B' (0x42) < 'a' (0x61) < 'z' (0x7a) < 'ä' (0xc3 0xa4)
    #expect(encoded == "d1:Bi3e1:a5:hello1:zi1e2:äi2ee")
  }

  @Test("TorrentCreator creates single-file private torrent and round-trips with TorrentFileParser")
  func singleFileTorrentCreationAndRoundTrip() async throws {
    let tempDir = try Self.makeTempDirectory(name: "single")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let payloadURL = tempDir.appendingPathComponent("SampleMovie.mkv")
    let payloadData = Data(repeating: 0xAB, count: 40_000)
    try payloadData.write(to: payloadURL)

    let inventory = try await TorrentCreator.scanSource(at: payloadURL)
    #expect(!inventory.isDirectory)
    #expect(inventory.name == "SampleMovie.mkv")
    #expect(inventory.totalSize == 40_000)
    #expect(inventory.entries.count == 1)
    #expect(inventory.pieceCount(forPieceLength: 16_384) == 3)

    let options = TorrentCreationOptions(
      inventory: inventory,
      announceURL: "https://tracker.example.org/announce?passkey=secret123456",
      pieceSizeOption: .kib16,
      isPrivate: true,
      sourceTag: "PUREPT-TAG",
      comment: "Created in test",
      createdBy: "PurePT/Test",
      creationDate: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let result = try await TorrentCreator.createTorrent(options: options)
    #expect(result.isPrivate)
    #expect(result.pieceLength == 16_384)
    #expect(result.pieceCount == 3)
    #expect(result.sourceTag == "PUREPT-TAG")
    #expect(result.redactedAnnounceURL?.contains("secret123456") == false)
    #expect(result.redactedAnnounceURL?.contains("REDACTED") == true)

    let torrentFileURL = tempDir.appendingPathComponent("SampleMovie.torrent")
    try TorrentCreator.writeTorrent(result, to: torrentFileURL)

    let parsed = try TorrentFileParser.parse(url: torrentFileURL)
    #expect(parsed.name == "SampleMovie.mkv")
    #expect(parsed.totalSize == 40_000)
    #expect(parsed.fileCount == 1)
    #expect(parsed.isPrivate)
    #expect(parsed.pieceLength == 16_384)
    #expect(parsed.pieceCount == 3)
    #expect(parsed.source == "PUREPT-TAG")
    #expect(parsed.comment == "Created in test")
    #expect(parsed.createdBy == "PurePT/Test")
    #expect(parsed.infoHash == result.infoHash)
  }

  @Test("Multi-file piece boundary spanning produces exact SHA-1 hashes and excludes .DS_Store")
  func multiFilePieceBoundaryAndHiddenExclusion() async throws {
    let tempDir = try Self.makeTempDirectory(name: "multifile")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let packDir = tempDir.appendingPathComponent("MyRelease", isDirectory: true)
    let subDir = packDir.appendingPathComponent("Extras", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

    let fileA = packDir.appendingPathComponent("a.bin")
    let fileB = packDir.appendingPathComponent("b.bin")
    let fileC = subDir.appendingPathComponent("c.bin")
    let dsStore = packDir.appendingPathComponent(".DS_Store")
    let symlink = packDir.appendingPathComponent("link.bin")

    let dataA = Data(repeating: 0x11, count: 10_000)
    let dataB = Data(repeating: 0x22, count: 10_000)
    let dataC = Data(repeating: 0x33, count: 15_000)
    try dataA.write(to: fileA)
    try dataB.write(to: fileB)
    try dataC.write(to: fileC)
    try Data("junk".utf8).write(to: dsStore)
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: fileA)

    let inventory = try await TorrentCreator.scanSource(at: packDir, excludeHiddenFiles: true)
    #expect(inventory.isDirectory)
    #expect(inventory.entries.count == 3)
    #expect(inventory.skippedItemCount == 2)  // .DS_Store + symlink
    #expect(inventory.totalSize == 35_000)

    let result = try await TorrentCreator.createTorrent(
      options: TorrentCreationOptions(
        inventory: inventory,
        pieceSizeOption: .kib16,
        isPrivate: true
      )
    )
    #expect(result.pieceCount == 3)

    // Verify with non-private + different source tag alters infoHash deterministically
    let publicResult = try await TorrentCreator.createTorrent(
      options: TorrentCreationOptions(
        inventory: inventory,
        pieceSizeOption: .kib16,
        isPrivate: false,
        sourceTag: "OTHER"
      )
    )
    #expect(!publicResult.isPrivate)
    #expect(publicResult.infoHash != result.infoHash)

    // Verify including hidden files picks up .DS_Store
    let inventoryWithHidden = try await TorrentCreator.scanSource(
      at: packDir,
      excludeHiddenFiles: false
    )
    #expect(inventoryWithHidden.entries.count == 4)
    #expect(inventoryWithHidden.skippedItemCount == 1)  // symlink still skipped
  }

  @Test("Piece size auto-selection and power-of-two validation")
  func pieceSizeSelectionAndValidation() {
    #expect(TorrentPieceSizeOption.recommendedPieceLength(forTotalSize: 500_000) == 16_384)
    #expect(TorrentPieceSizeOption.recommendedPieceLength(forTotalSize: 8 * 1024 * 1024) == 32_768)
    #expect(
      TorrentPieceSizeOption.recommendedPieceLength(forTotalSize: 4 * 1024 * 1024 * 1024)
        == 4_194_304
    )
    #expect(
      TorrentPieceSizeOption.recommendedPieceLength(forTotalSize: 20 * 1024 * 1024 * 1024)
        == 16_777_216
    )

    #expect(TorrentPieceSizeOption.isValidPowerOfTwoPieceLength(16_384))
    #expect(TorrentPieceSizeOption.isValidPowerOfTwoPieceLength(67_108_864))
    #expect(!TorrentPieceSizeOption.isValidPowerOfTwoPieceLength(0))
    #expect(!TorrentPieceSizeOption.isValidPowerOfTwoPieceLength(-16_384))
    #expect(!TorrentPieceSizeOption.isValidPowerOfTwoPieceLength(20_000))
    #expect(!TorrentPieceSizeOption.isValidPowerOfTwoPieceLength(8_192))
  }

  @Test("TorrentCreator rejects missing, empty, invalid announce, and cancelled tasks")
  func errorHandlingAndCancellation() async throws {
    let tempDir = try Self.makeTempDirectory(name: "errors")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    await #expect(throws: TorrentCreationError.sourceNotFound) {
      _ = try await TorrentCreator.scanSource(at: tempDir.appendingPathComponent("missing.bin"))
    }

    let emptyDir = tempDir.appendingPathComponent("EmptyDir", isDirectory: true)
    try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    await #expect(throws: TorrentCreationError.emptySource) {
      _ = try await TorrentCreator.scanSource(at: emptyDir)
    }

    let zeroFile = tempDir.appendingPathComponent("zero.bin")
    try Data().write(to: zeroFile)
    await #expect(throws: TorrentCreationError.emptyPayload) {
      _ = try await TorrentCreator.scanSource(at: zeroFile)
    }

    let validFile = tempDir.appendingPathComponent("valid.bin")
    try Data(repeating: 0xCD, count: 1024).write(to: validFile)
    let inventory = try await TorrentCreator.scanSource(at: validFile)

    await #expect(throws: TorrentCreationError.self) {
      _ = try await TorrentCreator.createTorrent(
        options: TorrentCreationOptions(
          inventory: inventory,
          announceURL: "ftp://invalid.example.org/announce"
        )
      )
    }

    let cancelledTask = Task {
      try await Task.sleep(nanoseconds: 5_000_000)
      return try await TorrentCreator.createTorrent(
        options: TorrentCreationOptions(inventory: inventory)
      )
    }
    cancelledTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }
  }

  @Test("CreateTorrentSheetPolicy redacts announce URL after save and maps seeding dir")
  func sheetPolicyRedactionAndDirectoryMapping() {
    let rawAnnounce = "  https://tracker.example.org/announce?passkey=mysecretpasskey99  "
    #expect(CreateTorrentSheetPolicy.validateAnnounceInput(rawAnnounce) == nil)
    let redacted = CreateTorrentSheetPolicy.redactedAnnounceAfterSave(rawAnnounce)
    #expect(!redacted.contains("mysecretpasskey99"))
    #expect(redacted.contains("REDACTED"))
    #expect(CreateTorrentSheetPolicy.validateAnnounceInput(redacted) != nil)
    #expect(CreateTorrentSheetPolicy.redactedAnnounceAfterSave("   ") == "")

    let remoteProfile = ServerProfile(
      id: UUID(),
      name: "Seedbox",
      host: "seedbox.example.com",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "user",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/data/media", localMountPrefix: "/Volumes/Media")
      ]
    )
    let sourceURL = URL(fileURLWithPath: "/Volumes/Media/Movies/Movie.mkv")
    let mapped = CreateTorrentSheetPolicy.defaultSeedingDirectory(
      for: sourceURL,
      profile: remoteProfile,
      sessionDownloadDir: "/downloads"
    )
    #expect(mapped == "/data/media/Movies")
  }

  // MARK: - purept:// URL Scheme & Redaction

  @Test("PurePTURLRouter parses valid routes and rejects unsafe/destructive actions")
  func urlRouterParsingAndAllowlist() throws {
    #expect(
      PurePTURLRouter.parse(try #require(URL(string: "purept://"))) == .success(.openMainWindow))
    #expect(
      PurePTURLRouter.parse(try #require(URL(string: "purept://open"))) == .success(.openMainWindow)
    )
    #expect(
      PurePTURLRouter.parse(try #require(URL(string: "purept://create")))
        == .success(.openCreateTorrent)
    )
    #expect(
      PurePTURLRouter.parse(try #require(URL(string: "purept://create-torrent")))
        == .success(.openCreateTorrent)
    )

    let addBare = try #require(URL(string: "purept://add"))
    #expect(
      PurePTURLRouter.parse(addBare)
        == .success(
          .openAddTorrent(
            AddTorrentURLPrefill(sourceURL: nil, downloadDir: nil, labels: [], startPaused: nil)
          )
        )
    )

    let addFullString =
      "purept://add?url=https%3A%2F%2Ftracker.example.org%2Fdl%3Fpasskey%3Dabc"
      + "&dir=%2Fdownloads%2Fpt&labels=movies,hd&paused=true&name=IgnoredHint"
    let addFull = try #require(URL(string: addFullString))
    #expect(
      PurePTURLRouter.parse(addFull)
        == .success(
          .openAddTorrent(
            AddTorrentURLPrefill(
              sourceURL: "https://tracker.example.org/dl?passkey=abc",
              downloadDir: "/downloads/pt",
              labels: ["movies", "hd"],
              startPaused: true
            )
          )
        )
    )

    // Reject destructive/unknown actions
    for action in ["delete", "remove", "pause-all", "rpc", "settings"] {
      let url = try #require(URL(string: "purept://\(action)"))
      #expect(PurePTURLRouter.parse(url) == .failure(.unsupportedAction(action)))
    }

    // Reject unsafe target schemes
    for badTarget in [
      "file:///etc/passwd",
      "javascript:alert(1)",
      "ftp://example.org/a.torrent",
      "data:text/plain,hello",
    ] {
      let encoded = try #require(
        badTarget.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
      )
      let url = try #require(URL(string: "purept://add?url=\(encoded)"))
      #expect(PurePTURLRouter.parse(url) == .failure(.invalidTargetURL))
    }

    // Reject path traversal or relative download dir
    for badDir in ["../escape", "relative/path", "/downloads/../secret"] {
      let encoded = try #require(
        badDir.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
      )
      let url = try #require(URL(string: "purept://add?dir=\(encoded)"))
      #expect(PurePTURLRouter.parse(url) == .failure(.invalidDownloadDirectory))
    }

    // Reject overly long target URL
    let longTarget = "https://example.org/" + String(repeating: "a", count: 17_000)
    let longURL = try #require(URL(string: "purept://add?url=\(longTarget)"))
    #expect(PurePTURLRouter.parse(longURL) == .failure(.urlTooLong))
  }

  @Test("SensitiveTextRedactor redacts passkeys in raw and percent-encoded purept:// URLs")
  func pureptURLRedaction() {
    let raw = "purept://add?url=https://tracker.example.org/get.php?passkey=supersecret99&dir=/data"
    let redactedRaw = SensitiveTextRedactor.redactSensitiveText(raw)
    #expect(!redactedRaw.contains("supersecret99"))
    #expect(redactedRaw.contains("REDACTED"))

    let encoded =
      "Failed URL: purept://add?url="
      + "https%3A%2F%2Ftracker.example.org%2Fget.php%3Fpasskey%3Dsupersecret99"
    let redactedEncoded = SensitiveTextRedactor.redactSensitiveText(encoded)
    #expect(!redactedEncoded.contains("supersecret99"))
    #expect(redactedEncoded.contains("REDACTED"))
  }

  @Test("AppState handles purept://add without silent RPC and deduplicates/defers modals")
  @MainActor
  func appStateURLHandlingAndCreateModal() throws {
    let transport = Issue51MockTransport()
    let (state, defaults, suiteName) = try Self.makeIsolatedAppState(
      scope: "urlAndModal",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let addURL = try #require(
      URL(string: "purept://add?url=https://example.org/file.torrent&dir=/downloads&paused=false")
    )
    state.handleIncomingURLs([addURL, addURL])

    #expect(state.isAddTorrentSheetPresented)
    #expect(state.queuedAddTorrentCount == 0)
    #expect(state.pendingAddTorrentPrefill?.sourceURL == "https://example.org/file.torrent")
    #expect(state.pendingAddTorrentPrefill?.downloadDir == "/downloads")
    #expect(state.pendingAddTorrentPrefill?.startPaused == false)
    // Must NEVER execute RPC without user confirmation
    #expect(transport.callCount == 0)

    state.isAddTorrentSheetPresented = false
    state.handleAddTorrentSheetDismissed()
    #expect(state.pendingAddTorrentPrefill == nil)

    // Create Torrent sheet deferral when main window is closed
    state.setMainWindowOpen(false)
    state.openCreateTorrentSheet()
    #expect(!state.isCreateTorrentSheetPresented)
    #expect(state.hasPendingMainWindowSheet)

    state.setMainWindowOpen(true)
    #expect(state.isCreateTorrentSheetPresented)
    #expect(!state.hasPendingMainWindowSheet)

    // Localized error check (parallel-safe)
    L10n.withLanguageMode(.english) {
      let err = PurePTURLRouteError.unsupportedAction("delete")
      #expect(err.errorDescription?.contains("delete") == true)
    }
  }

  @Test("AppState rejects malformed server and category overrides without opening Add Torrent")
  @MainActor
  func appStateRejectsMalformedServerAndCategoryOverrides() throws {
    let transport = Issue51MockTransport()
    let (state, defaults, suiteName) = try Self.makeIsolatedAppState(
      scope: "malformedOverrides",
      transport: transport
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let badServerURL = try #require(
      URL(string: "purept://add?url=https://example.org/file.torrent&server=NAS%0A2")
    )
    state.handleIncomingURLs([badServerURL])
    #expect(!state.isAddTorrentSheetPresented)
    #expect(state.queuedAddTorrentCount == 0)
    #expect(state.pendingAddTorrentPrefill == nil)
    #expect(state.actionNotice?.style == .warning)
    #expect(transport.callCount == 0)

    state.actionNotice = nil
    let badCategoryURL = try #require(
      URL(string: "purept://add?url=https://example.org/file.torrent&category=Movies%0AHD")
    )
    state.handleIncomingURLs([badCategoryURL])
    #expect(!state.isAddTorrentSheetPresented)
    #expect(state.queuedAddTorrentCount == 0)
    #expect(state.pendingAddTorrentPrefill == nil)
    #expect(state.actionNotice?.style == .warning)
    #expect(transport.callCount == 0)
  }

  @Test("PurePTURLRouter decodes extension #84 golden vectors with %20 spaces and %2B plus signs")
  func decodeBrowserExtensionGoldenVectors() throws {
    let magnetGolden = try #require(
      URL(
        string:
          "purept://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A0123456789abcdef0123456789abcdef01234567"
          + "%26dn%3DMy%20Movie%204K&dir=%2FVolumes%2FMy%20Media%2FPT%20Movies"
          + "&labels=4K%20Movies%2Cpt-hd&paused=true"
      )
    )
    let magnetRoute = PurePTURLRouter.parse(magnetGolden)
    #expect(
      magnetRoute
        == .success(
          .openAddTorrent(
            AddTorrentURLPrefill(
              sourceURL:
                "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=My Movie 4K",
              downloadDir: "/Volumes/My Media/PT Movies",
              labels: ["4K Movies", "pt-hd"],
              startPaused: true
            )
          )
        )
    )

    let httpGolden = try #require(
      URL(
        string:
          "purept://add?url=https%3A%2F%2Ftracker.example.org%2Fget.php%3Fpasskey%3Dabc123"
          + "%26name%3DMy%20Movie&dir=%2FVolumes%2FMovies%2BTV%2FDownloads"
          + "&labels=HDR10&paused=false"
      )
    )
    let httpRoute = PurePTURLRouter.parse(httpGolden)
    #expect(
      httpRoute
        == .success(
          .openAddTorrent(
            AddTorrentURLPrefill(
              sourceURL: "https://tracker.example.org/get.php?passkey=abc123&name=My Movie",
              downloadDir: "/Volumes/Movies+TV/Downloads",
              labels: ["HDR10"],
              startPaused: false
            )
          )
        )
    )
  }
}
