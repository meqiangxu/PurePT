import AppKit
import CryptoKit
import Darwin
import Foundation
import SafariServices

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

private final class LockedResponseBox: @unchecked Sendable {
  private let lock = NSLock()
  private var data: Data?
  private var statusCode: Int = 0
  private var sessionId: String?

  func set(data: Data?, statusCode: Int, sessionId: String?) {
    lock.lock()
    self.data = data
    self.statusCode = statusCode
    self.sessionId = sessionId
    lock.unlock()
  }

  func snapshot() -> (data: Data?, statusCode: Int, sessionId: String?) {
    lock.lock()
    defer { lock.unlock() }
    return (data, statusCode, sessionId)
  }
}

/// Safari Web Extension native bridge matching the Chrome Native Messaging protocol.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
  private static let maxTorrentBytes = 16 * 1024 * 1024
  private static let maxBencodeDepth = 64
  private static let maxTargetUrlLength = 16384
  private static let maxCachedSessionIds = 32
  private static let defaultRpcUrl = "http://127.0.0.1:9091/transmission/rpc"

  private let sessionLock = NSLock()
  private var sessionIdCache: [String: String] = [:]
  private let noRedirectDelegate = NoRedirectSessionDelegate()

  var rpcEndpoint: URL?
  var stagingBaseDirectory: URL?
  var stagingMaxAgeSeconds: TimeInterval = 3600
  var requestTimeoutSeconds: TimeInterval = 2.0
  var openURLHandler: (URL) -> Bool = { url in
    NSWorkspace.shared.open(url)
  }
  var applicationURLResolver: (String) -> URL? = { bundleIdentifier in
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
  }
  var workspaceOpenFileHandler: ([URL], URL, NSWorkspace.OpenConfiguration) -> Void = {
    urls, appURL, config in
    NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config)
  }
  var openFileHandler: ((URL) -> Bool)?

  func beginRequest(with context: NSExtensionContext) {
    let item = context.inputItems.first as? NSExtensionItem
    let rawPayload = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]

    let responsePayload = handleRequest(rawPayload)
    let responseItem = NSExtensionItem()
    responseItem.userInfo = [SFExtensionMessageKey: responsePayload]
    context.completeRequest(returningItems: [responseItem], completionHandler: nil)
  }

  func handleRequest(_ request: [String: Any]) -> [String: Any] {
    guard let action = request["action"] as? String else {
      return ["ok": false, "errorCode": "missing_action", "message": "Missing action"]
    }

    switch action {
    case "ping":
      return [
        "ok": true,
        "protocolVersion": 1,
        "appInstalled": isPurePTInstalled(),
      ]
    case "open_purept_url":
      return handleOpenPurePTUrl(request)
    case "handoff_torrent":
      return handleHandoffTorrent(request)
    case "check_duplicates":
      return handleCheckDuplicates(request)
    default:
      return ["ok": false, "errorCode": "unsupported_action", "message": "Unsupported action"]
    }
  }

  private func isPurePTInstalled() -> Bool {
    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.purept.app") != nil {
      return true
    }
    return FileManager.default.fileExists(atPath: "/Applications/PurePT.app")
  }

  private func handleOpenPurePTUrl(_ request: [String: Any]) -> [String: Any] {
    guard let rawUrl = request["url"] as? String,
      let validUrl = validatePurePTUrl(rawUrl)
    else {
      return ["ok": false, "errorCode": "invalid_url", "message": "Invalid purept:// URL"]
    }
    let opened = openURLHandler(validUrl)
    return opened
      ? ["ok": true]
      : ["ok": false, "errorCode": "open_failed", "message": "Failed to open PurePT URL"]
  }

  func validatePurePTUrl(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || containsRawOrEncodedControlChars(trimmed) {
      return nil
    }
    guard let components = URLComponents(string: trimmed),
      components.scheme?.lowercased() == "purept",
      components.user == nil,
      components.password == nil,
      components.port == nil
    else {
      return nil
    }

    let action: String
    if let host = components.host?.lowercased(), !host.isEmpty {
      action = host
    } else {
      let trimmedPath = components.path
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        .lowercased()
      action = trimmedPath.split(separator: "/").first.map(String.init) ?? ""
    }
    if action.isEmpty || action == "open" || action == "create" || action == "create-torrent" {
      return components.url
    }
    guard action == "add" else {
      return nil
    }

    let items = components.queryItems ?? []
    let target = items.first {
      let name = $0.name.lowercased()
      return name == "url" || name == "uri" || name == "magnet"
    }?.value

    guard let targetUrl = target,
      !targetUrl.isEmpty,
      targetUrl.count <= Self.maxTargetUrlLength,
      !containsControlChars(targetUrl)
    else {
      return nil
    }

    let lower = targetUrl.lowercased()
    if lower.hasPrefix("magnet:?") {
      // Valid magnet target
    } else if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
      guard let targetComponents = URLComponents(string: targetUrl),
        let scheme = targetComponents.scheme?.lowercased(),
        scheme == "http" || scheme == "https",
        let host = targetComponents.host,
        !host.isEmpty
      else {
        return nil
      }
    } else {
      return nil
    }

    for item in items {
      let name = item.name.lowercased()
      if name == "dir" || name == "download-dir" || name == "downloaddir" {
        if let dirValue = item.value, !dirValue.isEmpty {
          if containsControlChars(dirValue) || !dirValue.hasPrefix("/") {
            return nil
          }
          let segments = dirValue.split(separator: "/", omittingEmptySubsequences: false)
          if segments.contains("..") {
            return nil
          }
        }
      } else if name == "labels" || name == "label" {
        if let labelValue = item.value, containsControlChars(labelValue) {
          return nil
        }
      }
    }

    return components.url
  }

  private func handleHandoffTorrent(_ request: [String: Any]) -> [String: Any] {
    guard let b64 = request["metainfoBase64"] as? String,
      let rawData = Data(base64Encoded: b64)
    else {
      return ["ok": false, "errorCode": "invalid_payload", "message": "Invalid base64 torrent"]
    }
    guard let infoHash = validateAndHashTorrent(rawData) else {
      return ["ok": false, "errorCode": "invalid_torrent", "message": "Invalid .torrent bencode"]
    }

    let prefix = "\(UUID().uuidString.prefix(8))-"
    let maxNameBytes = min(
      Self.maxFilenameUtf8Bytes,
      Self.maxStagedFilenameUtf8Bytes - prefix.utf8.count
    )
    let maxNameUtf16 = Self.maxStagedFilenameUtf16 - prefix.utf16.count
    let filename = sanitizeFilename(
      request["filename"] as? String,
      maxBytes: maxNameBytes,
      maxUtf16: maxNameUtf16
    )
    do {
      let staging = try ensureStagingDirectory()
      let target = staging.appendingPathComponent("\(prefix)\(filename)")
      try writePrivateFileAtomically(rawData, to: target)
      guard openTorrentInPurePT(target) else {
        try? FileManager.default.removeItem(at: target)
        return [
          "ok": false,
          "errorCode": "open_failed",
          "message": "Failed to open .torrent in PurePT",
        ]
      }
      return ["ok": true, "infoHash": infoHash]
    } catch {
      return ["ok": false, "errorCode": "handoff_failed", "message": "Failed to stage .torrent"]
    }
  }

  private func openTorrentInPurePT(_ target: URL) -> Bool {
    if let openFileHandler {
      return openFileHandler(target)
    }
    guard let appUrl = applicationURLResolver("com.purept.app") else {
      return false
    }
    let config = NSWorkspace.OpenConfiguration()
    workspaceOpenFileHandler([target], appUrl, config)
    return true
  }

  private func writePrivateFileAtomically(_ data: Data, to target: URL) throws {
    let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    var writeFailed = false
    defer {
      close(fd)
      if writeFailed {
        _ = unlink(target.path)
      }
    }

    try data.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else {
        return
      }
      var remaining = rawBuffer.count
      var offset = 0
      while remaining > 0 {
        let written = Darwin.write(fd, baseAddress.advanced(by: offset), remaining)
        if written < 0 {
          if errno == EINTR {
            continue
          }
          writeFailed = true
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        offset += written
        remaining -= written
      }
    }
  }

  func ensureStagingDirectory() throws -> URL {
    let baseDir = stagingBaseDirectory ?? FileManager.default.temporaryDirectory
    let dir = baseDir.appendingPathComponent("purept-companion-\(getuid())", isDirectory: true)

    var st = stat()
    if lstat(dir.path, &st) == 0 {
      guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
      }
      if chmod(dir.path, 0o700) != 0 {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    } else {
      try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
    }

    pruneStaleTorrents(in: dir)
    return dir
  }

  private func pruneStaleTorrents(in dir: URL) {
    let cutoff = Date().addingTimeInterval(-stagingMaxAgeSeconds)
    let keys: [URLResourceKey] = [.isSymbolicLinkKey, .contentModificationDateKey]
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: dir,
        includingPropertiesForKeys: keys,
        options: []
      )
    else {
      return
    }
    for item in entries {
      guard item.pathExtension.lowercased() == "torrent" else {
        continue
      }
      let values = try? item.resourceValues(forKeys: Set(keys))
      if values?.isSymbolicLink == true {
        continue
      }
      if let mtime = values?.contentModificationDate, mtime < cutoff {
        try? FileManager.default.removeItem(at: item)
      }
    }
  }

  static let maxFilenameUtf8Bytes = 200
  static let maxStagedFilenameUtf8Bytes = 255
  static let maxStagedFilenameUtf16 = 255
  static let maxFilenameNfdUtf16 = maxStagedFilenameUtf16 - 9
  private static let torrentSuffix = ".torrent"

  private func truncateFilenameStem(_ text: String, maxBytes: Int, maxUtf16: Int) -> String {
    guard maxBytes > 0, maxUtf16 > 0 else {
      return ""
    }
    var usedBytes = 0
    var usedUtf16 = 0
    var endIndex = text.unicodeScalars.startIndex
    for scalar in text.unicodeScalars {
      let scalarBytes = scalar.utf8.count
      let scalarUtf16 = String(scalar).decomposedStringWithCanonicalMapping.utf16.count
      if usedBytes + scalarBytes > maxBytes || usedUtf16 + scalarUtf16 > maxUtf16 {
        break
      }
      usedBytes += scalarBytes
      usedUtf16 += scalarUtf16
      endIndex = text.unicodeScalars.index(after: endIndex)
    }
    return String(text.unicodeScalars[..<endIndex])
  }

  func sanitizeFilename(
    _ raw: String?,
    maxBytes: Int = maxFilenameUtf8Bytes,
    maxUtf16: Int = maxFilenameNfdUtf16
  ) -> String {
    let withoutControls = String(
      (raw ?? "").unicodeScalars.filter { scalar in
        scalar.value >= 0x20 && scalar.value != 0x7f
      }
    )
    var name =
      withoutControls
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: "\\.{2,}", with: ".", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty || name == "." || name == ".." {
      name = "download\(Self.torrentSuffix)"
    }
    if !name.lowercased().hasSuffix(Self.torrentSuffix) {
      name += Self.torrentSuffix
    }
    let effectiveMaxBytes = max(Self.torrentSuffix.utf8.count, maxBytes)
    let effectiveMaxUtf16 = max(Self.torrentSuffix.utf16.count, maxUtf16)
    let nfdUtf16Count = name.decomposedStringWithCanonicalMapping.utf16.count
    if name.utf8.count > effectiveMaxBytes || nfdUtf16Count > effectiveMaxUtf16 {
      let stem = String(name.unicodeScalars.dropLast(Self.torrentSuffix.count))
      let maxStemBytes = effectiveMaxBytes - Self.torrentSuffix.utf8.count
      let maxStemUtf16 = effectiveMaxUtf16 - Self.torrentSuffix.utf16.count
      name =
        truncateFilenameStem(stem, maxBytes: maxStemBytes, maxUtf16: maxStemUtf16)
        + Self.torrentSuffix
    }
    return name
  }

  private func containsControlChars(_ text: String) -> Bool {
    return text.unicodeScalars.contains { scalar in
      scalar.value == 0 || CharacterSet.controlCharacters.contains(scalar)
    }
  }

  private func containsRawOrEncodedControlChars(_ text: String) -> Bool {
    if containsControlChars(text) {
      return true
    }
    let bytes = Array(text.utf8)
    var decodedBytes: [UInt8] = []
    decodedBytes.reserveCapacity(bytes.count)
    var index = 0
    while index < bytes.count {
      if bytes[index] == 0x25,
        index + 2 < bytes.count,
        let high = hexNibble(bytes[index + 1]),
        let low = hexNibble(bytes[index + 2])
      {
        decodedBytes.append((high << 4) | low)
        index += 3
        continue
      }
      decodedBytes.append(bytes[index])
      index += 1
    }
    return containsControlChars(String(decoding: decodedBytes, as: UTF8.self))
  }

  private func hexNibble(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39:
      return byte - 0x30
    case 0x41...0x46:
      return byte - 0x41 + 10
    case 0x61...0x66:
      return byte - 0x61 + 10
    default:
      return nil
    }
  }

  private func hasHtmlOrXmlPreamble(_ data: Data) -> Bool {
    let prefix = data.prefix(64)
    guard let text = String(data: prefix, encoding: .utf8) ?? String(data: prefix, encoding: .ascii)
    else {
      return false
    }
    let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return lower.hasPrefix("<!doctype") || lower.hasPrefix("<html") || lower.hasPrefix("<?xml")
  }

  func validateAndHashTorrent(_ data: Data) -> String? {
    if data.isEmpty || data.count > Self.maxTorrentBytes || hasHtmlOrXmlPreamble(data) {
      return nil
    }
    guard data.first == 0x64 else {
      return nil
    }
    var offset = 0
    var infoRange: Range<Int>?

    func readBytes() -> Data? {
      guard offset < data.count,
        let colon = data[offset...].firstIndex(of: 0x3a),
        colon > offset
      else {
        return nil
      }
      let lenSlice = data[offset..<colon]
      for byte in lenSlice where byte < 0x30 || byte > 0x39 {
        return nil
      }
      if lenSlice.count > 1 && lenSlice.first == 0x30 {
        return nil
      }
      guard let lenStr = String(data: lenSlice, encoding: .ascii),
        let len = Int(lenStr),
        len >= 0
      else {
        return nil
      }
      let start = colon + 1
      let (end, overflow) = start.addingReportingOverflow(len)
      guard !overflow && end <= data.count else {
        return nil
      }
      offset = end
      return data[start..<end]
    }

    func validateInteger() -> Bool {
      offset += 1
      guard offset < data.count,
        let end = data[offset...].firstIndex(of: 0x65),
        end > offset
      else {
        return false
      }
      var numStart = offset
      if data[numStart] == 0x2d {
        numStart += 1
        guard numStart < end else {
          return false
        }
        if data[numStart] == 0x30 {
          return false
        }
      } else if end - numStart > 1 && data[numStart] == 0x30 {
        return false
      }
      for byte in data[numStart..<end] where byte < 0x30 || byte > 0x39 {
        return false
      }
      offset = end + 1
      return true
    }

    func decode(depth: Int) -> Bool {
      if depth > Self.maxBencodeDepth || offset >= data.count {
        return false
      }
      let marker = data[offset]
      if marker == 0x69 {
        return validateInteger()
      }
      if marker == 0x6c {
        offset += 1
        while offset < data.count && data[offset] != 0x65 {
          if !decode(depth: depth + 1) { return false }
        }
        guard offset < data.count && data[offset] == 0x65 else { return false }
        offset += 1
        return true
      }
      if marker == 0x64 {
        offset += 1
        while offset < data.count && data[offset] != 0x65 {
          guard let keyData = readBytes() else { return false }
          let valStart = offset
          if !decode(depth: depth + 1) { return false }
          let valEnd = offset
          if depth == 0 && keyData == Data("info".utf8) {
            guard valEnd > valStart && data[valStart] == 0x64 else {
              return false
            }
            infoRange = valStart..<valEnd
          }
        }
        guard offset < data.count && data[offset] == 0x65 else { return false }
        offset += 1
        return true
      }
      if marker >= 0x30 && marker <= 0x39 {
        return readBytes() != nil
      }
      return false
    }

    guard decode(depth: 0), offset == data.count, let range = infoRange else {
      return nil
    }
    let digest = Insecure.SHA1.hash(data: data[range])
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  private func cachedSessionId(for endpointKey: String) -> String? {
    sessionLock.lock()
    defer { sessionLock.unlock() }
    return sessionIdCache[endpointKey]
  }

  private func setCachedSessionId(_ sessionId: String, for endpointKey: String) {
    sessionLock.lock()
    if sessionIdCache.count >= Self.maxCachedSessionIds && sessionIdCache[endpointKey] == nil {
      sessionIdCache.removeAll()
    }
    sessionIdCache[endpointKey] = sessionId
    sessionLock.unlock()
  }

  private func filterValidHashes(_ rawHashes: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for raw in rawHashes {
      let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard normalized.count == 40,
        normalized.unicodeScalars.allSatisfy({
          ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x61 && $0.value <= 0x66)
        }),
        seen.insert(normalized).inserted
      else {
        continue
      }
      result.append(normalized)
      if result.count >= 200 {
        break
      }
    }
    return result
  }

  private func handleCheckDuplicates(_ request: [String: Any]) -> [String: Any] {
    guard let hashes = request["hashes"] as? [String], !hashes.isEmpty else {
      return ["ok": true, "matches": [:]]
    }
    let validHashes = filterValidHashes(hashes)
    if validHashes.isEmpty {
      return ["ok": true, "matches": [:]]
    }
    let wanted = Set(validHashes)
    guard let endpoint = rpcEndpoint ?? URL(string: Self.defaultRpcUrl) else {
      return ["ok": false, "errorCode": "invalid_config", "matches": [:]]
    }
    let endpointKey = endpoint.absoluteString

    let bodyDict: [String: Any] = [
      "method": "torrent-get",
      "arguments": [
        "ids": validHashes,
        "fields": ["hashString", "status", "percentDone"],
      ],
    ]
    guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyDict) else {
      return ["ok": false, "errorCode": "encode_error", "matches": [:]]
    }

    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    let session = URLSession(
      configuration: config, delegate: noRedirectDelegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    var currentSessionId = cachedSessionId(for: endpointKey)
    for attempt in 0..<2 {
      var req = URLRequest(url: endpoint, timeoutInterval: requestTimeoutSeconds)
      req.httpMethod = "POST"
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      if let sid = currentSessionId {
        req.setValue(sid, forHTTPHeaderField: "X-Transmission-Session-Id")
      }
      req.httpBody = bodyData

      let box = LockedResponseBox()
      let semaphore = DispatchSemaphore(value: 0)
      let task = session.dataTask(with: req) { data, response, _ in
        let http = response as? HTTPURLResponse
        box.set(
          data: data,
          statusCode: http?.statusCode ?? 0,
          sessionId: http?.value(forHTTPHeaderField: "X-Transmission-Session-Id")
        )
        semaphore.signal()
      }
      task.resume()

      let waitResult = semaphore.wait(timeout: .now() + requestTimeoutSeconds + 0.5)
      if waitResult == .timedOut {
        task.cancel()
        return ["ok": false, "errorCode": "daemon_unreachable", "matches": [:]]
      }

      let snapshot = box.snapshot()
      if snapshot.statusCode == 409, attempt == 0, let sid = snapshot.sessionId, !sid.isEmpty {
        currentSessionId = sid
        setCachedSessionId(sid, for: endpointKey)
        continue
      }
      guard snapshot.statusCode == 200,
        let data = snapshot.data,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let args = json["arguments"] as? [String: Any],
        let torrents = args["torrents"] as? [[String: Any]]
      else {
        return ["ok": false, "errorCode": "daemon_unreachable", "matches": [:]]
      }
      var matches: [String: Any] = [:]
      for item in torrents {
        guard let hash = (item["hashString"] as? String)?.lowercased(),
          wanted.contains(hash)
        else { continue }
        matches[hash] = [
          "status": item["status"] ?? 0,
          "percentDone": item["percentDone"] ?? 0,
        ]
      }
      return ["ok": true, "matches": matches]
    }

    return ["ok": false, "errorCode": "daemon_unreachable", "matches": [:]]
  }
}
