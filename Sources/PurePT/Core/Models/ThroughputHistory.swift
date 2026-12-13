import Foundation

/// A single timestamped throughput measurement for upload and download rates.
struct ThroughputSample: Identifiable, Equatable, Sendable {
  let id: UInt64
  let timestamp: Date
  let uploadSpeed: Int64
  let downloadSpeed: Int64

  init(id: UInt64, timestamp: Date, uploadSpeed: Int64, downloadSpeed: Int64) {
    self.id = id
    self.timestamp = timestamp
    self.uploadSpeed = max(0, uploadSpeed)
    self.downloadSpeed = max(0, downloadSpeed)
  }
}

/// Identifies which directional throughput metric to project from a sample.
enum ThroughputMetric: String, CaseIterable, Sendable {
  case upload
  case download

  func value(in sample: ThroughputSample) -> Int64 {
    switch self {
    case .upload:
      return sample.uploadSpeed
    case .download:
      return sample.downloadSpeed
    }
  }
}

/// Fixed-capacity circular buffer storing chronological throughput samples in O(1) time.
struct ThroughputRingBuffer: Equatable, Sendable {
  static let defaultCapacity = 60

  let capacity: Int

  private var storage: [ThroughputSample?]
  private var head: Int = 0
  private(set) var count: Int = 0
  private var nextSampleID: UInt64 = 1

  init(capacity: Int = defaultCapacity) {
    let resolvedCapacity = max(1, capacity)
    self.capacity = resolvedCapacity
    self.storage = Array(repeating: nil, count: resolvedCapacity)
  }

  var isEmpty: Bool { count == 0 }

  var isFull: Bool { count == capacity }

  var latest: ThroughputSample? {
    guard count > 0 else { return nil }
    return storage[(head + count - 1) % capacity]
  }

  var samples: [ThroughputSample] {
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

  var peakUploadSpeed: Int64 {
    var peak: Int64 = 0
    for offset in 0..<count {
      if let sample = storage[(head + offset) % capacity], sample.uploadSpeed > peak {
        peak = sample.uploadSpeed
      }
    }
    return peak
  }

  var peakDownloadSpeed: Int64 {
    var peak: Int64 = 0
    for offset in 0..<count {
      if let sample = storage[(head + offset) % capacity], sample.downloadSpeed > peak {
        peak = sample.downloadSpeed
      }
    }
    return peak
  }

  var peakCombinedSpeed: Int64 {
    max(peakUploadSpeed, peakDownloadSpeed)
  }

  mutating func append(timestamp: Date = Date(), uploadSpeed: Int64, downloadSpeed: Int64) {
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

  mutating func replaceLatest(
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

  static func == (lhs: ThroughputRingBuffer, rhs: ThroughputRingBuffer) -> Bool {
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

  mutating func record(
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

  mutating func reset() {
    storage = Array(repeating: nil, count: capacity)
    head = 0
    count = 0
  }
}

/// A right-aligned data point ready for Swift Charts sparkline rendering.
struct SparklinePoint: Identifiable, Equatable, Sendable {
  let slot: Int
  let bytesPerSecond: Double

  var id: Int { slot }
}

/// Projects ring-buffer samples into stable, non-degenerate Swift Charts series.
enum SparklineSeriesBuilder {
  static func xDomain(capacity: Int = ThroughputRingBuffer.defaultCapacity) -> ClosedRange<Int> {
    let resolvedCapacity = max(2, capacity)
    return 0...(resolvedCapacity - 1)
  }

  static func yAxisUpperBound(peakBytesPerSecond: Int64) -> Double {
    max(1.0, Double(max(0, peakBytesPerSecond)) * 1.15)
  }

  static func points(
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
