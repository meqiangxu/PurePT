import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #212 Lazy Home Directory Resolution Tests")
struct Issue212LazyHomeDirectoryTests {
  @Test("Disabled tilde expansion performs zero home lookups")
  func disabledExpansionSkipsHomeLookup() {
    let paths = [
      "/data/Release.1.1080p",
      "/",
      "///data//nested///./item/",
      "/data/../etc/passwd",
      "/data/bad\0path",
      "~",
      "~/Downloads",
      "~/Downloads/../etc",
      "relative/path",
      "",
    ]

    var lookupCount = 0
    let provider = {
      lookupCount += 1
      return "/should-not-be-called"
    }

    for path in paths {
      _ = LocalFilePathResolver.normalizePOSIXPath(
        path,
        expandTilde: false,
        homeDirectoryProvider: provider
      )
      _ = LocalFilePathResolver.absolutePathComponents(
        path,
        expandTilde: false,
        homeDirectoryProvider: provider
      )
    }

    #expect(lookupCount == 0)
  }

  @Test("Enabled tilde expansion only resolves home for leading ~ or ~/")
  func enabledExpansionResolvesHomeLazily() {
    var lookupCount = 0
    let provider = {
      lookupCount += 1
      return "/mock-home/"
    }

    // Absolute paths and invalid inputs should never trigger a home lookup.
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "/data/Release.1.1080p",
        expandTilde: true,
        homeDirectoryProvider: provider
      ) == "/data/Release.1.1080p"
    )
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "/",
        expandTilde: true,
        homeDirectoryProvider: provider
      ) == "/"
    )
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~other/Downloads",
        expandTilde: true,
        homeDirectoryProvider: provider
      ) == nil
    )
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~/bad\0path",
        expandTilde: true,
        homeDirectoryProvider: provider
      ) == nil
    )
    #expect(lookupCount == 0)

    // Leading ~ triggers one lookup.
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~",
        expandTilde: true,
        homeDirectoryProvider: provider
      ) == "/mock-home"
    )
    #expect(lookupCount == 1)

    // Leading ~/ triggers one lookup and normalizes trailing slashes on home.
    #expect(
      LocalFilePathResolver.normalizePOSIXPath(
        "~/Downloads//item/",
        expandTilde: true,
        homeDirectoryProvider: provider
      ) == "/mock-home/Downloads/item"
    )
    #expect(lookupCount == 2)
  }

  @Test("Normalized outputs match between default nil home and explicit home injection")
  func exactOutputEquivalence() {
    let cases: [(path: String, expectedDisabled: String?, expectedDisabledComponents: [String]?)] =
      [
        ("/data/Release.42.1080p", "/data/Release.42.1080p", ["data", "Release.42.1080p"]),
        ("/", "/", []),
        ("///a//b/./c///", "/a/b/c", ["a", "b", "c"]),
        ("/a/../b", nil, nil),
        ("/a\\..\\b", nil, nil),
        ("/a/bad\0b", nil, nil),
        ("~", nil, nil),
        ("~/Downloads", nil, nil),
        ("relative", nil, nil),
        ("", nil, nil),
      ]

    let explicitHome = "/explicit-home"
    for item in cases {
      #expect(
        LocalFilePathResolver.normalizePOSIXPath(item.path, expandTilde: false)
          == item.expectedDisabled
      )
      #expect(
        LocalFilePathResolver.normalizePOSIXPath(
          item.path,
          expandTilde: false,
          homeDirectory: explicitHome
        ) == item.expectedDisabled
      )
      #expect(
        LocalFilePathResolver.absolutePathComponents(item.path, expandTilde: false)
          == item.expectedDisabledComponents
      )
      #expect(
        LocalFilePathResolver.absolutePathComponents(
          item.path,
          expandTilde: false,
          homeDirectory: explicitHome
        ) == item.expectedDisabledComponents
      )
    }

    let systemHome = NSHomeDirectory()
    let expectedHome =
      systemHome.count > 1 && systemHome.hasSuffix("/")
      ? String(systemHome.dropLast())
      : systemHome
    let expectedDownloads = expectedHome == "/" ? "/Downloads" : "\(expectedHome)/Downloads"

    #expect(LocalFilePathResolver.normalizePOSIXPath("~", expandTilde: true) == expectedHome)
    #expect(
      LocalFilePathResolver.normalizePOSIXPath("~/Downloads/", expandTilde: true)
        == expectedDownloads
    )
    #expect(
      LocalFilePathResolver.normalizePOSIXPath("~/Downloads/../etc", expandTilde: true) == nil
    )
    #expect(
      LocalFilePathResolver.expandingTildePath("~/Downloads", homeDirectory: "/") == "/Downloads"
    )
  }

  @Test("Remote path resolution stays independent of local home directory")
  func remotePathResolutionSkipsHomeLookup() {
    var lookupCount = 0
    let provider = {
      lookupCount += 1
      return "/should-not-be-called"
    }

    let remoteProfile = ServerProfile(
      name: "NAS",
      host: "192.168.1.50",
      remotePathMappings: [
        RemotePathMapping(remotePrefix: "/volume1/PT", localMountPrefix: "/Volumes/PT")
      ]
    )

    let resolved = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "/volume1/PT/Movies",
      profile: remoteProfile,
      homeDirectoryProvider: provider
    )
    #expect(resolved?.path == "/Volumes/PT/Movies")
    #expect(lookupCount == 0)

    let tildeRemote = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "~/Downloads",
      profile: remoteProfile,
      homeDirectoryProvider: provider
    )
    #expect(tildeRemote == nil)
    #expect(lookupCount == 0)

    let localProfile = ServerProfile(name: "Local", host: "127.0.0.1")
    let tildeLocal = LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: "~/Downloads/PT",
      profile: localProfile,
      homeDirectoryProvider: {
        lookupCount += 1
        return "/mock-home"
      }
    )
    #expect(tildeLocal?.path == "/mock-home/Downloads/PT")
    #expect(lookupCount == 1)
  }

  private let multipleMounts = ServerProfile(
    name: "NAS",
    host: "192.168.1.50",
    remotePathMappings: [
      RemotePathMapping(remotePrefix: "/data", localMountPrefix: "~/Storage"),
      RemotePathMapping(remotePrefix: "/data/HD", localMountPrefix: "~/Storage/Movies"),
      RemotePathMapping(remotePrefix: "/other", localMountPrefix: "/Volumes/Other"),
    ]
  )

  @Test("Unrelated tilde mounts never trigger a home lookup")
  func skipsUnmatchedTildeMounts() {
    var lookups = 0
    func resolve(_ path: String) -> String? {
      LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: path,
        profile: multipleMounts,
        homeDirectoryProvider: {
          lookups += 1
          return "/mock-home"
        }
      )?.path
    }

    #expect(resolve("/database/Film") == nil)
    #expect(resolve("/other/Film") == "/Volumes/Other/Film")
    #expect(lookups == 0)
  }

  @Test("Overlapping tilde mounts share one home lookup per mapping operation")
  func sharesHomeLookupAcrossTildeMounts() throws {
    var lookups = 0
    let provider = {
      lookups += 1
      return "/mock-home"
    }

    let local = try #require(
      LocalFilePathResolver.resolveBaseDirectory(
        downloadDir: "/data/HD/Film",
        profile: multipleMounts,
        homeDirectoryProvider: provider
      )
    )
    #expect(local.path == "/mock-home/Storage/Movies/Film")
    #expect(lookups == 1)

    lookups = 0
    let remote = LocalFilePathResolver.reverseMapLocalDirectory(
      local,
      profile: multipleMounts,
      homeDirectoryProvider: provider
    )
    #expect(remote == "/data/HD/Film")
    #expect(lookups == 1)
  }
}
