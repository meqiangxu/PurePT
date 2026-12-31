import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("Issue #584 server editor PT Safe Mode presentation")
struct Issue584ServerEditorPTSafeTests {
  private final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
      lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
      lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
      lock.withLock { values[key] = nil }
    }
  }

  private struct NoopLocalNetworkProber: LocalNetworkPermissionProbing {
    func checkLocalNetworkAccess(host: String, port: Int) async -> LocalNetworkAccessStatus {
      .allowed
    }
  }

  private struct StubTransport: RPCTransport {
    let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      try handler(request)
    }
  }

  private static func makeHTTPResponse(
    url: URL,
    statusCode: Int = 200,
    headers: [String: String]? = ["Content-Type": "application/json"]
  ) throws -> HTTPURLResponse {
    try #require(
      HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    )
  }

  private static func makeTransmissionController(
    sessionArguments: [String: Any]
  ) throws -> SingleServerProfileController {
    let sessionData = try JSONSerialization.data(withJSONObject: [
      "result": "success",
      "arguments": sessionArguments,
    ])
    let statsData = try JSONSerialization.data(withJSONObject: [
      "result": "success",
      "arguments": [
        "activeTorrentCount": 2,
        "pausedTorrentCount": 1,
        "torrentCount": 3,
        "downloadSpeed": 0,
        "uploadSpeed": 0,
      ],
    ])
    let unknownData = try JSONSerialization.data(withJSONObject: ["result": "unknown method"])
    let defaults = try #require(InMemoryDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    return SingleServerProfileController(
      store: store,
      transportFactory: { _ in
        StubTransport { request in
          let url = try #require(request.url)
          let body = try #require(request.httpBody)
          let payload = try #require(
            JSONSerialization.jsonObject(with: body) as? [String: Any]
          )
          let method = payload["method"] as? String
          let data: Data
          if method == "session-get" {
            data = sessionData
          } else if method == "session-stats" {
            data = statsData
          } else {
            data = unknownData
          }
          return (data, try makeHTTPResponse(url: url))
        }
      },
      localNetworkProber: NoopLocalNetworkProber()
    )
  }

  private static func makeQBittorrentController(
    preferences: [String: Any]
  ) throws -> SingleServerProfileController {
    let preferencesData = try JSONSerialization.data(withJSONObject: preferences)
    let transferInfoData = try JSONSerialization.data(withJSONObject: [
      "dl_info_speed": 0,
      "up_info_speed": 0,
    ])
    let defaults = try #require(InMemoryDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    return SingleServerProfileController(
      store: store,
      transportFactory: { _ in
        StubTransport { request in
          let url = try #require(request.url)
          let path = url.path
          let data: Data
          if path.hasSuffix("/app/version") {
            data = Data("v5.0.0".utf8)
          } else if path.hasSuffix("/app/webapiVersion") {
            data = Data("2.11.0".utf8)
          } else if path.hasSuffix("/app/preferences") {
            data = preferencesData
          } else if path.hasSuffix("/torrents/info") {
            data = Data("[]".utf8)
          } else if path.hasSuffix("/transfer/info") {
            data = transferInfoData
          } else if path.hasSuffix("/transfer/speedLimitsMode") {
            data = Data("0".utf8)
          } else {
            data = Data("{}".utf8)
          }
          return (data, try makeHTTPResponse(url: url))
        }
      },
      localNetworkProber: NoopLocalNetworkProber()
    )
  }

  @Test("Transmission test connection distinguishes unavailable, warning, and verified states")
  func testTransmissionThreeStatesInEditor() async throws {
    let profile = ServerProfile(
      name: "NAS",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )

    // 1. DHT omitted -> PT Safe Unavailable (not Warning / No)
    let omittedController = try Self.makeTransmissionController(
      sessionArguments: [
        "version": "4.0.6",
        "pex-enabled": false,
        "lpd-enabled": false,
      ]
    )
    let omittedSummary = try await omittedController.testConnection(profile: profile).get()
    #expect(omittedSummary.ptSafeAssessment.state == .unavailable(.missingDaemonFlags([.dht])))

    // 2. DHT enabled -> PT Safe Warning
    let enabledController = try Self.makeTransmissionController(
      sessionArguments: [
        "version": "4.0.6",
        "dht-enabled": true,
        "pex-enabled": false,
        "lpd-enabled": false,
      ]
    )
    let enabledSummary = try await enabledController.testConnection(profile: profile).get()
    #expect(
      enabledSummary.ptSafeAssessment.state
        == .unsafe(enabledProtocols: [.dht], unknownProtocols: [])
    )

    // 3. All disabled -> PT Safe Verified
    let disabledController = try Self.makeTransmissionController(
      sessionArguments: [
        "version": "4.0.6",
        "dht-enabled": false,
        "pex-enabled": false,
        "lpd-enabled": false,
      ]
    )
    let disabledSummary = try await disabledController.testConnection(profile: profile).get()
    #expect(disabledSummary.ptSafeAssessment.state == .verified)

    L10n.withLanguageMode(.english) {
      let omitted = ServerEditorPTSafePresentation(assessment: omittedSummary.ptSafeAssessment)
      #expect(omitted.badgeTitle == omittedSummary.ptSafeAssessment.badgeTitle)
      #expect(omitted.badgeTitle == "PT Safe Unavailable")
      #expect(omitted.symbolName == "shield.slash")
      #expect(omitted.tone == .unavailable)
      #expect(omitted.detailText == omittedSummary.ptSafeAssessment.explanation)
      #expect(omitted.detailText?.contains("DHT") == true)

      let enabled = ServerEditorPTSafePresentation(assessment: enabledSummary.ptSafeAssessment)
      #expect(enabled.badgeTitle == enabledSummary.ptSafeAssessment.badgeTitle)
      #expect(enabled.badgeTitle == "PT Safe Warning")
      #expect(enabled.symbolName == "exclamationmark.shield.fill")
      #expect(enabled.tone == .warning)
      #expect(enabled.detailText == enabledSummary.ptSafeAssessment.explanation)
      #expect(enabled.detailText?.contains("DHT") == true)

      let disabled = ServerEditorPTSafePresentation(assessment: disabledSummary.ptSafeAssessment)
      #expect(disabled.badgeTitle == disabledSummary.ptSafeAssessment.badgeTitle)
      #expect(disabled.badgeTitle == "PT Safe Verified")
      #expect(disabled.symbolName == "lock.shield.fill")
      #expect(disabled.tone == .verified)
      #expect(disabled.detailText == nil)
    }

    for mode in [AppLanguageMode.spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        let omitted = ServerEditorPTSafePresentation(assessment: omittedSummary.ptSafeAssessment)
        let enabled = ServerEditorPTSafePresentation(assessment: enabledSummary.ptSafeAssessment)
        let disabled = ServerEditorPTSafePresentation(assessment: disabledSummary.ptSafeAssessment)
        #expect(omitted.badgeTitle == omittedSummary.ptSafeAssessment.badgeTitle)
        #expect(omitted.badgeTitle != "PT Safe Unavailable")
        #expect(omitted.badgeTitle != enabled.badgeTitle)
        #expect(omitted.symbolName == "shield.slash")
        #expect(omitted.detailText?.contains("DHT") == true)
        #expect(enabled.badgeTitle == enabledSummary.ptSafeAssessment.badgeTitle)
        #expect(enabled.badgeTitle != "PT Safe Warning")
        #expect(enabled.detailText?.contains("DHT") == true)
        #expect(disabled.badgeTitle == disabledSummary.ptSafeAssessment.badgeTitle)
        #expect(disabled.badgeTitle != "PT Safe Verified")
        #expect(disabled.detailText == nil)
      }
    }
  }

  @Test("Unsafe assessment with unreported flag names both enabled and unreported protocols")
  func testUnsafeWithMissingFlagShowsBoth() async throws {
    let profile = ServerProfile(
      name: "NAS",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    let controller = try Self.makeTransmissionController(
      sessionArguments: [
        "version": "4.0.6",
        "dht-enabled": true,
        "pex-enabled": false,
      ]
    )
    let summary = try await controller.testConnection(profile: profile).get()
    #expect(
      summary.ptSafeAssessment.state
        == .unsafe(enabledProtocols: [.dht], unknownProtocols: [.lpd])
    )
    L10n.withLanguageMode(.english) {
      let presentation = ServerEditorPTSafePresentation(assessment: summary.ptSafeAssessment)
      #expect(presentation.tone == .warning)
      #expect(presentation.symbolName == "exclamationmark.shield.fill")
      #expect(presentation.detailText?.contains("DHT") == true)
      #expect(presentation.detailText?.contains("LPD") == true)
    }
  }

  @Test("qBittorrent missing dht preference renders unavailable and names DHT")
  func testQBittorrentMissingFlagRendersUnavailable() async throws {
    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let controller = try Self.makeQBittorrentController(
      preferences: [
        "pex": false,
        "lsd": false,
      ]
    )
    let summary = try await controller.testConnection(profile: profile).get()
    #expect(summary.ptSafeAssessment.state == .unavailable(.missingDaemonFlags([.dht])))
    L10n.withLanguageMode(.english) {
      let presentation = ServerEditorPTSafePresentation(assessment: summary.ptSafeAssessment)
      #expect(presentation.badgeTitle == "PT Safe Unavailable")
      #expect(presentation.symbolName == "shield.slash")
      #expect(presentation.tone == .unavailable)
      #expect(presentation.detailText?.contains("DHT") == true)
    }
  }

  @Test("Unsupported backend capability renders unavailable and names the protocol")
  func testUnsupportedCapabilityRendersUnavailable() {
    let session = SessionConfig(
      version: "1.0",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      discoveryFlagsAvailability: .allReported
    )
    let capabilities = BackendCapabilities(
      supportsTorrentBandwidthPriority: true,
      supportsHonorsSessionLimits: true,
      supportedFilePriorities: [.low, .normal, .high],
      supportsSeparateSeedQueueToggle: true,
      supportsArbitraryTurtleScheduleDays: true,
      supportsDHTControl: false,
      supportsPEXControl: true,
      supportsLPDControl: true
    )
    let assessment = PTSafeModeEvaluator.evaluate(
      session: session,
      capabilities: capabilities,
      engine: .transmission,
      policyEnabled: true
    )
    L10n.withLanguageMode(.english) {
      let presentation = ServerEditorPTSafePresentation(assessment: assessment)
      #expect(presentation.badgeTitle == "PT Safe Unavailable")
      #expect(presentation.symbolName == "shield.slash")
      #expect(presentation.tone == .unavailable)
      #expect(presentation.detailText?.contains("DHT") == true)
    }
  }
}
