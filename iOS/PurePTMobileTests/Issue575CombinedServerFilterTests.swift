import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("Issue #575 Combined Server Filter Presentation")
struct Issue575CombinedServerFilterTests {
  private static func makeServerState(
    name: String = "Seedbox",
    health: FleetHealthStatus = .error,
    isConnected: Bool = false,
    credentialLoadWarning: String? = nil,
    lastErrorMessage: String? = nil,
    isPolling: Bool = false
  ) -> CombinedServerState {
    CombinedServerState(
      id: UUID(),
      profileName: name,
      redactedEndpoint: "https://example.invalid:9091",
      engine: .transmission,
      health: health,
      isConnected: isConnected,
      isStale: health == .error,
      freshnessState: .initial,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 0,
      errorTorrentCount: 0,
      isPTSafe: isConnected ? true : nil,
      lastErrorMessage: lastErrorMessage,
      credentialLoadWarning: credentialLoadWarning,
      lastUpdatedAt: nil,
      isPolling: isPolling
    )
  }

  @Test("Single-server filtered copy identifies the server across en, es, and zh-Hans")
  func testSingleServerCopyLocalization() {
    let offline = Self.makeServerState(name: "Box B", health: .error, isConnected: false)
    let loading = Self.makeServerState(name: "Box B", health: .connecting, isConnected: false)
    let empty = Self.makeServerState(name: "Box B", health: .healthy, isConnected: true)

    L10n.withLanguageMode(.english) {
      let loadingCopy = CombinedTransferStateCopy.resolve(
        viewState: .loading,
        filteredServer: loading
      )
      #expect(loadingCopy.description == "Loading transfers from Box B...")

      let emptyCopy = CombinedTransferStateCopy.resolve(
        viewState: .empty,
        filteredServer: empty
      )
      #expect(emptyCopy.title == "No Transfers")
      #expect(emptyCopy.description == "No transfers were reported by Box B.")
      #expect(emptyCopy.showsAction)
      #expect(!emptyCopy.isActionDisabled)

      let noResultsCopy = CombinedTransferStateCopy.resolve(
        viewState: .noResults(totalCount: 3),
        filteredServer: empty
      )
      #expect(
        noResultsCopy.description
          == "No transfers match the active filter or search (3 total on Box B)."
      )

      let offlineCopy = CombinedTransferStateCopy.resolve(
        viewState: .allOffline(message: "Connection refused"),
        filteredServer: offline
      )
      #expect(offlineCopy.title == "Box B is offline")
      #expect(offlineCopy.description == "Connection refused")
      #expect(offlineCopy.showsAction)
      #expect(!offlineCopy.isActionDisabled)
    }

    L10n.withLanguageMode(.spanish) {
      let loadingCopy = CombinedTransferStateCopy.resolve(
        viewState: .loading,
        filteredServer: loading
      )
      #expect(loadingCopy.description == "Cargando transferencias de Box B…")

      let noResultsCopy = CombinedTransferStateCopy.resolve(
        viewState: .noResults(totalCount: 3),
        filteredServer: empty
      )
      let expectedNoResults =
        "Ninguna transferencia coincide con el filtro o la búsqueda actual"
        + " (3 en total en Box B)."
      #expect(noResultsCopy.description == expectedNoResults)

      let offlineCopy = CombinedTransferStateCopy.resolve(
        viewState: .allOffline(message: "Box B está desconectado en este momento."),
        filteredServer: offline
      )
      #expect(offlineCopy.title == "Box B está desconectado")
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      let loadingCopy = CombinedTransferStateCopy.resolve(
        viewState: .loading,
        filteredServer: loading
      )
      #expect(loadingCopy.description == "正在从 Box B 加载传输…")

      let noResultsCopy = CombinedTransferStateCopy.resolve(
        viewState: .noResults(totalCount: 3),
        filteredServer: empty
      )
      #expect(
        noResultsCopy.description
          == "没有符合当前筛选或搜索条件的传输任务（Box B 共 3 个）。"
      )

      let emptyCopy = CombinedTransferStateCopy.resolve(
        viewState: .empty,
        filteredServer: empty
      )
      #expect(emptyCopy.description == "Box B 当前没有传输任务。")

      let offlineCopy = CombinedTransferStateCopy.resolve(
        viewState: .allOffline(message: "Box B 当前处于离线状态。"),
        filteredServer: offline
      )
      #expect(offlineCopy.title == "Box B 已离线")
    }
  }

  @Test("All-servers copy preserves fleet wording when unfiltered")
  func testUnfilteredCopyPreservesFleetWording() {
    L10n.withLanguageMode(.english) {
      #expect(
        CombinedTransferStateCopy.resolve(viewState: .loading, filteredServer: nil).description
          == "Loading transfers..."
      )
      #expect(
        CombinedTransferStateCopy.resolve(viewState: .empty, filteredServer: nil).description
          == "No transfers were reported by your connected servers."
      )
      #expect(
        CombinedTransferStateCopy.resolve(
          viewState: .noResults(totalCount: 5),
          filteredServer: nil
        ).description
          == "No transfers match the active filter or search (5 total across servers)."
      )
      let offlineCopy = CombinedTransferStateCopy.resolve(
        viewState: .allOffline(message: "All configured servers are currently offline."),
        filteredServer: nil
      )
      #expect(offlineCopy.title == "All Servers Offline")
      #expect(offlineCopy.showsAction)
      #expect(!offlineCopy.isActionDisabled)
    }
  }

  @Test("Filtered offline action hides retry for credential warnings and disables while polling")
  func testFilteredActionState() {
    let warningServer = Self.makeServerState(
      name: "Locked Server",
      health: .error,
      isConnected: false,
      credentialLoadWarning: "Keychain unavailable"
    )
    let pollingServer = Self.makeServerState(
      name: "Retrying Server",
      health: .error,
      isConnected: false,
      lastErrorMessage: "Timed out",
      isPolling: true
    )

    let warningCopy = CombinedTransferStateCopy.resolve(
      viewState: .allOffline(message: "Keychain unavailable"),
      filteredServer: warningServer
    )
    #expect(!warningCopy.showsAction)

    let pollingCopy = CombinedTransferStateCopy.resolve(
      viewState: .allOffline(message: "Timed out"),
      filteredServer: pollingServer
    )
    #expect(pollingCopy.showsAction)
    #expect(pollingCopy.isActionDisabled)
  }

  @Test("Coordinator integrates with CombinedTransferStateCopy for connected A and offline B")
  @MainActor
  func testCoordinatorCopyIntegration() async {
    let profileA = ServerProfile(name: "Server A", host: "10.0.0.1")
    let profileB = ServerProfile(name: "Server B", host: "10.0.0.2")
    let backendA = StubTorrentBackend(profile: profileA)
    let backendB = StubTorrentBackend(
      profile: profileB,
      torrents: [],
      forcedError: URLError(.cannotConnectToHost)
    )
    let coordinator = MobileFleetTransferCoordinator { profile, _ in
      profile.id == profileA.id ? backendA : backendB
    }
    coordinator.activate(
      servers: [
        SavedServerState(profile: profileA, hasStoredPassword: false),
        SavedServerState(profile: profileB, hasStoredPassword: false),
      ],
      sceneActivity: .inactive
    )
    defer { coordinator.deactivate() }

    await coordinator.refreshAll()
    coordinator.setServerFilter(profileB.id)

    L10n.withLanguageMode(.english) {
      let copy = CombinedTransferStateCopy.resolve(
        viewState: coordinator.viewState,
        filteredServer: coordinator.filteredServerState
      )
      #expect(copy.title == "Server B is offline")
      #expect(copy.showsAction)
      #expect(!copy.description.isEmpty)
    }
  }
}
