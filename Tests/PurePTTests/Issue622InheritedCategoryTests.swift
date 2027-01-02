import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor Issue622QBTMockTransport: RPCTransport {
  enum CategoryBehavior: Sendable {
    case empty
    case list([String])
    case fail
  }

  private let behaviorByHost: [String: CategoryBehavior]
  private var addFieldsByHost: [String: [String: String]] = [:]

  init(behaviorByHost: [String: CategoryBehavior]) {
    self.behaviorByHost = behaviorByHost
  }

  func lastAddFields(for host: String) -> [String: String]? {
    addFieldsByHost[host]
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let host = url.host ?? ""
    let path = url.path

    func response(
      status: Int = 200,
      headers: [String: String] = ["Content-Type": "application/json"],
      body: String
    ) -> (Data, HTTPURLResponse) {
      guard
        let http = HTTPURLResponse(
          url: url,
          statusCode: status,
          httpVersion: "HTTP/1.1",
          headerFields: headers
        )
      else {
        preconditionFailure("Failed to construct HTTPURLResponse for \(url)")
      }
      return (Data(body.utf8), http)
    }

    let categoriesJSON: String = {
      switch behaviorByHost[host] ?? .empty {
      case .empty, .fail:
        return "{}"
      case .list(let names):
        let entries = names.map { name in
          "\"\(name)\":{\"name\":\"\(name)\",\"savePath\":\"/downloads/\(host)/\(name)\"}"
        }.joined(separator: ",")
        return "{\(entries)}"
      }
    }()

    switch path {
    case _ where path.hasSuffix("/auth/login"):
      return response(
        headers: ["Set-Cookie": "SID=issue622-\(host); Path=/; HttpOnly"],
        body: "Ok."
      )
    case _ where path.hasSuffix("/app/webapiVersion"):
      return response(body: "2.11.4")
    case _ where path.hasSuffix("/app/version"):
      return response(body: "v5.2.2")
    case _ where path.hasSuffix("/app/preferences"):
      return response(
        body: """
          {"save_path":"/downloads/\(host)","dht":false,"pex":false,"lsd":false,\
          "alt_dl_limit":0,"alt_up_limit":0}
          """
      )
    case _ where path.hasSuffix("/transfer/speedLimitsMode"):
      return response(body: "0")
    case _ where path.hasSuffix("/sync/maindata"):
      return response(
        body: """
          {"rid":1,"full_update":true,"torrents":{},"categories":\(categoriesJSON),"tags":[],\
          "server_state":{"dl_info_speed":0,"up_info_speed":0,"free_space_on_disk":90000000000}}
          """
      )
    case _ where path.hasSuffix("/torrents/info"):
      return response(body: "[]")
    case _ where path.hasSuffix("/torrents/categories"):
      if case .fail = behaviorByHost[host] ?? .empty {
        return response(status: 500, body: "Internal Server Error")
      }
      return response(body: categoriesJSON)
    case _ where path.hasSuffix("/torrents/add"):
      let body = request.httpBody ?? Data()
      addFieldsByHost[host] = Self.parseMultipartFields(body)
      return response(body: "Ok.")
    default:
      return response(body: "{}")
    }
  }

  private static func parseMultipartFields(_ data: Data) -> [String: String] {
    guard let text = String(data: data, encoding: .utf8) else { return [:] }
    var fields: [String: String] = [:]
    let blocks = text.components(separatedBy: "\r\n--")
    for block in blocks {
      guard let headerEnd = block.range(of: "\r\n\r\n") else { continue }
      let header = String(block[..<headerEnd.lowerBound])
      guard let nameRange = header.range(of: "name=\"") else { continue }
      let rest = header[nameRange.upperBound...]
      guard let nameEnd = rest.firstIndex(of: "\"") else { continue }
      let name = String(rest[..<nameEnd])
      var value = String(block[headerEnd.upperBound...])
      if value.hasSuffix("\r\n") {
        value.removeLast(2)
      }
      if let closing = value.range(of: "\r\n--") {
        value = String(value[..<closing.lowerBound])
      }
      fields[name] = value
    }
    return fields
  }
}

@Suite("Issue #622 inherited category picker options")
struct Issue622InheritedCategoryTests {
  private static func makeTargetReview(
    supportsCategories: Bool = true,
    effectiveCategory: String?,
    availableCategories: [TorrentCategory],
    categoriesLoaded: Bool
  ) -> MultiServerImportTargetReview {
    MultiServerImportTargetReview(
      serverID: UUID(),
      serverName: "qBT Target",
      engine: supportsCategories ? .qbittorrent : .transmission,
      displayAddress: "qbt.example:8080",
      endpointDedupKey: "qbittorrent|http://qbt.example:8080",
      connectionGeneration: 1,
      connectionToken: "token-qbt",
      binding: nil,
      isAdditionalCopy: false,
      targetPath: "/downloads",
      targetPathSource: .sessionDefault,
      availableSpace: .known(bytes: 50_000_000_000, path: "/downloads"),
      supportsCategories: supportsCategories,
      effectiveCategory: effectiveCategory,
      availableCategories: availableCategories,
      categoriesLoaded: categoriesLoaded,
      supportsLabels: true,
      effectiveLabels: [],
      fileSelectionSummary: "All files",
      hasFileMetadata: true,
      unwantedFileIndices: [],
      proposedPaused: false,
      ptSafeStatus: .verifiedSafe,
      identityStatus: .noBaseline,
      baselineIdentity: nil,
      warnings: [],
      disposition: .ready,
      requiresReviewAcknowledgement: false,
      reviewAcknowledged: false
    )
  }

  @Test("Empty server category list keeps inherited category visible and selectable for clearing")
  func emptyCategoryListWithInheritedCategory() {
    let target = Self.makeTargetReview(
      effectiveCategory: "Movies",
      availableCategories: [],
      categoriesLoaded: true
    )
    let options = MultiServerImportReviewSheet.categoryPickerOptions(for: target)
    #expect(options.shouldShowPicker == true)
    #expect(options.selectedTag == "Movies")
    #expect(options.missingEffectiveCategory == "Movies")
    #expect(options.availableCategoryNames.isEmpty)
  }

  @Test(
    "Disjoint server category list includes inherited category explicitly alongside loaded ones")
  func disjointCategoryListWithInheritedCategory() {
    let target = Self.makeTargetReview(
      effectiveCategory: "Movies",
      availableCategories: [TorrentCategory(name: "Music", savePath: "/downloads/Music")],
      categoriesLoaded: true
    )
    let options = MultiServerImportReviewSheet.categoryPickerOptions(for: target)
    #expect(options.shouldShowPicker == true)
    #expect(options.selectedTag == "Movies")
    #expect(options.missingEffectiveCategory == "Movies")
    #expect(options.availableCategoryNames == ["Music"])
  }

  @Test("Failed category lookup keeps inherited category visible so user can select None")
  func failedCategoryLookupWithInheritedCategory() {
    let target = Self.makeTargetReview(
      effectiveCategory: "Movies",
      availableCategories: [TorrentCategory(name: "Stale", savePath: "/downloads/Stale")],
      categoriesLoaded: false
    )
    let options = MultiServerImportReviewSheet.categoryPickerOptions(for: target)
    #expect(options.shouldShowPicker == true)
    #expect(options.selectedTag == "Movies")
    #expect(options.missingEffectiveCategory == "Movies")
    #expect(options.availableCategoryNames.isEmpty)
  }

  @Test("Matching server category list does not duplicate inherited category as missing")
  func matchingCategoryList() {
    let target = Self.makeTargetReview(
      effectiveCategory: "Movies",
      availableCategories: [
        TorrentCategory(name: "Movies", savePath: "/downloads/Movies"),
        TorrentCategory(name: "Movies", savePath: "/downloads/MoviesDup"),
        TorrentCategory(name: "TV", savePath: "/downloads/TV"),
      ],
      categoriesLoaded: true
    )
    let options = MultiServerImportReviewSheet.categoryPickerOptions(for: target)
    #expect(options.shouldShowPicker == true)
    #expect(options.selectedTag == "Movies")
    #expect(options.missingEffectiveCategory == nil)
    #expect(options.availableCategoryNames == ["Movies", "TV"])
  }

  @Test("Picker stays hidden without inherited category when list is empty, failed, or unsupported")
  func hiddenPickerCases() {
    let emptyNone = Self.makeTargetReview(
      effectiveCategory: nil,
      availableCategories: [],
      categoriesLoaded: true
    )
    #expect(
      MultiServerImportReviewSheet.categoryPickerOptions(for: emptyNone).shouldShowPicker == false)

    let failedNone = Self.makeTargetReview(
      effectiveCategory: "   ",
      availableCategories: [],
      categoriesLoaded: false
    )
    #expect(
      MultiServerImportReviewSheet.categoryPickerOptions(for: failedNone).shouldShowPicker == false
    )

    let unsupported = Self.makeTargetReview(
      supportsCategories: false,
      effectiveCategory: "Movies",
      availableCategories: [TorrentCategory(name: "Movies", savePath: "/downloads/Movies")],
      categoriesLoaded: true
    )
    #expect(
      MultiServerImportReviewSheet.categoryPickerOptions(for: unsupported).shouldShowPicker == false
    )
  }

  @MainActor
  @Test("Clearing inherited category sends no category for empty, disjoint, and failed lookups")
  func clearingInheritedCategorySendsNoCategory() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue622-inherited-category")
    defer {
      TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let emptyServer = ServerProfile(
      id: UUID(),
      name: "qBT Empty",
      host: "qbt-empty.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let disjointServer = ServerProfile(
      id: UUID(),
      name: "qBT Disjoint",
      host: "qbt-disjoint.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let failedServer = ServerProfile(
      id: UUID(),
      name: "qBT Failed",
      host: "qbt-failed.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = Issue622QBTMockTransport(
      behaviorByHost: [
        "qbt-empty.example": .empty,
        "qbt-disjoint.example": .list(["Music"]),
        "qbt-failed.example": .fail,
      ]
    )
    let appState = AppState(
      profiles: [emptyServer, disjointServer, failedServer],
      selectedProfileID: emptyServer.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "v5.2.2",
      rpcVersion: 2,
      downloadDir: "/downloads/qbt-empty.example",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.sessionStats = SessionStats(
      activeTorrentCount: 0,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: 0,
      uploadSpeed: 0
    )
    appState.torrents = []
    appState.ptSafeModeEnabled = true

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "e", count: 40))&dn=Issue622"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [emptyServer.id, disjointServer.id, failedServer.id],
      initialPaused: false,
      initialCategory: "Movies"
    )
    await appState.fleetBridge.multiServerImportProbeTask?.value

    let plan = try #require(appState.multiServerImportPlan)
    let emptyTarget = try #require(plan.targets.first { $0.serverID == emptyServer.id })
    let disjointTarget = try #require(plan.targets.first { $0.serverID == disjointServer.id })
    let failedTarget = try #require(plan.targets.first { $0.serverID == failedServer.id })

    let emptyOptions = MultiServerImportReviewSheet.categoryPickerOptions(for: emptyTarget)
    #expect(emptyOptions.shouldShowPicker == true)
    #expect(emptyOptions.selectedTag == "Movies")
    #expect(emptyOptions.missingEffectiveCategory == "Movies")
    #expect(emptyOptions.availableCategoryNames.isEmpty)

    let disjointOptions = MultiServerImportReviewSheet.categoryPickerOptions(for: disjointTarget)
    #expect(disjointOptions.shouldShowPicker == true)
    #expect(disjointOptions.selectedTag == "Movies")
    #expect(disjointOptions.missingEffectiveCategory == "Movies")
    #expect(disjointOptions.availableCategoryNames == ["Music"])

    let failedOptions = MultiServerImportReviewSheet.categoryPickerOptions(for: failedTarget)
    #expect(failedOptions.shouldShowPicker == true)
    #expect(failedOptions.selectedTag == "Movies")
    #expect(failedOptions.missingEffectiveCategory == "Movies")
    #expect(failedOptions.availableCategoryNames.isEmpty)

    // Clear all three via the exact value emitted by the "None" picker option.
    appState.setMultiServerImportCategory("", for: emptyServer.id)
    appState.setMultiServerImportCategory("", for: disjointServer.id)
    appState.setMultiServerImportCategory("", for: failedServer.id)

    let clearedPlan = try #require(appState.multiServerImportPlan)
    #expect(clearedPlan.targets.first { $0.serverID == emptyServer.id }?.effectiveCategory == nil)
    #expect(
      clearedPlan.targets.first { $0.serverID == disjointServer.id }?.effectiveCategory == nil
    )
    #expect(clearedPlan.targets.first { $0.serverID == failedServer.id }?.effectiveCategory == nil)

    #expect(clearedPlan.canExecute)
    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 3)
    #expect(result.totalCounts.failed == 0)

    let emptyFields = try #require(await transport.lastAddFields(for: "qbt-empty.example"))
    let disjointFields = try #require(await transport.lastAddFields(for: "qbt-disjoint.example"))
    let failedFields = try #require(await transport.lastAddFields(for: "qbt-failed.example"))
    #expect(emptyFields["category"] == nil)
    #expect(disjointFields["category"] == nil)
    #expect(failedFields["category"] == nil)
  }
}
