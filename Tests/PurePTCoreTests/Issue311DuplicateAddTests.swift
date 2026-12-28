import CryptoKit
import Foundation
import Testing

@testable import PurePTCore

private func makeIssue311Profile() -> ServerProfile {
  ServerProfile(
    name: "Issue 311 Test",
    host: "127.0.0.1",
    port: 8080,
    rpcPath: "/api/v2",
    useHTTPS: false,
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

private func makeIssue311PrivateTorrent() throws -> (base64: String, infoHash: String, name: String)
{
  let name = "Private.Fixture.v1"
  let announce = "https://tracker.example.org/announce?passkey=secret"
  let files =
    "l"
    + "d6:lengthi1024e4:pathl7:one.binee"
    + "d6:lengthi2048e4:pathl7:two.binee"
    + "e"
  let info =
    "d5:files\(files)4:name\(name.utf8.count):\(name)"
    + "12:piece lengthi16384e6:pieces20:123456789012345678907:privatei1ee"
  let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
  let data = Data(root.utf8)
  let metadata = try TorrentFileParser.parse(data: data)
  let infoHash = try #require(metadata.infoHash)
  return (data.base64EncodedString(), infoHash.lowercased(), name)
}

private func makeIssue311PureV2Torrent() throws -> (base64: String, infoHash: String, name: String)
{
  let name = "Private.Fixture.v2"
  let announce = "https://tracker.example.org/announce"
  let info =
    "d12:meta versioni2e4:name\(name.utf8.count):\(name)"
    + "12:piece lengthi16384e7:privatei1ee"
  let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
  let data = Data(root.utf8)
  let metadata = try TorrentFileParser.parse(data: data)
  let infoHash = try #require(metadata.infoHash)
  #expect(infoHash.count == 64)
  return (data.base64EncodedString(), infoHash.lowercased(), name)
}

private func makeIssue311HTTPResponse(
  url: URL,
  statusCode: Int,
  contentType: String = "application/json"
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": contentType]
    )
  )
}

private final class Issue311MockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRequest: Sendable {
    let path: String
    let query: String?
    let method: String
  }

  private let lock = NSLock()
  private var recorded: [RecordedRequest] = []
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  var requests: [RecordedRequest] {
    lock.withLock { recorded }
  }

  var paths: [String] {
    lock.withLock { recorded.map(\.path) }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    lock.withLock {
      recorded.append(
        RecordedRequest(
          path: url.path,
          query: url.query,
          method: request.httpMethod ?? "GET"
        )
      )
    }
    return try await handler(request)
  }
}

private func handleIssue311VersionEndpoints(_ url: URL) throws -> (Data, HTTPURLResponse)? {
  switch url.path {
  case "/api/v2/app/version":
    return (Data("v5.2.2".utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
  case "/api/v2/app/webapiVersion":
    return (Data("2.11.4".utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
  default:
    return nil
  }
}

@Suite("Issue #311 qBittorrent duplicate add confirmation")
struct Issue311DuplicateAddTests {
  @Test("Private metainfo 409 confirmed on daemon returns duplicate without mutating files/state")
  func privateMetainfoConfirmedDuplicateSkipsMutations() async throws {
    let fixture = try makeIssue311PrivateTorrent()
    let transport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      if url.path == "/api/v2/torrents/info" {
        let json = """
          [{
            "hash": "\(fixture.infoHash)",
            "infohash_v1": "\(fixture.infoHash)",
            "name": "\(fixture.name)"
          }]
          """
        return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      }
      Issue.record("Unexpected request path: \(url.path)")
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }

    let backend = QBittorrentBackend(profile: makeIssue311Profile(), transport: transport)
    let result = try await backend.addTorrent(
      metainfoBase64: fixture.base64,
      downloadDir: "/downloads",
      paused: false,
      labels: ["movies"],
      filesUnwanted: [1]
    )

    #expect(result.isDuplicate == true)
    #expect(result.id.rawValue == fixture.infoHash)
    #expect(result.hashString == fixture.infoHash)
    #expect(result.name == fixture.name)

    let paths = transport.paths
    #expect(paths.contains("/api/v2/torrents/add"))
    #expect(paths.contains("/api/v2/torrents/info"))
    #expect(!paths.contains("/api/v2/torrents/filePrio"))
    #expect(!paths.contains("/api/v2/torrents/files"))
    #expect(!paths.contains("/api/v2/torrents/start"))
    #expect(!paths.contains("/api/v2/torrents/stop"))
    #expect(!paths.contains("/api/v2/torrents/addTags"))
  }

  @Test("Known-hash magnet 409 confirmed on daemon returns duplicate")
  func knownHashMagnetConfirmedDuplicate() async throws {
    let hash = "0123456789abcdef0123456789abcdef01234567"
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Ubuntu.Magnet"
    let transport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      if url.path == "/api/v2/torrents/info" {
        let json = """
          [{"hash":"\(hash)","infohash_v1":"\(hash)","name":"Ubuntu.Magnet"}]
          """
        return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      }
      Issue.record("Unexpected request path: \(url.path)")
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }

    let backend = QBittorrentBackend(profile: makeIssue311Profile(), transport: transport)
    let result = try await backend.addTorrent(
      filenameOrMagnet: magnet,
      downloadDir: "/downloads",
      paused: true,
      labels: ["iso"]
    )

    #expect(result.isDuplicate == true)
    #expect(result.id.rawValue == hash)
    #expect(result.hashString == hash)
    #expect(result.name == "Ubuntu.Magnet")
  }

  @Test("Unrelated 409 with empty or mismatched daemon inventory preserves HTTP 409 error")
  func unrelatedConflictPreservesError() async throws {
    let fixture = try makeIssue311PrivateTorrent()
    let otherHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

    for json in [
      "[]", "[{\"hash\":\"\(otherHash)\",\"infohash_v1\":\"\(otherHash)\",\"name\":\"Other\"}]",
    ] {
      let transport = Issue311MockTransport { request in
        let url = try #require(request.url)
        if let version = try handleIssue311VersionEndpoints(url) { return version }
        if url.path == "/api/v2/torrents/add" {
          return (
            Data("Conflict".utf8),
            try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
          )
        }
        if url.path == "/api/v2/torrents/info" {
          return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
        }
        return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
      }

      let backend = QBittorrentBackend(profile: makeIssue311Profile(), transport: transport)
      do {
        _ = try await backend.addTorrent(
          metainfoBase64: fixture.base64,
          downloadDir: "/downloads",
          paused: true,
          labels: [],
          filesUnwanted: []
        )
        Issue.record("Expected HTTP 409 error for unconfirmed conflict")
      } catch let error as TransmissionRPCError {
        if case .httpError(let statusCode, _) = error {
          #expect(statusCode == 409)
        } else {
          Issue.record("Unexpected RPC error: \(error)")
        }
      }
    }
  }

  @Test("HTTP URL add without known hash preserves 409 without querying torrents/info")
  func urlAddWithoutHashSkipsDuplicateProbe() async throws {
    let transport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      Issue.record("Unexpected request path: \(url.path)")
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }

    let backend = QBittorrentBackend(profile: makeIssue311Profile(), transport: transport)
    do {
      _ = try await backend.addTorrent(
        filenameOrMagnet: "https://tracker.example.org/download.php?id=1",
        downloadDir: "/downloads",
        paused: true,
        labels: []
      )
      Issue.record("Expected HTTP 409 error for URL add without known hash")
    } catch let error as TransmissionRPCError {
      if case .httpError(let statusCode, _) = error {
        #expect(statusCode == 409)
      } else {
        Issue.record("Unexpected RPC error: \(error)")
      }
    }
    #expect(!transport.paths.contains("/api/v2/torrents/info"))
  }

  @Test("Pure v2 metainfo verifies exact infohash_v2 and rejects truncated collision")
  func pureV2ExactMatchAndCollisionRejection() async throws {
    let fixture = try makeIssue311PureV2Torrent()
    let truncated = String(fixture.infoHash.prefix(40))
    let wrongV2 =
      String(fixture.infoHash.prefix(63)) + (fixture.infoHash.hasSuffix("0") ? "1" : "0")

    let matchTransport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      if url.path == "/api/v2/torrents/info" {
        let json = """
          [{
            "hash": "\(truncated)",
            "infohash_v1": "",
            "infohash_v2": "\(fixture.infoHash)",
            "name": "\(fixture.name)"
          }]
          """
        return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      }
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }
    let matchBackend = QBittorrentBackend(profile: makeIssue311Profile(), transport: matchTransport)
    let dup = try await matchBackend.addTorrent(
      metainfoBase64: fixture.base64,
      downloadDir: nil,
      paused: true,
      labels: [],
      filesUnwanted: []
    )
    #expect(dup.isDuplicate == true)
    #expect(dup.id.rawValue == truncated)

    let collisionTransport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      if url.path == "/api/v2/torrents/info" {
        let json = """
          [{"hash":"\(truncated)","infohash_v1":"","infohash_v2":"\(wrongV2)","name":"Other"}]
          """
        return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      }
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }
    let collisionBackend = QBittorrentBackend(
      profile: makeIssue311Profile(),
      transport: collisionTransport
    )
    do {
      _ = try await collisionBackend.addTorrent(
        metainfoBase64: fixture.base64,
        downloadDir: nil,
        paused: true,
        labels: [],
        filesUnwanted: []
      )
      Issue.record("Expected HTTP 409 error when infohash_v2 differs")
    } catch let error as TransmissionRPCError {
      if case .httpError(let statusCode, _) = error {
        #expect(statusCode == 409)
      } else {
        Issue.record("Unexpected RPC error: \(error)")
      }
    }

    let missingV2JSONs = [
      "[{\"hash\":\"\(truncated)\",\"name\":\"MissingV2\"}]",
      """
      [{"hash":"\(truncated)","infohash_v1":"","infohash_v2":"","name":"EmptyV2"}]
      """,
    ]
    for json in missingV2JSONs {
      let missingV2Transport = Issue311MockTransport { request in
        let url = try #require(request.url)
        if let version = try handleIssue311VersionEndpoints(url) { return version }
        if url.path == "/api/v2/torrents/add" {
          return (
            Data("Conflict".utf8),
            try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
          )
        }
        if url.path == "/api/v2/torrents/info" {
          return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
        }
        return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
      }
      let missingV2Backend = QBittorrentBackend(
        profile: makeIssue311Profile(),
        transport: missingV2Transport
      )
      do {
        _ = try await missingV2Backend.addTorrent(
          metainfoBase64: fixture.base64,
          downloadDir: nil,
          paused: true,
          labels: [],
          filesUnwanted: []
        )
        Issue.record("Expected HTTP 409 when infohash_v2 is missing or empty")
      } catch let error as TransmissionRPCError {
        if case .httpError(let statusCode, _) = error {
          #expect(statusCode == 409)
        } else {
          Issue.record("Unexpected RPC error: \(error)")
        }
      }
    }
  }

  @Test("Multi-line urls input preserves HTTP 409 without querying torrents/info")
  func multiLineURLsSkipDuplicateProbe() async throws {
    let hash = "0123456789abcdef0123456789abcdef01234567"
    let multiLine = "magnet:?xt=urn:btih:\(hash)&dn=One\nhttps://example.org/other.torrent"
    let transport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      Issue.record("Unexpected request path: \(url.path)")
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }

    let backend = QBittorrentBackend(profile: makeIssue311Profile(), transport: transport)
    do {
      _ = try await backend.addTorrent(
        filenameOrMagnet: multiLine,
        downloadDir: "/downloads",
        paused: true,
        labels: []
      )
      Issue.record("Expected HTTP 409 error for multi-line urls input")
    } catch let error as TransmissionRPCError {
      if case .httpError(let statusCode, _) = error {
        #expect(statusCode == 409)
      } else {
        Issue.record("Unexpected RPC error: \(error)")
      }
    }
    #expect(!transport.paths.contains("/api/v2/torrents/info"))
  }

  @Test("Failing, cancelled, and profile-changed duplicate probes preserve exact errors")
  func duplicateProbeErrorPropagation() async throws {
    let fixture = try makeIssue311PrivateTorrent()

    let serverErrorTransport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      if url.path == "/api/v2/torrents/info" {
        return (
          Data("Server Error".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 500, contentType: "text/plain")
        )
      }
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }
    let serverErrorBackend = QBittorrentBackend(
      profile: makeIssue311Profile(),
      transport: serverErrorTransport
    )
    do {
      _ = try await serverErrorBackend.addTorrent(
        metainfoBase64: fixture.base64,
        downloadDir: nil,
        paused: true,
        labels: [],
        filesUnwanted: []
      )
      Issue.record("Expected HTTP 409 when torrents/info fails with HTTP 500")
    } catch let error as TransmissionRPCError {
      if case .httpError(let statusCode, _) = error {
        #expect(statusCode == 409)
      } else {
        Issue.record("Unexpected RPC error: \(error)")
      }
    }

    let cancelTransport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      if url.path == "/api/v2/torrents/info" {
        throw CancellationError()
      }
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }
    let cancelBackend = QBittorrentBackend(
      profile: makeIssue311Profile(),
      transport: cancelTransport
    )
    do {
      _ = try await cancelBackend.addTorrent(
        metainfoBase64: fixture.base64,
        downloadDir: nil,
        paused: true,
        labels: [],
        filesUnwanted: []
      )
      Issue.record("Expected CancellationError to propagate from torrents/info probe")
    } catch is CancellationError {
      // Expected.
    }

    let profileChangedBox = ProfileSwitchBox()
    let profileSwitchTransport = Issue311MockTransport { request in
      let url = try #require(request.url)
      if let version = try handleIssue311VersionEndpoints(url) { return version }
      if url.path == "/api/v2/torrents/add" {
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      }
      if url.path == "/api/v2/torrents/info" {
        await profileChangedBox.switchProfile()
        let json = """
          [{
            "hash": "\(fixture.infoHash)",
            "infohash_v1": "\(fixture.infoHash)",
            "name": "\(fixture.name)"
          }]
          """
        return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      }
      return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
    }
    let switchBackend = QBittorrentBackend(
      profile: makeIssue311Profile(),
      transport: profileSwitchTransport
    )
    let replacement = ServerProfile(
      name: "Other qB",
      host: "127.0.0.2",
      port: 9090,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .qbittorrent
    )
    profileChangedBox.handler = { await switchBackend.updateProfile(replacement) }
    do {
      _ = try await switchBackend.addTorrent(
        metainfoBase64: fixture.base64,
        downloadDir: nil,
        paused: true,
        labels: [],
        filesUnwanted: []
      )
      Issue.record("Expected profileChanged to propagate when profile changes during probe")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }
  }
}

private final class ProfileSwitchBox: @unchecked Sendable {
  private let lock = NSLock()
  private var action: (@Sendable () async -> Void)?

  var handler: (@Sendable () async -> Void)? {
    get { lock.withLock { action } }
    set { lock.withLock { action = newValue } }
  }

  func switchProfile() async {
    await lock.withLock { action }?()
  }
}
