import Charts
import PurePTCore
import SwiftUI

struct TransferHistoryChartSection: View, Equatable {
  @Environment(\.colorScheme) private var colorScheme

  let history: ServerTransferHistory
  let liveTrackerHosts: [String]
  let alertPolicy: TrackerQuotaAlertPolicy

  @State private var selectedRange: TransferHistoryTimeRange = .day24h
  @State private var selectedMetric: TransferHistoryChartMetric = .transferDelta
  @State private var selectedTrackerHost: String?

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.history == rhs.history
      && lhs.liveTrackerHosts == rhs.liveTrackerHosts
      && lhs.alertPolicy == rhs.alertPolicy
  }

  /// Extracts sorted, distinct non-empty tracker hostnames from an analytics snapshot.
  static func liveTrackerHosts(from analytics: SeedingAnalyticsSnapshot) -> [String] {
    var hosts = Set<String>()
    for row in analytics.trackerBreakdown {
      if let host = row.trackerHost, !host.isEmpty {
        hosts.insert(host)
      }
    }
    return hosts.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
  }

  /// Merges persisted history hosts with live tracker hosts in case-insensitive sorted order.
  static func mergedTrackerHosts(
    history: ServerTransferHistory,
    liveTrackerHosts: [String]
  ) -> [String] {
    let historyHosts = history.availableTrackerHosts()
    guard !liveTrackerHosts.isEmpty else { return historyHosts }
    var merged = Set(historyHosts)
    var added = false
    for host in liveTrackerHosts where !host.isEmpty {
      if merged.insert(host).inserted {
        added = true
      }
    }
    guard added else { return historyHosts }
    return merged.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
  }

  var body: some View {
    let availableHosts = Self.mergedTrackerHosts(
      history: history,
      liveTrackerHosts: liveTrackerHosts
    )
    let resolvedHost =
      selectedTrackerHost.flatMap { host in
        availableHosts.contains(host) ? host : nil
      }
    let summary = TransferHistorySeriesBuilder.build(
      from: history,
      range: selectedRange,
      trackerHost: resolvedHost
    )

    VStack(alignment: .leading, spacing: 12) {
      headerRow(availableHosts: availableHosts, resolvedHost: resolvedHost)

      summaryStrip(summary: summary)

      chartBody(summary: summary)
    }
    .padding(14)
    .background(RoundedRectangle(cornerRadius: 10).fill(ThemePalette.cardFill(for: colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(ThemePalette.cardBorder(for: colorScheme), lineWidth: 0.75)
    )
  }

  private func headerRow(availableHosts: [String], resolvedHost: String?) -> some View {
    HStack(alignment: .center, spacing: 10) {
      VStack(alignment: .leading, spacing: 1) {
        Text("Transfer History")
          .font(.system(size: 13.5, weight: .semibold))
        Text("Hourly (72h) & daily (365d) local snapshots")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }

      Spacer()

      Picker(
        "Tracker Scope",
        selection: Binding(
          get: { resolvedHost ?? "" },
          set: { selectedTrackerHost = $0.isEmpty ? nil : $0 }
        )
      ) {
        Text("All Trackers").tag("")
        ForEach(availableHosts, id: \.self) { host in
          Text(host).tag(host)
        }
      }
      .labelsHidden()
      .controlSize(.small)
      .frame(width: 150)
      .accessibilityLabel(L10n.string("Tracker Scope"))

      Picker("Chart Metric", selection: $selectedMetric) {
        ForEach(TransferHistoryChartMetric.allCases) { metric in
          Text(metric.localizedTitle).tag(metric)
        }
      }
      .labelsHidden()
      .controlSize(.small)
      .frame(width: 148)
      .accessibilityLabel(L10n.string("Chart Metric"))

      Picker("Time Range", selection: $selectedRange) {
        ForEach(TransferHistoryTimeRange.allCases) { range in
          Text(range.localizedTitle).tag(range)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.small)
      .frame(width: 220)
      .accessibilityLabel(L10n.string("Time Range"))
    }
  }

  private func summaryStrip(summary: TransferHistorySeriesSummary) -> some View {
    HStack(spacing: 12) {
      summaryCell(
        label: "Period Uploaded",
        value: Formatters.bytes(summary.totalUploadedDeltaBytes),
        tint: ThroughputPalette.upload(for: colorScheme)
      )
      summaryCell(
        label: "Period Downloaded",
        value: Formatters.bytes(summary.totalDownloadedDeltaBytes),
        tint: ThroughputPalette.download(for: colorScheme)
      )
      summaryCell(
        label: "Net Delta",
        value: Formatters.signedBytesDelta(summary.netDeltaBytes),
        tint: summary.netDeltaBytes > 0
          ? .green : (summary.netDeltaBytes < 0 ? .orange : .secondary)
      )
      summaryCell(
        label: "Latest Ratio",
        value: summary.latestRatio.map { Formatters.ratio($0) } ?? "—",
        tint: .primary
      )
    }
  }

  private func summaryCell(label: String, value: String, tint: Color) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(L10n.string(label))
        .font(.caption2)
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 13, weight: .semibold).monospacedDigit())
        .foregroundStyle(tint)
        .lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.035)))
  }

  @ViewBuilder
  private func chartBody(summary: TransferHistorySeriesSummary) -> some View {
    if summary.points.count < 2 {
      VStack(spacing: 5) {
        Image(systemName: "chart.xyaxis.line")
          .font(.system(size: 20, weight: .light))
          .foregroundStyle(.secondary)
        Text("Collecting history snapshots...")
          .font(.callout.weight(.medium))
          .foregroundStyle(.secondary)
        Text("Keep PurePT connected to build hourly and daily transfer trends.")
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
      .frame(maxWidth: .infinity, minHeight: 170)
    } else {
      switch selectedMetric {
      case .transferDelta:
        transferDeltaChart(points: summary.points, summary: summary)
      case .weightedRatio:
        ratioTrendChart(points: summary.points, summary: summary)
      }
    }
  }

  private func transferDeltaChart(
    points: [TransferHistoryChartPoint],
    summary: TransferHistorySeriesSummary
  ) -> some View {
    let uploadColor = ThroughputPalette.upload(for: colorScheme)
    let downloadColor = ThroughputPalette.download(for: colorScheme)
    let uploadLabel = L10n.string("Uploaded")
    let downloadLabel = L10n.string("Downloaded")

    return Chart {
      ForEach(points) { point in
        BarMark(
          x: .value("Time", point.bucketStart),
          y: .value("Bytes", point.uploadedDeltaBytes)
        )
        .position(by: .value("Series", uploadLabel))
        .foregroundStyle(by: .value("Series", uploadLabel))

        BarMark(
          x: .value("Time", point.bucketStart),
          y: .value("Bytes", point.downloadedDeltaBytes)
        )
        .position(by: .value("Series", downloadLabel))
        .foregroundStyle(by: .value("Series", downloadLabel))
      }
    }
    .chartForegroundStyleScale([
      uploadLabel: uploadColor,
      downloadLabel: downloadColor,
    ])
    .chartYAxis {
      AxisMarks(position: .leading) { value in
        AxisGridLine()
        AxisValueLabel {
          if let raw = value.as(Double.self), raw.isFinite {
            let safeBytes = Int64(exactly: max(0, raw).rounded(.down)) ?? Int64.max
            Text(Formatters.compactBytes(safeBytes))
              .font(.caption2.monospacedDigit())
          }
        }
      }
    }
    .chartXAxis {
      AxisMarks(values: .automatic(desiredCount: 5)) { value in
        AxisGridLine()
        AxisValueLabel(format: xAxisDateFormat)
          .font(.caption2)
      }
    }
    .frame(height: 190)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(L10n.string("Transfer History"))
    .accessibilityValue(
      L10n.format(
        "Uploaded %@, Downloaded %@",
        Formatters.bytes(summary.totalUploadedDeltaBytes),
        Formatters.bytes(summary.totalDownloadedDeltaBytes)
      )
    )
  }

  @ViewBuilder
  private func ratioTrendChart(
    points: [TransferHistoryChartPoint],
    summary: TransferHistorySeriesSummary
  ) -> some View {
    let ratioPoints = points.compactMap { point -> (date: Date, ratio: Double)? in
      guard let ratio = point.weightedRatio, ratio.isFinite, ratio >= 0 else { return nil }
      return (point.bucketStart, ratio)
    }

    if ratioPoints.count < 2 {
      VStack(spacing: 5) {
        Text("No ratio data in this range.")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, minHeight: 170)
    } else {
      Chart {
        ForEach(ratioPoints, id: \.date) { item in
          AreaMark(
            x: .value("Time", item.date),
            y: .value("Ratio", item.ratio)
          )
          .interpolationMethod(.monotone)
          .foregroundStyle(
            LinearGradient(
              colors: [
                Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.20),
                Color.accentColor.opacity(0.02),
              ],
              startPoint: .top,
              endPoint: .bottom
            )
          )

          LineMark(
            x: .value("Time", item.date),
            y: .value("Ratio", item.ratio)
          )
          .interpolationMethod(.monotone)
          .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
          .foregroundStyle(Color.accentColor)
        }

        if alertPolicy.isEnabled,
          let threshold = alertPolicy.minTrackerWeightedRatio,
          threshold.isFinite,
          threshold > 0
        {
          RuleMark(y: .value("Threshold", threshold))
            .lineStyle(StrokeStyle(lineWidth: 1.25, dash: [4, 4]))
            .foregroundStyle(.orange)
            .annotation(position: .top, alignment: .trailing) {
              Text(L10n.format("Min %@", Formatters.ratio(threshold)))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.orange)
            }
        }
      }
      .chartYAxis {
        AxisMarks(position: .leading) { value in
          AxisGridLine()
          AxisValueLabel {
            if let raw = value.as(Double.self), raw.isFinite {
              Text(Formatters.ratio(raw))
                .font(.caption2.monospacedDigit())
            }
          }
        }
      }
      .chartXAxis {
        AxisMarks(values: .automatic(desiredCount: 5)) { value in
          AxisGridLine()
          AxisValueLabel(format: xAxisDateFormat)
            .font(.caption2)
        }
      }
      .frame(height: 190)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(L10n.string("Ratio Trend"))
      .accessibilityValue(summary.latestRatio.map { Formatters.ratio($0) } ?? "—")
    }
  }

  private var xAxisDateFormat: Date.FormatStyle {
    switch selectedRange {
    case .day24h:
      return .dateTime.hour(.defaultDigits(amPM: .omitted)).minute()
    case .week7d, .month30d, .allTime:
      return .dateTime.month(.abbreviated).day()
    }
  }
}
