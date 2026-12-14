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

/// Cubic Bezier segment produced by monotone cubic Hermite interpolation.
struct SparklineCubicSegment: Equatable, Sendable {
  let control1: CGPoint
  let control2: CGPoint
  let end: CGPoint
}

/// Pure screen-space projection and monotone cubic spline math for Canvas sparklines.
enum SparklineGeometry: Sendable {
  static let defaultVerticalInset: CGFloat = 0.75

  static func screenPoints(
    from points: [SparklinePoint],
    capacity: Int,
    upperBound: Double,
    size: CGSize,
    verticalInset: CGFloat = defaultVerticalInset
  ) -> [CGPoint] {
    guard size.width.isFinite, size.height.isFinite,
      size.width > 0, size.height > 0,
      upperBound.isFinite, upperBound > 0,
      !points.isEmpty
    else {
      return []
    }

    let maxSlot = CGFloat(max(2, capacity) - 1)
    let safeInset = verticalInset.isFinite ? verticalInset : 0
    let inset = min(max(0, safeInset), size.height * 0.25)
    let topY = inset
    let bottomY = max(topY, size.height - inset)
    let drawableHeight = bottomY - topY

    return points.map { point in
      let clampedSlot = min(max(0, CGFloat(point.slot)), maxSlot)
      let rawValue =
        (point.bytesPerSecond.isFinite && point.bytesPerSecond > 0) ? point.bytesPerSecond : 0
      let normalizedY = min(1.0, rawValue / upperBound)
      let x = (clampedSlot / maxSlot) * size.width
      let y = bottomY - CGFloat(normalizedY) * drawableHeight
      return CGPoint(x: x, y: y)
    }
  }

  /// Computes Fritsch-Carlson monotone cubic Hermite segments without overshoot.
  static func monotoneCubicSegments(for points: [CGPoint]) -> [SparklineCubicSegment] {
    guard points.count >= 2,
      points.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
    else {
      return []
    }

    let count = points.count
    let segmentCount = count - 1
    var dx = [CGFloat](repeating: 0, count: segmentCount)
    var slopes = [CGFloat](repeating: 0, count: segmentCount)

    for index in 0..<segmentCount {
      let deltaX = points[index + 1].x - points[index].x
      dx[index] = deltaX
      if deltaX > 0 {
        slopes[index] = (points[index + 1].y - points[index].y) / deltaX
      }
    }

    var tangents = [CGFloat](repeating: 0, count: count)
    tangents[0] = slopes[0]
    tangents[count - 1] = slopes[segmentCount - 1]

    if count > 2 {
      for index in 1..<(count - 1) {
        let prevSlope = slopes[index - 1]
        let nextSlope = slopes[index]
        if prevSlope * nextSlope > 0, dx[index - 1] > 0, dx[index] > 0 {
          let w1 = 2 * dx[index] + dx[index - 1]
          let w2 = dx[index] + 2 * dx[index - 1]
          let numerator = (w1 + w2) * prevSlope * nextSlope
          let denominator = w1 * nextSlope + w2 * prevSlope
          if numerator.isFinite, denominator.isFinite, abs(denominator) > 1e-18 {
            tangents[index] = numerator / denominator
          }
        }
      }
    }

    for index in 0..<segmentCount {
      let slope = slopes[index]
      if abs(slope) < 1e-12 || dx[index] <= 0 {
        tangents[index] = 0
        tangents[index + 1] = 0
      } else {
        let alpha = tangents[index] / slope
        let beta = tangents[index + 1] / slope
        let radiusSquared = alpha * alpha + beta * beta
        if radiusSquared > 9.0 {
          let scale = 3.0 / sqrt(radiusSquared)
          tangents[index] = scale * alpha * slope
          tangents[index + 1] = scale * beta * slope
        }
      }
    }

    var segments: [SparklineCubicSegment] = []
    segments.reserveCapacity(segmentCount)
    for index in 0..<segmentCount {
      let p0 = points[index]
      let p1 = points[index + 1]
      let thirdDX = max(0, dx[index]) / 3.0
      let minY = min(p0.y, p1.y)
      let maxY = max(p0.y, p1.y)
      let rawC1Y = p0.y + tangents[index] * thirdDX
      let rawC2Y = p1.y - tangents[index + 1] * thirdDX
      let c1 = CGPoint(x: p0.x + thirdDX, y: min(max(rawC1Y, minY), maxY))
      let c2 = CGPoint(x: p1.x - thirdDX, y: min(max(rawC2Y, minY), maxY))
      segments.append(SparklineCubicSegment(control1: c1, control2: c2, end: p1))
    }
    return segments
  }

  static func linePath(for screenPoints: [CGPoint]) -> Path {
    guard screenPoints.count >= 2,
      let first = screenPoints.first,
      screenPoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
    else {
      return Path()
    }
    let segments = monotoneCubicSegments(for: screenPoints)
    var path = Path()
    path.move(to: first)
    for segment in segments {
      path.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
    }
    return path
  }

  static func areaPath(for screenPoints: [CGPoint], baselineY: CGFloat) -> Path {
    guard screenPoints.count >= 2,
      baselineY.isFinite,
      let first = screenPoints.first,
      let last = screenPoints.last,
      screenPoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
    else {
      return Path()
    }
    var path = linePath(for: screenPoints)
    path.addLine(to: CGPoint(x: last.x, y: baselineY))
    path.addLine(to: CGPoint(x: first.x, y: baselineY))
    path.closeSubpath()
    return path
  }
}

private func drawSparklineSeries(
  in context: inout GraphicsContext,
  size: CGSize,
  points: [SparklinePoint],
  capacity: Int,
  upperBound: Double,
  tint: Color,
  topOpacity: Double,
  bottomOpacity: Double
) {
  let screenPoints = SparklineGeometry.screenPoints(
    from: points,
    capacity: capacity,
    upperBound: upperBound,
    size: size
  )
  guard screenPoints.count >= 2 else { return }

  let areaPath = SparklineGeometry.areaPath(for: screenPoints, baselineY: size.height)
  let linePath = SparklineGeometry.linePath(for: screenPoints)

  context.fill(
    areaPath,
    with: .linearGradient(
      Gradient(colors: [tint.opacity(topOpacity), tint.opacity(bottomOpacity)]),
      startPoint: .zero,
      endPoint: CGPoint(x: 0, y: size.height)
    )
  )
  context.stroke(
    linePath,
    with: .color(tint),
    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
  )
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
    let topOpacity = ThroughputPalette.areaTopOpacity(for: colorScheme)
    let bottomOpacity = ThroughputPalette.areaBottomOpacity(for: colorScheme)

    Canvas { context, size in
      guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
        return
      }
      drawSparklineSeries(
        in: &context,
        size: size,
        points: points,
        capacity: resolvedCapacity,
        upperBound: upperBound,
        tint: tint,
        topOpacity: topOpacity,
        bottomOpacity: bottomOpacity
      )
    }
    .frame(height: height)
    .clipped()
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

    Canvas { context, size in
      guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
        return
      }
      drawSparklineSeries(
        in: &context,
        size: size,
        points: downloadPoints,
        capacity: resolvedCapacity,
        upperBound: upperBound,
        tint: downloadColor,
        topOpacity: topOpacity,
        bottomOpacity: bottomOpacity
      )
      drawSparklineSeries(
        in: &context,
        size: size,
        points: uploadPoints,
        capacity: resolvedCapacity,
        upperBound: upperBound,
        tint: uploadColor,
        topOpacity: topOpacity * 0.92,
        bottomOpacity: bottomOpacity
      )
    }
    .frame(height: height)
    .clipped()
    .accessibilityHidden(true)
  }
}
