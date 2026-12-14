import PurePTCore
import SwiftUI

enum PieceMapLayout: Sendable {
  static func usesDiscreteCells(pieceCount: Int, width: CGFloat) -> Bool {
    guard pieceCount > 0, pieceCount <= 64, width >= CGFloat(pieceCount) else {
      return false
    }
    let gap: CGFloat = width >= CGFloat(pieceCount * 3) ? 1.0 : 0.5
    let totalGap = gap * CGFloat(max(0, pieceCount - 1))
    let cellWidth = (width - totalGap) / CGFloat(pieceCount)
    return cellWidth >= 1.0
  }
}

struct PieceMapBarView: View {
  let pieceMap: TorrentPieceMap
  var accentColor: Color = .blue
  var height: CGFloat = 14

  var body: some View {
    Canvas { context, size in
      guard size.width.isFinite, size.height.isFinite,
        size.width > 0, size.height > 0,
        pieceMap.pieceCount > 0
      else {
        return
      }

      let trackRect = CGRect(origin: .zero, size: size)
      context.fill(Path(trackRect), with: .color(Color.primary.opacity(0.08)))

      if PieceMapLayout.usesDiscreteCells(pieceCount: pieceMap.pieceCount, width: size.width) {
        let buckets = pieceMap.completionBuckets(bucketCount: pieceMap.pieceCount)
        let count = buckets.count
        let gap: CGFloat = size.width >= CGFloat(count * 3) ? 1.0 : 0.5
        let totalGap = gap * CGFloat(max(0, count - 1))
        let cellWidth = (size.width - totalGap) / CGFloat(count)

        for (index, fraction) in buckets.enumerated() where fraction > 0 {
          let x = CGFloat(index) * (cellWidth + gap)
          let rect = CGRect(x: x, y: 0, width: cellWidth, height: size.height)
          let color = fraction >= 0.999 ? accentColor : accentColor.opacity(0.25 + 0.65 * fraction)
          context.fill(Path(rect), with: .color(color))
        }
      } else {
        let clampedWidth = min(floor(size.width), CGFloat(pieceMap.pieceCount))
        let bucketCount = max(1, min(pieceMap.pieceCount, Int(clampedWidth)))
        let buckets = pieceMap.completionBuckets(bucketCount: bucketCount)
        let colWidth = size.width / CGFloat(buckets.count)

        for (index, fraction) in buckets.enumerated() where fraction > 0 {
          let startX = floor(CGFloat(index) * colWidth)
          let endX = ceil(CGFloat(index + 1) * colWidth)
          let rect = CGRect(x: startX, y: 0, width: max(1, endX - startX), height: size.height)
          let color = fraction >= 0.999 ? accentColor : accentColor.opacity(0.22 + 0.70 * fraction)
          context.fill(Path(rect), with: .color(color))
        }
      }
    }
    .frame(height: height)
    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 4, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
    )
    .accessibilityLabel(
      AccessibilityFormatter.pieceMapLabel(
        pieceCount: pieceMap.pieceCount,
        completionFraction: pieceMap.completionFraction
      )
    )
    .accessibilityValue(Formatters.percent(pieceMap.completionFraction))
  }
}

struct PieceMapCardView: View {
  @Environment(\.colorScheme) private var colorScheme

  let pieceMap: TorrentPieceMap?
  let expectedPieceCount: Int
  let expectedPieceSize: Int64
  let isLoading: Bool
  let accentColor: Color

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 6) {
        Text("Piece Map")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)

        Spacer()

        if let pieceMap {
          Text(headerSummary(for: pieceMap))
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
        } else if expectedPieceCount > 0 {
          Text(metadataOnlySummary)
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }

      if let pieceMap {
        PieceMapBarView(pieceMap: pieceMap, accentColor: accentColor, height: 14)
          .help(tooltipText(for: pieceMap))

        HStack(spacing: 10) {
          legendItem(color: accentColor, label: "Downloaded")
          if !pieceMap.isComplete {
            legendItem(color: accentColor.opacity(0.5), label: "Partial")
            legendItem(color: Color.primary.opacity(0.14), label: "Missing")
          }
          Spacer()
          Text(Formatters.percent(pieceMap.completionFraction))
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.secondary)
        }
      } else if isLoading {
        HStack(spacing: 6) {
          ProgressView()
            .controlSize(.mini)
          Text("Loading piece map...")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
      } else {
        Text("Piece map unavailable (waiting for torrent metadata).")
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func headerSummary(for pieceMap: TorrentPieceMap) -> String {
    let counts = "\(pieceMap.completedCount) / \(pieceMap.pieceCount)"
    if pieceMap.pieceSize > 0 {
      return "\(counts) · \(Formatters.compactBytes(pieceMap.pieceSize))"
    }
    return counts
  }

  private var metadataOnlySummary: String {
    if expectedPieceSize > 0 {
      return L10n.format(
        "%lld pieces · %@",
        expectedPieceCount,
        Formatters.compactBytes(expectedPieceSize)
      )
    }
    return L10n.format("%lld pieces", expectedPieceCount)
  }

  private func tooltipText(for pieceMap: TorrentPieceMap) -> String {
    var text = L10n.format(
      "%lld of %lld pieces downloaded (%@)",
      pieceMap.completedCount,
      pieceMap.pieceCount,
      Formatters.percent(pieceMap.completionFraction)
    )
    if pieceMap.pieceSize > 0 {
      text += L10n.format(" · Piece size: %@", Formatters.bytes(pieceMap.pieceSize))
    }
    return text
  }

  private func legendItem(color: Color, label: String) -> some View {
    HStack(spacing: 4) {
      RoundedRectangle(cornerRadius: 1.5, style: .continuous)
        .fill(color)
        .frame(width: 8, height: 8)
      Text(L10n.string(label))
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
    }
  }
}
