import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #707 Query-Only URL Route Tests")
struct Issue707QueryOnlyURLRouteTests {
  @Test("Query-only URL without engine hint resolves default RPC route per selected engine")
  func queryOnlyURLResolvesDefaultRoutePerEngine() throws {
    let raw = "https://nas.example.com?tenant=blue"
    let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()
    #expect(parsed.suggestedEngine == nil)
    #expect(parsed.basePath == "?tenant=blue")

    var transmissionDraft = ServerEndpointDraft(engine: .transmission)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &transmissionDraft)
    let transmissionProfile = try transmissionDraft.buildProfile()
    #expect(transmissionProfile.engine == .transmission)
    #expect(transmissionProfile.rpcPath == "/transmission/rpc?tenant=blue")

    var qbittorrentDraft = ServerEndpointDraft(engine: .qbittorrent)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &qbittorrentDraft)
    let qbittorrentProfile = try qbittorrentDraft.buildProfile()
    #expect(qbittorrentProfile.engine == .qbittorrent)
    #expect(qbittorrentProfile.rpcPath == "/api/v2?tenant=blue")
  }

  @Test("Explicit root slash with query stays distinct from omitted path for Transmission")
  func explicitSlashWithQueryPreservedForTransmission() throws {
    let raw = "https://nas.example.com/?tenant=blue"
    let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()
    #expect(parsed.suggestedEngine == nil)
    #expect(parsed.basePath == "/?tenant=blue")

    var transmissionDraft = ServerEndpointDraft(engine: .transmission)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &transmissionDraft)
    let transmissionProfile = try transmissionDraft.buildProfile()
    #expect(transmissionProfile.engine == .transmission)
    #expect(transmissionProfile.rpcPath == "/?tenant=blue")

    var qbittorrentDraft = ServerEndpointDraft(engine: .qbittorrent)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &qbittorrentDraft)
    let qbittorrentProfile = try qbittorrentDraft.buildProfile()
    #expect(qbittorrentProfile.engine == .qbittorrent)
    #expect(qbittorrentProfile.rpcPath == "/api/v2?tenant=blue")
  }

  @Test("Query-only URL with empty query preserves existing Transmission base path")
  func emptyQueryOnlyURLPreservesExistingPath() throws {
    let parsed = try ServerEndpointSetupHelper.parseURL("https://nas.example.com?").get()
    #expect(parsed.suggestedEngine == nil)
    #expect(!parsed.hasExplicitPath)

    var customDraft = ServerEndpointDraft(
      engine: .transmission,
      basePath: "/custom/rpc"
    )
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &customDraft)
    let profile = try customDraft.buildProfile()
    #expect(profile.rpcPath == "/custom/rpc")
  }

  @Test("Query-only URL with default engine port resolves that engine's RPC route")
  func queryOnlyURLWithDefaultPort() throws {
    let txParsed = try ServerEndpointSetupHelper.parseURL(
      "http://100.64.0.10:9091?tenant=blue"
    ).get()
    #expect(txParsed.suggestedEngine == .transmission)
    #expect(txParsed.basePath == "/transmission/rpc?tenant=blue")

    var draft = ServerEndpointDraft(engine: .qbittorrent)
    ServerEndpointSetupHelper.applyParsedURL(txParsed, to: &draft)
    let profile = try draft.buildProfile()
    #expect(profile.engine == .transmission)
    #expect(profile.rpcPath == "/transmission/rpc?tenant=blue")
  }

  @Test("Direct draft buildProfile handles query-only pasted URL consistently")
  func directDraftBuildProfileHandlesQueryOnlyURL() throws {
    let txDraft = ServerEndpointDraft(
      engine: .transmission,
      host: "https://nas.example.com?tenant=blue"
    )
    let txProfile = try txDraft.buildProfile()
    #expect(txProfile.rpcPath == "/transmission/rpc?tenant=blue")

    let qbDraft = ServerEndpointDraft(
      engine: .qbittorrent,
      host: "https://nas.example.com?tenant=blue"
    )
    let qbProfile = try qbDraft.buildProfile()
    #expect(qbProfile.rpcPath == "/api/v2?tenant=blue")
  }

  @Test("Switching engines after applying query-only URL updates route and keeps query")
  func applyEngineChangePreservesQueryOnDefaultRoute() throws {
    let raw = "https://nas.example.com?tenant=blue"
    let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()

    var draft = ServerEndpointDraft(engine: .transmission)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)
    #expect(draft.basePath == "/transmission/rpc?tenant=blue")

    draft.applyEngineChange(.qbittorrent)
    let qbProfile = try draft.buildProfile()
    #expect(qbProfile.engine == .qbittorrent)
    #expect(qbProfile.rpcPath == "/api/v2?tenant=blue")

    var reverseDraft = ServerEndpointDraft(engine: .qbittorrent)
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &reverseDraft)
    #expect(reverseDraft.basePath == "/api/v2?tenant=blue")

    reverseDraft.applyEngineChange(.transmission)
    let txProfile = try reverseDraft.buildProfile()
    #expect(txProfile.engine == .transmission)
    #expect(txProfile.rpcPath == "/transmission/rpc?tenant=blue")
  }
}
