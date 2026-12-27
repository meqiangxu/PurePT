import CryptoKit
import Foundation
import Testing

@testable import PurePTCore

private final class Issue313RecordedRequests: @unchecked Sendable {
  struct Entry: Sendable {
    let method: String
    let path: String
    let query: String?
    let body: String
  }

  private let lock = NSLock()
  private var entries: [Entry] = []

  func append(_ request: URLRequest) {
    let bodyString =
      request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
    let entry = Entry(
      method: request.httpMethod ?? "GET",
      path: request.url?.path ?? "",
      query: request.url?.query,
      body: bodyString
    )
    lock.lock()
    entries.append(entry)
    lock.unlock()
  }

  func all() -> [Entry] {
    lock.lock()
    defer { lock.unlock() }
    return entries
  }

  func count(pathSuffix: String) -> Int {
    all().filter { $0.path.hasSuffix(pathSuffix) }.count
  }

  func first(pathSuffix: String) -> Entry? {
    all().first { $0.path.hasSuffix(pathSuffix) }
  }
}

private struct Issue313MockTransport: RPCTransport {
  let recorder: Issue313RecordedRequests
  let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    recorder.append(request)
    return try await handler(request)
  }
}

private enum Issue313Bencode {
  case integer(Int64)
  case bytes(Data)
  case string(String)
  case list([Issue313Bencode])
  case dictionary([String: Issue313Bencode])

  func encoded() -> Data {
    var data = Data()
    appendEncoded(to: &data)
    return data
  }

  private func appendEncoded(to buffer: inout Data) {
    switch self {
    case .integer(let value):
      buffer.append(contentsOf: "i\(value)e".utf8)
    case .bytes(let bytes):
      buffer.append(contentsOf: "\(bytes.count):".utf8)
      buffer.append(bytes)
    case .string(let text):
      let utf8 = Data(text.utf8)
      buffer.append(contentsOf: "\(utf8.count):".utf8)
      buffer.append(utf8)
    case .list(let items):
      buffer.append(contentsOf: "l".utf8)
      for item in items {
        item.appendEncoded(to: &buffer)
      }
      buffer.append(contentsOf: "e".utf8)
    case .dictionary(let dict):
      buffer.append(contentsOf: "d".utf8)
      let sorted = dict.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
      for (key, value) in sorted {
        Issue313Bencode.string(key).appendEncoded(to: &buffer)
        value.appendEncoded(to: &buffer)
      }
      buffer.append(contentsOf: "e".utf8)
    }
  }
}

private func makeIssue313HTTPResponse(
  url: URL,
  statusCode: Int
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    )
  )
}

private func makeIssue313Profile() -> ServerProfile {
  ServerProfile(
    name: "QBit-Issue313",
    host: "127.0.0.1",
    port: 8080,
    rpcPath: "/api/v2",
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

private func makeIssue313PaddedTorrentData(
  name: String = "PaddedPack",
  markPaddingWithAttr: Bool = true
) -> Data {
  let pieceLength = 16_384
  let fileA = Data(repeating: 0x41, count: 8_192)
  let pad = Data(repeating: 0x00, count: 8_192)
  let fileB = Data(repeating: 0x42, count: 16_384)
  let fileC = Data(repeating: 0x43, count: 16_384)

  var payload = Data()
  payload.append(fileA)
  payload.append(pad)
  payload.append(fileB)
  payload.append(fileC)

  var pieces = Data()
  var offset = 0
  while offset < payload.count {
    let end = min(offset + pieceLength, payload.count)
    pieces.append(contentsOf: Insecure.SHA1.hash(data: payload[offset..<end]))
    offset = end
  }

  var padDict: [String: Issue313Bencode] = [
    "length": .integer(Int64(pad.count)),
    "path": .list([.string(".pad"), .string("8192")]),
  ]
  if markPaddingWithAttr {
    padDict["attr"] = .string("p")
  }

  let files: [Issue313Bencode] = [
    .dictionary([
      "length": .integer(Int64(fileA.count)),
      "path": .list([.string("A.bin")]),
    ]),
    .dictionary(padDict),
    .dictionary([
      "length": .integer(Int64(fileB.count)),
      "path": .list([.string("B.bin")]),
    ]),
    .dictionary([
      "length": .integer(Int64(fileC.count)),
      "path": .list([.string("C.bin")]),
    ]),
  ]

  let info: Issue313Bencode = .dictionary([
    "files": .list(files),
    "name": .string(name),
    "piece length": .integer(Int64(pieceLength)),
    "pieces": .bytes(pieces),
    "private": .integer(1),
  ])

  let root: Issue313Bencode = .dictionary([
    "announce": .string("https://tracker.example.invalid/announce"),
    "info": info,
  ])
  return root.encoded()
}

private func makeIssue313StandardQBitFilesJSON(name: String = "PaddedPack") -> String {
  """
  [
    {"index":0,"name":"\(name)/A.bin","size":8192,"progress":0,"priority":1},
    {"index":1,"name":"\(name)/B.bin","size":16384,"progress":0,"priority":1},
    {"index":2,"name":"\(name)/C.bin","size":16384,"progress":0,"priority":1}
  ]
  """
}

private func makeIssue313Backend(
  recorder: Issue313RecordedRequests,
  filesHandler: @escaping @Sendable (URL) async throws -> (Data, URLResponse)
) -> QBittorrentBackend {
  let transport = Issue313MockTransport(recorder: recorder) { request in
    let url = try #require(request.url)
    if url.path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.4".utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    if url.path.hasSuffix("/torrents/add") {
      return (Data("Ok.".utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    if url.path.hasSuffix("/torrents/files") {
      return try await filesHandler(url)
    }
    return (Data("Ok.".utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
  }
  return QBittorrentBackend(profile: makeIssue313Profile(), transport: transport)
}

private func parsedFormValue(named key: String, in body: String) -> String? {
  var components = URLComponents()
  components.percentEncodedQuery = body
  return components.queryItems?.first(where: { $0.name == key })?.value
}

@Suite("Issue #313 Padded Torrent File Selection Mapping Tests")
struct Issue313PaddedFileSelectionTests {
  @Test("TorrentFileParser tracks BEP 47 attr=p explicitly without relying on .pad prefix")
  func parserTracksPaddingExplicitly() throws {
    let paddedData = makeIssue313PaddedTorrentData(markPaddingWithAttr: true)
    let paddedMeta = try TorrentFileParser.parse(data: paddedData)
    #expect(paddedMeta.files.count == 4)
    #expect(paddedMeta.files.map(\.index) == [0, 1, 2, 3])
    #expect(paddedMeta.files.map(\.isPadding) == [false, true, false, false])

    let fakePadData = makeIssue313PaddedTorrentData(markPaddingWithAttr: false)
    let fakePadMeta = try TorrentFileParser.parse(data: fakePadData)
    #expect(fakePadMeta.files.count == 4)
    #expect(fakePadMeta.files.map(\.index) == [0, 1, 2, 3])
    #expect(fakePadMeta.files.map(\.isPadding) == [false, false, false, false])
  }

  @Test("Excluding B or C in a padded torrent maps to actual qBittorrent IDs before starting")
  func excludingPayloadFilesMapsActualQBitIDs() async throws {
    let torrentBase64 = makeIssue313PaddedTorrentData().base64EncodedString()

    // Unchecking B (metainfo index 2) must send qBittorrent id=1, then start.
    let recorderB = Issue313RecordedRequests()
    let backendB = makeIssue313Backend(recorder: recorderB) { url in
      (
        Data(makeIssue313StandardQBitFilesJSON().utf8),
        try makeIssue313HTTPResponse(url: url, statusCode: 200)
      )
    }
    _ = try await backendB.addTorrent(
      metainfoBase64: torrentBase64,
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [2]
    )
    let prioB = try #require(recorderB.first(pathSuffix: "/torrents/filePrio"))
    #expect(parsedFormValue(named: "id", in: prioB.body) == "1")
    #expect(parsedFormValue(named: "priority", in: prioB.body) == "0")
    #expect(recorderB.count(pathSuffix: "/torrents/start") == 1)

    // Unchecking C (metainfo index 3) must send qBittorrent id=2, then start.
    let recorderC = Issue313RecordedRequests()
    let backendC = makeIssue313Backend(recorder: recorderC) { url in
      (
        Data(makeIssue313StandardQBitFilesJSON().utf8),
        try makeIssue313HTTPResponse(url: url, statusCode: 200)
      )
    }
    _ = try await backendC.addTorrent(
      metainfoBase64: torrentBase64,
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [3]
    )
    let prioC = try #require(recorderC.first(pathSuffix: "/torrents/filePrio"))
    #expect(parsedFormValue(named: "id", in: prioC.body) == "2")
    #expect(parsedFormValue(named: "priority", in: prioC.body) == "0")
    #expect(recorderC.count(pathSuffix: "/torrents/start") == 1)

    // Unchecking padding + B (metainfo 1, 2) must send only id=1.
    let recorderBoth = Issue313RecordedRequests()
    let backendBoth = makeIssue313Backend(recorder: recorderBoth) { url in
      (
        Data(makeIssue313StandardQBitFilesJSON().utf8),
        try makeIssue313HTTPResponse(url: url, statusCode: 200)
      )
    }
    _ = try await backendBoth.addTorrent(
      metainfoBase64: torrentBase64,
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [1, 2]
    )
    let prioBoth = try #require(recorderBoth.first(pathSuffix: "/torrents/filePrio"))
    #expect(parsedFormValue(named: "id", in: prioBoth.body) == "1")
    #expect(recorderBoth.count(pathSuffix: "/torrents/start") == 1)
  }

  @Test("Unchecking only a BEP 47 padding file skips filePrio and preserves requested pause state")
  func uncheckingOnlyPaddingSkipsFilePrio() async throws {
    let torrentBase64 = makeIssue313PaddedTorrentData().base64EncodedString()
    let recorder = Issue313RecordedRequests()
    let backend = makeIssue313Backend(recorder: recorder) { url in
      (
        Data(makeIssue313StandardQBitFilesJSON().utf8),
        try makeIssue313HTTPResponse(url: url, statusCode: 200)
      )
    }
    _ = try await backend.addTorrent(
      metainfoBase64: torrentBase64,
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [1]
    )
    #expect(recorder.count(pathSuffix: "/torrents/files") == 0)
    #expect(recorder.count(pathSuffix: "/torrents/filePrio") == 0)
    let addReq = try #require(recorder.first(pathSuffix: "/torrents/add"))
    #expect(addReq.body.contains("name=\"stopped\"\r\n\r\nfalse"))
  }

  @Test("Mapping handles non-contiguous daemon IDs and daemons that retain padding entries")
  func mapsNonContiguousAndRetainedPaddingLists() async throws {
    let torrentBase64 = makeIssue313PaddedTorrentData().base64EncodedString()

    // Non-contiguous IDs with stripped padding.
    let nonContiguousJSON = """
      [
        {"index":10,"name":"PaddedPack/A.bin","size":8192,"progress":0,"priority":1},
        {"index":25,"name":"PaddedPack/B.bin","size":16384,"progress":0,"priority":1},
        {"index":40,"name":"PaddedPack/C.bin","size":16384,"progress":0,"priority":1}
      ]
      """
    let recorder1 = Issue313RecordedRequests()
    let backend1 = makeIssue313Backend(recorder: recorder1) { url in
      (Data(nonContiguousJSON.utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    _ = try await backend1.addTorrent(
      metainfoBase64: torrentBase64,
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [3]
    )
    let prio1 = try #require(recorder1.first(pathSuffix: "/torrents/filePrio"))
    #expect(parsedFormValue(named: "id", in: prio1.body) == "40")

    // Daemon retains padding entry.
    let retainedPadJSON = """
      [
        {"index":0,"name":"PaddedPack/A.bin","size":8192,"progress":0,"priority":1},
        {"index":1,"name":"PaddedPack/.pad/8192","size":8192,"progress":0,"priority":1},
        {"index":2,"name":"PaddedPack/B.bin","size":16384,"progress":0,"priority":1},
        {"index":3,"name":"PaddedPack/C.bin","size":16384,"progress":0,"priority":1}
      ]
      """
    let recorder2 = Issue313RecordedRequests()
    let backend2 = makeIssue313Backend(recorder: recorder2) { url in
      (Data(retainedPadJSON.utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    _ = try await backend2.addTorrent(
      metainfoBase64: torrentBase64,
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [2]
    )
    let prio2 = try #require(recorder2.first(pathSuffix: "/torrents/filePrio"))
    #expect(parsedFormValue(named: "id", in: prio2.body) == "2")
  }

  @Test("File named .pad/8192 without attr=p is mapped as a real payload file")
  func fileNamedPadWithoutAttrIsMapped() async throws {
    let torrentBase64 = makeIssue313PaddedTorrentData(markPaddingWithAttr: false)
      .base64EncodedString()
    let daemonJSON = """
      [
        {"index":0,"name":"PaddedPack/A.bin","size":8192,"progress":0,"priority":1},
        {"index":1,"name":"PaddedPack/.pad/8192","size":8192,"progress":0,"priority":1},
        {"index":2,"name":"PaddedPack/B.bin","size":16384,"progress":0,"priority":1},
        {"index":3,"name":"PaddedPack/C.bin","size":16384,"progress":0,"priority":1}
      ]
      """
    let recorder = Issue313RecordedRequests()
    let backend = makeIssue313Backend(recorder: recorder) { url in
      (Data(daemonJSON.utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    _ = try await backend.addTorrent(
      metainfoBase64: torrentBase64,
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [1]
    )
    let prio = try #require(recorder.first(pathSuffix: "/torrents/filePrio"))
    #expect(parsedFormValue(named: "id", in: prio.body) == "1")
    #expect(recorder.count(pathSuffix: "/torrents/start") == 1)
  }

  @Test("Failed file-list requests keep torrent stopped and skip filePrio and start")
  func failedFileListKeepsTorrentStopped() async throws {
    let torrentBase64 = makeIssue313PaddedTorrentData().base64EncodedString()

    // 1. Timeout on torrents/files.
    let timeoutRecorder = Issue313RecordedRequests()
    let timeoutBackend = makeIssue313Backend(recorder: timeoutRecorder) { _ in
      throw URLError(.timedOut)
    }
    await #expect {
      _ = try await timeoutBackend.addTorrent(
        metainfoBase64: torrentBase64,
        downloadDir: nil,
        paused: false,
        labels: [],
        filesUnwanted: [2]
      )
    } throws: { error in
      guard case TransmissionRPCError.addedTorrentFileSelectionFailed(let name, _) = error else {
        return false
      }
      return name == "PaddedPack"
        && (error.localizedDescription.localizedCaseInsensitiveContains("stopped"))
    }
    let addReq = try #require(timeoutRecorder.first(pathSuffix: "/torrents/add"))
    #expect(addReq.body.contains("name=\"stopped\"\r\n\r\ntrue"))
    #expect(timeoutRecorder.count(pathSuffix: "/torrents/filePrio") == 0)
    #expect(timeoutRecorder.count(pathSuffix: "/torrents/start") == 0)

    // 2. Empty file list response.
    let emptyRecorder = Issue313RecordedRequests()
    let emptyBackend = makeIssue313Backend(recorder: emptyRecorder) { url in
      (Data("[]".utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    await #expect {
      _ = try await emptyBackend.addTorrent(
        metainfoBase64: torrentBase64,
        downloadDir: nil,
        paused: false,
        labels: [],
        filesUnwanted: [2]
      )
    } throws: { error in
      if case TransmissionRPCError.addedTorrentFileSelectionFailed = error { return true }
      return false
    }
    #expect(emptyRecorder.count(pathSuffix: "/torrents/filePrio") == 0)
    #expect(emptyRecorder.count(pathSuffix: "/torrents/start") == 0)

    // 3. Invalid JSON response.
    let invalidRecorder = Issue313RecordedRequests()
    let invalidBackend = makeIssue313Backend(recorder: invalidRecorder) { url in
      (Data("not-json".utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    await #expect {
      _ = try await invalidBackend.addTorrent(
        metainfoBase64: torrentBase64,
        downloadDir: nil,
        paused: false,
        labels: [],
        filesUnwanted: [2]
      )
    } throws: { error in
      if case TransmissionRPCError.addedTorrentFileSelectionFailed = error { return true }
      return false
    }
    #expect(invalidRecorder.count(pathSuffix: "/torrents/filePrio") == 0)
    #expect(invalidRecorder.count(pathSuffix: "/torrents/start") == 0)
  }

  @Test("Ambiguous daemon file mapping keeps torrent stopped and skips filePrio and start")
  func ambiguousMappingKeepsTorrentStopped() async throws {
    let torrentBase64 = makeIssue313PaddedTorrentData().base64EncodedString()
    let wrongSizeJSON = """
      [
        {"index":0,"name":"PaddedPack/A.bin","size":8192,"progress":0,"priority":1},
        {"index":1,"name":"PaddedPack/B.bin","size":99999,"progress":0,"priority":1},
        {"index":2,"name":"PaddedPack/C.bin","size":16384,"progress":0,"priority":1}
      ]
      """
    let recorder = Issue313RecordedRequests()
    let backend = makeIssue313Backend(recorder: recorder) { url in
      (Data(wrongSizeJSON.utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    await #expect {
      _ = try await backend.addTorrent(
        metainfoBase64: torrentBase64,
        downloadDir: nil,
        paused: false,
        labels: [],
        filesUnwanted: [2]
      )
    } throws: { error in
      if case TransmissionRPCError.addedTorrentFileSelectionFailed = error { return true }
      return false
    }
    #expect(recorder.count(pathSuffix: "/torrents/filePrio") == 0)
    #expect(recorder.count(pathSuffix: "/torrents/start") == 0)
  }

  @Test("Transmission addTorrent preserves metainfo indices including padding")
  func transmissionPreservesMetainfoIndices() async throws {
    let recorder = Issue313RecordedRequests()
    let transport = Issue313MockTransport(recorder: recorder) { request in
      let url = try #require(request.url)
      let response = try makeIssue313HTTPResponse(url: url, statusCode: 200)
      let json = """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": 42,
              "name": "PaddedPack",
              "hashString": "0123456789abcdef0123456789abcdef01234567"
            }
          }
        }
        """
      return (Data(json.utf8), response)
    }
    let profile = ServerProfile(
      name: "Trans-Issue313",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      username: "",
      password: "",
      engine: .transmission
    )
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let paddedData = makeIssue313PaddedTorrentData()
    let parsed = try TorrentFileParser.parse(data: paddedData)
    #expect(parsed.files.map(\.index) == [0, 1, 2, 3])
    #expect(parsed.files.map(\.isPadding) == [false, true, false, false])

    _ = try await client.addTorrent(
      metainfoBase64: paddedData.base64EncodedString(),
      downloadDir: nil,
      paused: true,
      labels: [],
      filesUnwanted: [2]
    )
    let addReq = try #require(recorder.first(pathSuffix: "/transmission/rpc"))
    let bodyObj = try #require(
      JSONSerialization.jsonObject(with: Data(addReq.body.utf8)) as? [String: Any]
    )
    let args = try #require(bodyObj["arguments"] as? [String: Any])
    let unwanted = try #require(args["files-unwanted"] as? [Int])
    #expect(unwanted == [2])
  }

  @Test("Consistent path mode prevents cross-level Pack/A.bin vs A.bin misdirection")
  func consistentPathModePreventsCrossLevelMisdirection() throws {
    let meta = TorrentFileMetadata(
      sourceURL: nil,
      name: "Pack",
      totalSize: 400,
      fileCount: 4,
      files: [
        TorrentParsedFile(index: 0, pathComponents: ["A.bin"], length: 100),
        TorrentParsedFile(index: 1, pathComponents: [".pad", "100"], length: 100, isPadding: true),
        TorrentParsedFile(index: 2, pathComponents: ["Pack", "A.bin"], length: 100),
        TorrentParsedFile(index: 3, pathComponents: ["B.bin"], length: 200),
      ],
      announceURL: nil,
      trackerHost: nil,
      isPrivate: true,
      torrentFileBytes: 0,
      metainfoBase64: ""
    )
    let daemonFiles = [
      QBittorrentFileDTO(index: 0, name: "Pack/A.bin", size: 100, progress: 0, priority: 1),
      QBittorrentFileDTO(index: 1, name: "Pack/B.bin", size: 200, progress: 0, priority: 1),
    ]
    #expect(throws: QBittorrentBackend.FileMappingError.ambiguousFileMapping("Pack/A.bin")) {
      _ = try QBittorrentBackend.mapParsedUnwantedFileIDs(
        metadata: meta,
        unwantedIndices: [2],
        daemonFiles: daemonFiles
      )
    }
  }

  @Test("Fallback matcher rejects duplicate metadata files claiming the same daemon entry")
  func fallbackRejectsDuplicateMetadataClaim() throws {
    let meta = TorrentFileMetadata(
      sourceURL: nil,
      name: "DupPack",
      totalSize: 300,
      fileCount: 3,
      files: [
        TorrentParsedFile(index: 0, pathComponents: ["A.bin"], length: 100),
        TorrentParsedFile(index: 1, pathComponents: ["A.bin"], length: 100),
        TorrentParsedFile(index: 2, pathComponents: ["B.bin"], length: 100),
      ],
      announceURL: nil,
      trackerHost: nil,
      isPrivate: true,
      torrentFileBytes: 0,
      metainfoBase64: ""
    )
    let daemonFiles = [
      QBittorrentFileDTO(index: 0, name: "DupPack/A.bin", size: 100, progress: 0, priority: 1),
      QBittorrentFileDTO(index: 1, name: "DupPack/B.bin", size: 100, progress: 0, priority: 1),
    ]
    #expect(throws: QBittorrentBackend.FileMappingError.ambiguousFileMapping("A.bin")) {
      _ = try QBittorrentBackend.mapParsedUnwantedFileIDs(
        metadata: meta,
        unwantedIndices: [1],
        daemonFiles: daemonFiles
      )
    }
  }

  @Test(
    "Mapper rejects duplicate/negative IDs, negative sizes for 0-byte files, and supports nil IDs")
  func mapperValidatesIDsAndNegativeSizes() throws {
    let meta = TorrentFileMetadata(
      sourceURL: nil,
      name: "EdgePack",
      totalSize: 10,
      fileCount: 2,
      files: [
        TorrentParsedFile(index: 0, pathComponents: ["empty.txt"], length: 0),
        TorrentParsedFile(index: 1, pathComponents: ["data.bin"], length: 10),
      ],
      announceURL: nil,
      trackerHost: nil,
      isPrivate: true,
      torrentFileBytes: 0,
      metainfoBase64: ""
    )

    // Duplicate IDs.
    #expect(throws: QBittorrentBackend.FileMappingError.invalidDaemonFileIDs) {
      _ = try QBittorrentBackend.mapParsedUnwantedFileIDs(
        metadata: meta,
        unwantedIndices: [1],
        daemonFiles: [
          QBittorrentFileDTO(
            index: 5, name: "EdgePack/empty.txt", size: 0, progress: 0, priority: 1),
          QBittorrentFileDTO(
            index: 5, name: "EdgePack/data.bin", size: 10, progress: 0, priority: 1),
        ]
      )
    }

    // Negative ID.
    #expect(throws: QBittorrentBackend.FileMappingError.invalidDaemonFileIDs) {
      _ = try QBittorrentBackend.mapParsedUnwantedFileIDs(
        metadata: meta,
        unwantedIndices: [1],
        daemonFiles: [
          QBittorrentFileDTO(
            index: -1, name: "EdgePack/empty.txt", size: 0, progress: 0, priority: 1),
          QBittorrentFileDTO(
            index: 1, name: "EdgePack/data.bin", size: 10, progress: 0, priority: 1),
        ]
      )
    }

    // Negative daemon size must not match 0-byte file.
    #expect(throws: QBittorrentBackend.FileMappingError.ambiguousFileMapping("empty.txt")) {
      _ = try QBittorrentBackend.mapParsedUnwantedFileIDs(
        metadata: meta,
        unwantedIndices: [0],
        daemonFiles: [
          QBittorrentFileDTO(
            index: 0, name: "EdgePack/empty.txt", size: -1, progress: 0, priority: 1),
          QBittorrentFileDTO(
            index: 1, name: "EdgePack/data.bin", size: 10, progress: 0, priority: 1),
        ]
      )
    }

    // Legacy nil index falls back to sorted offset.
    let nilIDs = try QBittorrentBackend.mapParsedUnwantedFileIDs(
      metadata: meta,
      unwantedIndices: [1],
      daemonFiles: [
        QBittorrentFileDTO(
          index: nil, name: "EdgePack/empty.txt", size: 0, progress: 0, priority: 1),
        QBittorrentFileDTO(
          index: nil, name: "EdgePack/data.bin", size: 10, progress: 0, priority: 1),
      ]
    )
    #expect(nilIDs == [1])
  }

  @Test("Fallback matcher handles reordered daemon entries with non-contiguous IDs")
  func fallbackHandlesReorderedDaemonEntries() throws {
    let meta = TorrentFileMetadata(
      sourceURL: nil,
      name: "PaddedPack",
      totalSize: 40_960,
      fileCount: 4,
      files: [
        TorrentParsedFile(index: 0, pathComponents: ["A.bin"], length: 8_192),
        TorrentParsedFile(
          index: 1,
          pathComponents: [".pad", "8192"],
          length: 8_192,
          isPadding: true
        ),
        TorrentParsedFile(index: 2, pathComponents: ["B.bin"], length: 16_384),
        TorrentParsedFile(index: 3, pathComponents: ["C.bin"], length: 16_384),
      ],
      announceURL: nil,
      trackerHost: nil,
      isPrivate: true,
      torrentFileBytes: 0,
      metainfoBase64: ""
    )
    let reordered = [
      QBittorrentFileDTO(
        index: 30, name: "PaddedPack/C.bin", size: 16_384, progress: 0, priority: 1),
      QBittorrentFileDTO(
        index: 10, name: "PaddedPack/A.bin", size: 8_192, progress: 0, priority: 1),
      QBittorrentFileDTO(
        index: 20, name: "PaddedPack/B.bin", size: 16_384, progress: 0, priority: 1),
    ]
    let mapped = try QBittorrentBackend.mapParsedUnwantedFileIDs(
      metadata: meta,
      unwantedIndices: [2],
      daemonFiles: reordered
    )
    #expect(mapped == [20])
  }

  @Test("Out-of-range index fails before upload; unparseable metainfo and HTTP 409 keep stopped")
  func preUploadValidationUnparseableAndFilePrio409() async throws {
    let torrentBase64 = makeIssue313PaddedTorrentData().base64EncodedString()

    // 1. Out-of-range unwanted index fails before /torrents/add.
    let oobRecorder = Issue313RecordedRequests()
    let oobBackend = makeIssue313Backend(recorder: oobRecorder) { url in
      (
        Data(makeIssue313StandardQBitFilesJSON().utf8),
        try makeIssue313HTTPResponse(url: url, statusCode: 200)
      )
    }
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await oobBackend.addTorrent(
        metainfoBase64: torrentBase64,
        downloadDir: nil,
        paused: false,
        labels: [],
        filesUnwanted: [99]
      )
    }
    #expect(oobRecorder.count(pathSuffix: "/torrents/add") == 0)

    // 2. Unparseable metainfo with non-empty filesUnwanted uploads stopped and fails closed.
    let badMetaRecorder = Issue313RecordedRequests()
    let badMetaBackend = makeIssue313Backend(recorder: badMetaRecorder) { url in
      (
        Data(makeIssue313StandardQBitFilesJSON().utf8),
        try makeIssue313HTTPResponse(url: url, statusCode: 200)
      )
    }
    await #expect {
      _ = try await badMetaBackend.addTorrent(
        metainfoBase64: Data("not-bencode".utf8).base64EncodedString(),
        downloadDir: nil,
        paused: false,
        labels: [],
        filesUnwanted: [0]
      )
    } throws: { error in
      if case TransmissionRPCError.addedTorrentFileSelectionFailed = error { return true }
      return false
    }
    let addReq = try #require(badMetaRecorder.first(pathSuffix: "/torrents/add"))
    #expect(addReq.body.contains("name=\"stopped\"\r\n\r\ntrue"))
    #expect(badMetaRecorder.count(pathSuffix: "/torrents/filePrio") == 0)
    #expect(badMetaRecorder.count(pathSuffix: "/torrents/start") == 0)

    // 3. HTTP 409 from torrents/filePrio keeps torrent stopped and skips torrents/start.
    let prio409Recorder = Issue313RecordedRequests()
    let prio409Transport = Issue313MockTransport(recorder: prio409Recorder) { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/files") {
        return (
          Data(makeIssue313StandardQBitFilesJSON().utf8),
          try makeIssue313HTTPResponse(url: url, statusCode: 200)
        )
      }
      if url.path.hasSuffix("/torrents/filePrio") {
        return (
          Data("File ID is not valid".utf8),
          try makeIssue313HTTPResponse(url: url, statusCode: 409)
        )
      }
      return (Data("Ok.".utf8), try makeIssue313HTTPResponse(url: url, statusCode: 200))
    }
    let prio409Backend = QBittorrentBackend(
      profile: makeIssue313Profile(),
      transport: prio409Transport
    )
    await #expect {
      _ = try await prio409Backend.addTorrent(
        metainfoBase64: torrentBase64,
        downloadDir: nil,
        paused: false,
        labels: [],
        filesUnwanted: [2]
      )
    } throws: { error in
      guard case TransmissionRPCError.addedTorrentFileSelectionFailed(_, let detail) = error else {
        return false
      }
      return detail.contains("409")
    }
    #expect(prio409Recorder.count(pathSuffix: "/torrents/filePrio") == 1)
    #expect(prio409Recorder.count(pathSuffix: "/torrents/start") == 0)
  }
}
