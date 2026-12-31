import Foundation
import Testing

@testable import PurePTCore

@Suite("ServerConnectionListImporter Tests")
struct ServerConnectionListImporterTests {
  @Test("Synthetic example parses cleanly with nested proxy and IPv6")
  func syntheticExampleParses() {
    let preview = ServerConnectionListImporter.preview(
      jsonText: ServerConnectionListImporter.syntheticExampleJSON,
      existingProfiles: []
    )
    #expect(preview.schemaVersion == 1)
    #expect(preview.globalErrors.isEmpty)
    #expect(preview.rows.count == 2)
    #expect(preview.newCount == 2)
    #expect(preview.invalidCount == 0)

    let first = preview.rows[0].candidate
    #expect(first?.engine == .transmission)
    #expect(first?.useHTTPS == true)
    #expect(first?.port == 443)
    #expect(first?.rpcPath == "/apps/transmission/rpc")
    #expect(first?.downloadDirPresets == ["/volume1/Media/Movies", "/volume1/Media/TV"])

    let second = preview.rows[1].candidate
    #expect(second?.engine == .qbittorrent)
    #expect(second?.useHTTPS == false)
    #expect(second?.port == 8080)
    #expect(second?.host == "[2001:db8::10]")
    #expect(second?.rpcPath == "/proxy/qbit/api/v2")
  }

  @Test("Nested proxy prefixes normalize consistently for Transmission and qBittorrent")
  func nestedProxyPrefixes() {
    let existingQBit = ServerProfile(
      name: "Seedbox qB",
      host: "seedbox.example.com",
      port: 443,
      rpcPath: "/services/dl/qb/api/v2",
      useHTTPS: true,
      engine: .qbittorrent
    )
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "qbittorrent",
            "name": "Duplicate Without Suffix",
            "endpoint": "https://seedbox.example.com/services/dl/qb"
          },
          {
            "engine": "qbittorrent",
            "name": "Duplicate Trailing Slash",
            "endpoint": "https://seedbox.example.com:443/services/dl/qb/api/v2/"
          },
          {
            "engine": "transmission",
            "name": "Nested TR",
            "endpoint": "https://nas.example.com:8443/a/b/c/transmission/rpc"
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(
      jsonText: json,
      existingProfiles: [existingQBit]
    )
    #expect(preview.globalErrors.isEmpty)
    #expect(preview.alreadyPresentCount == 2)
    #expect(preview.newCount == 1)
    #expect(preview.rows[2].candidate?.rpcPath == "/a/b/c/transmission/rpc")
    #expect(preview.rows[2].candidate?.port == 8443)
  }

  @Test("IPv6 canonicalization matches compressed, expanded, uppercase, and zone IDs")
  func ipv6CanonicalizationAndDuplicates() {
    let existingPrimary = ServerProfile(
      name: "IPv6 NAS",
      host: "[2001:db8::1]",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      engine: .transmission,
      alternativeEndpoints: [
        ServerEndpoint(
          label: "Link-Local",
          host: "fe80::1%en0",
          port: 9091,
          rpcPath: "/transmission/rpc",
          useHTTPS: false
        )
      ]
    )
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Expanded Uppercase",
            "endpoint": "http://[2001:0DB8:0000:0000:0000:0000:0000:0001]:9091/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Zone ID Match",
            "endpoint": "http://[fe80::1%en0]:9091/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Encoded Zone ID Duplicate",
            "endpoint": "http://[fe80::1%25en0]:9091/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "New IPv6 Proxy",
            "endpoint": "https://[2001:db8::2]/nested/tr/transmission/rpc"
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(
      jsonText: json,
      existingProfiles: [existingPrimary]
    )
    #expect(preview.globalErrors.isEmpty)
    #expect(preview.invalidCount == 0)
    #expect(preview.alreadyPresentCount == 3)
    #expect(preview.newCount == 1)

    if case .alreadyPresent(let id, _, _, let isAlt) = preview.rows[0].classification {
      #expect(id == existingPrimary.id)
      #expect(isAlt == false)
    } else {
      Issue.record("Expected expanded IPv6 to match primary endpoint.")
    }
    if case .alreadyPresent(let id, _, _, let isAlt) = preview.rows[1].classification {
      #expect(id == existingPrimary.id)
      #expect(isAlt == true)
    } else {
      Issue.record("Expected zone-ID IPv6 to match alternative endpoint.")
    }
    if case .alreadyPresent(let id, _, _, let isAlt) = preview.rows[2].classification {
      #expect(id == existingPrimary.id)
      #expect(isAlt == true)
    } else {
      Issue.record("Expected percent-encoded zone-ID IPv6 to match alternative endpoint.")
    }
  }

  @Test("Same display name on different origin stays new and duplicates within file are flagged")
  func neverInfersIdentityFromNameAndDetectsFileDuplicates() {
    let existing = ServerProfile(
      name: "Home NAS",
      host: "nas-a.example.com",
      port: 443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      engine: .transmission
    )
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Home NAS",
            "endpoint": "https://nas-b.example.com/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Same As Row 1 With Explicit Port",
            "endpoint": "https://nas-b.example.com:443/transmission/rpc"
          },
          {
            "engine": "qbittorrent",
            "name": "Different Engine Same Host",
            "endpoint": "https://nas-a.example.com:443/transmission/rpc"
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(
      jsonText: json,
      existingProfiles: [existing]
    )
    #expect(preview.rows[0].classification == .new)
    if case .alreadyPresent(let existingID, _, let dupRow, _) = preview.rows[1].classification {
      #expect(existingID == nil)
      #expect(dupRow == 0)
    } else {
      Issue.record("Expected row 1 to be flagged as duplicate of row 0.")
    }
    #expect(preview.rows[2].classification == .new)
  }

  @Test("Possible alias detects same origin and HTTPS downgrade without matching by name")
  func possibleAliasClassification() {
    let existing = ServerProfile(
      name: "Primary NAS",
      host: "nas.example.com",
      port: 443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      engine: .transmission
    )
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Totally Different Label",
            "endpoint": "https://nas.example.com/alt/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Plaintext Port",
            "endpoint": "http://nas.example.com:9091/transmission/rpc"
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(
      jsonText: json,
      existingProfiles: [existing]
    )
    #expect(preview.possibleAliasCount == 2)
    if case .possibleAlias(let matches) = preview.rows[0].classification {
      #expect(matches.count == 1)
      #expect(matches[0].profileID == existing.id)
      #expect(matches[0].isSameOrigin == true)
      #expect(matches[0].isHTTPSDowngrade == false)
    } else {
      Issue.record("Expected row 0 to be classified as possibleAlias.")
    }
    if case .possibleAlias(let matches) = preview.rows[1].classification {
      #expect(matches.count == 1)
      #expect(matches[0].isSameOrigin == false)
      #expect(matches[0].isHTTPSDowngrade == true)
    } else {
      Issue.record("Expected row 1 to be classified as possibleAlias with HTTPS downgrade.")
    }
  }

  @Test("Rejects embedded secrets, session data, unsupported engines, and malformed records")
  func rejectsSecretsSessionDataAndMalformedEntriesWithRedaction() {
    let secretValue = "SuperSecretValue98765"
    let passkeyValue = "abcdef0123456789abcdef0123456789"
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Valid Row",
            "endpoint": "https://valid.example.com/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Password Field",
            "endpoint": "https://secret1.example.com/transmission/rpc",
            "password": "\(secretValue)",
            "cookies": "SID=\(secretValue)"
          },
          {
            "engine": "transmission",
            "name": "Userinfo URL",
            "endpoint": "https://alice:\(secretValue)@secret2.example.com/transmission/rpc"
          },
          {
            "engine": "transmission",
            "name": "Query Passkey",
            "endpoint": "https://secret3.example.com/transmission/rpc?passkey=\(passkeyValue)"
          },
          {
            "engine": "transmission",
            "name": "Path Passkey",
            "endpoint": "https://secret4.example.com/\(passkeyValue)/transmission/rpc"
          },
          {
            "engine": "deluge",
            "name": "Unsupported Engine",
            "endpoint": "https://deluge.example.com/json"
          },
          {
            "engine": "qbittorrent",
            "name": "Bad Preset",
            "endpoint": "https://qb.example.com/api/v2",
            "downloadDirPresets": ["relative/dir", "/ok/../traversal", "https://bad.example.com"]
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(jsonText: json, existingProfiles: [])
    #expect(preview.globalErrors.isEmpty)
    #expect(preview.newCount == 1)
    #expect(preview.invalidCount == 6)

    for row in preview.rows where row.rowIndex > 0 {
      #expect(row.classification == .invalid)
      #expect(!row.errors.isEmpty)
      for error in row.errors {
        #expect(!error.message.contains(secretValue))
        #expect(!error.message.contains(passkeyValue))
        #expect(!error.field.contains(secretValue))
      }
    }

    #expect(preview.rows[1].errors.contains { $0.field == "connections[1].password" })
    #expect(preview.rows[1].errors.contains { $0.field == "connections[1].cookies" })
    #expect(preview.rows[2].errors.contains { $0.field == "connections[2].endpoint" })
    #expect(preview.rows[3].errors.contains { $0.field == "connections[3].endpoint" })
    #expect(preview.rows[4].errors.contains { $0.field == "connections[4].endpoint" })
    #expect(preview.rows[5].errors.contains { $0.field == "connections[5].engine" })
    #expect(
      preview.rows[6].errors.contains { $0.field == "connections[6].downloadDirPresets[0]" }
    )
    #expect(
      preview.rows[6].errors.contains { $0.field == "connections[6].downloadDirPresets[1]" }
    )
    #expect(
      preview.rows[6].errors.contains { $0.field == "connections[6].downloadDirPresets[2]" }
    )
  }

  @Test("Rejects root secrets, session fields, boolean schemaVersion, and oversized payloads")
  func rejectsInvalidRootDocuments() {
    let secretRoot = """
      {
        "schemaVersion": true,
        "sessionId": "sensitive-token",
        "torrents": [],
        "connections": []
      }
      """
    let preview = ServerConnectionListImporter.preview(jsonText: secretRoot, existingProfiles: [])
    #expect(!preview.globalErrors.isEmpty)
    #expect(preview.globalErrors.contains { $0.field == "schemaVersion" })
    #expect(preview.globalErrors.contains { $0.field == "sessionId" })
    #expect(preview.globalErrors.contains { $0.field == "torrents" })

    let oversized = Data(repeating: 0x20, count: ServerConnectionListImporter.maxPayloadBytes + 1)
    let oversizedPreview = ServerConnectionListImporter.preview(
      data: oversized,
      existingProfiles: []
    )
    #expect(oversizedPreview.globalErrors.count == 1)
  }

  @Test("Repeat import classifies previously imported profiles as already present")
  func repeatImportClassifiesAsAlreadyPresent() {
    let firstPreview = ServerConnectionListImporter.preview(
      jsonText: ServerConnectionListImporter.syntheticExampleJSON,
      existingProfiles: []
    )
    let imported = firstPreview.rows.compactMap { $0.candidate?.makeNewProfile() }
    #expect(imported.count == 2)

    let secondPreview = ServerConnectionListImporter.preview(
      jsonText: ServerConnectionListImporter.syntheticExampleJSON,
      existingProfiles: imported
    )
    #expect(secondPreview.newCount == 0)
    #expect(secondPreview.alreadyPresentCount == 2)
    #expect(secondPreview.invalidCount == 0)
  }

  @Test("Rejects session/cookie/CSRF query params, secret values, and encoded delimiters")
  func rejectsForbiddenQueryParamsAndEncodedDelimiters() {
    let secret = "TopSecretToken999"
    let passkey = "abcdef0123456789abcdef0123456789"
    let json = """
      {
        "schemaVersion": 1,
        "connections": [
          {
            "engine": "transmission",
            "name": "Cookie Query",
            "endpoint": "https://a.example.com/transmission/rpc?cookie=SID=\(secret)"
          },
          {
            "engine": "transmission",
            "name": "CSRF Query",
            "endpoint": "https://b.example.com/transmission/rpc?csrf=\(secret)"
          },
          {
            "engine": "qbittorrent",
            "name": "QBT SID Value",
            "endpoint": "https://c.example.com/api/v2?note=QBT_SID_8080%3D\(secret)"
          },
          {
            "engine": "transmission",
            "name": "Encoded Query Delimiter",
            "endpoint": "https://d.example.com/apps/tr/transmission/rpc%3Fpasskey%3D\(passkey)"
          },
          {
            "engine": "transmission",
            "name": "Encoded Fragment Delimiter",
            "endpoint": "https://e.example.com/apps/tr/transmission/rpc%23frag"
          },
          {
            "engine": "transmission",
            "name": "Credential Query Keys",
            "endpoint": "https://f.example.com/transmission/rpc?username=alice&xsrf=\(secret)"
          }
        ]
      }
      """
    let preview = ServerConnectionListImporter.preview(jsonText: json, existingProfiles: [])
    #expect(preview.globalErrors.isEmpty)
    #expect(preview.newCount == 0)
    #expect(preview.invalidCount == 6)
    for row in preview.rows {
      #expect(row.classification == .invalid)
      #expect(row.errors.contains { $0.field == "connections[\(row.rowIndex)].endpoint" })
      for error in row.errors {
        #expect(!error.message.contains(secret))
        #expect(!error.message.contains(passkey))
      }
    }
  }

  @Test(
    "validateDirectoryPreset accepts supported absolute paths and normalizes them",
    arguments: [
      ("/volume1/Media/Movies", "/volume1/Media/Movies"),
      ("  /volume1/Media/Movies/  ", "/volume1/Media/Movies"),
      ("/volume1//Media/./Movies/", "/volume1/Media/Movies"),
      ("/", "/"),
      ("///", "/"),
      ("/volume1/Movies..2025", "/volume1/Movies..2025"),
      ("C:\\", "C:\\"),
      ("D:/", "D:/"),
      ("D:\\PT\\Movies\\", "D:\\PT\\Movies"),
      ("D:/PT/Series/", "D:/PT/Series"),
      ("\\\\nas\\media\\Movies\\", "\\\\nas\\media\\Movies"),
      ("//nas/media/Movies/", "//nas/media/Movies"),
    ]
  )
  func validateDirectoryPresetAcceptsAbsolutePaths(raw: String, expected: String) {
    #expect(ServerConnectionListImporter.validateDirectoryPreset(raw) == .success(expected))
  }

  @Test(
    "validateDirectoryPreset rejects relative paths, traversal, URLs, and control chars",
    arguments: [
      ("", ServerConnectionListImporter.DirectoryPresetValidationError.empty),
      ("   ", .empty),
      ("relative/dir", .notAbsolutePath),
      ("./movies", .notAbsolutePath),
      ("~/Downloads", .notAbsolutePath),
      ("C:relative", .notAbsolutePath),
      ("\\single\\root", .notAbsolutePath),
      ("\\\\", .notAbsolutePath),
      ("\\\\server", .notAbsolutePath),
      ("//server", .notAbsolutePath),
      ("\\\\.\\C:\\Movies", .notAbsolutePath),
      ("\\\\?\\C:\\Movies", .notAbsolutePath),
      ("file:/volume1/movies", .notAbsolutePath),
      ("D:\\PT\\Movies.", .notAbsolutePath),
      ("D:\\PT\\file:stream", .notAbsolutePath),
      ("../outside", .containsTraversalSegment),
      ("/ok/../traversal", .containsTraversalSegment),
      ("/ok/..\\traversal", .containsTraversalSegment),
      ("C:\\PT\\..\\outside", .containsTraversalSegment),
      ("D:\\PT\\..\\\u{0301}x", .containsTraversalSegment),
      ("\\\\nas\\share\\..\\outside", .containsTraversalSegment),
      ("https://bad.example.com/movies", .urlNotAllowed),
      ("http://bad.example.com/movies", .urlNotAllowed),
      ("file:///volume1/movies", .urlNotAllowed),
      ("ftp://nas.local/movies", .urlNotAllowed),
      ("/volume1/https://bad.example.com", .urlNotAllowed),
      ("/volume1/Movies\0bad", .containsControlCharacters),
      ("/volume1/Movies\n", .containsControlCharacters),
      ("/volume1/Movies\r", .containsControlCharacters),
      ("\t/volume1/Movies", .containsControlCharacters),
      ("/volume1/Movies\u{007F}", .containsControlCharacters),
    ]
  )
  func validateDirectoryPresetRejectsInvalidPaths(
    raw: String,
    expectedError: ServerConnectionListImporter.DirectoryPresetValidationError
  ) {
    #expect(ServerConnectionListImporter.validateDirectoryPreset(raw) == .failure(expectedError))
  }
}
