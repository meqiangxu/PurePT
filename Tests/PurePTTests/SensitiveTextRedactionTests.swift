import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Sensitive Text & Tracker URL Redaction")
struct SensitiveTextRedactionTests {
  private func makeTorrent(
    id: Int = 1,
    error: Int = 0,
    errorString: String = "",
    trackerStats: [TrackerStat] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID("t\(id)"),
      transmissionID: id,
      name: "Test.Release.2026.2160p",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 2_000_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: error,
      errorString: errorString,
      downloadDir: "/Volumes/PT/Downloads",
      addedDate: 1_700_000_000,
      trackerStats: trackerStats
    )
  }

  @Test("Query parameters redact all PT secret keys while preserving benign params")
  func queryParameterRedaction() {
    let requiredKeys = [
      "passkey",
      "torrent_pass",
      "pid",
      "auth",
      "authkey",
      "token",
      "key",
      "apikey",
      "api_key",
      "pk",
      "secret",
      "password",
      "passwd",
      "pwd",
      "sig",
      "sign",
    ]

    for key in requiredKeys {
      let secretVal = "secVal_\(key)_98765"
      let url = "https://tracker.example.org/announce?\(key)=\(secretVal)&ok=1&compact=1"
      let redacted = SensitiveTextRedactor.redactTrackerURL(url)
      #expect(!redacted.contains(secretVal), "Leaked secret for key \(key)")
      #expect(redacted.contains("\(key)=REDACTED"), "Expected \(key)=REDACTED in \(redacted)")
      #expect(redacted.contains("ok=1"))
      #expect(redacted.contains("compact=1"))
    }

    // Case preservation, compound keys, duplicate keys, fragment, and benign params
    let mixedURL =
      "https://tracker.example.org/announce?PASSKEY=upper1&TORRENT_PASS=tp2"
      + "&user_passkey=pref3&client_api_key=comp4&pid=dup1&pid=dup2"
      + "&rapid=1&design=2&monkey=3&numwant=50#passkey=fragSecret&view=1"
    let redactedMixed = SensitiveTextRedactor.redactTrackerURL(mixedURL)
    for leaked in ["upper1", "tp2", "pref3", "comp4", "dup1", "dup2", "fragSecret"] {
      #expect(!redactedMixed.contains(leaked))
    }
    #expect(redactedMixed.contains("PASSKEY=REDACTED"))
    #expect(redactedMixed.contains("TORRENT_PASS=REDACTED"))
    #expect(redactedMixed.contains("user_passkey=REDACTED"))
    #expect(redactedMixed.contains("client_api_key=REDACTED"))
    #expect(redactedMixed.contains("pid=REDACTED"))
    #expect(redactedMixed.contains("rapid=1"))
    #expect(redactedMixed.contains("design=2"))
    #expect(redactedMixed.contains("monkey=3"))
    #expect(redactedMixed.contains("numwant=50"))
    #expect(redactedMixed.contains("#passkey=REDACTED&view=1"))
  }

  @Test("Magnet links redact unencoded and percent-encoded tracker URLs")
  func magnetURIRedaction() {
    let unencoded =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https://pt.example.org/announce?passkey=rawmag11"
      + "&tr=https://gazelle.example.org/fedcba9876543210fedcba9876543210/announce"
    let redactedUnencoded = SensitiveTextRedactor.redactTrackerURL(unencoded)
    #expect(!redactedUnencoded.contains("rawmag11"))
    #expect(!redactedUnencoded.contains("fedcba9876543210fedcba9876543210"))
    #expect(redactedUnencoded.contains("passkey=REDACTED"))
    #expect(redactedUnencoded.contains("https://gazelle.example.org/REDACTED/announce"))
    #expect(redactedUnencoded.contains("xt=urn:btih:0123456789abcdef0123456789abcdef01234567"))

    let encoded =
      "magnet:?xt=urn:btih:abcdef0123456789abcdef0123456789abcdef01"
      + "&tr=https%3A%2F%2Fpt.example.org%2Fannounce%3Ftorrent_pass%3Dencmag22"
    let redactedEncoded = SensitiveTextRedactor.redactTrackerURL(encoded)
    #expect(!redactedEncoded.contains("encmag22"))
    #expect(redactedEncoded.contains("REDACTED"))
  }

  @Test("Path-embedded PT passkeys are redacted while benign paths are preserved")
  func pathEmbeddedPasskeyRedaction() {
    let gazelleToken = "0123456789abcdef0123456789abcdef"
    let unit3dToken = "Unit3dAlphaNumToken998877665544"
    let mamToken = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    let gazelleAnnounce = SensitiveTextRedactor.redactTrackerURL(
      "https://gazelle.example.org/\(gazelleToken)/announce"
    )
    #expect(gazelleAnnounce == "https://gazelle.example.org/REDACTED/announce")

    let gazelleScrape = SensitiveTextRedactor.redactTrackerURL(
      "https://gazelle.example.org/\(gazelleToken)/scrape"
    )
    #expect(gazelleScrape == "https://gazelle.example.org/REDACTED/scrape")

    let unit3dAnnounce = SensitiveTextRedactor.redactTrackerURL(
      "https://unit3d.example.org/announce/\(unit3dToken)"
    )
    #expect(unit3dAnnounce == "https://unit3d.example.org/announce/REDACTED")

    let unit3dScrape = SensitiveTextRedactor.redactTrackerURL(
      "https://unit3d.example.org/scrape/\(unit3dToken)"
    )
    #expect(unit3dScrape == "https://unit3d.example.org/scrape/REDACTED")

    let unit3dUIDAndPasskey = SensitiveTextRedactor.redactTrackerURL(
      "https://unit3d.example.org/announce/12345/\(unit3dToken)"
    )
    #expect(unit3dUIDAndPasskey == "https://unit3d.example.org/announce/REDACTED/REDACTED")

    let unit3dVersioned = SensitiveTextRedactor.redactTrackerURL(
      "https://unit3d.example.org/announce/v2/\(unit3dToken)"
    )
    #expect(unit3dVersioned == "https://unit3d.example.org/announce/v2/REDACTED")

    let mamAnnounce = SensitiveTextRedactor.redactTrackerURL(
      "https://t.myanonamouse.example/tracker.php/\(mamToken)/announce"
    )
    #expect(mamAnnounce == "https://t.myanonamouse.example/tracker.php/REDACTED/announce")

    let labeledPath = SensitiveTextRedactor.redactTrackerURL(
      "https://tracker.example.org/passkey/mySecretToken123/announce"
    )
    #expect(labeledPath == "https://tracker.example.org/passkey/REDACTED/announce")

    // Benign routing paths must remain intact.
    let benignURLs = [
      "https://tracker.example.org/announce",
      "https://tracker.example.org/tracker/announce",
      "https://tracker.example.org/api/v2/announce",
      "http://127.0.0.1:9091/transmission/rpc",
    ]
    for benign in benignURLs {
      #expect(SensitiveTextRedactor.redactTrackerURL(benign) == benign)
    }
  }

  @Test("URL userinfo is redacted while query @ values are preserved")
  func urlUserinfoRedaction() {
    #expect(
      SensitiveTextRedactor.redactTrackerURL("https://user:secret@tracker.example.org/announce")
        == "https://REDACTED:REDACTED@tracker.example.org/announce"
    )
    #expect(
      SensitiveTextRedactor.redactTrackerURL("udp://user:secret@tracker.example.org:6969/announce")
        == "udp://REDACTED:REDACTED@tracker.example.org:6969/announce"
    )
    #expect(
      SensitiveTextRedactor.redactTrackerURL("wss://tokenonly@tracker.example.org/announce")
        == "wss://REDACTED@tracker.example.org/announce"
    )
    #expect(
      SensitiveTextRedactor.redactTrackerURL("https://:secret@tracker.example.org/announce")
        == "https://REDACTED:REDACTED@tracker.example.org/announce"
    )
    #expect(
      SensitiveTextRedactor.redactTrackerURL(
        "https://tracker.example.org/announce?email=a@b.com&passkey=sec123"
      ) == "https://tracker.example.org/announce?email=a@b.com&passkey=REDACTED"
    )
  }

  @Test("Malformed and scheme-less URLs and displayHost fallback never leak secrets")
  func malformedURLAndDisplayHostFallback() {
    let badPort = SensitiveTextRedactor.redactTrackerURL(
      "https://user:secret@tracker.example.org:badport/0123456789abcdef0123456789abcdef/announce"
        + "?torrent_pass=abc"
    )
    #expect(!badPort.contains("secret"))
    #expect(!badPort.contains("0123456789abcdef0123456789abcdef"))
    #expect(!badPort.contains("abc"))
    #expect(
      badPort == "https://REDACTED:REDACTED@tracker.example.org:badport/REDACTED/announce"
        + "?torrent_pass=REDACTED"
    )

    let spacesInQuery = SensitiveTextRedactor.redactTrackerURL(
      "https://tracker.example.org/announce?passkey=secret with space&ok=1"
    )
    #expect(!spacesInQuery.contains("secret"))
    #expect(spacesInQuery == "https://tracker.example.org/announce?passkey=REDACTED&ok=1")

    let schemeless = SensitiveTextRedactor.redactTrackerURL(
      "user:pass@tracker.example.org/0123456789abcdef0123456789abcdef/announce?pid=123"
    )
    #expect(!schemeless.contains("pass"))
    #expect(!schemeless.contains("0123456789abcdef0123456789abcdef"))
    #expect(!schemeless.contains("123"))
    #expect(schemeless == "REDACTED:REDACTED@tracker.example.org/REDACTED/announce?pid=REDACTED")

    let malformedTracker = TrackerStat(
      id: 1,
      announce: "https://tracker.example.org:badport/0123456789abcdef0123456789abcdef/announce",
      host: "user:hostpass@tracker.example.org:badport"
    )
    #expect(!malformedTracker.displayHost.contains("hostpass"))
    #expect(malformedTracker.displayHost == "REDACTED:REDACTED@tracker.example.org:badport")

    let emptyHostTracker = TrackerStat(
      id: 2,
      announce: "https://tracker.example.org:badport/announce?passkey=fallbackSecret",
      host: ""
    )
    #expect(!emptyHostTracker.displayHost.contains("fallbackSecret"))
    #expect(emptyHostTracker.displayHost.contains("passkey=REDACTED"))
  }

  @Test("Cards, Inspector, Table Tooltip, and Torrent models redact all secret forms")
  func uiPresentationAndModelRedaction() {
    let gazelleToken = "abcdef0123456789abcdef0123456789"
    let unit3dToken = "Unit3dSecretToken9876543210"
    let failingTracker = TrackerStat(
      id: 10,
      announce: "https://alice:pw1@pt.example.org/\(gazelleToken)/announce?torrent_pass=tp1",
      host: "pt.example.org",
      lastAnnounceSucceeded: false,
      lastAnnounceResult:
        "Timeout contacting https://bob:pw2@pt.example.org/announce/\(unit3dToken)"
        + "?pid=pidsecret1&secret=sec2",
      hasAnnounced: true
    )

    // 1. Direct errorString torrent (Cards + Inspector Overview + Table Tooltip)
    let directErrorTorrent = makeTorrent(
      id: 1,
      error: 2,
      errorString:
        "Tracker rejected (https://carol:pw3@pt.example.org/\(gazelleToken)/announce"
        + "?torrent_pass=tp3&pid=pid3).",
      trackerStats: [failingTracker]
    )

    let displayError = directErrorTorrent.displayErrorMessage ?? ""
    for leaked in ["pw3", gazelleToken, "tp3", "pid3"] {
      #expect(!displayError.contains(leaked))
    }
    #expect(displayError.contains("REDACTED:REDACTED@pt.example.org/REDACTED/announce"))
    #expect(displayError.contains("torrent_pass=REDACTED"))
    #expect(displayError.contains("pid=REDACTED"))

    let cardBanner = TorrentRowPresentation.errorBannerText(for: directErrorTorrent) ?? ""
    for leaked in ["pw3", gazelleToken, "tp3", "pid3"] {
      #expect(!cardBanner.contains(leaked))
    }
    #expect(cardBanner.hasPrefix("Tracker Error: "))
    #expect(cardBanner.contains("torrent_pass=REDACTED"))

    let inspectorOverview =
      TorrentInspectorPresentation.overviewErrorMessage(for: directErrorTorrent) ?? ""
    for leaked in ["pw3", gazelleToken, "tp3", "pid3"] {
      #expect(!inspectorOverview.contains(leaked))
    }
    #expect(inspectorOverview.contains("pid=REDACTED"))

    let tableTooltip = TorrentTableCellPresentation.errorTooltip(for: directErrorTorrent) ?? ""
    for leaked in ["pw3", gazelleToken, "tp3", "pid3"] {
      #expect(!tableTooltip.contains(leaked))
    }
    #expect(tableTooltip.contains("torrent_pass=REDACTED"))

    // 2. Empty errorString fallback to failingTracker.lastAnnounceResult
    let fallbackErrorTorrent = makeTorrent(
      id: 2,
      error: 2,
      errorString: "",
      trackerStats: [failingTracker]
    )
    let fallbackDisplay = fallbackErrorTorrent.displayErrorMessage ?? ""
    for leaked in ["pw2", unit3dToken, "pidsecret1", "sec2"] {
      #expect(!fallbackDisplay.contains(leaked))
    }
    #expect(fallbackDisplay.contains("REDACTED:REDACTED@pt.example.org/announce/REDACTED"))
    #expect(fallbackDisplay.contains("pid=REDACTED"))
    #expect(fallbackDisplay.contains("secret=REDACTED"))

    // 3. Inspector Trackers tab helpers
    let trackerURL = TorrentInspectorPresentation.trackerAnnounceURL(for: failingTracker)
    #expect(!trackerURL.contains("pw1"))
    #expect(!trackerURL.contains(gazelleToken))
    #expect(!trackerURL.contains("tp1"))
    #expect(
      trackerURL
        == "https://REDACTED:REDACTED@pt.example.org/REDACTED/announce?torrent_pass=REDACTED")

    let trackerResult =
      TorrentInspectorPresentation.trackerAnnounceResult(for: failingTracker) ?? ""
    #expect(!trackerResult.contains("pw2"))
    #expect(!trackerResult.contains(unit3dToken))
    #expect(!trackerResult.contains("pidsecret1"))
    #expect(!trackerResult.contains("sec2"))
    #expect(trackerResult.contains("REDACTED:REDACTED@pt.example.org/announce/REDACTED"))

    // 4. Table tooltip when error == 0 and tracker failed announce
    let announceOnlyTorrent = makeTorrent(
      id: 3,
      error: 0,
      errorString: "",
      trackerStats: [failingTracker]
    )
    let announceTooltip = TorrentTableCellPresentation.errorTooltip(for: announceOnlyTorrent) ?? ""
    #expect(!announceTooltip.contains("pw2"))
    #expect(!announceTooltip.contains(unit3dToken))
    #expect(!announceTooltip.contains("pidsecret1"))
    #expect(!announceTooltip.contains("sec2"))
    #expect(announceTooltip.contains("pt.example.org"))

    // 5. Non-ASCII tracker messages remain intact
    let nonASCIITorrent = makeTorrent(
      id: 4,
      error: 2,
      errorString:
        "超过连接数限制！请访问 https://pt.example.org/announce?passkey=cnsecret 核查"
    )
    let nonASCIIDisplay = nonASCIITorrent.displayErrorMessage ?? ""
    #expect(nonASCIIDisplay.contains("超过连接数限制！"))
    #expect(!nonASCIIDisplay.contains("cnsecret"))
    #expect(nonASCIIDisplay.contains("passkey=REDACTED"))
  }

  @Test("Redaction is idempotent across URLs and free text")
  func redactionIsIdempotent() {
    let inputs = [
      "https://alice:secret@pt.example.org/0123456789abcdef0123456789abcdef/announce"
        + "?passkey=abc&ok=1",
      "GET /announce/unit3dSecretToken999 failed; Authorization: Bearer secretJwt123; pid=42",
      "user:pass@tracker.example.org/announce/secret99?torrent_pass=tp99",
      "超过连接数限制！您只可同时从一处下载",
      "tracker.example.org/0123456789abcdef0123456789abcdef/announce",
      "Invalid passkey: 0123456789abcdef0123456789abcdef",
      "{\"passkey\":\"0123456789abcdef\",\"pid\":123456,\"ok\":true}",
      "Invalid passkey 0123456789abcdef0123456789abcdef",
      "passkey=\"secret123\"",
    ]

    for input in inputs {
      let onceURL = SensitiveTextRedactor.redactTrackerURL(input)
      let twiceURL = SensitiveTextRedactor.redactTrackerURL(onceURL)
      #expect(onceURL == twiceURL)

      let onceText = SensitiveTextRedactor.redactSensitiveText(input)
      let twiceText = SensitiveTextRedactor.redactSensitiveText(onceText)
      #expect(onceText == twiceText)
    }
  }

  @Test("Schemeless host/path URLs redact tracker tokens while preserving benign paths")
  func schemelessHostURLRedaction() {
    let gazelle =
      "Failed to connect to tracker.example.org/0123456789abcdef0123456789abcdef/announce"
    let redactedGazelle = SensitiveTextRedactor.redactSensitiveText(gazelle)
    #expect(!redactedGazelle.contains("0123456789abcdef0123456789abcdef"))
    #expect(redactedGazelle.contains("tracker.example.org/REDACTED/announce"))

    let unit3d = "Error from unit3d.example.org:8443/announce/unit3dSecretToken999."
    let redactedUnit3d = SensitiveTextRedactor.redactSensitiveText(unit3d)
    #expect(!redactedUnit3d.contains("unit3dSecretToken999"))
    #expect(redactedUnit3d.contains("unit3d.example.org:8443/announce/REDACTED."))

    let mam = "Rejected by t.myanonamouse.example/tracker.php/mamSecretHex123456/announce"
    let redactedMAM = SensitiveTextRedactor.redactSensitiveText(mam)
    #expect(!redactedMAM.contains("mamSecretHex123456"))
    #expect(redactedMAM.contains("t.myanonamouse.example/tracker.php/REDACTED/announce"))

    let ipv4 = "Timeout on 192.168.1.50:8080/0123456789abcdef0123456789abcdef/announce"
    let redactedIPv4 = SensitiveTextRedactor.redactSensitiveText(ipv4)
    #expect(!redactedIPv4.contains("0123456789abcdef0123456789abcdef"))
    #expect(redactedIPv4.contains("192.168.1.50:8080/REDACTED/announce"))

    let benign = "Missing file release.2026.mkv/sample.mkv on disk"
    #expect(SensitiveTextRedactor.redactSensitiveText(benign) == benign)
  }

  @Test("Colon, JSON, space, and quoted-equals secrets redact without prose false positives")
  func structuredAndProseSecretRedaction() {
    let colonHex = "Invalid passkey: 0123456789abcdef0123456789abcdef"
    let redactedColon = SensitiveTextRedactor.redactSensitiveText(colonHex)
    #expect(redactedColon == "Invalid passkey: REDACTED")

    let jsonPayload =
      "{\"passkey\":\"0123456789abcdef\",\"torrent_pass\":\"tpSecret99\","
      + "\"pid\":123456,\"ok\":true}"
    let redactedJSON = SensitiveTextRedactor.redactSensitiveText(jsonPayload)
    #expect(!redactedJSON.contains("0123456789abcdef"))
    #expect(!redactedJSON.contains("tpSecret99"))
    #expect(!redactedJSON.contains("123456"))
    #expect(redactedJSON.contains("\"passkey\":\"REDACTED\""))
    #expect(redactedJSON.contains("\"torrent_pass\":\"REDACTED\""))
    #expect(redactedJSON.contains("\"pid\":REDACTED"))
    #expect(redactedJSON.contains("\"ok\":true"))

    let spaceHex = "Invalid passkey 0123456789abcdef0123456789abcdef"
    #expect(SensitiveTextRedactor.redactSensitiveText(spaceHex) == "Invalid passkey REDACTED")

    let spaceQuoted = "Invalid passkey 'mysecret'"
    #expect(SensitiveTextRedactor.redactSensitiveText(spaceQuoted) == "Invalid passkey 'REDACTED'")

    let quotedEquals = "passkey=\"secret123\"&ok=1"
    #expect(SensitiveTextRedactor.redactSensitiveText(quotedEquals) == "passkey=\"REDACTED\"&ok=1")

    let benignInputs = [
      "Authentication failed (HTTP 401). Check your RPC username and password in Settings.",
      "Invalid passkey provided",
      "Passkey not found",
      "Passkey: invalid",
      "Secret Release",
      "Unregistered torrent pass",
      "Authorization: Bearer secretJwt123".replacingOccurrences(
        of: "secretJwt123",
        with: "REDACTED"
      ),
    ]
    for benign in benignInputs {
      #expect(SensitiveTextRedactor.redactSensitiveText(benign) == benign)
    }
  }

  @Test("Redacts qBittorrent 5.2 QBT_SID_<port> cookies across header and base64 formats")
  func qBittorrentPortQualifiedCookieRedaction() {
    let token = "wwyTQFAs/2jqVyWdkTDCBlcdBkm3H1FO=="
    for nested in [
      "http:headers=\"Cookie: QBT_SID_8080=\(token)\"",
      "{\"message\":\"Cookie='theme=dark; QBT_SID_8080=\(token)'\"}",
    ] {
      let expected = nested.replacingOccurrences(of: token, with: "REDACTED")
      #expect(SensitiveTextRedactor.redactSensitiveText(nested) == expected)
    }

    let cookieHeader = "Cookie: QBT_SID_8080=\(token); theme=dark"
    let redactedCookie = SensitiveTextRedactor.redactSensitiveText(cookieHeader)
    #expect(!redactedCookie.contains(token))
    #expect(redactedCookie == "Cookie: QBT_SID_8080=REDACTED; theme=dark")

    let compactHeader = "Set-Cookie:QBT_SID_9090=\(token); HttpOnly; Path=/"
    let redactedCompact = SensitiveTextRedactor.redactSensitiveText(compactHeader)
    #expect(!redactedCompact.contains(token))
    #expect(redactedCompact == "Set-Cookie:QBT_SID_9090=REDACTED; HttpOnly; Path=/")

    let jsonCookie = "{\"Cookie\":\"QBT_SID_8080=\(token); theme=dark\"}"
    let redactedJSONCookie = SensitiveTextRedactor.redactSensitiveText(jsonCookie)
    #expect(!redactedJSONCookie.contains(token))
    #expect(redactedJSONCookie == "{\"Cookie\":\"QBT_SID_8080=REDACTED; theme=dark\"}")

    let jsonSetCookie = "{\"Set-Cookie\":\"QBT_SID_8080=\(token); HttpOnly; Path=/\"}"
    let redactedJSONSetCookie = SensitiveTextRedactor.redactSensitiveText(jsonSetCookie)
    #expect(!redactedJSONSetCookie.contains(token))
    #expect(redactedJSONSetCookie == "{\"Set-Cookie\":\"QBT_SID_8080=REDACTED; HttpOnly; Path=/\"}")
  }
}
