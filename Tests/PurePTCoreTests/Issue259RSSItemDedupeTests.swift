import CryptoKit
import Foundation
import PurePTCore
import Testing

@Suite("Issue #259 RSS Item Deduplication Identity")
struct Issue259RSSItemDedupeTests {
  private static func isSHA256Hex(_ value: String) -> Bool {
    guard value.count == 64 else { return false }
    return value.utf8.allSatisfy { byte in
      (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
    }
  }

  private static func sha256Hex(_ value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  @Test("Path UUIDs, 40-char infohashes, and 16+-char slugs produce distinct dedupe keys")
  func distinctPathIdentifiersStayUnique() {
    let uuidA = "https://tracker.example/torrent/550e8400-e29b-41d4-a716-446655440000"
    let uuidB = "https://tracker.example/torrent/6ba7b810-9dad-11d1-80b4-00c04fd430c8"
    let hashA = "https://tracker.example/torrent/0123456789abcdef0123456789abcdef01234567"
    let hashB = "https://tracker.example/torrent/fedcba9876543210fedcba9876543210fedcba98"
    let slugA = "https://tracker.example/torrent/releaseAlpha2026abc"
    let slugB = "https://tracker.example/torrent/releaseBravo2026xyz"

    let pairs = [(uuidA, uuidB), (hashA, hashB), (slugA, slugB)]
    for (urlA, urlB) in pairs {
      let keyA = RSSFeedItem.makeDedupeKey(
        guid: urlA,
        downloadURL: nil,
        link: nil,
        title: "Identical Title"
      )
      let keyB = RSSFeedItem.makeDedupeKey(
        guid: urlB,
        downloadURL: nil,
        link: nil,
        title: "Identical Title"
      )
      #expect(Self.isSHA256Hex(keyA))
      #expect(Self.isSHA256Hex(keyB))
      #expect(keyA != keyB)

      // Title edits must not churn keys when the URL identifier is intact.
      let keyAEdited = RSSFeedItem.makeDedupeKey(
        guid: urlA,
        downloadURL: nil,
        link: nil,
        title: "Identical Title [FREE]"
      )
      #expect(keyA == keyAEdited)
    }
  }

  @Test("Passkey rotation preserves dedupe keys across UUIDs, infohashes, and slugs")
  func passkeyRotationAcrossAllThreePatterns() {
    let identifiers: [(name: String, first: String, second: String)] = [
      (
        "uuid",
        "550e8400-e29b-41d4-a716-446655440000",
        "6ba7b810-9dad-11d1-80b4-00c04fd430c8"
      ),
      (
        "infohash",
        "0123456789abcdef0123456789abcdef01234567",
        "fedcba9876543210fedcba9876543210fedcba98"
      ),
      (
        "slug",
        "ubuntu2604desktop1",
        "debian1301server99"
      ),
    ]

    let oldKey = "oldsecretkey001122334455"
    let newKey = "newsecretkey998877665544"

    for entry in identifiers {
      let templates: [(String) -> String] = [
        { key in "https://tracker.example/torrent/\(entry.first)?passkey=\(key)" },
        { key in "https://tracker.example/torrent/\(entry.first)?torrent_pass=\(key)" },
        { key in "https://tracker.example/passkey/\(key)/torrent/\(entry.first)" },
        { key in "https://tracker.example/rsskey/\(key)/torrent/\(entry.first)" },
        { key in "https://tracker.example/dlkey/\(key)/torrent/\(entry.first)" },
        { key in "https://tracker.example/torrent/\(entry.first)/passkey/\(key)" },
        { key in "https://user:\(key)@tracker.example/torrent/\(entry.first)" },
      ]

      for makeURL in templates {
        let oldURL = makeURL(oldKey)
        let newURL = makeURL(newKey)
        let dedupeOld = RSSFeedItem.makeDedupeKey(
          guid: oldURL,
          downloadURL: nil,
          link: nil,
          title: "Release \(entry.name)"
        )
        let dedupeNew = RSSFeedItem.makeDedupeKey(
          guid: newURL,
          downloadURL: nil,
          link: nil,
          title: "Release \(entry.name) [FREE]"
        )
        #expect(Self.isSHA256Hex(dedupeOld))
        #expect(dedupeOld == dedupeNew)
        #expect(!dedupeOld.contains(oldKey))
        #expect(!dedupeNew.contains(newKey))
      }

      // Same passkey with a different identifier must still produce a distinct key.
      let idOld = RSSFeedItem.makeDedupeKey(
        guid: "https://tracker.example/passkey/\(oldKey)/torrent/\(entry.first)",
        downloadURL: nil,
        link: nil,
        title: "Same Title"
      )
      let idOther = RSSFeedItem.makeDedupeKey(
        guid: "https://tracker.example/passkey/\(oldKey)/torrent/\(entry.second)",
        downloadURL: nil,
        link: nil,
        title: "Same Title"
      )
      #expect(idOld != idOther)

      let queryOld = RSSFeedItem.makeDedupeKey(
        guid: "https://tracker.example/torrent/\(entry.first)?passkey=\(oldKey)",
        downloadURL: nil,
        link: nil,
        title: "Same Title"
      )
      let queryOther = RSSFeedItem.makeDedupeKey(
        guid: "https://tracker.example/torrent/\(entry.second)?passkey=\(oldKey)",
        downloadURL: nil,
        link: nil,
        title: "Same Title"
      )
      #expect(queryOld != queryOther)
    }
  }

  @Test("Title and candidate fallbacks trigger when redaction strips all distinguishing components")
  func fallbackWhenRedactedURLLosesDistinguishingComponents() {
    let oldPass = "oldannouncepass11223344"
    let newPass = "newannouncepass99887766"

    let strippedURLTemplates: [(String) -> String] = [
      { key in "https://tracker.example/announce/\(key)" },
      { key in "https://tracker.example/\(key)/announce" },
      { key in "https://tracker.example/tracker.php/\(key)/announce" },
      { key in "https://tracker.example/passkey/\(key)" },
      { key in "https://tracker.example/passkey/\(key)/download" },
      { key in "https://tracker.example/download.php?passkey=\(key)" },
      { key in "https://tracker.example/dl?passkey=\(key)" },
      { key in "https://tracker.example/rss?rsskey=\(key)" },
      { key in "https://tracker.example:badport/announce/\(key)" },
      { key in "https://user:\(key)@tracker.example/announce" },
      { key in "#passkey=\(key)" },
    ]

    for makeURL in strippedURLTemplates {
      let itemA = RSSFeedItem.makeDedupeKey(
        guid: makeURL(oldPass),
        downloadURL: nil,
        link: nil,
        title: "Episode.01.1080p"
      )
      let itemB = RSSFeedItem.makeDedupeKey(
        guid: makeURL(oldPass),
        downloadURL: nil,
        link: nil,
        title: "Episode.02.1080p"
      )
      let itemARotated = RSSFeedItem.makeDedupeKey(
        guid: makeURL(newPass),
        downloadURL: nil,
        link: nil,
        title: "Episode.01.1080p"
      )
      #expect(Self.isSHA256Hex(itemA))
      #expect(Self.isSHA256Hex(itemB))
      #expect(itemA != itemB)
      #expect(itemA == itemARotated)
      #expect(!itemA.contains(oldPass))
      #expect(!itemARotated.contains(newPass))
    }

    // Falls back to downloadURL/link before title when guid loses distinguishing components.
    let viaDownloadA = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/announce/\(oldPass)",
      downloadURL: "https://tracker.example/torrent/550e8400-e29b-41d4-a716-446655440000"
        + "?passkey=\(oldPass)",
      link: nil,
      title: "Show S01E01"
    )
    let viaDownloadRotatedAndRetitled = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/announce/\(newPass)",
      downloadURL: "https://tracker.example/torrent/550e8400-e29b-41d4-a716-446655440000"
        + "?passkey=\(newPass)",
      link: nil,
      title: "Show S01E01 [FREE]"
    )
    let viaDownloadOther = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/announce/\(oldPass)",
      downloadURL: "https://tracker.example/torrent/6ba7b810-9dad-11d1-80b4-00c04fd430c8"
        + "?passkey=\(oldPass)",
      link: nil,
      title: "Show S01E01"
    )
    #expect(viaDownloadA == viaDownloadRotatedAndRetitled)
    #expect(viaDownloadA != viaDownloadOther)

    let viaLinkA = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/passkey/\(oldPass)",
      downloadURL: "https://tracker.example/download.php?passkey=\(oldPass)",
      link: "https://tracker.example/details.php?id=101&passkey=\(oldPass)",
      title: "Movie A"
    )
    let viaLinkRotated = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/passkey/\(newPass)",
      downloadURL: "https://tracker.example/download.php?passkey=\(newPass)",
      link: "https://tracker.example/details.php?id=101&passkey=\(newPass)",
      title: "Movie A [2x]"
    )
    #expect(viaLinkA == viaLinkRotated)

    // Empty title fallback still returns a valid SHA-256 hex digest.
    let emptyTitleKey = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example/announce/\(oldPass)",
      downloadURL: nil,
      link: nil,
      title: "   "
    )
    #expect(emptyTitleKey == Self.sha256Hex("https://tracker.example/announce/REDACTED"))

    // Title containing a secret query URL is redacted before hashing.
    let titleSecretOld = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "https://tracker.example/details.php?id=7&passkey=\(oldPass)"
    )
    let titleSecretNew = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "https://tracker.example/details.php?id=7&passkey=\(newPass)"
    )
    #expect(titleSecretOld == titleSecretNew)

    // Existing ?id=...&passkey=... key format remains unchanged.
    let legacyKey = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example.org/details.php?id=42&passkey=oldpasskey111",
      downloadURL: nil,
      link: nil,
      title: "Release"
    )
    #expect(
      legacyKey == Self.sha256Hex("https://tracker.example.org/details.php?id=42&passkey=REDACTED")
    )
  }

  @Test("Magnet URIs keep xt identity while broken magnets fall back to title")
  func magnetIdentityAndFallback() {
    let oldPass = "oldmagnetpass1234"
    let newPass = "newmagnetpass5678"
    let magnetA =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.example%2F\(oldPass)%2Fannounce"
    let magnetARotated =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.example%2F\(newPass)%2Fannounce"
    let magnetB =
      "magnet:?xt=urn:btih:fedcba9876543210fedcba9876543210fedcba98"
      + "&tr=https%3A%2F%2Ftracker.example%2F\(oldPass)%2Fannounce"

    let keyA = RSSFeedItem.makeDedupeKey(
      guid: magnetA,
      downloadURL: nil,
      link: nil,
      title: "Same Title"
    )
    let keyARotated = RSSFeedItem.makeDedupeKey(
      guid: magnetARotated,
      downloadURL: nil,
      link: nil,
      title: "Same Title [FREE]"
    )
    let keyB = RSSFeedItem.makeDedupeKey(
      guid: magnetB,
      downloadURL: nil,
      link: nil,
      title: "Same Title"
    )
    #expect(keyA == keyARotated)
    #expect(keyA != keyB)

    let brokenA = RSSFeedItem.makeDedupeKey(
      guid: "magnet:?tr=https%3A%2F%2Ftracker.example%2F\(oldPass)%2Fannounce",
      downloadURL: nil,
      link: nil,
      title: "Release One"
    )
    let brokenARotated = RSSFeedItem.makeDedupeKey(
      guid: "magnet:?tr=https%3A%2F%2Ftracker.example%2F\(newPass)%2Fannounce",
      downloadURL: nil,
      link: nil,
      title: "Release One"
    )
    let brokenB = RSSFeedItem.makeDedupeKey(
      guid: "magnet:?tr=https%3A%2F%2Ftracker.example%2F\(oldPass)%2Fannounce",
      downloadURL: nil,
      link: nil,
      title: "Release Two"
    )
    #expect(brokenA == brokenARotated)
    #expect(brokenA != brokenB)
  }

  @Test("Parsed RSS feed items stay unseen after baseline and seenItemKeys persist only SHA-256")
  func rssRuleEngineAndPersistedSeenKeys() throws {
    let secret = "superSecretPasskey99887766"
    let baseURL = "https://tracker.example"
    let uuidA = "550e8400-e29b-41d4-a716-446655440000"
    let uuidB = "6ba7b810-9dad-11d1-80b4-00c04fd430c8"
    let hashA = "0123456789abcdef0123456789abcdef01234567"
    let hashB = "fedcba9876543210fedcba9876543210fedcba98"
    let slugA = "releaseSlug2026abc"
    let slugB = "releaseSlug2026xyz"
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Tracker Feed</title>
          <item>
            <title>Release UUID One</title>
            <guid>\(baseURL)/torrent/\(uuidA)</guid>
            <enclosure
              url="\(baseURL)/passkey/\(secret)/torrent/\(uuidA)"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Release Hash Two</title>
            <enclosure
              url="\(baseURL)/torrent/\(hashA)?passkey=\(secret)"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Release Slug Three</title>
            <guid>\(baseURL)/rsskey/\(secret)/torrent/\(slugA)</guid>
            <enclosure
              url="\(baseURL)/rsskey/\(secret)/torrent/\(slugA)"
              type="application/x-bittorrent" />
          </item>
        </channel>
      </rss>
      """

    let parsedBaseline = try RSSFeedParser.parse(data: Data(xml.utf8))
    #expect(parsedBaseline.items.count == 3)
    #expect(Set(parsedBaseline.items.map(\.id)).count == 3)

    let rule = RSSFilterRule(name: "All Releases", includePattern: "Release")
    var feed = RSSFeed(
      name: "Tracker Feed",
      redactedURLPreview: "\(baseURL)/rss?passkey=REDACTED",
      rules: [rule]
    )
    feed.markSeenKeys(parsedBaseline.items.map(\.id))
    feed.hasCompletedInitialBaseline = true

    // Verify display redaction remains strictly fail-closed.
    for item in parsedBaseline.items {
      if let redactedDownload = item.redactedDownloadURL {
        #expect(!redactedDownload.contains(secret))
        #expect(redactedDownload.contains("REDACTED"))
      }
      if let redactedLink = item.redactedLink {
        #expect(!redactedLink.contains(secret))
      }
    }

    // Verify persisted JSON contains only SHA-256 hex keys and zero raw passkeys.
    let encoded = try JSONEncoder().encode(feed)
    let encodedText = String(decoding: encoded, as: UTF8.self)
    #expect(!encodedText.contains(secret))
    #expect(!encodedText.contains(uuidA))
    #expect(!encodedText.contains(hashA))
    #expect(!encodedText.contains(slugA))

    let decoded = try JSONDecoder().decode(RSSFeed.self, from: encoded)
    #expect(decoded.seenItemKeys.count == 3)
    #expect(decoded.seenItemKeys.allSatisfy(Self.isSHA256Hex))

    // Follow-up poll with new UUID, infohash, and slug items must mark all new items unseen.
    let rotatedSecret = "rotatedSecretPasskey112233"
    let followUpXML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Tracker Feed</title>
          <item>
            <title>Release UUID One</title>
            <guid>\(baseURL)/torrent/\(uuidA)</guid>
            <enclosure
              url="\(baseURL)/passkey/\(rotatedSecret)/torrent/\(uuidA)"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Release Hash Two</title>
            <enclosure
              url="\(baseURL)/torrent/\(hashA)?passkey=\(rotatedSecret)"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Release Slug Three</title>
            <guid>\(baseURL)/rsskey/\(rotatedSecret)/torrent/\(slugA)</guid>
            <enclosure
              url="\(baseURL)/rsskey/\(rotatedSecret)/torrent/\(slugA)"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Release UUID New</title>
            <guid>\(baseURL)/torrent/\(uuidB)</guid>
            <enclosure
              url="\(baseURL)/passkey/\(rotatedSecret)/torrent/\(uuidB)"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Release Hash New</title>
            <enclosure
              url="\(baseURL)/torrent/\(hashB)?passkey=\(rotatedSecret)"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Release Slug New</title>
            <guid>\(baseURL)/rsskey/\(rotatedSecret)/torrent/\(slugB)</guid>
            <enclosure
              url="\(baseURL)/rsskey/\(rotatedSecret)/torrent/\(slugB)"
              type="application/x-bittorrent" />
          </item>
        </channel>
      </rss>
      """

    let parsedFollowUp = try RSSFeedParser.parse(data: Data(followUpXML.utf8))
    let evaluations = RSSRuleEngine.evaluateItems(
      parsedFollowUp.items,
      rules: decoded.rules,
      seenKeys: Set(decoded.seenItemKeys)
    )
    #expect(evaluations.count == 6)
    #expect(evaluations.filter(\.isSeen).count == 3)
    #expect(evaluations.filter { !$0.isSeen && $0.matchedRule != nil }.count == 3)
  }

  @Test("Parsed feeds redact unlabeled invariant path passkeys across rotation")
  func unlabeledPathPasskeyRotationInParsedFeeds() throws {
    let oldToken = "0123456789abcdef0123456789abcdef"
    let newToken = "fedcba9876543210fedcba9876543210"
    let uuidA = "550e8400-e29b-41d4-a716-446655440000"
    let uuidB = "6ba7b810-9dad-11d1-80b4-00c04fd430c8"
    let baseURL = "https://tracker.example"

    func makeFeedXML(token: String) -> Data {
      let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Unlabeled Passkey Feed</title>
            <item>
              <title>Torrent One</title>
              <guid>\(baseURL)/download/\(token)/1.torrent</guid>
            </item>
            <item>
              <title>Torrent Two</title>
              <guid>\(baseURL)/download/\(token)/2.torrent</guid>
            </item>
            <item>
              <title>UUID One</title>
              <guid>\(baseURL)/rss/\(token)/\(uuidA)</guid>
            </item>
            <item>
              <title>UUID Two</title>
              <guid>\(baseURL)/rss/\(token)/\(uuidB)</guid>
            </item>
          </channel>
        </rss>
        """
      return Data(xml.utf8)
    }

    let before = try RSSFeedParser.parse(data: makeFeedXML(token: oldToken))
    let after = try RSSFeedParser.parse(data: makeFeedXML(token: newToken))

    #expect(before.items.count == 4)
    #expect(after.items.count == 4)
    #expect(Set(before.items.map(\.id)).count == 4)
    #expect(before.items.map(\.id) == after.items.map(\.id))
    #expect(before.items.map(\.id).allSatisfy(Self.isSHA256Hex))
    #expect(!before.items.map(\.id).joined().contains(oldToken))
    #expect(!after.items.map(\.id).joined().contains(newToken))

    // Distinct high-entropy tokens in the same slot must NOT be treated as invariant passkeys.
    let sameTokenDifferentQueryXML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Query Token Dedupe</title>
          <item>
            <title>Item One</title>
            <guid>\(baseURL)/torrent/\(uuidA)?token=\(oldToken)</guid>
          </item>
          <item>
            <title>Item One Rotated</title>
            <guid>\(baseURL)/torrent/\(uuidA)?token=\(newToken)</guid>
          </item>
          <item>
            <title>Item Two</title>
            <guid>\(baseURL)/torrent/\(uuidB)?token=\(oldToken)</guid>
          </item>
        </channel>
      </rss>
      """
    let parsedQuery = try RSSFeedParser.parse(data: Data(sameTokenDifferentQueryXML.utf8))
    #expect(parsedQuery.items.count == 3)
    #expect(parsedQuery.items[0].id == parsedQuery.items[1].id)
    #expect(parsedQuery.items[0].id != parsedQuery.items[2].id)
  }

  @Test("purept:// deep links preserve nested item IDs and fall back when stripped")
  func purePTDeepLinkDedupeAndFallback() {
    let baseURL = "https://tracker.example"
    let uuidA = "550e8400-e29b-41d4-a716-446655440000"
    let uuidB = "6ba7b810-9dad-11d1-80b4-00c04fd430c8"
    let hashA = "0123456789abcdef0123456789abcdef01234567"
    let hashB = "fedcba9876543210fedcba9876543210fedcba98"
    let slugA = "releaseAlpha2026abc"
    let slugB = "releaseBravo2026xyz"

    for (idA, idB) in [(uuidA, uuidB), (hashA, hashB), (slugA, slugB)] {
      let encodedA =
        "https%3A%2F%2Ftracker.example%2Ftorrent%2F\(idA)%3Fpasskey%3Doldkey111"
      let encodedARotated =
        "https%3A%2F%2Ftracker.example%2Ftorrent%2F\(idA)%3Fpasskey%3Dnewkey222"
      let encodedB =
        "https%3A%2F%2Ftracker.example%2Ftorrent%2F\(idB)%3Fpasskey%3Doldkey111"
      let keyA = RSSFeedItem.makeDedupeKey(
        guid: "purept://add?url=\(encodedA)",
        downloadURL: nil,
        link: nil,
        title: "Same Title"
      )
      let keyARotated = RSSFeedItem.makeDedupeKey(
        guid: "purept://add?url=\(encodedARotated)",
        downloadURL: nil,
        link: nil,
        title: "Same Title [FREE]"
      )
      let keyB = RSSFeedItem.makeDedupeKey(
        guid: "purept://add?url=\(encodedB)",
        downloadURL: nil,
        link: nil,
        title: "Same Title"
      )
      #expect(keyA == keyARotated)
      #expect(keyA != keyB)
    }

    // Stripped target inside purept:// must trigger title fallback even with dir= present.
    let strippedA = RSSFeedItem.makeDedupeKey(
      guid: "purept://add?url=https%3A%2F%2Ftracker.example%2Fannounce%2Foldpass&dir=%2Fdl",
      downloadURL: nil,
      link: nil,
      title: "Episode One"
    )
    let strippedARotated = RSSFeedItem.makeDedupeKey(
      guid: "purept://add?url=https%3A%2F%2Ftracker.example%2Fannounce%2Fnewpass&dir=%2Fdl",
      downloadURL: nil,
      link: nil,
      title: "Episode One"
    )
    let strippedB = RSSFeedItem.makeDedupeKey(
      guid: "purept://add?url=https%3A%2F%2Ftracker.example%2Fannounce%2Foldpass&dir=%2Fdl",
      downloadURL: nil,
      link: nil,
      title: "Episode Two"
    )
    #expect(strippedA == strippedARotated)
    #expect(strippedA != strippedB)

    // Display redaction for purept:// stays strictly fail-closed.
    let displayInput =
      "purept://add?url=\(baseURL)/download/0123456789abcdef0123456789abcdef/1.torrent"
    let displayRedacted = SensitiveTextRedactor.redactSensitiveText(displayInput)
    #expect(!displayRedacted.contains("0123456789abcdef0123456789abcdef"))
  }

  @Test("Title fallback avoids @/ collisions and redacts standalone keys and multiple URLs")
  func titleFallbackEdgeCases() {
    let bandA = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Band A - Live @ Madison Square/2026"
    )
    let bandB = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Band B - Live @ Madison Square/2026"
    )
    #expect(bandA != bandB)

    let secret2026 = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "The Secret 2026"
    )
    let secret2027 = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "The Secret 2027"
    )
    #expect(secret2026 != secret2027)

    let userinfoA = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Release Alpha user:old@host.example/announce/s1"
    )
    let userinfoARotated = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Release Alpha user:new@host.example/announce/s2"
    )
    let userinfoB = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Release Beta user:old@host.example/announce/s1"
    )
    #expect(userinfoA == userinfoARotated)
    #expect(userinfoA != userinfoB)

    let standaloneOld = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Release One passkey=oldPass123"
    )
    let standaloneNew = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Release One passkey=newPass456"
    )
    #expect(standaloneOld == standaloneNew)

    let multiURLOld = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Release One https://a.example/item?id=1 https://b.example/announce/oldPass123"
    )
    let multiURLNew = RSSFeedItem.makeDedupeKey(
      guid: nil,
      downloadURL: nil,
      link: nil,
      title: "Release One https://a.example/item?id=1 https://b.example/announce/newPass456"
    )
    #expect(multiURLOld == multiURLNew)
  }

  @Test("Pre-redacted and bare generic URLs trigger candidate and title fallback")
  func preRedactedAndBareGenericURLFallback() {
    let bareURLs = [
      "https://tracker.example/announce/REDACTED",
      "https://tracker.example/download.php?passkey=REDACTED",
      "https://tracker.example/download.php",
    ]

    for bare in bareURLs {
      let itemA = RSSFeedItem.makeDedupeKey(
        guid: bare,
        downloadURL: nil,
        link: nil,
        title: "Movie A"
      )
      let itemB = RSSFeedItem.makeDedupeKey(
        guid: bare,
        downloadURL: nil,
        link: nil,
        title: "Movie B"
      )
      #expect(itemA != itemB)

      let fallbackToDownloadA = RSSFeedItem.makeDedupeKey(
        guid: bare,
        downloadURL: "https://tracker.example/torrent/550e8400-e29b-41d4-a716-446655440000",
        link: nil,
        title: "Same Title"
      )
      let fallbackToDownloadB = RSSFeedItem.makeDedupeKey(
        guid: bare,
        downloadURL: "https://tracker.example/torrent/6ba7b810-9dad-11d1-80b4-00c04fd430c8",
        link: nil,
        title: "Same Title"
      )
      #expect(fallbackToDownloadA != fallbackToDownloadB)
    }

    // Opaque non-URL GUIDs are preserved unchanged.
    let opaqueKey = RSSFeedItem.makeDedupeKey(
      guid: "tag:example.org,2026:item-42",
      downloadURL: nil,
      link: nil,
      title: "Release"
    )
    #expect(opaqueKey == Self.sha256Hex("tag:example.org,2026:item-42"))
    let simpleKey = RSSFeedItem.makeDedupeKey(
      guid: "episode-42",
      downloadURL: nil,
      link: nil,
      title: "Release"
    )
    #expect(simpleKey == Self.sha256Hex("episode-42"))
  }
}
