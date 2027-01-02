import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #717 Preserve Pasted Custom Route Tests")
struct Issue717PreservePastedCustomRouteTests {
  @Test("Custom Transmission route on port 8080 survives applyEngineChange correction")
  func customTransmissionRouteOn8080PreservedOnCorrection() throws {
    let raw = "https://nas.example.com:8080/custom/rpc"
    let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()
    #expect(parsed.suggestedEngine == .qbittorrent)
    #expect(parsed.hasExplicitPort)
    #expect(parsed.hasExplicitPath)
    #expect(parsed.port == 8080)
    #expect(parsed.basePath == "/custom/rpc")

    var draft = ServerEndpointDraft(engine: .transmission)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)
    #expect(draft.engine == .qbittorrent)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/custom/rpc")

    draft.applyEngineChange(.transmission)
    #expect(draft.engine == .transmission)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/custom/rpc")

    let profile = try draft.buildProfile()
    #expect(profile.engine == .transmission)
    #expect(profile.port == 8080)
    #expect(profile.rpcPath == "/custom/rpc")
    #expect(profile.rpcURL?.absoluteString == raw)

    // Repeated toggling keeps the explicitly pasted port and route intact.
    draft.applyEngineChange(.qbittorrent)
    draft.applyEngineChange(.transmission)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/custom/rpc")
  }

  @Test("Custom Transmission route with query string on 8080 is preserved")
  func customTransmissionRouteWithQueryOn8080Preserved() throws {
    let raw = "https://nas.example.com:8080/custom/rpc?tenant=blue"
    let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()

    var draft = ServerEndpointDraft(engine: .transmission)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)
    #expect(draft.basePath == "/custom/rpc?tenant=blue")

    draft.applyEngineChange(.transmission)
    let profile = try draft.buildProfile()
    #expect(profile.engine == .transmission)
    #expect(profile.port == 8080)
    #expect(profile.rpcPath == "/custom/rpc?tenant=blue")
  }

  @Test("Real qBittorrent proxy paths build with exactly one /api/v2 suffix")
  func qbittorrentProxyPathsGetSingleAPISuffix() throws {
    let cases: [(raw: String, expectedPath: String)] = [
      ("https://nas.example.com:8080/custom/rpc", "/custom/rpc/api/v2"),
      ("https://nas.example.com:8080/qbit", "/qbit/api/v2"),
      ("https://nas.example.com:8080/qbit/", "/qbit/api/v2"),
      ("https://nas.example.com:8080/qbit/api/v2", "/qbit/api/v2"),
      (
        "https://nas.example.com:8080/custom/proxy?tenant=blue",
        "/custom/proxy/api/v2?tenant=blue"
      ),
    ]

    for item in cases {
      let parsed = try ServerEndpointSetupHelper.parseURL(item.raw).get()
      var draft = ServerEndpointDraft()
      ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)
      #expect(draft.engine == .qbittorrent)
      let profile = try draft.buildProfile()
      #expect(profile.rpcPath == item.expectedPath)
      #expect(
        draft.redactedEndpointPreview
          == "https://nas.example.com:8080\(item.expectedPath)"
      )
    }
  }

  @Test("Custom qBittorrent route on port 9091 preserves port and appends suffix")
  func customQBittorrentRouteOn9091Preserved() throws {
    let raw = "http://nas.example.com:9091/custom/qb"
    let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()
    #expect(parsed.suggestedEngine == .transmission)
    #expect(parsed.hasExplicitPort)

    var draft = ServerEndpointDraft(engine: .qbittorrent)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)
    #expect(draft.engine == .transmission)
    #expect(draft.portText == "9091")
    #expect(draft.basePath == "/custom/qb")

    draft.applyEngineChange(.qbittorrent)
    #expect(draft.engine == .qbittorrent)
    #expect(draft.portText == "9091")
    #expect(draft.basePath == "/custom/qb")

    let profile = try draft.buildProfile()
    #expect(profile.engine == .qbittorrent)
    #expect(profile.port == 9091)
    #expect(profile.rpcPath == "/custom/qb/api/v2")
  }

  @Test("Origin-only URL with explicit port keeps port while switching default path")
  func originOnlyExplicitPortKeptWhileDefaultPathUpdates() throws {
    let parsed = try ServerEndpointSetupHelper.parseURL("http://100.64.0.10:8080").get()
    #expect(!parsed.hasExplicitPath)
    #expect(parsed.hasExplicitPort)

    var draft = ServerEndpointDraft()
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)
    #expect(draft.engine == .qbittorrent)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/api/v2")

    draft.applyEngineChange(.transmission)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/transmission/rpc")
  }

  @Test("Applying a preset clears explicit port tracking")
  func presetClearsExplicitPortTracking() throws {
    let parsed = try ServerEndpointSetupHelper.parseURL(
      "https://nas.example.com:8080/custom/rpc"
    ).get()
    var draft = ServerEndpointDraft()
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)

    ServerEndpointSetupHelper.applyPreset(.lanHTTP, to: &draft)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/api/v2")

    draft.applyEngineChange(.transmission)
    #expect(draft.portText == "9091")
    #expect(draft.basePath == "/transmission/rpc")
  }

  @Test("Direct host paste preserves explicit port and draft equality matches manual entry")
  func directHostPastePreservesExplicitPortAndEquality() throws {
    var pasted = ServerEndpointDraft(
      engine: .qbittorrent,
      host: "https://nas.example.com:8080/custom/rpc"
    )
    let ingested = pasted.ingestPastedURLIfNeeded()
    #expect(ingested)

    let manual = ServerEndpointDraft(
      engine: .qbittorrent,
      host: "nas.example.com",
      portText: "8080",
      basePath: "/custom/rpc",
      useHTTPS: true
    )
    #expect(pasted == manual)

    pasted.applyEngineChange(.transmission)
    #expect(pasted.portText == "8080")
    #expect(pasted.basePath == "/custom/rpc")
  }

  @Test("Explicit port tracking does not override clearing the port field")
  func clearingPortFieldAllowsEngineDefault() throws {
    let parsed = try ServerEndpointSetupHelper.parseURL(
      "https://nas.example.com:8080/custom/rpc"
    ).get()
    var draft = ServerEndpointDraft()
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)

    draft.portText = ""
    draft.applyEngineChange(.transmission)
    #expect(draft.portText == "9091")
    #expect(draft.basePath == "/custom/rpc")
  }

  @Test("Importing a connection candidate clears stale explicit port tracking")
  func applyConnectionCandidateClearsExplicitPortTracking() throws {
    let parsed = try ServerEndpointSetupHelper.parseURL(
      "https://nas.example.com:8080/custom/rpc"
    ).get()
    var draft = ServerEndpointDraft()
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)

    let candidate = ServerConnectionCandidate(
      engine: .qbittorrent,
      name: "Imported qBittorrent",
      host: "qbit.example.com",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      canonicalComparisonKey: "qbittorrent|http://qbit.example.com:8080/api/v2",
      canonicalOrigin: "http://qbit.example.com:8080",
      canonicalHost: "qbit.example.com",
      redactedEndpoint: "http://qbit.example.com:8080/api/v2"
    )
    ServerEndpointSetupHelper.applyConnectionCandidate(candidate, to: &draft)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/api/v2")

    draft.applyEngineChange(.transmission)
    #expect(draft.portText == "9091")
    #expect(draft.basePath == "/transmission/rpc")
  }
}
