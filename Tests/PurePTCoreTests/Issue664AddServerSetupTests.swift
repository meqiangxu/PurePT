import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #664 Add Server Setup Tests")
struct Issue664AddServerSetupTests {
  @Test("Parses HTTPS Transmission URL with custom port and RPC path")
  func parsesTransmissionHTTPSURL() throws {
    let result = ServerEndpointSetupHelper.parseURL(
      "https://bt.example.com:8443/transmission/rpc"
    )
    let parsed = try result.get()
    #expect(parsed.useHTTPS)
    #expect(parsed.host == "bt.example.com")
    #expect(parsed.port == 8443)
    #expect(parsed.basePath == "/transmission/rpc")
    #expect(parsed.suggestedEngine == .transmission)
    #expect(!parsed.hadStrippedCredentials)
    #expect(parsed.strippedUserinfoUsername == nil)
  }

  @Test("Parses Tailscale HTTP qBittorrent URL and defaults path")
  func parsesTailscaleQBittorrentURL() throws {
    let result = ServerEndpointSetupHelper.parseURL("http://100.64.0.10:8080")
    let parsed = try result.get()
    #expect(!parsed.useHTTPS)
    #expect(parsed.host == "100.64.0.10")
    #expect(parsed.port == 8080)
    #expect(parsed.basePath == "/api/v2")
    #expect(parsed.suggestedEngine == .qbittorrent)
    #expect(!parsed.hadStrippedCredentials)
  }

  @Test("Parses IPv6 URLs and custom reverse-proxy subpaths")
  func parsesIPv6AndSubpaths() throws {
    let txResult = ServerEndpointSetupHelper.parseURL(
      "http://[fd7a:115c:a1e0::1]:9091/apps/transmission/rpc"
    )
    let tx = try txResult.get()
    #expect(!tx.useHTTPS)
    #expect(tx.host == "[fd7a:115c:a1e0::1]")
    #expect(tx.port == 9091)
    #expect(tx.basePath == "/apps/transmission/rpc")
    #expect(tx.suggestedEngine == .transmission)

    let qbResult = ServerEndpointSetupHelper.parseURL(
      "https://[2001:db8::1]/qbit"
    )
    let qb = try qbResult.get()
    #expect(qb.useHTTPS)
    #expect(qb.host == "[2001:db8::1]")
    #expect(qb.port == 443)
    #expect(qb.basePath == "/qbit")
    #expect(qb.suggestedEngine == .qbittorrent)
  }

  @Test("Strips embedded userinfo password without leaking it")
  func stripsEmbeddedCredentials() throws {
    let secret = "super-secret-pw-664"
    let raw = "https://alice:\(secret)@nas.example.com:8443/qbit/api/v2"
    let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()

    #expect(parsed.hadStrippedCredentials)
    #expect(parsed.strippedUserinfoUsername == "alice")
    #expect(parsed.host == "nas.example.com")
    #expect(parsed.port == 8443)
    #expect(parsed.basePath == "/qbit/api/v2")
    #expect(parsed.suggestedEngine == .qbittorrent)
    #expect(!String(describing: parsed).contains(secret))

    var draft = ServerEndpointDraft(
      engine: .transmission,
      username: "existing-user",
      password: "existing-password",
      credentialMode: .keepExisting,
      hasStoredPassword: true
    )
    ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)

    #expect(draft.engine == .qbittorrent)
    #expect(draft.username == "existing-user")
    #expect(draft.password == "existing-password")
    #expect(draft.credentialMode == .keepExisting)
    #expect(draft.hasStoredPassword)
  }

  @Test("Rejects empty, unsupported, malformed, and sensitive URLs")
  func rejectsInvalidURLs() {
    #expect(ServerEndpointSetupHelper.parseURL("   ") == .failure(.emptyURL))
    #expect(
      ServerEndpointSetupHelper.parseURL("ftp://nas.local/files")
        == .failure(.unsupportedScheme("ftp"))
    )
    #expect(
      ServerEndpointSetupHelper.parseURL("https://nas.local:99999/rpc")
        == .failure(.invalidPort)
    )
    #expect(
      ServerEndpointSetupHelper.parseURL("https://nas.local/transmission/rpc#frag")
        == .failure(.invalidBasePath)
    )
    #expect(
      ServerEndpointSetupHelper.parseURL("https://nas.local/transmission/rpc?passkey=abc123")
        == .failure(.sensitivePathOrQuery)
    )
    #expect(
      ServerEndpointSetupHelper.parseURL("https://nas.example.com\\@evil.com/rpc")
        == .failure(.invalidURL)
    )
    #expect(
      ServerEndpointSetupHelper.parseURL("https://[not-ipv6]:8080/api/v2")
        == .failure(.invalidURL)
    )
  }

  @Test("Drops percent-encoded passwords and bearer tokens from userinfo username")
  func dropsPercentEncodedPasswordsAndTokens() throws {
    let encoded = try ServerEndpointSetupHelper.parseURL(
      "https://alice%3Asupersecret664@nas.example.com:8443/transmission/rpc"
    ).get()
    #expect(encoded.hadStrippedCredentials)
    #expect(encoded.strippedUserinfoUsername == nil)
    #expect(!String(describing: encoded).contains("supersecret664"))

    let token = String(repeating: "aB3_", count: 7)
    let bareToken = try ServerEndpointSetupHelper.parseURL(
      "https://\(token)@nas.example.com:8443/transmission/rpc"
    ).get()
    #expect(bareToken.hadStrippedCredentials)
    #expect(bareToken.strippedUserinfoUsername == nil)
    #expect(!String(describing: bareToken).contains(token))
  }

  @Test("Origin-only URLs without default engine port preserve Transmission RPC path")
  func originOnlyURLPreservesExistingPath() throws {
    for raw in [
      "https://bt.example.com",
      "https://bt.example.com:8443",
      "http://100.64.0.10:9092",
    ] {
      let parsed = try ServerEndpointSetupHelper.parseURL(raw).get()
      #expect(!parsed.hasExplicitPath)
      #expect(parsed.suggestedEngine == nil)

      var draft = ServerEndpointDraft(engine: .transmission)
      ServerEndpointSetupHelper.applyParsedURL(parsed, to: &draft)
      #expect(draft.engine == .transmission)
      #expect(draft.basePath == "/transmission/rpc")

      var customDraft = ServerEndpointDraft(
        engine: .transmission,
        basePath: "/custom/rpc"
      )
      ServerEndpointSetupHelper.applyParsedURL(parsed, to: &customDraft)
      #expect(customDraft.basePath == "/custom/rpc")
    }
  }

  @Test("Applies LAN HTTP and HTTPS reverse proxy presets without losing credentials")
  func appliesPresetsAndPlaceholders() {
    #expect(ServerEndpointSetupHelper.portPlaceholder(for: .transmission) == "9091")
    #expect(ServerEndpointSetupHelper.pathPlaceholder(for: .transmission) == "/transmission/rpc")
    #expect(ServerEndpointSetupHelper.portPlaceholder(for: .qbittorrent) == "8080")
    #expect(ServerEndpointSetupHelper.pathPlaceholder(for: .qbittorrent) == "/")

    var draft = ServerEndpointDraft(
      name: "Home Box",
      engine: .qbittorrent,
      host: "100.64.0.20",
      username: "admin",
      password: "keep-me",
      credentialMode: .replace
    )

    ServerEndpointSetupHelper.applyPreset(.httpsReverseProxy, to: &draft)
    #expect(draft.useHTTPS)
    #expect(draft.portText == "443")
    #expect(draft.basePath == "/api/v2")
    #expect(draft.host == "100.64.0.20")
    #expect(draft.password == "keep-me")

    ServerEndpointSetupHelper.applyPreset(.lanHTTP, to: &draft)
    #expect(!draft.useHTTPS)
    #expect(draft.portText == "8080")
    #expect(draft.basePath == "/api/v2")
    #expect(draft.name == "Home Box")
    #expect(draft.username == "admin")
  }

  @Test("Exposes concise actionable next-step hints on diagnoses")
  func diagnosisNextStepHints() {
    let kinds: [ServerConnectionFailureKind] = [
      .localNetworkPermissionDenied,
      .unreachableHost,
      .timeout,
      .certificateFailure,
      .invalidCredentials,
      .accessForbidden,
    ]
    L10n.withLanguageMode(.english) {
      for kind in kinds {
        let diagnosis = ServerConnectionDiagnosis(
          kind: kind,
          title: "Title",
          message: "Message",
          detail: "",
          recoverySteps: [],
          actions: [.retry]
        )
        let hint = diagnosis.quickNextStepHint
        #expect(hint != nil)
        #expect(!(hint ?? "").isEmpty)
      }
      let localNet = ServerConnectionDiagnosis(
        kind: .localNetworkPermissionDenied,
        title: "Title",
        message: "Message",
        detail: "",
        recoverySteps: [],
        actions: [.retry]
      )
      #expect(localNet.quickNextStepHint?.contains("Local Network") == true)

      let cert = ServerConnectionDiagnosis(
        kind: .certificateFailure,
        title: "Title",
        message: "Message",
        detail: "",
        recoverySteps: [],
        actions: [.retry]
      )
      #expect(cert.quickNextStepHint?.contains("CA") == true)

      let unknown = ServerConnectionDiagnosis(
        kind: .unknown,
        title: "Title",
        message: "Message",
        detail: "",
        recoverySteps: [],
        actions: [.retry]
      )
      #expect(unknown.quickNextStepHint == nil)
    }
  }

  @Test("Password-free macOS JSON import fills draft metadata and rejects passwords")
  func macOSImportHandoffIsPasswordFree() throws {
    let preview = ServerConnectionListImporter.preview(
      jsonText: ServerConnectionListImporter.syntheticExampleJSON,
      existingProfiles: []
    )
    #expect(preview.globalErrors.isEmpty)
    let candidate = try #require(preview.rows.first?.candidate)

    var draft = ServerEndpointDraft(password: "typed-locally")
    ServerEndpointSetupHelper.applyConnectionCandidate(candidate, to: &draft)

    #expect(draft.name == "Home NAS (HTTPS Proxy)")
    #expect(draft.engine == .transmission)
    #expect(draft.host == "nas.example.com")
    #expect(draft.portText == "443")
    #expect(draft.basePath == "/apps/transmission/rpc")
    #expect(draft.useHTTPS)
    #expect(draft.password == "typed-locally")

    let jsonWithPassword = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Bad Entry",
            "endpoint": "https://nas.example.com/transmission/rpc",
            "password": "must-be-rejected"
          }
        ]
      }
      """
    let rejected = ServerConnectionListImporter.preview(
      jsonText: jsonWithPassword,
      existingProfiles: []
    )
    #expect(rejected.rows.first?.candidate == nil)
    #expect(!(rejected.rows.first?.errors.isEmpty ?? true))
  }
}
