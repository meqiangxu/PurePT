import Foundation
import Testing

@testable import PurePTCore

private final class CategoryMockTransport: RPCTransport, @unchecked Sendable {
  struct Recorded: Sendable {
    let method: String
    let path: String
    let query: String?
    let bodyString: String
  }

  private let lock = NSLock()
  private var recorded: [Recorded] = []
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
    lock.withLock {
      recorded.append(
        Recorded(
          method: request.httpMethod ?? "GET",
          path: request.url?.path ?? "",
          query: request.url?.query,
          bodyString: body
        )
      )
    }
    return try await handler(request)
  }

  func requests() -> [Recorded] {
    lock.withLock { recorded }
  }
}

private func mockHTTPResponse(
  _ url: URL,
  status: Int = 200,
  headers: [String: String] = [:]
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
  )
}

@Suite("Issue #330 qBittorrent Categories & Models")
struct Issue330CategoryTests {
  private let hashA = "0123456789abcdef0123456789abcdef01234567"

  @Test("BackendCapabilities exposes supportsCategories only for qBittorrent")
  func capabilitiesMatrix() {
    #expect(BackendCapabilities.forEngine(.transmission).supportsCategories == false)
    #expect(BackendCapabilities.forEngine(.qbittorrent).supportsCategories == true)
  }

  @Test("TorrentCategoryUtility preserves Unicode and rejects empty or newline names")
  func categoryUtilityValidation() {
    #expect(TorrentCategoryUtility.normalizeName("  电影/4K  ") == "电影/4K")
    #expect(TorrentCategoryUtility.normalizeName("Movies") == "Movies")
    #expect(TorrentCategoryUtility.normalizeName("") == nil)
    #expect(TorrentCategoryUtility.normalizeName("   ") == nil)
    #expect(TorrentCategoryUtility.normalizeName("Bad\nName") == nil)
    #expect(TorrentCategoryUtility.normalizeName("Bad\rName") == nil)
    #expect(TorrentCategoryUtility.normalizeSavePath("  /data/媒体  ") == "/data/媒体")
    #expect(TorrentCategoryUtility.savePathChanged(from: "/a", to: "/a ") == false)
    #expect(TorrentCategoryUtility.savePathChanged(from: "/a", to: "/b") == true)
  }

  @Test("Torrent and TrackerProfile round-trip optional category cleanly")
  func modelRoundTrip() throws {
    let legacyJSON = #"""
      {
        "id": "0123456789abcdef0123456789abcdef01234567",
        "name": "Legacy",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 100,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 1.0,
        "uploadedEver": 100,
        "downloadedEver": 100,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 0,
        "labels": ["Movies"]
      }
      """#
    let decodedLegacy = try JSONDecoder().decode(Torrent.self, from: Data(legacyJSON.utf8))
    #expect(decodedLegacy.category == nil)
    #expect(decodedLegacy.autoManaged == nil)
    #expect(decodedLegacy.isUncategorized == true)
    #expect(decodedLegacy.labels == ["Movies"])

    let modern = decodedLegacy.updatingOptimisticFields(
      category: .some("电影"),
      autoManaged: .some(true)
    )
    let encoded = try JSONEncoder().encode(modern)
    let decodedModern = try JSONDecoder().decode(Torrent.self, from: encoded)
    #expect(decodedModern.category == "电影")
    #expect(decodedModern.autoManaged == true)
    #expect(decodedModern.isUncategorized == false)
    #expect(decodedModern.hasCategory("电影") == true)
    #expect(decodedModern.hasCategory("Movies") == false)
    #expect(decodedModern.labels == ["Movies"])

    // TrackerProfile optional category field for #329
    let profile = TrackerProfile(
      displayName: "Example",
      hostRules: [TrackerHostRule(host: "tracker.example.org")],
      labels: ["Movies"],
      category: "  电影/HDR  "
    )
    #expect(profile.category == "电影/HDR")
    let profileData = try JSONEncoder().encode(profile)
    let decodedProfile = try JSONDecoder().decode(TrackerProfile.self, from: profileData)
    #expect(decodedProfile.category == "电影/HDR")
    #expect(decodedProfile.labels == ["Movies"])
  }

  @Test("TransmissionRPCClient rejects category operations as unsupported")
  func transmissionUnsupported() async throws {
    let profile = ServerProfile(
      name: "Transmission",
      host: "127.0.0.1",
      port: 9091,
      engine: .transmission
    )
    let client = TransmissionRPCClient(profile: profile)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await client.getCategories()
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.createCategory(name: "Movies", savePath: "/movies")
    }
    let id = try #require(TorrentID(validating: hashA))
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setTorrentCategory(
        ids: [id],
        category: "Movies"
      )
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setTorrentAutoManagement(
        ids: [id],
        enabled: true
      )
    }
  }

  @Test("QBittorrentBackend manages categories independently of tags and merges sync deltas")
  func qbitCategoryLifecycle() async throws {
    let transport = CategoryMockTransport { request in
      let url = try #require(request.url)
      let path = url.path
      if path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          try mockHTTPResponse(url, headers: ["Set-Cookie": "SID=test-sid; Path=/"])
        )
      }
      if path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), try mockHTTPResponse(url))
      }
      if path.hasSuffix("/app/version") {
        return (Data("v5.0.3".utf8), try mockHTTPResponse(url))
      }
      if path.hasSuffix("/torrents/categories") {
        let json = """
          {
            "Movies": { "name": "Movies", "savePath": "/downloads/电影" },
            "FallbackKey": { "name": "", "savePath": "/downloads/fallback" }
          }
          """
        return (Data(json.utf8), try mockHTTPResponse(url))
      }
      if path.hasSuffix("/sync/maindata") {
        let rid =
          URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first(where: { $0.name == "rid" })?.value ?? "0"
        guard rid == "0" else {
          let json = """
            {
              "rid": 2,
              "categories_removed": ["Movies"],
              "torrents": {
                "\(hashA)": { "category": "" }
              }
            }
            """
          return (Data(json.utf8), try mockHTTPResponse(url))
        }
        let json = """
          {
            "rid": 1,
            "full_update": true,
            "categories": {
              "Movies": { "name": "Movies", "savePath": "/downloads/电影" }
            },
            "torrents": {
              "\(hashA)": {
                "hash": "\(hashA)",
                "name": "Sample",
                "state": "stalledUP",
                "progress": 1.0,
                "size": 100,
                "save_path": "/downloads/电影",
                "tags": "Movies, 4K",
                "category": "Movies",
                "auto_tmm": true
              }
            }
          }
          """
        return (Data(json.utf8), try mockHTTPResponse(url))
      }
      return (Data(), try mockHTTPResponse(url))
    }

    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let id = try #require(TorrentID(validating: hashA))

    // Fetch categories (including empty dto.name falling back to dictionary key)
    let cats = try await backend.getCategories()
    #expect(
      cats == [
        TorrentCategory(name: "FallbackKey", savePath: "/downloads/fallback"),
        TorrentCategory(name: "Movies", savePath: "/downloads/电影"),
      ]
    )

    // Full sync preserves same-name category and tag separately + auto_tmm
    let full = try await backend.getTorrentDelta(target: .all)
    #expect(full.torrents.count == 1)
    #expect(full.torrents[0].category == "Movies")
    #expect(full.torrents[0].labels == ["Movies", "4K"])
    #expect(full.torrents[0].autoManaged == true)

    // Create, edit, assign, clear, remove, and setAutoManagement
    try await backend.createCategory(name: "电视", savePath: "/downloads/电视")
    try await backend.editCategory(name: "电视", savePath: "/downloads/剧集")
    try await backend.setTorrentCategory(ids: [id], category: "电视")
    try await backend.setTorrentCategory(ids: [id], category: nil)
    try await backend.setTorrentAutoManagement(ids: [id], enabled: false)
    try await backend.removeCategories(names: ["Movies", "电视"])

    // Add magnet with category & tags & explicit autoManaged
    _ = try await backend.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:\(hashA)&dn=Test",
      downloadDir: nil,
      paused: true,
      labels: ["Movies"],
      category: "电视",
      autoManaged: true,
      canSubmit: nil
    )

    // Incremental sync removes category and clears torrent category while preserving tags
    let inc = try await backend.getTorrentDelta(target: .recentlyActive)
    #expect(inc.torrents.first?.category == nil)
    #expect(inc.torrents.first?.labels == ["Movies", "4K"])

    let recorded = transport.requests()
    #expect(recorded.contains { $0.path.hasSuffix("/torrents/createCategory") })
    #expect(recorded.contains { $0.path.hasSuffix("/torrents/editCategory") })
    #expect(recorded.contains { $0.path.hasSuffix("/torrents/setCategory") })
    #expect(recorded.contains { $0.path.hasSuffix("/torrents/setAutoManagement") })
    #expect(recorded.contains { $0.path.hasSuffix("/torrents/removeCategories") })
    let addReq = recorded.first { $0.path.hasSuffix("/torrents/add") }
    #expect(addReq?.bodyString.contains("category=") == true)
    #expect(addReq?.bodyString.contains("tags=Movies") == true)
    #expect(addReq?.bodyString.contains("autoTMM=true") == true)

    // downloadDir != nil with autoManaged == nil forces autoTMM=false
    _ = try await backend.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:\(hashA)&dn=CustomDir",
      downloadDir: "/custom/path",
      paused: true,
      labels: [],
      category: "电视",
      autoManaged: nil,
      canSubmit: nil
    )
    let customDirReq = transport.requests().last { $0.path.hasSuffix("/torrents/add") }
    #expect(customDirReq?.bodyString.contains("autoTMM=false") == true)
    #expect(customDirReq?.bodyString.contains("savepath=") == true)

    // metainfoBase64 overload with category & autoManaged == true
    let dummyMetainfo = Data("d4:infod4:name4:testee".utf8).base64EncodedString()
    _ = try await backend.addTorrent(
      metainfoBase64: dummyMetainfo,
      downloadDir: "/custom/path",
      paused: true,
      labels: ["Movies"],
      category: "电视",
      autoManaged: true,
      filesUnwanted: [],
      canSubmit: nil
    )
    let metaReq = transport.requests().last { $0.path.hasSuffix("/torrents/add") }
    #expect(metaReq?.bodyString.contains("name=\"category\"") == true)
    #expect(metaReq?.bodyString.contains("name=\"autoTMM\"") == true)
    #expect(metaReq?.bodyString.contains("name=\"tags\"") == true)
  }

  @Test(
    "withInspectorDetails, withPeers, and loadTargetsWithTrackers preserve category and autoTMM")
  func inspectorAndTrackerMergePreserveCategoryAndAutoManaged() async throws {
    let id = try #require(TorrentID(validating: hashA))
    let originalTracker = TrackerStat(
      id: 0,
      announce: "https://a.test/announce",
      host: "a.test",
      tier: 0
    )
    let refreshedTracker = TrackerStat(
      id: 1,
      announce: "https://b.test/announce",
      host: "b.test",
      tier: 1
    )
    let file = TorrentFile(name: "movie.mkv", length: 4096, bytesCompleted: 4096)
    let fileStat = TorrentFileStat(bytesCompleted: 4096, wanted: true, priority: 0)
    let peer = TorrentPeer(
      address: "198.51.100.10",
      port: 51413,
      clientName: "qBittorrent",
      progress: 1.0,
      rateToClient: 0,
      rateToPeer: 0
    )

    let categorized = Torrent(
      id: id,
      name: "Movie",
      status: .seed,
      percentDone: 1.0,
      totalSize: 4096,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 4096,
      downloadedEver: 4096,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/movies",
      addedDate: 0,
      trackerStats: [originalTracker],
      labels: ["4K"],
      category: "电影/HDR",
      autoManaged: true,
      isPrivate: false,
      isPrivateUnknown: true
    )

    let withDetails = categorized.withInspectorDetails(
      files: [file],
      fileStats: [fileStat],
      peers: [peer],
      trackerStats: [originalTracker, refreshedTracker],
      confirmedPrivacy: true
    )
    #expect(withDetails.category == "电影/HDR")
    #expect(withDetails.autoManaged == true)
    #expect(withDetails.labels == ["4K"])
    #expect(withDetails.files == [file])
    #expect(withDetails.fileStats == [fileStat])
    #expect(withDetails.peers == [peer])
    #expect(withDetails.trackerStats.count == 2)
    #expect(withDetails.isPrivate == true)
    #expect(withDetails.isPrivateUnknown == false)

    let withPeersCopy = categorized.withPeers([peer])
    #expect(withPeersCopy.category == "电影/HDR")
    #expect(withPeersCopy.autoManaged == true)
    #expect(withPeersCopy.labels == ["4K"])
    #expect(withPeersCopy.peers == [peer])

    let manualUncategorized = Torrent(
      id: id,
      name: "Manual",
      status: .seed,
      percentDone: 1.0,
      totalSize: 4096,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 4096,
      downloadedEver: 4096,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 0,
      category: nil,
      autoManaged: false
    )
    let manualCopy = manualUncategorized.withInspectorDetails(
      files: [file],
      fileStats: [fileStat],
      peers: []
    )
    #expect(manualCopy.category == nil)
    #expect(manualCopy.autoManaged == false)

    let transport = CategoryMockTransport { request in
      let url = try #require(request.url)
      let json: String
      if url.path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          try mockHTTPResponse(url, headers: ["Set-Cookie": "SID=test; Path=/"])
        )
      } else if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), try mockHTTPResponse(url))
      } else if url.path.hasSuffix("/app/version") {
        return (Data("v5.0.3".utf8), try mockHTTPResponse(url))
      } else if url.path.hasSuffix("/torrents/info") {
        json = """
          [{"hash":"\(hashA)","name":"Movie","state":"uploading","progress":1.0,
            "size":4096,"total_size":4096,"amount_left":0,"seeding_time":288000,
            "ratio":1.0,"category":"电影/HDR","auto_tmm":true,"tags":"4K",
            "tracker":"https://a.test/announce","trackers_count":2}]
          """
      } else if url.path.hasSuffix("/torrents/trackers") {
        json = """
          [{"url":"https://a.test/announce","status":2,"tier":0},
           {"url":"https://b.test/announce","status":2,"tier":1}]
          """
      } else if url.path.hasSuffix("/torrents/properties") {
        json = #"{"is_private":true}"#
      } else {
        json = "{}"
      }
      return (Data(json.utf8), try mockHTTPResponse(url))
    }
    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let verified = try await DaemonSafetyOperations.loadTargetsWithTrackers(
      [categorized],
      using: backend,
      includePaused: true
    )
    #expect(verified.count == 1)
    #expect(verified[0].category == "电影/HDR")
    #expect(verified[0].autoManaged == true)
    #expect(verified[0].labels == ["4K"])
    #expect(verified[0].trackerStats.count == 2)
    #expect(verified[0].isPrivate == true)
    #expect(verified[0].isPrivateUnknown == false)
  }
}
