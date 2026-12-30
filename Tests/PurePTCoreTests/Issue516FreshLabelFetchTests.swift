import Foundation
import Testing

@testable import PurePTCore

private final class FreshLabelQBitTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private var infoResponseJSON: String

  init(infoResponseJSON: String) {
    self.infoResponseJSON = infoResponseJSON
  }

  var recordedPaths: [String] {
    lock.withLock { paths }
  }

  func resetPaths() {
    lock.withLock { paths.removeAll() }
  }

  func setInfoResponseJSON(_ json: String) {
    lock.withLock { infoResponseJSON = json }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let path = request.url?.path ?? ""
    let payload = lock.withLock { () -> String in
      paths.append(path)
      return infoResponseJSON
    }
    guard let url = request.url else {
      throw URLError(.badURL)
    }

    let headers: [String: String]?
    let body: Data
    if path.hasSuffix("/auth/login") {
      headers = ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
      body = Data("Ok.".utf8)
    } else if path.hasSuffix("/sync/maindata") {
      headers = nil
      body = Data(payload.utf8)
    } else if path.hasSuffix("/torrents/info") {
      headers = nil
      body = Data(payload.utf8)
    } else if path.hasSuffix("/app/webapiVersion") {
      headers = nil
      body = Data("2.9.3".utf8)
    } else {
      headers = nil
      body = Data("[]".utf8)
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}

@Suite("Issue 516 Fresh Label Fetch")
struct Issue516FreshLabelFetchTests {
  private static let hashA = String(repeating: "a", count: 40)
  private static let hashB = String(repeating: "b", count: 40)
  private static let hashC = String(repeating: "c", count: 40)

  @Test("fetchFreshTorrentsForLabels bypasses qBittorrent cache without extra detail calls")
  func qBittorrentBypassesCacheAndTracksMissingTagsAndDuplicates() async throws {
    let initialMainData = """
      {
        "rid": 1,
        "full_update": true,
        "torrents": {
          "\(Self.hashA)": {
            "name": "Alpha", "tags": "movies, pt", "state": "stalledUP", "progress": 1
          },
          "\(Self.hashB)": {
            "name": "Beta", "tags": "tv, pt", "state": "stalledUP", "progress": 1
          },
          "\(Self.hashC)": {
            "name": "Gamma", "tags": "docs, pt", "state": "stalledUP", "progress": 1
          }
        }
      }
      """
    let transport = FreshLabelQBitTransport(infoResponseJSON: initialMainData)
    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(
      profile: profile,
      transport: transport
    )

    // Warm cache.torrentsByHash via sync/maindata full listing.
    let initial = try await backend.getTorrentDelta(target: .all)
    #expect(initial.torrents.count == 3)
    #expect(await backend.cachedTagsForTesting(hash: Self.hashA) == "movies, pt")
    #expect(await backend.cachedTagsForTesting(hash: Self.hashB) == "tv, pt")
    #expect(await backend.cachedTagsForTesting(hash: Self.hashC) == "docs, pt")
    transport.resetPaths()

    // External changes only on daemon: A edited, B omits tags, C duplicated.
    let freshInfo = """
      [
        {"hash":"\(Self.hashA)","name":"Alpha","tags":"external","state":"stalledUP","progress":1},
        {"hash":"\(Self.hashB)","name":"Beta","state":"stalledUP","progress":1},
        {"hash":"\(Self.hashC)","name":"Gamma","tags":"one","state":"stalledUP","progress":1},
        {"hash":"\(Self.hashC)","name":"Gamma","tags":"two","state":"stalledUP","progress":1}
      ]
      """
    transport.setInfoResponseJSON(freshInfo)

    let ids = [TorrentID(Self.hashA), TorrentID(Self.hashB), TorrentID(Self.hashC)]
    let fresh = try await DaemonSafetyOperations.fetchFreshTorrentsForLabels(
      ids: ids,
      using: backend
    )

    // Must hit torrents/info and avoid unnecessary tracker/property fetches.
    #expect(transport.recordedPaths.contains { $0.hasSuffix("/torrents/info") })
    #expect(!transport.recordedPaths.contains { $0.hasSuffix("/torrents/trackers") })
    #expect(!transport.recordedPaths.contains { $0.hasSuffix("/torrents/properties") })

    #expect(fresh.count == 4)
    let torrentA = fresh.first { $0.id == TorrentID(Self.hashA) }
    #expect(torrentA?.labels == ["external"])
    #expect(torrentA?.hasLabelsEvidence == true)

    let torrentB = fresh.first { $0.id == TorrentID(Self.hashB) }
    #expect(torrentB?.hasLabelsEvidence == false)

    let matchesC = fresh.filter { $0.id == TorrentID(Self.hashC) }
    #expect(matchesC.count == 2)

    // Cached snapshot tags update only for unique valid entries (A updated, C untouched).
    #expect(await backend.cachedTagsForTesting(hash: Self.hashA) == "external")
    #expect(await backend.cachedTagsForTesting(hash: Self.hashB) == "tv, pt")
    #expect(await backend.cachedTagsForTesting(hash: Self.hashC) == "docs, pt")
  }
}

extension QBittorrentBackend {
  fileprivate func cachedTagsForTesting(hash: String) -> String? {
    cache.torrentsByHash[hash]?.tags
  }
}
