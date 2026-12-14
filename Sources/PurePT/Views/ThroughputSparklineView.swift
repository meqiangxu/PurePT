import Charts
import PurePTCore
import SwiftUI

/// Consistent throughput colors shared across sparklines and speed readouts.
enum ThroughputPalette {
  static func upload(for colorScheme: ColorScheme) -> Color {
    ThemePalette.throughputUpload.color(for: colorScheme)
  }

  static func download(for colorScheme: ColorScheme) -> Color {
    ThemePalette.throughputDownload.color(for: colorScheme)
  }

  static func areaTopOpacity(for colorScheme: ColorScheme) -> Double {
    colorScheme == .dark ? 0.30 : 0.22
  }

  static func areaBottomOpacity(for colorScheme: ColorScheme) -> Double {
    colorScheme == .dark ? 0.03 : 0.02
  }
}

/// Renders a single-metric real-time sparkline with a soft vertical gradient fill.
struct SingleMetricSparklineView: View {
  @Environment(\.colorScheme) private var colorScheme

  let samples: [ThroughputSample]
  var capacity: Int = ThroughputRingBuffer.defaultCapacity
  let metric: ThroughputMetric
  let tint: Color
  var height: CGFloat = 26

  var body: some View {
    let resolvedCapacity = max(2, capacity)
    let tail = Array(samples.suffix(resolvedCapacity))
    let points = SparklineSeriesBuilder.points(
      from: tail,
      capacity: resolvedCapacity,
      metric: metric
    )
    let peak = tail.reduce(Int64(0)) { currentMax, sample in
      max(currentMax, metric.value(in: sample))
    }
    let upperBound = SparklineSeriesBuilder.yAxisUpperBound(peakBytesPerSecond: peak)

    Chart(points) { point in
      AreaMark(
        x: .value("Sample", point.slot),
        y: .value("Speed", point.bytesPerSecond)
      )
      .interpolationMethod(.monotone)
      .foregroundStyle(
        LinearGradient(
          colors: [
            tint.opacity(ThroughputPalette.areaTopOpacity(for: colorScheme)),
            tint.opacity(ThroughputPalette.areaBottomOpacity(for: colorScheme)),
          ],
          startPoint: .top,
          endPoint: .bottom
        )
      )

      LineMark(
        x: .value("Sample", point.slot),
        y: .value("Speed", point.bytesPerSecond)
      )
      .interpolationMethod(.monotone)
      .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
      .foregroundStyle(tint)
    }
    .chartXScale(domain: SparklineSeriesBuilder.xDomain(capacity: resolvedCapacity))
    .chartYScale(domain: 0...upperBound)
    .chartXAxis(.hidden)
    .chartYAxis(.hidden)
    .chartLegend(.hidden)
    .chartPlotStyle { plotArea in
      plotArea.clipped()
    }
    .frame(height: height)
    .animation(nil, value: samples.last?.id)
    .accessibilityHidden(true)
  }
}

/// Renders overlaid upload and download sparklines sharing a unified Y-axis scale.
struct DualThroughputSparklineView: View {
  @Environment(\.colorScheme) private var colorScheme

  let samples: [ThroughputSample]
  var capacity: Int = ThroughputRingBuffer.defaultCapacity
  var height: CGFloat = 46

  var body: some View {
    let uploadColor = ThroughputPalette.upload(for: colorScheme)
    let downloadColor = ThroughputPalette.download(for: colorScheme)
    let topOpacity = ThroughputPalette.areaTopOpacity(for: colorScheme)
    let bottomOpacity = ThroughputPalette.areaBottomOpacity(for: colorScheme)
    let resolvedCapacity = max(2, capacity)
    let tail = Array(samples.suffix(resolvedCapacity))
    let downloadPoints = SparklineSeriesBuilder.points(
      from: tail,
      capacity: resolvedCapacity,
      metric: .download
    )
    let uploadPoints = SparklineSeriesBuilder.points(
      from: tail,
      capacity: resolvedCapacity,
      metric: .upload
    )
    let peak = tail.reduce(Int64(0)) { currentMax, sample in
      max(currentMax, max(sample.uploadSpeed, sample.downloadSpeed))
    }
    let upperBound = SparklineSeriesBuilder.yAxisUpperBound(peakBytesPerSecond: peak)

    Chart {
      ForEach(downloadPoints) { point in
        AreaMark(
          x: .value("Sample", point.slot),
          y: .value("Speed", point.bytesPerSecond),
          series: .value("Series", "Download"),
          stacking: .unstacked
        )
        .interpolationMethod(.monotone)
        .foregroundStyle(
          LinearGradient(
            colors: [
              downloadColor.opacity(topOpacity),
              downloadColor.opacity(bottomOpacity),
            ],
            startPoint: .top,
            endPoint: .bottom
          )
        )

        LineMark(
          x: .value("Sample", point.slot),
          y: .value("Speed", point.bytesPerSecond),
          series: .value("Series", "Download")
        )
        .interpolationMethod(.monotone)
        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        .foregroundStyle(by: .value("Series", "Download"))
      }

      ForEach(uploadPoints) { point in
        AreaMark(
          x: .value("Sample", point.slot),
          y: .value("Speed", point.bytesPerSecond),
          series: .value("Series", "Upload"),
          stacking: .unstacked
        )
        .interpolationMethod(.monotone)
        .foregroundStyle(
          LinearGradient(
            colors: [
              uploadColor.opacity(topOpacity * 0.92),
              uploadColor.opacity(bottomOpacity),
            ],
            startPoint: .top,
            endPoint: .bottom
          )
        )

        LineMark(
          x: .value("Sample", point.slot),
          y: .value("Speed", point.bytesPerSecond),
          series: .value("Series", "Upload")
        )
        .interpolationMethod(.monotone)
        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        .foregroundStyle(by: .value("Series", "Upload"))
      }
    }
    .chartForegroundStyleScale([
      "Download": downloadColor,
      "Upload": uploadColor,
    ])
    .chartXScale(domain: SparklineSeriesBuilder.xDomain(capacity: resolvedCapacity))
    .chartYScale(domain: 0...upperBound)
    .chartXAxis(.hidden)
    .chartYAxis(.hidden)
    .chartLegend(.hidden)
    .chartPlotStyle { plotArea in
      plotArea.clipped()
    }
    .frame(height: height)
    .animation(nil, value: samples.last?.id)
    .accessibilityHidden(true)
  }
}
