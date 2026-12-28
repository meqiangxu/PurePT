import Foundation
import PurePTCore
import Security
import Testing

@testable import PurePT

private final class MockPushHTTPTransport: PushHTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []
  private var handler: @Sendable (URLRequest, Int) throws -> (Data, URLResponse)

  init(
    handler: @escaping @Sendable (URLRequest, Int) throws -> (Data, URLResponse) = {
      request, _ in
      let url = request.url ?? URL(string: "https://example.invalid") ?? URL(fileURLWithPath: "/")
      guard
        let response = HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: nil,
          headerFields: nil
        )
      else {
        throw URLError(.badServerResponse)
      }
      return (Data(#"{"code":200,"ok":true,"status":1}"#.utf8), response)
    }
  ) {
    self.handler = handler
  }

  func setHandler(
    _ newHandler: @escaping @Sendable (URLRequest, Int) throws -> (Data, URLResponse)
  ) {
    lock.lock()
    handler = newHandler
    lock.unlock()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let (index, currentHandler): (Int, @Sendable (URLRequest, Int) throws -> (Data, URLResponse)) =
      lock.withLock {
        let idx = recordedRequests.count
        recordedRequests.append(request)
        return (idx, handler)
      }
    return try currentHandler(request, index)
  }

  func requests() -> [URLRequest] {
    lock.withLock { recordedRequests }
  }
}

private final class MockPushRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var handler: @Sendable (URLRequest) throws -> (Data, URLResponse)
  var isCompletedPhase: Bool = false

  init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func setCompletedPhase(_ value: Bool) {
    lock.lock()
    isCompletedPhase = value
    lock.unlock()
  }

  func currentCompletedPhase() -> Bool {
    lock.withLock { isCompletedPhase }
  }

  func setHandler(_ newHandler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
    lock.lock()
    handler = newHandler
    lock.unlock()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let current = lock.withLock { handler }
    return try current(request)
  }
}

private final class MockKeychainBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storedData: [String: Data] = [:]
  private var simulateACL = false

  func setSimulateACL(_ value: Bool) {
    lock.lock()
    simulateACL = value
    lock.unlock()
  }

  func copyMatching(account: String) -> (OSStatus, Data?) {
    lock.withLock {
      guard let data = storedData[account] else { return (errSecItemNotFound, nil) }
      return (errSecSuccess, data)
    }
  }

  func update(account: String, data: Data?) -> OSStatus {
    lock.withLock {
      if simulateACL {
        return errSecAuthFailed
      }
      guard storedData[account] != nil, let newData = data else {
        return errSecItemNotFound
      }
      storedData[account] = newData
      return errSecSuccess
    }
  }

  func add(account: String, data: Data) -> OSStatus {
    lock.withLock {
      if storedData[account] != nil { return errSecDuplicateItem }
      storedData[account] = data
      return errSecSuccess
    }
  }

  func delete(account: String) -> OSStatus {
    lock.withLock {
      simulateACL = false
      if storedData.removeValue(forKey: account) == nil {
        return errSecItemNotFound
      }
      return errSecSuccess
    }
  }
}

@Suite("Outgoing Push & Webhook Engine Tests")
struct PushNotificationEngineTests {
  // MARK: - Helpers

  private static func makeHTTPResponse(url: URL, statusCode: Int) throws -> HTTPURLResponse {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: nil
      )
    else {
      throw PushDeliveryError.invalidResponse
    }
    return response
  }

  private static func makeSampleEvent(
    eventType: PushEventType = .downloadCompleted,
    severity: PushEventSeverity = .info,
    serverID: UUID = UUID(),
    serverName: String = "Home Seedbox",
    torrentHash: String = "hash-123",
    torrentName: String = "Ubuntu.24.04.ISO",
    trackerHost: String = "tracker.example.org",
    title: String = "Download Completed",
    subtitle: String = "Home Seedbox",
    body: String = "Ubuntu.24.04.ISO (4.2 GB)",
    timestamp: Date = Date(timeIntervalSince1970: 1_700_000_000)
  ) -> RedactedPushEvent {
    RedactedPushEvent(
      sanitizing: PushNotificationEvent(
        eventType: eventType,
        severity: severity,
        serverID: serverID,
        serverName: serverName,
        torrentHash: torrentHash,
        torrentName: torrentName,
        trackerHost: trackerHost,
        title: title,
        subtitle: subtitle,
        body: body,
        timestamp: timestamp
      )
    )
  }

  private static func makeTorrent(
    id: Int = 1,
    hashString: String = "abc123",
    name: String = "Linux.ISO",
    status: Int = 6,
    percentDone: Double = 1.0,
    totalSize: Int64 = 1_073_741_824,
    downloadedEver: Int64 = 1_073_741_824,
    uploadedEver: Int64 = 0,
    secondsSeeding: Int64 = 0,
    error: Int = 0,
    errorString: String = "",
    trackerHost: String = "tracker.example.org",
    trackerError: String = "",
    lastAnnounceSucceeded: Bool = true,
    hasAnnounced: Bool = true
  ) throws -> Torrent {
    let escapedName = name.replacingOccurrences(of: "\"", with: "\\\"")
    let escapedError = errorString.replacingOccurrences(of: "\"", with: "\\\"")
    let escapedTrackerErr = trackerError.replacingOccurrences(of: "\"", with: "\\\"")
    let json = """
      {
        "id": \(id),
        "hashString": "\(hashString)",
        "name": "\(escapedName)",
        "status": \(status),
        "percentDone": \(percentDone),
        "totalSize": \(totalSize),
        "sizeWhenDone": \(totalSize),
        "leftUntilDone": \(percentDone >= 1.0 ? 0 : totalSize),
        "downloadedEver": \(downloadedEver),
        "uploadedEver": \(uploadedEver),
        "secondsSeeding": \(secondsSeeding),
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": \(totalSize > 0 ? Double(uploadedEver) / Double(totalSize) : 0),
        "addedDate": 1700000000,
        "doneDate": \(percentDone >= 1.0 ? 1_700_000_100 : 0),
        "error": \(error),
        "errorString": "\(escapedError)",
        "isPrivate": true,
        "trackers": [{"id": 1, "announce": "https://\(trackerHost)/announce?passkey=secret999"}],
        "trackerStats": [{
          "id": 1,
          "announce": "https://\(trackerHost)/announce?passkey=secret999",
          "host": "\(trackerHost)",
          "hasAnnounced": \(hasAnnounced),
          "lastAnnounceSucceeded": \(lastAnnounceSucceeded),
          "lastAnnounceResult": "\(escapedTrackerErr)"
        }],
        "labels": []
      }
      """
    return try JSONDecoder().decode(Torrent.self, from: Data(json.utf8))
  }

  // MARK: - 1. Adapter Payload Encoding

  @Test("Bark adapter builds normalized /push JSON and validates response code")
  func testBarkAdapterAndValidation() async throws {
    let event = Self.makeSampleEvent()
    let config = PushChannelConfig(
      name: "My Bark",
      kind: .bark,
      barkSound: "bell",
      barkGroup: "Seedbox",
      barkLevel: .timeSensitive
    )
    let secrets = PushChannelSecrets(
      barkServerURL: "https://bark.example.com/push/",
      barkDeviceKey: "bark-dev-key"
    )

    let request = try PushAdapterBuilder.buildRequest(for: event, config: config, secrets: secrets)
    #expect(request.httpMethod == "POST")
    #expect(request.url?.absoluteString == "https://bark.example.com/push/")
    let bodyData = try #require(request.httpBody)
    let json = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
    #expect(json["device_key"] as? String == "bark-dev-key")
    #expect(json["title"] as? String == "Download Completed")
    #expect(json["subtitle"] as? String == "Home Seedbox")
    #expect(json["body"] as? String == "Ubuntu.24.04.ISO (4.2 GB)")
    #expect(json["group"] as? String == "Seedbox")
    #expect(json["sound"] as? String == "bell")
    #expect(json["level"] as? String == "timeSensitive")

    let url = try #require(request.url)
    let http200 = try Self.makeHTTPResponse(url: url, statusCode: 200)
    #expect(throws: PushDeliveryError.providerRejected("bad device key")) {
      try PushAdapterBuilder.validateResponse(
        data: Data(#"{"code":400,"message":"bad device key"}"#.utf8),
        response: http200,
        kind: .bark,
        secrets: secrets
      )
    }
  }

  @Test("Telegram adapter supports HTML and MarkdownV2 escaping and rejects ok=false")
  func testTelegramAdapterHTMLAndMarkdownV2() throws {
    let event = Self.makeSampleEvent(
      title: "Alert <1> & [test]",
      subtitle: "Server_A.org!",
      body: "a+b=c (100%)"
    )
    let secrets = PushChannelSecrets(
      telegramBotToken: "123456:ABC-DEF",
      telegramChatID: "-100999"
    )

    let htmlConfig = PushChannelConfig(
      name: "TG HTML",
      kind: .telegram,
      telegramParseMode: .html,
      telegramDisableNotification: true
    )
    let htmlReq = try PushAdapterBuilder.buildRequest(
      for: event,
      config: htmlConfig,
      secrets: secrets
    )
    #expect(htmlReq.url?.absoluteString == "https://api.telegram.org/bot123456:ABC-DEF/sendMessage")
    let htmlReqBodyData = try #require(htmlReq.httpBody)
    let htmlBody = try #require(
      try JSONSerialization.jsonObject(with: htmlReqBodyData) as? [String: Any]
    )
    #expect(htmlBody["chat_id"] as? String == "-100999")
    #expect(htmlBody["parse_mode"] as? String == "HTML")
    #expect(htmlBody["disable_notification"] as? Bool == true)
    let htmlText = try #require(htmlBody["text"] as? String)
    #expect(htmlText.contains("<b>Alert &lt;1&gt; &amp; [test]</b>"))

    let mdConfig = PushChannelConfig(
      name: "TG MD",
      kind: .telegram,
      telegramParseMode: .markdownV2,
      telegramDisableNotification: false
    )
    let mdReq = try PushAdapterBuilder.buildRequest(for: event, config: mdConfig, secrets: secrets)
    let mdReqBodyData = try #require(mdReq.httpBody)
    let mdBody = try #require(
      try JSONSerialization.jsonObject(with: mdReqBodyData) as? [String: Any]
    )
    #expect(mdBody["parse_mode"] as? String == "MarkdownV2")
    let mdText = try #require(mdBody["text"] as? String)
    #expect(mdText.contains(#"Alert <1> & \[test\]"#) == false)
    #expect(mdText.contains(#"\[test\]"#))
    #expect(mdText.contains(#"Server\_A\.org\!"#))
    #expect(mdText.contains(#"a\+b\=c \(100%\)"#))

    let http200 = try Self.makeHTTPResponse(url: try #require(htmlReq.url), statusCode: 200)
    #expect(throws: PushDeliveryError.providerRejected("Forbidden")) {
      try PushAdapterBuilder.validateResponse(
        data: Data(#"{"ok":false,"description":"Forbidden"}"#.utf8),
        response: http200,
        kind: .telegram,
        secrets: secrets
      )
    }
  }

  @Test("ntfy adapter encodes RFC 2047 titles, auth headers, and strips CRLF")
  func testNtfyAdapterAndHeaderSafety() throws {
    let event = Self.makeSampleEvent(title: "下载完成\r\nX-Injected: bad")
    let bearerConfig = PushChannelConfig(
      name: "ntfy bearer",
      kind: .ntfy,
      ntfyPriority: .high,
      ntfyAuthMode: .bearer,
      ntfyTags: "white_check_mark,\r\nseed"
    )
    let bearerSecrets = PushChannelSecrets(
      ntfyServerURL: "https://ntfy.example.com",
      ntfyTopic: "purept-alerts",
      ntfyPasswordOrToken: "tk_secret\r\n"
    )
    let req = try PushAdapterBuilder.buildRequest(
      for: event,
      config: bearerConfig,
      secrets: bearerSecrets
    )
    #expect(req.url?.absoluteString == "https://ntfy.example.com/purept-alerts")
    #expect(req.value(forHTTPHeaderField: "Priority") == "4")
    #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tk_secret")
    #expect(req.value(forHTTPHeaderField: "Tags") == "white_check_mark,seed")
    let titleHeader = try #require(req.value(forHTTPHeaderField: "Title"))
    #expect(titleHeader.hasPrefix("=?UTF-8?B?"))
    #expect(titleHeader.contains("\r") == false)
    #expect(titleHeader.contains("\n") == false)

    let basicConfig = PushChannelConfig(name: "ntfy basic", kind: .ntfy, ntfyAuthMode: .basic)
    let basicSecrets = PushChannelSecrets(
      ntfyServerURL: "https://ntfy.example.com",
      ntfyTopic: "alerts",
      ntfyUsername: "alice",
      ntfyPasswordOrToken: "s3cr3t"
    )
    let basicReq = try PushAdapterBuilder.buildRequest(
      for: Self.makeSampleEvent(title: "ASCII Title"),
      config: basicConfig,
      secrets: basicSecrets
    )
    #expect(basicReq.value(forHTTPHeaderField: "Title") == "ASCII Title")
    let expectedBasic = Data("alice:s3cr3t".utf8).base64EncodedString()
    #expect(basicReq.value(forHTTPHeaderField: "Authorization") == "Basic \(expectedBasic)")
  }

  @Test("Pushover adapter encodes required fields and priority")
  func testPushoverAdapter() throws {
    let event = Self.makeSampleEvent()
    let config = PushChannelConfig(name: "Pushover", kind: .pushover, pushoverPriority: .high)
    let secrets = PushChannelSecrets(pushoverAppToken: "app-tok", pushoverUserKey: "usr-key")

    let req = try PushAdapterBuilder.buildRequest(for: event, config: config, secrets: secrets)
    #expect(req.url?.absoluteString == "https://api.pushover.net/1/messages.json")
    let reqBodyData = try #require(req.httpBody)
    let json = try #require(
      try JSONSerialization.jsonObject(with: reqBodyData) as? [String: Any]
    )
    #expect(json["token"] as? String == "app-tok")
    #expect(json["user"] as? String == "usr-key")
    #expect(json["title"] as? String == "Download Completed")
    #expect(json["priority"] as? Int == 1)
    #expect(json["timestamp"] as? Int == 1_700_000_000)
  }

  @Test("Generic webhook escapes JSON injection, strips header CRLF, and rejects bad templates")
  func testGenericWebhookPresetsAndInjectionPrevention() throws {
    let nastyEvent = Self.makeSampleEvent(
      torrentName: "Evil\"}\n\\,\"injected\":true",
      body: "Line1\nLine2\t\"quoted\""
    )
    let secrets = PushChannelSecrets(
      webhookURL: "https://hooks.example.com/notify",
      webhookCustomHeaders: [
        PushWebhookHeader(name: "X-Custom\r\n", value: "val\r\nue")
      ]
    )

    for preset in GenericWebhookPreset.allCases {
      let config = PushChannelConfig(
        name: "Hook \(preset.rawValue)",
        kind: .genericWebhook,
        webhookPreset: preset,
        webhookPayloadTemplate: preset.defaultPayloadTemplate
      )
      let req = try PushAdapterBuilder.buildRequest(
        for: nastyEvent, config: config, secrets: secrets)
      #expect(req.value(forHTTPHeaderField: "X-Custom") == "value")
      let body = try #require(req.httpBody)
      let parsed = try JSONSerialization.jsonObject(with: body)
      #expect(parsed is [String: Any])
    }

    let invalidConfig = PushChannelConfig(
      name: "Broken",
      kind: .genericWebhook,
      webhookPreset: .standard,
      webhookPayloadTemplate: "{not valid json"
    )
    #expect(throws: Error.self) {
      _ = try PushAdapterBuilder.buildRequest(
        for: nastyEvent,
        config: invalidConfig,
        secrets: secrets
      )
    }
  }

  // MARK: - 2. Strict Passkey Redaction & Error Scrubbing

  @Test("All 5 push adapters redact passkeys, path tokens, and Basic Auth URLs")
  func testStrictPasskeyRedactionAcrossAllAdapters() throws {
    let rawBody =
      "Error on https://user:superpass@pt.example.com/announce/0123456789abcdef0123456789abcdef"
      + "?passkey=secret_pk_value&authkey=secret_ak_value "
      + "and Authorization: Bearer secret_bearer_tok"
    let event = Self.makeSampleEvent(
      serverName: "Box https://alice:pw@host.local",
      torrentName: "Release?token=secret_query_tok",
      trackerHost: "pt.example.com",
      title: "Tracker Error",
      subtitle: "https://pt.example.com/announce?passkey=secret_sub_pk",
      body: rawBody
    )

    let configs: [(PushChannelConfig, PushChannelSecrets)] = [
      (
        PushChannelConfig(name: "Bark", kind: .bark),
        PushChannelSecrets(barkServerURL: "https://api.day.app", barkDeviceKey: "dk")
      ),
      (
        PushChannelConfig(name: "TG", kind: .telegram),
        PushChannelSecrets(telegramBotToken: "111:AAA", telegramChatID: "222")
      ),
      (
        PushChannelConfig(name: "ntfy", kind: .ntfy),
        PushChannelSecrets(ntfyServerURL: "https://ntfy.sh", ntfyTopic: "topic1")
      ),
      (
        PushChannelConfig(name: "Pushover", kind: .pushover),
        PushChannelSecrets(pushoverAppToken: "app1", pushoverUserKey: "usr1")
      ),
      (
        PushChannelConfig(name: "Webhook", kind: .genericWebhook),
        PushChannelSecrets(webhookURL: "https://hooks.example.com/hook")
      ),
    ]

    let forbiddenSecrets = [
      "superpass",
      "secret_pk_value",
      "secret_ak_value",
      "secret_bearer_tok",
      "secret_query_tok",
      "secret_sub_pk",
      "0123456789abcdef0123456789abcdef",
      "alice:pw",
    ]

    for (config, secrets) in configs {
      let req = try PushAdapterBuilder.buildRequest(for: event, config: config, secrets: secrets)
      let bodyStr = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
      let headerStr = (req.allHTTPHeaderFields ?? [:]).values.joined(separator: " ")
      let combined = "\(req.url?.absoluteString ?? "") \(headerStr) \(bodyStr)"
      for forbidden in forbiddenSecrets {
        #expect(combined.contains(forbidden) == false)
      }
    }
  }

  @Test("Dispatcher scrubs bot token and webhook URLs from failed transport errors")
  func testTransportErrorScrubbing() async {
    let secretToken = "987654321:SECRET_BOT_TOKEN_XYZ"
    let transport = MockPushHTTPTransport { _, _ in
      throw URLError(
        .cannotConnectToHost,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Failed connecting to https://api.telegram.org/bot\(secretToken)/sendMessage"
        ]
      )
    }
    let store = InMemoryCredentialStore()
    let dispatcher = PushNotificationDispatcher(transport: transport, secretStore: store)
    let config = PushChannelConfig(name: "TG", kind: .telegram)
    let secrets = PushChannelSecrets(telegramBotToken: secretToken, telegramChatID: "12345")

    let result = await dispatcher.sendTestNotification(
      config: config,
      secrets: secrets,
      serverName: "Box"
    )
    #expect(result.succeeded == false)
    #expect(result.message.contains(secretToken) == false)
    #expect(result.message.contains("REDACTED"))
  }

  @Test("LivePushHTTPTransport refuses cross-origin and https->http redirects")
  func testLivePushHTTPTransportRedirectPolicy() throws {
    let originalHTTPS = try #require(URL(string: "https://hooks.example.com/push"))
    let crossOrigin = URLRequest(url: try #require(URL(string: "https://evil.example.net/steal")))
    #expect(
      LivePushHTTPTransport.redirectedRequest(original: originalHTTPS, proposed: crossOrigin)
        == nil
    )

    let downgrade = URLRequest(url: try #require(URL(string: "http://hooks.example.com/push")))
    #expect(
      LivePushHTTPTransport.redirectedRequest(original: originalHTTPS, proposed: downgrade) == nil
    )

    let sameOrigin = URLRequest(url: try #require(URL(string: "https://hooks.example.com/v2/push")))
    #expect(
      LivePushHTTPTransport.redirectedRequest(original: originalHTTPS, proposed: sameOrigin)?.url
        == sameOrigin.url
    )
  }

  // MARK: - 3. Keychain Secret Storage & Zero Plaintext UserDefaults

  @Test("AppState stores secrets only in PushSecretStoring and never in UserDefaults")
  @MainActor
  func testZeroSecretsInUserDefaultsAndKeychainErrors() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "push-secrets")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = InMemoryCredentialStore()
    let state = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store,
      pushSecretStore: store
    )

    let barkConfig = PushChannelConfig(name: "Bark", kind: .bark)
    let barkSecrets = PushChannelSecrets(
      barkServerURL: "https://bark.private.invalid",
      barkDeviceKey: "ULTRA_SECRET_BARK_KEY"
    )
    try state.savePushChannel(barkConfig, secrets: barkSecrets)

    let tgConfig = PushChannelConfig(name: "Telegram", kind: .telegram)
    let tgSecrets = PushChannelSecrets(
      telegramBotToken: "555555:SUPER_SECRET_TG_TOKEN",
      telegramChatID: "-100777888"
    )
    try state.savePushChannel(tgConfig, secrets: tgSecrets)

    let hookConfig = PushChannelConfig(name: "Webhook", kind: .genericWebhook)
    let hookSecrets = PushChannelSecrets(
      webhookURL: "https://hooks.private.invalid/secret-path-999",
      webhookCustomHeaders: [PushWebhookHeader(name: "X-API-Key", value: "HEADER_SECRET_ABC")]
    )
    try state.savePushChannel(hookConfig, secrets: hookSecrets)

    let rawDefaultsData = try #require(defaults.data(forKey: "PurePT.pushNotificationSettings"))
    let rawDefaultsJSON = try #require(String(data: rawDefaultsData, encoding: .utf8))
    #expect(rawDefaultsJSON.contains("ULTRA_SECRET_BARK_KEY") == false)
    #expect(rawDefaultsJSON.contains("bark.private.invalid") == false)
    #expect(rawDefaultsJSON.contains("SUPER_SECRET_TG_TOKEN") == false)
    #expect(rawDefaultsJSON.contains("-100777888") == false)
    #expect(rawDefaultsJSON.contains("secret-path-999") == false)
    #expect(rawDefaultsJSON.contains("HEADER_SECRET_ABC") == false)

    #expect(store.secretSnapshot().count == 3)

    // Keychain save failure must not mutate channels
    store.setForcedSaveError(KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed))
    let failingConfig = PushChannelConfig(name: "Fail", kind: .pushover)
    #expect(throws: Error.self) {
      try state.savePushChannel(
        failingConfig,
        secrets: PushChannelSecrets(pushoverAppToken: "a", pushoverUserKey: "b")
      )
    }
    #expect(state.pushNotificationSettings.channels.count == 3)
    store.setForcedSaveError(nil)

    // Deleting channel removes secret from Keychain
    try state.deletePushChannel(id: barkConfig.id)
    #expect(state.pushNotificationSettings.channels.count == 2)
    #expect(store.secretSnapshot()[barkConfig.id.uuidString] == nil)
  }

  @Test("KeychainCredentialStore PushSecretStoring supports add, update, ACL recovery, and delete")
  func testKeychainCredentialStorePushSecretsWithMockOps() throws {
    let box = MockKeychainBox()

    let ops = KeychainOperations(
      copyMatching: { query, result in
        let dict = query as NSDictionary
        let account = dict[kSecAttrAccount] as? String ?? ""
        let (status, data) = box.copyMatching(account: account)
        if let data {
          result?.pointee = data as CFData
        }
        return status
      },
      update: { query, attributes in
        let dict = query as NSDictionary
        let attrDict = attributes as NSDictionary
        let account = dict[kSecAttrAccount] as? String ?? ""
        return box.update(account: account, data: attrDict[kSecValueData] as? Data)
      },
      add: { attributes, _ in
        let dict = attributes as NSDictionary
        let account = dict[kSecAttrAccount] as? String ?? ""
        let data = dict[kSecValueData] as? Data ?? Data()
        return box.add(account: account, data: data)
      },
      delete: { query in
        let dict = query as NSDictionary
        let account = dict[kSecAttrAccount] as? String ?? ""
        return box.delete(account: account)
      }
    )

    let store = KeychainCredentialStore(
      service: KeychainCredentialStore.pushWebhookService,
      itemLabel: "PurePT Push Webhook Secret",
      operations: ops
    )
    try store.saveSecret("secret-v1", forKey: "chan-1")
    #expect(try store.loadSecret(forKey: "chan-1") == "secret-v1")

    try store.saveSecret("secret-v2", forKey: "chan-1")
    #expect(try store.loadSecret(forKey: "chan-1") == "secret-v2")

    box.setSimulateACL(true)
    #expect(throws: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)) {
      try store.saveSecret("secret-v3", forKey: "chan-1")
    }
    try store.replaceSecret("secret-v3", forKey: "chan-1")
    #expect(try store.loadSecret(forKey: "chan-1") == "secret-v3")

    try store.deleteSecret(forKey: "chan-1")
    #expect(try store.loadSecret(forKey: "chan-1") == nil)
  }

  // MARK: - 4. Event Triggers, Grace Window & Cooldown

  @Test("Tracker suppresses transient tracker errors and fires persistent errors on idle delta")
  func testPersistentTrackerErrorGraceWindowAndIdleDelta() throws {
    var tracker = PushNotificationEventTracker()
    let serverID = UUID()
    let settings = PushNotificationSettings(
      isEnabled: true,
      channels: [PushChannelConfig(name: "Hook", kind: .genericWebhook)],
      triggers: PushEventTriggers(trackerErrorGraceMinutes: 5),
      cooldownMinutes: 15
    )

    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let healthy = try Self.makeTorrent(id: 1, hashString: "h1", name: "Movie.mkv")
    _ = tracker.processTorrentSnapshot(
      [healthy],
      serverID: serverID,
      profileName: "Box",
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      settings: settings,
      now: t0
    )

    // Transient error clears at +2m -> should not fire
    let errored = try Self.makeTorrent(
      id: 1,
      hashString: "h1",
      name: "Movie.mkv",
      error: 2,
      errorString: "Tracker timeout",
      trackerError: "Tracker timeout",
      lastAnnounceSucceeded: false
    )
    let transientEvents = tracker.processTorrentDelta(
      updated: [errored],
      removedIDs: [],
      serverID: serverID,
      profileName: "Box",
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      settings: settings,
      now: t0.addingTimeInterval(60)
    )
    #expect(transientEvents.isEmpty)

    let recovered = try Self.makeTorrent(id: 1, hashString: "h1", name: "Movie.mkv")
    let afterRecovery = tracker.processTorrentDelta(
      updated: [recovered],
      removedIDs: [],
      serverID: serverID,
      profileName: "Box",
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      settings: settings,
      now: t0.addingTimeInterval(180)
    )
    #expect(afterRecovery.isEmpty)

    // New persistent error starts at +200s, idle delta ticks at +400s (< 5m) and +500s (>= 5m)
    let startErr = tracker.processTorrentDelta(
      updated: [errored],
      removedIDs: [],
      serverID: serverID,
      profileName: "Box",
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      settings: settings,
      now: t0.addingTimeInterval(200)
    )
    #expect(startErr.isEmpty)

    let beforeGrace = tracker.evaluatePendingPersistentTrackerErrors(
      serverID: serverID,
      profileName: "Box",
      settings: settings,
      now: t0.addingTimeInterval(450)
    )
    #expect(beforeGrace.isEmpty)

    let atGrace = tracker.evaluatePendingPersistentTrackerErrors(
      serverID: serverID,
      profileName: "Box",
      settings: settings,
      now: t0.addingTimeInterval(500)
    )
    #expect(atGrace.count == 1)
    #expect(atGrace.first?.eventType == .persistentTrackerError)

    // Subsequent idle tick while still errored must not re-fire
    let repeatIdle = tracker.evaluatePendingPersistentTrackerErrors(
      serverID: serverID,
      profileName: "Box",
      settings: settings,
      now: t0.addingTimeInterval(1_500)
    )
    #expect(repeatIdle.isEmpty)
  }

  @Test("Tracker handles port unreachable, low disk space, H&R satisfied, and cooldown isolation")
  func testPortDiskHRAndCooldownIsolation() throws {
    var tracker = PushNotificationEventTracker()
    let serverA = UUID()
    let serverB = UUID()
    let settings = PushNotificationSettings(
      isEnabled: true,
      channels: [PushChannelConfig(name: "Hook", kind: .genericWebhook)],
      triggers: PushEventTriggers(lowDiskSpaceThresholdGB: 20),
      cooldownMinutes: 15
    )
    let t0 = Date(timeIntervalSince1970: 2_000_000)

    // Port unreachable: fires on .closed, suppresses repeat, re-arms after .open + cooldown
    let portClosed1 = tracker.recordPortReachability(
      .closed,
      peerPort: 51413,
      serverID: serverA,
      profileName: "A",
      settings: settings,
      now: t0
    )
    #expect(portClosed1?.eventType == .portUnreachable)
    #expect(
      tracker.recordPortReachability(
        .closed,
        peerPort: 51413,
        serverID: serverA,
        profileName: "A",
        settings: settings,
        now: t0.addingTimeInterval(60)
      ) == nil
    )
    #expect(
      tracker.recordPortReachability(
        .open,
        peerPort: 51413,
        serverID: serverA,
        profileName: "A",
        settings: settings,
        now: t0.addingTimeInterval(120)
      ) == nil
    )
    // Inside 15m cooldown -> suppressed
    #expect(
      tracker.recordPortReachability(
        .closed,
        peerPort: 51413,
        serverID: serverA,
        profileName: "A",
        settings: settings,
        now: t0.addingTimeInterval(180)
      ) == nil
    )
    // Re-open and close after cooldown -> fires
    _ = tracker.recordPortReachability(
      .open,
      peerPort: 51413,
      serverID: serverA,
      profileName: "A",
      settings: settings,
      now: t0.addingTimeInterval(800)
    )
    #expect(
      tracker.recordPortReachability(
        .closed,
        peerPort: 51413,
        serverID: serverA,
        profileName: "A",
        settings: settings,
        now: t0.addingTimeInterval(901)
      )?.eventType == .portUnreachable
    )

    // Disk space below 20 GB (also verifies full local path is not exposed in outbound body)
    let lowDisk = FreeSpaceResult(path: "/Users/alice/downloads", sizeBytes: 5 * 1_073_741_824)
    let okDisk = FreeSpaceResult(path: "/Users/alice/downloads", sizeBytes: 50 * 1_073_741_824)
    let diskEvent = L10n.withLanguageMode(.english) {
      tracker.recordDiskFreeSpace(
        lowDisk,
        serverID: serverA,
        profileName: "A",
        settings: settings,
        now: t0
      )
    }
    #expect(diskEvent?.eventType == .lowDiskSpace)
    #expect(diskEvent?.body.contains("/Users/alice") == false)
    #expect(diskEvent?.body.contains("downloads") == true)
    #expect(
      tracker.recordDiskFreeSpace(
        lowDisk,
        serverID: serverA,
        profileName: "A",
        settings: settings,
        now: t0.addingTimeInterval(60)
      ) == nil
    )
    _ = tracker.recordDiskFreeSpace(
      okDisk,
      serverID: serverA,
      profileName: "A",
      settings: settings,
      now: t0.addingTimeInterval(100)
    )
    #expect(
      tracker.recordDiskFreeSpace(
        lowDisk,
        serverID: serverA,
        profileName: "A",
        settings: settings,
        now: t0.addingTimeInterval(1_000)
      )?.eventType == .lowDiskSpace
    )

    // H&R satisfied transition + policy rebaseline
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 1, targetRatio: 1.0)
    )
    let protectedTorrent = try Self.makeTorrent(
      id: 2,
      hashString: "hr1",
      name: "HR.Torrent",
      secondsSeeding: 600
    )
    let satisfiedTorrent = try Self.makeTorrent(
      id: 2,
      hashString: "hr1",
      name: "HR.Torrent",
      secondsSeeding: 3_600
    )
    _ = tracker.processTorrentSnapshot(
      [protectedTorrent],
      serverID: serverA,
      profileName: "A",
      hitAndRunPolicy: policy,
      settings: settings,
      now: t0
    )
    let hrEvents = tracker.processTorrentDelta(
      updated: [satisfiedTorrent],
      removedIDs: [],
      serverID: serverA,
      profileName: "A",
      hitAndRunPolicy: policy,
      settings: settings,
      now: t0.addingTimeInterval(60)
    )
    #expect(hrEvents.map(\.eventType) == [.hitAndRunSatisfied])

    // Server switch preserves cooldown for serverA while allowing serverB
    tracker.resetActiveServerBaseline()
    _ = tracker.processTorrentSnapshot(
      [protectedTorrent],
      serverID: serverB,
      profileName: "B",
      hitAndRunPolicy: policy,
      settings: settings,
      now: t0.addingTimeInterval(100)
    )
    let serverBHREvents = tracker.processTorrentDelta(
      updated: [satisfiedTorrent],
      removedIDs: [],
      serverID: serverB,
      profileName: "B",
      hitAndRunPolicy: policy,
      settings: settings,
      now: t0.addingTimeInterval(120)
    )
    #expect(serverBHREvents.map(\.eventType) == [.hitAndRunSatisfied])
  }

  // MARK: - 5. End-to-End AppState Integration & Smoke Isolation

  @Test("AppState polling dispatches push notifications and test notifications update results")
  @MainActor
  func testAppStateEndToEndPushDispatchAndSmokeIsolation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "push-e2e")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let downloadingJSON = """
      {"id":1,"hashString":"e2e1","name":"E2E.ISO","status":4,"percentDone":0.5,\
      "totalSize":1000,"sizeWhenDone":1000,"leftUntilDone":500,"downloadedEver":500,\
      "uploadedEver":0,"secondsSeeding":0,"rateDownload":100,"rateUpload":0,"uploadRatio":0,\
      "addedDate":1700000000,"doneDate":0,"error":0,"errorString":"","isPrivate":true,\
      "trackers":[],"trackerStats":[],"labels":[]}
      """
    let completedJSON = """
      {"id":1,"hashString":"e2e1","name":"E2E.ISO","status":6,"percentDone":1.0,\
      "totalSize":1000,"sizeWhenDone":1000,"leftUntilDone":0,"downloadedEver":1000,\
      "uploadedEver":0,"secondsSeeding":10,"rateDownload":0,"rateUpload":0,"uploadRatio":0,\
      "addedDate":1700000000,"doneDate":1700000100,"error":0,"errorString":"","isPrivate":true,\
      "trackers":[],"trackerStats":[],"labels":[]}
      """
    let sessionJSON = """
      {"result":"success","arguments":{"download-dir":"/downloads","peer-port":51413,\
      "dht-enabled":false,"pex-enabled":false,"lpd-enabled":false}}
      """
    let statsJSON = """
      {"result":"success","arguments":{"activeTorrentCount":1,"downloadSpeed":0,\
      "uploadSpeed":0,"pausedTorrentCount":0,"torrentCount":1}}
      """

    let phaseBox = MockPushRPCTransport { _ in
      throw URLError(.unknown)
    }
    let rpcTransport = MockPushRPCTransport { request in
      let bodyStr = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
      let url = request.url ?? URL(fileURLWithPath: "/")
      let response = try Self.makeHTTPResponse(url: url, statusCode: 200)
      if bodyStr.contains("session-get") {
        return (Data(sessionJSON.utf8), response)
      }
      if bodyStr.contains("session-stats") {
        return (Data(statsJSON.utf8), response)
      }
      if bodyStr.contains("free-space") {
        return (
          Data(
            #"{"result":"success","arguments":{"path":"/downloads","size-bytes":100000000000}}"#
              .utf8), response
        )
      }
      if bodyStr.contains("port-test") {
        return (Data(#"{"result":"success","arguments":{"port-is-open":true}}"#.utf8), response)
      }
      let completed = phaseBox.currentCompletedPhase()
      let tJSON = completed ? completedJSON : downloadingJSON
      let payload = #"{"result":"success","arguments":{"torrents":[\#(tJSON)]}}"#
      return (Data(payload.utf8), response)
    }

    let pushTransport = MockPushHTTPTransport()
    let store = InMemoryCredentialStore()

    let state = AppState(
      profiles: [.defaultLocal],
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: store,
      pushSecretStore: store,
      pushTransport: pushTransport
    )

    let channel = PushChannelConfig(name: "E2E Hook", kind: .genericWebhook)
    try state.savePushChannel(
      channel,
      secrets: PushChannelSecrets(webhookURL: "https://hooks.example.com/e2e")
    )
    state.pushNotificationSettings.isEnabled = true

    // Baseline poll
    await state.refresh(forceSessionFetch: true)
    await state.waitForPendingPushDeliveriesForTesting()
    #expect(pushTransport.requests().isEmpty)

    // Completion poll
    phaseBox.setCompletedPhase(true)
    await state.refresh()
    await state.waitForPendingPushDeliveriesForTesting()
    #expect(pushTransport.requests().count == 1)

    // Manual test notification
    let testResult = await L10n.withLanguageMode(.english) {
      await state.sendTestPushNotification(for: channel.id)
    }
    #expect(testResult.succeeded)
    #expect(state.pushTestResultsByChannelID[channel.id] == testResult)
    #expect(pushTransport.requests().count == 2)

    // Smoke isolation check
    let (smokeDefaults, smokeSuite) = try TestUserDefaults.makeIsolated(scope: "smoke-push")
    defer { TestUserDefaults.cleanup(defaults: smokeDefaults, suiteName: smokeSuite) }
    let smokeState = AppState.makeForLaunch(
      environment: ["PUREPT_SMOKE_TEST": "1"],
      smokeUserDefaults: smokeDefaults
    )
    #expect(smokeState.isSmokeIsolatedForTesting)
  }
}
