import Charts
import SwiftUI

/// Consistent throughput colors shared across sparklines and speed readouts.
enum ThroughputPalette {
  static let upload = Color(red: 0.09, green: 0.76, blue: 0.49)
  static let download = Color(red: 0.16, green: 0.62, blue: 0.98)
}

/// Renders a single-metric real-time sparkline with a soft vertical gradient fill.
struct SingleMetricSparklineView: View {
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
          colors: [tint.opacity(0.32), tint.opacity(0.02)],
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
  let samples: [ThroughputSample]
  var capacity: Int = ThroughputRingBuffer.defaultCapacity
  var height: CGFloat = 46

  var body: some View {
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
              ThroughputPalette.download.opacity(0.26),
              ThroughputPalette.download.opacity(0.02),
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
              ThroughputPalette.upload.opacity(0.24),
              ThroughputPalette.upload.opacity(0.02),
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
      "Download": ThroughputPalette.download,
      "Upload": ThroughputPalette.upload,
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
