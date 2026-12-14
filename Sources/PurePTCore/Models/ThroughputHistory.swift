import Foundation

/// A single timestamped throughput measurement for upload and download rates.
public struct ThroughputSample: Identifiable, Equatable, Sendable {
  /// Monotonically increasing sample identifier.
  public let id: UInt64
  /// Timestamp when the measurement was recorded.
  public let timestamp: Date
  /// Upload speed in bytes per second.
  public let uploadSpeed: Int64
  /// Download speed in bytes per second.
  public let downloadSpeed: Int64

  /// Creates a throughput sample with non-negative upload and download rates.
  public init(id: UInt64, timestamp: Date, uploadSpeed: Int64, downloadSpeed: Int64) {
    self.id = id
    self.timestamp = timestamp
    self.uploadSpeed = max(0, uploadSpeed)
    self.downloadSpeed = max(0, downloadSpeed)
  }
}

/// Identifies which directional throughput metric to project from a sample.
public enum ThroughputMetric: String, CaseIterable, Sendable {
  /// Upload rate metric.
  case upload
  /// Download rate metric.
  case download

  /// Extracts the directional rate value from a throughput sample.
  public func value(in sample: ThroughputSample) -> Int64 {
    switch self {
    case .upload:
      return sample.uploadSpeed
    case .download:
      return sample.downloadSpeed
    }
  }
}

/// Fixed-capacity circular buffer storing chronological throughput samples in O(1) time.
public struct ThroughputRingBuffer: Equatable, Sendable {
  /// Default ring buffer capacity (60 samples).
  public static let defaultCapacity = 60

  /// Maximum number of retained throughput samples.
  public let capacity: Int

  private var storage: [ThroughputSample?]
  private var head: Int = 0
  /// Number of samples currently stored in the buffer.
  public private(set) var count: Int = 0
  private var nextSampleID: UInt64 = 1

  /// Creates an empty throughput ring buffer with at least one slot.
  public init(capacity: Int = defaultCapacity) {
    let resolvedCapacity = max(1, capacity)
    self.capacity = resolvedCapacity
    self.storage = Array(repeating: nil, count: resolvedCapacity)
  }

  /// Returns `true` when the buffer holds no samples.
  public var isEmpty: Bool { count == 0 }

  /// Returns `true` when the buffer has reached capacity.
  public var isFull: Bool { count == capacity }

  /// Most recently recorded sample, if any.
  public var latest: ThroughputSample? {
    guard count > 0 else { return nil }
    return storage[(head + count - 1) % capacity]
  }

  /// Chronologically ordered samples currently in the buffer.
  public var samples: [ThroughputSample] {
    guard count > 0 else { return [] }
    var result: [ThroughputSample] = []
    result.reserveCapacity(count)
    for offset in 0..<count {
      if let sample = storage[(head + offset) % capacity] {
        result.append(sample)
      }
    }
    return result
  }

  /// Peak upload speed across currently retained samples.
  public var peakUploadSpeed: Int64 {
    var peak: Int64 = 0
    for offset in 0..<count {
      if let sample = storage[(head + offset) % capacity], sample.uploadSpeed > peak {
        peak = sample.uploadSpeed
      }
    }
    return peak
  }

  /// Peak download speed across currently retained samples.
  public var peakDownloadSpeed: Int64 {
    var peak: Int64 = 0
    for offset in 0..<count {
      if let sample = storage[(head + offset) % capacity], sample.downloadSpeed > peak {
        peak = sample.downloadSpeed
      }
    }
    return peak
  }

  /// Maximum upload or download speed across currently retained samples.
  public var peakCombinedSpeed: Int64 {
    max(peakUploadSpeed, peakDownloadSpeed)
  }

  /// Appends a new throughput sample, evicting the oldest if full.
  public mutating func append(timestamp: Date = Date(), uploadSpeed: Int64, downloadSpeed: Int64) {
    let sample = ThroughputSample(
      id: nextSampleID,
      timestamp: timestamp,
      uploadSpeed: uploadSpeed,
      downloadSpeed: downloadSpeed
    )
    nextSampleID &+= 1

    if count < capacity {
      let insertIndex = (head + count) % capacity
      storage[insertIndex] = sample
      count += 1
    } else {
      storage[head] = sample
      head = (head + 1) % capacity
    }
  }

  /// Replaces the latest sample in place, or appends when empty.
  public mutating func replaceLatest(
    timestamp: Date = Date(),
    uploadSpeed: Int64,
    downloadSpeed: Int64
  ) {
    guard count > 0 else {
      append(timestamp: timestamp, uploadSpeed: uploadSpeed, downloadSpeed: downloadSpeed)
      return
    }
    let latestIndex = (head + count - 1) % capacity
    let sample = ThroughputSample(
      id: nextSampleID,
      timestamp: timestamp,
      uploadSpeed: uploadSpeed,
      downloadSpeed: downloadSpeed
    )
    nextSampleID &+= 1
    storage[latestIndex] = sample
  }

  /// Compares two ring buffers by capacity and logical sample sequence.
  public static func == (lhs: ThroughputRingBuffer, rhs: ThroughputRingBuffer) -> Bool {
    guard lhs.capacity == rhs.capacity, lhs.count == rhs.count else {
      return false
    }
    for offset in 0..<lhs.count {
      let lhsSample = lhs.storage[(lhs.head + offset) % lhs.capacity]
      let rhsSample = rhs.storage[(rhs.head + offset) % rhs.capacity]
      guard lhsSample?.timestamp == rhsSample?.timestamp,
        lhsSample?.uploadSpeed == rhsSample?.uploadSpeed,
        lhsSample?.downloadSpeed == rhsSample?.downloadSpeed
      else {
        return false
      }
    }
    return true
  }

  /// Records a throughput sample while coalescing samples faster than `minInterval`.
  public mutating func record(
    at timestamp: Date = Date(),
    uploadSpeed: Int64,
    downloadSpeed: Int64,
    minInterval: TimeInterval
  ) {
    if let latest {
      let elapsed = timestamp.timeIntervalSince(latest.timestamp)
      if elapsed < 0 {
        replaceLatest(
          timestamp: timestamp,
          uploadSpeed: uploadSpeed,
          downloadSpeed: downloadSpeed
        )
        return
      }
      if elapsed < minInterval {
        replaceLatest(
          timestamp: latest.timestamp,
          uploadSpeed: uploadSpeed,
          downloadSpeed: downloadSpeed
        )
        return
      }
    }
    append(timestamp: timestamp, uploadSpeed: uploadSpeed, downloadSpeed: downloadSpeed)
  }

  /// Clears all retained throughput samples.
  public mutating func reset() {
    storage = Array(repeating: nil, count: capacity)
    head = 0
    count = 0
  }
}

/// A right-aligned data point ready for Swift Charts sparkline rendering.
public struct SparklinePoint: Identifiable, Equatable, Sendable {
  /// Horizontal slot index within the sparkline window.
  public let slot: Int
  /// Rate value at this slot in bytes per second.
  public let bytesPerSecond: Double

  /// Stable identifier matching `slot`.
  public var id: Int { slot }

  /// Creates a sparkline chart point.
  public init(slot: Int, bytesPerSecond: Double) {
    self.slot = slot
    self.bytesPerSecond = bytesPerSecond
  }
}

/// Projects ring-buffer samples into stable, non-degenerate Swift Charts series.
public enum SparklineSeriesBuilder {
  /// Returns the closed horizontal slot range for a sparkline of the given capacity.
  public static func xDomain(
    capacity: Int = ThroughputRingBuffer.defaultCapacity
  ) -> ClosedRange<Int> {
    let resolvedCapacity = max(2, capacity)
    return 0...(resolvedCapacity - 1)
  }

  /// Computes a padded vertical axis upper bound from a peak rate.
  public static func yAxisUpperBound(peakBytesPerSecond: Int64) -> Double {
    max(1.0, Double(max(0, peakBytesPerSecond)) * 1.15)
  }

  /// Projects throughput samples into right-aligned sparkline points.
  public static func points(
    from samples: [ThroughputSample],
    capacity: Int = ThroughputRingBuffer.defaultCapacity,
    metric: ThroughputMetric
  ) -> [SparklinePoint] {
    let resolvedCapacity = max(2, capacity)

    if samples.isEmpty {
      return [
        SparklinePoint(slot: 0, bytesPerSecond: 0),
        SparklinePoint(slot: resolvedCapacity - 1, bytesPerSecond: 0),
      ]
    }

    if samples.count == 1, let onlySample = samples.first {
      let value = Double(max(0, metric.value(in: onlySample)))
      return [
        SparklinePoint(slot: resolvedCapacity - 2, bytesPerSecond: value),
        SparklinePoint(slot: resolvedCapacity - 1, bytesPerSecond: value),
      ]
    }

    let tail = samples.suffix(resolvedCapacity)
    let startSlot = resolvedCapacity - tail.count
    return tail.enumerated().map { offset, sample in
      SparklinePoint(
        slot: startSlot + offset,
        bytesPerSecond: Double(max(0, metric.value(in: sample)))
      )
    }
  }
}
