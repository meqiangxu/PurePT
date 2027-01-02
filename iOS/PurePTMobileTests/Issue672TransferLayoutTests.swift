import PurePTCore
import SwiftUI
import Testing
import UIKit

@testable import PurePTMobile

@Suite("Transfer telemetry layout")
@MainActor
struct Issue672TransferLayoutTests {
  private final class Measurements {
    var truncated: [Bool] = []
  }

  // A narrow list after accounting for row insets and the batch selection control.
  private func measure(_ row: some View, size: DynamicTypeSize, width: CGFloat = 240) -> CGFloat {
    let measurements = Measurements()
    let content =
      row
      .environment(\.dynamicTypeSize, size)
      .frame(width: width)
      .fixedSize(horizontal: false, vertical: true)
      .onPreferenceChange(Text.LayoutKey.self) { layouts in
        measurements.truncated = layouts.map {
          if #available(iOS 18, *) { return $0.layout.isTruncated }
          return false
        }
      }
    let host = UIHostingController(rootView: content)
    let bounds = CGSize(width: width, height: 1200)
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
    window.frame = CGRect(origin: .zero, size: bounds)
    window.rootViewController = host
    UIView.performWithoutAnimation { window.isHidden = false }
    defer { window.isHidden = true }
    window.layoutIfNeeded()
    let deadline = Date().addingTimeInterval(1)
    repeat {
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    } while measurements.truncated.isEmpty && Date() < deadline
    host.view.layoutIfNeeded()
    let height = host.sizeThatFits(in: bounds).height
    if #available(iOS 18, *) {
      #expect(measurements.truncated.count >= 7)
      #expect(!measurements.truncated.contains(true), "Dynamic Type \(size)")
    }
    return height
  }

  private func torrent(rate: Int64, status: TorrentStatus) -> Torrent {
    Torrent(
      id: TorrentID("test"),
      name: "Test",
      status: status,
      percentDone: 0.5,
      totalSize: 25 << 30,
      leftUntilDone: 12 << 30,
      rateDownload: rate,
      rateUpload: rate,
      uploadRatio: 1.25,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: 85500,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_750_000_000,
      trackerStats: [],
      labels: [],
      isPrivate: false,
      secondsSeeding: 0
    )
  }

  @Test("Combined rates and size remain readable through refresh")
  func combined() {
    let server = CombinedServerState(
      id: UUID(), profileName: "NAS", redactedEndpoint: "", engine: .transmission,
      health: .healthy, isConnected: true, isStale: false, freshnessState: .initial,
      downloadSpeed: 0, uploadSpeed: 0, activeTorrentCount: 1, totalTorrentCount: 1,
      errorTorrentCount: 0, isPTSafe: true
    )
    for size in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
      @MainActor func height(_ rate: Int64) -> CGFloat {
        let row = CombinedTransferRowPresentation(
          summary: FleetTorrentSummary(torrent: torrent(rate: rate, status: .download)),
          server: server, locale: "en"
        )
        return measure(CombinedTransferRowView(row: row, isSelected: true), size: size)
      }
      #expect(height(0) == height(1023 << 20))
    }
  }

  @Test("Spanish ETA fits beside the ratio at large non-accessibility sizes")
  func spanishETA() {
    L10n.withLanguageMode(.spanish) {
      for (status, width) in [(TorrentStatus.downloadWait, 240.0), (.download, 280.0)] {
        @MainActor func height(_ rate: Int64) -> CGFloat {
          let row = TransferRowPresentation(torrent: torrent(rate: rate, status: status))
          let view = TransferRowView(row: row, isSelected: true)
          return measure(view, size: .xxxLarge, width: width)
        }
        #expect(height(0) == height(1023 << 20))
      }
    }
  }
}
