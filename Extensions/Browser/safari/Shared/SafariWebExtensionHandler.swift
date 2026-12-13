import AppKit
import CryptoKit
import Foundation
import SafariServices

/// Safari Web Extension native bridge matching the Chrome Native Messaging protocol.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
  private static let maxTorrentBytes = 16 * 1024 * 1024
  private static let maxBencodeDepth = 64
  private static let maxTargetUrlLength = 16384
  private static let defaultRpcUrl = "http://127.0.0.1:9091/transmission/rpc"

  func beginRequest(with context: NSExtensionContext) {
    let item = context.inputItems.first as? NSExtensionItem
    let rawPayload = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]

    let responsePayload = handleRequest(rawPayload)
    let responseItem = NSExtensionItem()
    responseItem.userInfo = [SFExtensionMessageKey: responsePayload]
    context.completeRequest(returningItems: [responseItem], completionHandler: nil)
  }

  private func handleRequest(_ request: [String: Any]) -> [String: Any] {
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
    let opened = NSWorkspace.shared.open(validUrl)
    return opened
      ? ["ok": true]
      : ["ok": false, "errorCode": "open_failed", "message": "Failed to open PurePT URL"]
  }

  private func validatePurePTUrl(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || containsControlChars(trimmed) {
      return nil
    }
    guard let components = URLComponents(string: trimmed),
      components.scheme?.lowercased() == "purept"
    else {
      return nil
    }

    let action = (components.host ?? "").lowercased()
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
    guard lower.hasPrefix("magnet:?") || lower.hasPrefix("http://") || lower.hasPrefix("https://")
    else {
      return nil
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

    let filename = sanitizeFilename(request["filename"] as? String)
    do {
      let staging = try ensureStagingDirectory()
      let target = staging.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(filename)")
      try rawData.write(to: target, options: .withoutOverwriting)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)

      if let appUrl = NSWorkspace.shared.urlForApplication(
        withBundleIdentifier: "com.purept.app"
      ) {
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([target], withApplicationAt: appUrl, configuration: config)
      } else {
        NSWorkspace.shared.open(target)
      }
      return ["ok": true, "infoHash": infoHash]
    } catch {
      return ["ok": false, "errorCode": "handoff_failed", "message": "Failed to stage .torrent"]
    }
  }

  private func ensureStagingDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-companion-\(getuid())", isDirectory: true)
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    return dir
  }

  private func sanitizeFilename(_ raw: String?) -> String {
    let base = (raw ?? "")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: "..", with: ".")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var name = base.isEmpty ? "download.torrent" : base
    if !name.lowercased().hasSuffix(".torrent") {
      name += ".torrent"
    }
    return name
  }

  private func containsControlChars(_ text: String) -> Bool {
    return text.unicodeScalars.contains { scalar in
      scalar.value < 0x20 || scalar.value == 0x7f
    }
  }

  private func validateAndHashTorrent(_ data: Data) -> String? {
    if data.isEmpty || data.count > Self.maxTorrentBytes || data.first != 0x64 {
      return nil
    }
    var offset = 0
    var infoRange: Range<Int>?

    func readBytes() -> Data? {
      guard let colon = data[offset...].firstIndex(of: 0x3a) else { return nil }
      guard let lenStr = String(data: data[offset..<colon], encoding: .ascii),
        let len = Int(lenStr),
        len >= 0
      else { return nil }
      let start = colon + 1
      let end = start + len
      guard end <= data.count else { return nil }
      offset = end
      return data[start..<end]
    }

    func decode(depth: Int) -> Bool {
      if depth > Self.maxBencodeDepth || offset >= data.count {
        return false
      }
      let marker = data[offset]
      if marker == 0x69 {
        offset += 1
        guard let end = data[offset...].firstIndex(of: 0x65) else { return false }
        offset = end + 1
        return true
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

  private func handleCheckDuplicates(_ request: [String: Any]) -> [String: Any] {
    guard let hashes = request["hashes"] as? [String], !hashes.isEmpty else {
      return ["ok": true, "matches": [:]]
    }
    let wanted = Set(hashes.prefix(200).map { $0.lowercased() })
    guard let endpoint = URL(string: Self.defaultRpcUrl) else {
      return ["ok": false, "errorCode": "invalid_config", "matches": [:]]
    }
    let bodyDict: [String: Any] = [
      "method": "torrent-get",
      "arguments": ["fields": ["hashString", "status", "percentDone"]],
    ]
    guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyDict) else {
      return ["ok": false, "errorCode": "encode_error", "matches": [:]]
    }

    final class ResponseBox: @unchecked Sendable {
      var data: Data?
      var statusCode: Int = 0
      var sessionId: String?
    }

    var currentSessionId: String?
    for attempt in 0..<2 {
      var req = URLRequest(url: endpoint, timeoutInterval: 2.0)
      req.httpMethod = "POST"
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      if let sid = currentSessionId {
        req.setValue(sid, forHTTPHeaderField: "X-Transmission-Session-Id")
      }
      req.httpBody = bodyData

      let box = ResponseBox()
      let semaphore = DispatchSemaphore(value: 0)
      URLSession.shared.dataTask(with: req) { data, response, _ in
        box.data = data
        if let http = response as? HTTPURLResponse {
          box.statusCode = http.statusCode
          box.sessionId = http.value(forHTTPHeaderField: "X-Transmission-Session-Id")
        }
        semaphore.signal()
      }.resume()
      _ = semaphore.wait(timeout: .now() + 2.5)

      if box.statusCode == 409, attempt == 0, let sid = box.sessionId {
        currentSessionId = sid
        continue
      }
      guard box.statusCode == 200,
        let data = box.data,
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
