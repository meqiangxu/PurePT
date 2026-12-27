import CryptoKit
import Darwin
import Foundation

private func fail(_ message: String, line: UInt = #line) -> Never {
  fputs("FAIL (line \(line)): \(message)\n", stderr)
  exit(1)
}

private func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
  if !condition {
    fail(message, line: line)
  }
}

private func sha1Hex(_ data: Data) -> String {
  Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class LoopbackHTTPServer: @unchecked Sendable {
  private let listenFd: Int32
  let port: UInt16
  private let queue = DispatchQueue(label: "test.loopback.http")
  private let lock = NSLock()
  private var stopped = false
  private(set) var requestCount = 0
  private(set) var receivedSessionIds: [String?] = []
  private(set) var receivedBodies: [[String: Any]] = []
  private let handler: @Sendable (Int, String?, [String: Any]?) -> (Int, [String: String], Data)

  init(
    handler: @escaping @Sendable (Int, String?, [String: Any]?) -> (Int, [String: String], Data)
  ) throws {
    self.handler = handler
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindResult = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindResult == 0 else {
      close(fd)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    var boundAddr = sockaddr_in()
    var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        getsockname(fd, sa, &addrLen)
      }
    }
    guard nameResult == 0, listen(fd, 8) == 0 else {
      close(fd)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    self.listenFd = fd
    self.port = UInt16(bigEndian: boundAddr.sin_port)
    startAcceptLoop()
  }

  private func startAcceptLoop() {
    let fd = listenFd
    queue.async { [weak self] in
      while let self = self {
        self.lock.lock()
        let isStopped = self.stopped
        self.lock.unlock()
        if isStopped {
          break
        }
        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.accept(fd, sa, &clientLen)
          }
        }
        if clientFd < 0 {
          if errno == EINTR {
            continue
          }
          break
        }
        self.handleClient(clientFd)
      }
    }
  }

  private func handleClient(_ clientFd: Int32) {
    defer { close(clientFd) }
    var buffer = [UInt8](repeating: 0, count: 65536)
    var raw = Data()
    while true {
      let n = Darwin.read(clientFd, &buffer, buffer.count)
      if n <= 0 {
        break
      }
      raw.append(buffer, count: n)
      if let sepRange = raw.range(of: Data("\r\n\r\n".utf8)) {
        let headerData = raw[..<sepRange.lowerBound]
        let headerStr = String(data: headerData, encoding: .utf8) ?? ""
        let contentLength = Self.parseContentLength(headerStr)
        let bodyStart = sepRange.upperBound
        if raw.count - bodyStart >= contentLength {
          break
        }
      }
    }

    guard let sepRange = raw.range(of: Data("\r\n\r\n".utf8)) else {
      return
    }
    let headerStr = String(data: raw[..<sepRange.lowerBound], encoding: .utf8) ?? ""
    let bodyData = raw[sepRange.upperBound...]
    let sid = Self.parseHeader("X-Transmission-Session-Id", in: headerStr)
    let jsonBody = (try? JSONSerialization.jsonObject(with: Data(bodyData))) as? [String: Any]

    lock.lock()
    requestCount += 1
    let idx = requestCount
    receivedSessionIds.append(sid)
    if let jsonBody = jsonBody {
      receivedBodies.append(jsonBody)
    }
    lock.unlock()

    let (status, extraHeaders, respBody) = handler(idx, sid, jsonBody)
    var headerLines = ["HTTP/1.1 \(status) OK"]
    headerLines.append("Content-Length: \(respBody.count)")
    headerLines.append("Connection: close")
    for (k, v) in extraHeaders {
      headerLines.append("\(k): \(v)")
    }
    let responseHeader = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
    var outData = Data(responseHeader.utf8)
    outData.append(respBody)
    outData.withUnsafeBytes { ptr in
      guard let base = ptr.baseAddress else { return }
      var written = 0
      while written < ptr.count {
        let n = Darwin.write(clientFd, base.advanced(by: written), ptr.count - written)
        if n <= 0 { break }
        written += n
      }
    }
  }

  private static func parseContentLength(_ header: String) -> Int {
    if let val = parseHeader("Content-Length", in: header), let len = Int(val) {
      return max(0, len)
    }
    return 0
  }

  private static func parseHeader(_ name: String, in header: String) -> String? {
    let lowerName = name.lowercased()
    for line in header.split(separator: "\r\n") {
      if let colon = line.firstIndex(of: ":") {
        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        if key == lowerName {
          return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
      }
    }
    return nil
  }

  func stop() {
    lock.lock()
    stopped = true
    lock.unlock()
    close(listenFd)
  }
}

private func testBencodeValidation() {
  let handler = SafariWebExtensionHandler()

  let infoDict = Data("d4:name10:ubuntu.isoe".utf8)
  var validTorrent = Data("d8:announce17:http://a.test/ann4:info".utf8)
  validTorrent.append(infoDict)
  validTorrent.append(Data("e".utf8))
  expect(
    handler.validateAndHashTorrent(validTorrent) == sha1Hex(infoDict),
    "valid torrent should return exact infoHash"
  )

  let overflowTorrent = Data("d4:info9223372036854775807:ae".utf8)
  expect(
    handler.validateAndHashTorrent(overflowTorrent) == nil,
    "integer overflow length must be rejected"
  )

  let leadingZeroLen = Data("d4:info05:helloe".utf8)
  expect(
    handler.validateAndHashTorrent(leadingZeroLen) == nil,
    "leading zero string length must be rejected"
  )

  for badInt in ["ie", "i-0e", "i01e", "iabce"] {
    let payload = Data("d4:info\(badInt)e".utf8)
    expect(
      handler.validateAndHashTorrent(payload) == nil,
      "invalid bencode integer \(badInt) must be rejected"
    )
  }

  let nonDictInfo = Data("d4:infoi1ee".utf8)
  expect(
    handler.validateAndHashTorrent(nonDictInfo) == nil,
    "non-dict info value must be rejected"
  )

  let htmlPage = Data("  <!DOCTYPE html><html><body>Login</body></html>".utf8)
  expect(
    handler.validateAndHashTorrent(htmlPage) == nil,
    "HTML preamble must be rejected"
  )

  var deep = Data("d4:infod".utf8)
  for _ in 0..<70 {
    deep.append(Data("l".utf8))
  }
  for _ in 0..<70 {
    deep.append(Data("e".utf8))
  }
  deep.append(Data("ee".utf8))
  expect(
    handler.validateAndHashTorrent(deep) == nil,
    "bencode depth > 64 must be rejected"
  )
}

private func testPurePTUrlValidation() {
  let handler = SafariWebExtensionHandler()

  let validMagnet =
    "purept://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A0123456789abcdef0123456789abcdef01234567"
    + "&dir=%2FVolumes%2FMy%20Media%2FPT%20Movies&labels=4K%20Movies&paused=true"
  expect(handler.validatePurePTUrl(validMagnet) != nil, "valid magnet purept:// should pass")

  let validHttp = "purept://add?url=https%3A%2F%2Ftracker.example%2Fdl.torrent&dir=%2Ftmp%2Fdl"
  expect(handler.validatePurePTUrl(validHttp) != nil, "valid https purept:// should pass")

  expect(handler.validatePurePTUrl("purept://open") != nil, "purept://open should pass")
  expect(handler.validatePurePTUrl("purept://delete") == nil, "unknown action should fail")
  expect(
    handler.validatePurePTUrl("purept://add?url=https%3A%2F%2F") == nil,
    "empty HTTP host must be rejected"
  )
  expect(
    handler.validatePurePTUrl("purept://add?url=https%3A%2F%2Fa.test%2F1.torrent&dir=..%2Fetc")
      == nil,
    "relative dir with .. must be rejected"
  )
  expect(
    handler.validatePurePTUrl(
      "purept://add?url=https%3A%2F%2Fa.test%2F1.torrent&dir=%2Fdata%2F..%2Fetc"
    ) == nil,
    "dir traversal segment .. must be rejected"
  )
  expect(
    handler.validatePurePTUrl("purept://add?url=https%3A%2F%2Fa.test%2F1.torrent&labels=bad%0A")
      == nil,
    "control char in labels must be rejected"
  )

  let validPathAdd =
    "purept:///add?url=https%3A%2F%2Ftracker.example%2Fdl.torrent&dir=%2Ftmp%2Fdl"
  expect(handler.validatePurePTUrl(validPathAdd) != nil, "valid purept:///add should pass")
  expect(handler.validatePurePTUrl("purept:///open") != nil, "purept:///open should pass")
  expect(handler.validatePurePTUrl("purept:/open") != nil, "purept:/open should pass")

  let rejectedUrls = [
    "purept:///add?url=file:///etc/passwd&dir=../../etc",
    "purept:/add?url=javascript:alert(1)",
    "purept:add?url=file:///etc/passwd",
    "purept:///add/extra?url=file:///etc/passwd",
    "purept:///delete",
    "purept:/delete",
    "purept:///open;x",
    "purept:///%2Fadd?url=file:///etc/passwd",
    "purept://user:secret@add?url=https%3A%2F%2Fa.test%2F1.torrent",
    "purept://:9999/add?url=https%3A%2F%2Fa.test%2F1.torrent",
    "purept://open?x=%0A",
    "purept://?x=%00",
    "purept://open?x=%0A%FF",
    "purept://open?x=%C2%85",
    "purept://open?x=%C2%85%FF",
    "purept://open?x=%C2%9B%FF",
    "purept://add?url=https%3A%2F%2Fa.test%2F1.torrent&labels=a%C2%85%FFb",
    "purept:///open%7F",
  ]
  for bad in rejectedUrls {
    expect(handler.validatePurePTUrl(bad) == nil, "unsafe purept URL must be rejected: \(bad)")
  }

  expect(
    handler.validatePurePTUrl("purept://open?x=%C3%80") != nil,
    "valid multibyte UTF-8 %C3%80 should pass"
  )
  expect(
    handler.validatePurePTUrl(
      "purept://add?url=https%3A%2F%2Fa.test%2F1.torrent&labels=%E4%B8%AD"
    ) != nil,
    "valid multibyte UTF-8 label %E4%B8%AD should pass"
  )
}

private func testStagingAndHandoff() throws {
  let fm = FileManager.default
  let tempRoot = fm.temporaryDirectory.appendingPathComponent("purept-test-\(UUID().uuidString)")
  try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: tempRoot) }

  let handler = SafariWebExtensionHandler()
  handler.stagingBaseDirectory = tempRoot
  handler.stagingMaxAgeSeconds = 3600

  let stagingDir = try handler.ensureStagingDirectory()
  let dirAttrs = try fm.attributesOfItem(atPath: stagingDir.path)
  let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
  expect(dirPerms == 0o700, "staging dir must have 0700 permissions")

  let staleFile = stagingDir.appendingPathComponent("stale.torrent")
  let freshFile = stagingDir.appendingPathComponent("fresh.torrent")
  let symlinkFile = stagingDir.appendingPathComponent("link.torrent")
  try Data("old".utf8).write(to: staleFile)
  try Data("new".utf8).write(to: freshFile)
  try fm.createSymbolicLink(at: symlinkFile, withDestinationURL: freshFile)
  try fm.setAttributes(
    [.modificationDate: Date().addingTimeInterval(-7200)],
    ofItemAtPath: staleFile.path
  )

  var openedFile: URL?
  handler.openFileHandler = { url in
    openedFile = url
    return true
  }

  let infoDict = Data("d4:name9:test.filee".utf8)
  var torrentData = Data("d4:info".utf8)
  torrentData.append(infoDict)
  torrentData.append(Data("e".utf8))

  let res = handler.handleRequest([
    "action": "handoff_torrent",
    "metainfoBase64": torrentData.base64EncodedString(),
    "filename": "../evil/test.torrent",
  ])
  expect(res["ok"] as? Bool == true, "handoff_torrent should succeed")
  expect(res["infoHash"] as? String == sha1Hex(infoDict), "infoHash should match")
  guard let stagedTarget = openedFile else {
    fail("openFileHandler should be called")
  }
  let fileAttrs = try fm.attributesOfItem(atPath: stagedTarget.path)
  let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
  expect(filePerms == 0o600, "staged .torrent must have 0600 permissions")
  expect(!fm.fileExists(atPath: staleFile.path), "stale .torrent should be pruned")
  expect(fm.fileExists(atPath: freshFile.path), "fresh .torrent should be kept")
  expect(
    (try? fm.destinationOfSymbolicLink(atPath: symlinkFile.path)) != nil,
    "symlink should not be followed or removed as regular stale file"
  )
}

private func testHandoffFailsClosedWhenPurePTMissing() throws {
  let fm = FileManager.default
  let tempRoot = fm.temporaryDirectory.appendingPathComponent("purept-missing-\(UUID().uuidString)")
  try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: tempRoot) }

  let infoDict = Data("d4:name9:test.filee".utf8)
  var torrentData = Data("d4:info".utf8)
  torrentData.append(infoDict)
  torrentData.append(Data("e".utf8))
  let payload: [String: Any] = [
    "action": "handoff_torrent",
    "metainfoBase64": torrentData.base64EncodedString(),
    "filename": "test.torrent",
  ]

  let handler = SafariWebExtensionHandler()
  handler.stagingBaseDirectory = tempRoot
  handler.applicationURLResolver = { _ in nil }
  var openedWithApp: ([URL], URL)?
  handler.workspaceOpenFileHandler = { urls, appURL, _ in
    openedWithApp = (urls, appURL)
  }

  let missingRes = handler.handleRequest(payload)
  expect(missingRes["ok"] as? Bool == false, "missing PurePT.app must fail closed")
  expect(
    missingRes["errorCode"] as? String == "open_failed",
    "missing PurePT.app must return open_failed"
  )
  expect(openedWithApp == nil, "workspaceOpenFileHandler must not be called when app is missing")
  let stagingDir = try handler.ensureStagingDirectory()
  let leftover = try fm.contentsOfDirectory(atPath: stagingDir.path)
  expect(leftover.isEmpty, "staged .torrent must be removed when PurePT.app is missing")

  let expectedAppURL = URL(fileURLWithPath: "/Applications/PurePT.app")
  handler.applicationURLResolver = { bundleId in
    bundleId == "com.purept.app" ? expectedAppURL : nil
  }
  let okRes = handler.handleRequest(payload)
  expect(okRes["ok"] as? Bool == true, "present PurePT.app should succeed")
  expect(openedWithApp?.1 == expectedAppURL, "must open with resolved PurePT.app URL")
  expect(openedWithApp?.0.count == 1, "must pass staged .torrent URL")
}

private func testCheckDuplicates() throws {
  let targetHash = "0123456789abcdef0123456789abcdef01234567"
  let server = try LoopbackHTTPServer { idx, sid, _ in
    if idx == 1 {
      expect(sid == nil, "first request should have no cached session ID")
      return (
        409,
        ["X-Transmission-Session-Id": "sid-cached-123"],
        Data("409 Conflict".utf8)
      )
    }
    expect(sid == "sid-cached-123", "subsequent requests must send cached session ID")
    let payload: [String: Any] = [
      "result": "success",
      "arguments": [
        "torrents": [
          ["hashString": targetHash, "status": 6, "percentDone": 1.0]
        ]
      ],
    ]
    let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    return (200, ["Content-Type": "application/json"], data)
  }
  defer { server.stop() }

  let handler = SafariWebExtensionHandler()
  handler.rpcEndpoint = URL(string: "http://127.0.0.1:\(server.port)/transmission/rpc")

  let res1 = handler.handleRequest([
    "action": "check_duplicates",
    "hashes": [targetHash.uppercased(), "invalid-hash", targetHash],
  ])
  expect(res1["ok"] as? Bool == true, "first check_duplicates should succeed after 409")
  let matches1 = res1["matches"] as? [String: [String: Any]]
  expect(matches1?[targetHash] != nil, "first response should include matched hash")

  let res2 = handler.handleRequest([
    "action": "check_duplicates",
    "hashes": [targetHash],
  ])
  expect(res2["ok"] as? Bool == true, "second check_duplicates should reuse cached session ID")
  expect(server.requestCount == 3, "2nd call should not trigger another 409 (total 3 requests)")
  let firstArgs = server.receivedBodies.first?["arguments"] as? [String: Any]
  let ids = firstArgs?["ids"] as? [String]
  expect(ids == [targetHash], "torrent-get must include deduplicated valid ids")

  // Redirect refusal test
  let redirectServer = try LoopbackHTTPServer { _, _, _ in
    (302, ["Location": "http://127.0.0.1:\(server.port)/other"], Data())
  }
  defer { redirectServer.stop() }

  handler.rpcEndpoint = URL(string: "http://127.0.0.1:\(redirectServer.port)/transmission/rpc")
  let resRedirect = handler.handleRequest([
    "action": "check_duplicates",
    "hashes": [targetHash],
  ])
  expect(resRedirect["ok"] as? Bool == false, "302 redirect must be refused")

  // Timeout cancellation test
  let slowServer = try LoopbackHTTPServer { _, _, _ in
    Thread.sleep(forTimeInterval: 0.6)
    return (200, [:], Data())
  }
  defer { slowServer.stop() }

  handler.rpcEndpoint = URL(string: "http://127.0.0.1:\(slowServer.port)/transmission/rpc")
  handler.requestTimeoutSeconds = 0.1
  let resTimeout = handler.handleRequest([
    "action": "check_duplicates",
    "hashes": [targetHash],
  ])
  expect(resTimeout["ok"] as? Bool == false, "timed out request must fail cleanly")
}

private func testSanitizeFilenameAndHandoffLength() throws {
  let handler = SafariWebExtensionHandler()

  let cjk = handler.sanitizeFilename(String(repeating: "中", count: 90) + ".torrent")
  expect(cjk == String(repeating: "中", count: 64) + ".torrent", "CJK should cap at 64 chars")
  expect(cjk.utf8.count <= 200, "CJK filename must fit in 200 UTF-8 bytes")
  expect("deadbeef-\(cjk)".utf8.count <= 255, "staged CJK filename must fit in 255 UTF-8 bytes")

  let cjkOffset = handler.sanitizeFilename("a" + String(repeating: "中", count: 90) + ".torrent")
  expect(cjkOffset == "a" + String(repeating: "中", count: 63) + ".torrent", "CJK offset boundary")
  expect(cjkOffset.utf8.count == 198, "CJK offset byte length should be 198")

  let emojiExact = handler.sanitizeFilename(String(repeating: "😀", count: 50) + ".torrent")
  expect(emojiExact == String(repeating: "😀", count: 48) + ".torrent", "emoji exact cap")
  expect(emojiExact.utf8.count == 200, "emoji exact byte length should be 200")

  let emojiBoundary = handler.sanitizeFilename(
    "a" + String(repeating: "😀", count: 50) + ".torrent"
  )
  expect(
    emojiBoundary == "a" + String(repeating: "😀", count: 47) + ".torrent",
    "emoji 4-byte boundary must not split scalars"
  )
  expect(emojiBoundary.utf8.count == 197, "emoji boundary byte length should be 197")

  let asciiLong = handler.sanitizeFilename(String(repeating: "a", count: 300) + ".torrent")
  expect(asciiLong == String(repeating: "a", count: 192) + ".torrent", "ASCII should cap at 192")
  expect(asciiLong.utf8.count == 200, "ASCII byte length should be 200")

  expect(
    handler.sanitizeFilename(".\u{0000}.\u{001F}.\u{007F}") == "download.torrent",
    "control chars and collapsed dots must fall back"
  )
  expect(
    handler.sanitizeFilename("a...b\n\tc....torrent") == "a.bc.torrent",
    "multi-dot collapse and control stripping must align"
  )
  expect(
    handler.sanitizeFilename("../../etc/passwd") == "._._etc_passwd.torrent",
    "path traversal separators and dots must sanitize"
  )

  let fm = FileManager.default
  let tempRoot = fm.temporaryDirectory.appendingPathComponent("purept-name-\(UUID().uuidString)")
  try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: tempRoot) }

  handler.stagingBaseDirectory = tempRoot
  let infoDict = Data("d4:name9:test.filee".utf8)
  var torrentData = Data("d4:info".utf8)
  torrentData.append(infoDict)
  torrentData.append(Data("e".utf8))
  let b64 = torrentData.base64EncodedString()

  let nfdCases: [(String, Int, Int)] = [
    ("한", 95, 64),
    ("が", 95, 64),
    ("\u{01D8}", 96, 79),
    ("\u{03B0}", 96, 79),
    ("\u{1F82}", 64, 59),
    ("\u{1D160}", 48, 39),
  ]
  for (scalar, count, expectedCount) in nfdCases {
    let out = handler.sanitizeFilename(String(repeating: scalar, count: count) + ".torrent")
    expect(
      out == String(repeating: scalar, count: expectedCount) + ".torrent",
      "NFD-expanding filename must cap on scalar boundaries"
    )
    expect(out.utf8.count <= 200, "sanitized NFD-expanding name must be <= 200 NFC UTF-8 bytes")
    expect(
      "deadbeef-\(out)".decomposedStringWithCanonicalMapping.utf16.count <= 255,
      "staged NFD-expanding name must be <= 255 UTF-16 units"
    )
  }

  for rawName in [
    String(repeating: "中", count: 95) + ".torrent",
    "a" + String(repeating: "😀", count: 60) + ".torrent",
    String(repeating: "z", count: 300) + ".torrent",
    String(repeating: "한", count: 95) + ".torrent",
    String(repeating: "が", count: 95) + ".torrent",
    String(repeating: "\u{01D8}", count: 96) + ".torrent",
    String(repeating: "\u{03B0}", count: 96) + ".torrent",
    String(repeating: "\u{1F82}", count: 64) + ".torrent",
    String(repeating: "\u{1D160}", count: 48) + ".torrent",
  ] {
    let sanitized = handler.sanitizeFilename(rawName)
    expect(sanitized.utf8.count <= 200, "sanitized filename must be <= 200 NFC UTF-8 bytes")
    expect("deadbeef-\(sanitized)".utf8.count <= 255, "prefixed NFC name must be <= 255 bytes")
    var openedFile: URL?
    handler.openFileHandler = { url in
      openedFile = url
      return true
    }
    let res = handler.handleRequest([
      "action": "handoff_torrent",
      "metainfoBase64": b64,
      "filename": rawName,
    ])
    expect(res["ok"] as? Bool == true, "long filename handoff must succeed")
    guard let staged = openedFile else {
      fail("openFileHandler should be called for long filename")
    }
    expect(fm.fileExists(atPath: staged.path), "staged long-name file must exist")
    expect(staged.lastPathComponent.hasSuffix(".torrent"), "staged file must end with .torrent")
    expect(staged.lastPathComponent.utf16.count <= 255, "staged filename must be <= 255 UTF-16")
  }
}

@main
struct SafariWebExtensionHandlerTestsMain {
  static func main() throws {
    testBencodeValidation()
    testPurePTUrlValidation()
    try testStagingAndHandoff()
    try testSanitizeFilenameAndHandoffLength()
    try testHandoffFailsClosedWhenPurePTMissing()
    try testCheckDuplicates()
    print("SafariWebExtensionHandlerTests: all checks passed")
  }
}
