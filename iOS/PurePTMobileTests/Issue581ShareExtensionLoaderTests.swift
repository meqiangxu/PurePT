import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("Issue #581 Share Extension Loader")
struct Issue581ShareExtensionLoaderTests {
  private final class MockExtensionContext: NSExtensionContext {
    var items: [NSExtensionItem] = []
    override var inputItems: [Any] { items }
  }

  private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var mainThreadFlags: [Bool] = []

    func record(isMainThread: Bool) {
      lock.withLock {
        count += 1
        mainThreadFlags.append(isMainThread)
      }
    }

    var value: Int {
      lock.withLock { count }
    }

    var allOffMainThread: Bool {
      lock.withLock { !mainThreadFlags.isEmpty && mainThreadFlags.allSatisfy { !$0 } }
    }
  }

  private final class ParseGate: @unchecked Sendable {
    private let enteredStream: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let releaseSemaphore = DispatchSemaphore(value: 0)

    init() {
      let (stream, continuation) = AsyncStream<Void>.makeStream()
      self.enteredStream = stream
      self.enteredContinuation = continuation
    }

    func enterAndWait(timeout: TimeInterval = 30) {
      enteredContinuation.yield()
      enteredContinuation.finish()
      _ = releaseSemaphore.wait(timeout: .now() + timeout)
    }

    func waitUntilEntered(timeout: TimeInterval = 30) async -> Bool {
      await withTaskGroup(of: Bool.self) { group in
        group.addTask { [enteredStream] in
          var iterator = enteredStream.makeAsyncIterator()
          return await iterator.next() != nil
        }
        group.addTask {
          try? await Task.sleep(for: .seconds(timeout))
          return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        return result
      }
    }

    func release() {
      enteredContinuation.finish()
      releaseSemaphore.signal()
    }
  }

  private static func bencodeString(_ value: String) -> Data {
    let utf8 = Data(value.utf8)
    return Data("\(utf8.count):".utf8) + utf8
  }

  private static func makeLargeTorrentData(fileCount: Int = 20_000) -> Data {
    var data = Data()
    data.reserveCapacity(fileCount * 64 + 512)
    data.append(Data("d8:announce".utf8))
    data.append(bencodeString("https://pt.example.org/announce.php?passkey=SECRET"))
    data.append(Data("4:infod5:filesl".utf8))
    for index in 0..<fileCount {
      data.append(Data("d6:lengthi16384e4:pathl".utf8))
      data.append(bencodeString("f\(index).bin"))
      data.append(Data("ee".utf8))
    }
    data.append(Data("e4:name12:LargeFixture12:piece lengthi16384e6:pieces".utf8))
    let piecesLength = fileCount * 20
    data.append(Data("\(piecesLength):".utf8))
    data.append(Data(repeating: 0x62, count: piecesLength))
    data.append(Data("ee".utf8))
    return data
  }

  private static func makeTempTorrent(data: Data, name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString)-\(name).torrent")
    try data.write(to: url)
    return url
  }

  @Test("20,000-file attachment parses once off the main actor and returns preparedTorrent")
  @MainActor
  func testLargeAttachmentParsesOnceOffMainActor() async throws {
    let bytes = Self.makeLargeTorrentData(fileCount: 20_000)
    let source = try Self.makeTempTorrent(data: bytes, name: "large")
    defer { try? FileManager.default.removeItem(at: source) }

    let item = NSExtensionItem()
    item.attachments = [NSItemProvider(object: source as NSURL)]
    let context = MockExtensionContext()
    context.items = [item]

    let counter = LockedCounter()
    let batch = await ShareExtensionAttachmentLoader.load(
      from: context,
      parser: { input, maxBytes in
        counter.record(isMainThread: Thread.isMainThread)
        return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
      }
    )
    #expect(counter.value == 1)
    #expect(counter.allOffMainThread)
    guard case .preparedTorrent(let prepared) = batch.candidates.first,
      let metadata = prepared.metadata
    else {
      Issue.record("Expected preparedTorrent candidate. \(batch.loadErrors)")
      return
    }
    #expect(batch.candidates.count == 1)
    #expect(metadata.fileCount == 20_000)
    #expect(Data(base64Encoded: metadata.metainfoBase64) == bytes)
  }

  @Test("Loader stops at the first valid torrent without loading subsequent providers")
  @MainActor
  func testStopsAtFirstValidAttachment() async throws {
    let bytes = Self.makeLargeTorrentData(fileCount: 8)
    let firstURL = try Self.makeTempTorrent(data: bytes, name: "first")
    let secondURL = try Self.makeTempTorrent(data: bytes, name: "second")
    defer {
      try? FileManager.default.removeItem(at: firstURL)
      try? FileManager.default.removeItem(at: secondURL)
    }

    let firstProvider = NSItemProvider(object: firstURL as NSURL)
    let secondLoaded = LockedCounter()
    let secondProvider = NSItemProvider()
    secondProvider.registerDataRepresentation(
      forTypeIdentifier: "org.bittorrent.torrent",
      visibility: .all
    ) { completion in
      secondLoaded.record(isMainThread: Thread.isMainThread)
      completion(bytes, nil)
      return nil
    }

    let item = NSExtensionItem()
    item.attachments = [firstProvider, secondProvider]
    let context = MockExtensionContext()
    context.items = [item]

    let parseCounter = LockedCounter()
    let batch = await ShareExtensionAttachmentLoader.load(
      from: context,
      parser: { input, maxBytes in
        parseCounter.record(isMainThread: Thread.isMainThread)
        return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
      }
    )
    #expect(parseCounter.value == 1)
    #expect(secondLoaded.value == 0)
    guard case .preparedTorrent = batch.candidates.first else {
      Issue.record("Expected preparedTorrent from first attachment")
      return
    }
    #expect(batch.candidates.count == 1)
    #expect(batch.loadErrors.isEmpty)
  }

  @Test("Loader skips corrupt or oversized attachments before returning a valid torrent")
  @MainActor
  func testCorruptAndOversizedAttachments() async throws {
    let validBytes = Self.makeLargeTorrentData(fileCount: 4)
    let corruptURL = try Self.makeTempTorrent(data: Data("not-bencode".utf8), name: "corrupt")
    let validURL = try Self.makeTempTorrent(data: validBytes, name: "valid")
    defer {
      try? FileManager.default.removeItem(at: corruptURL)
      try? FileManager.default.removeItem(at: validURL)
    }

    let item = NSExtensionItem()
    item.attachments = [
      NSItemProvider(object: corruptURL as NSURL),
      NSItemProvider(object: validURL as NSURL),
    ]
    let context = MockExtensionContext()
    context.items = [item]

    let batch = await ShareExtensionAttachmentLoader.load(from: context)
    guard case .preparedTorrent(let prepared) = batch.candidates.first else {
      Issue.record("Expected valid torrent after corrupt attachment")
      return
    }
    #expect(batch.candidates.count == 1)
    #expect(batch.loadErrors.isEmpty)
    #expect(prepared.metadata?.fileCount == 4)

    let oversizedItem = NSExtensionItem()
    oversizedItem.attachments = [NSItemProvider(object: validURL as NSURL)]
    let oversizedContext = MockExtensionContext()
    oversizedContext.items = [oversizedItem]

    let parseCounter = LockedCounter()
    let oversizedBatch = await ShareExtensionAttachmentLoader.load(
      from: oversizedContext,
      maxTorrentBytes: validBytes.count - 1,
      parser: { input, maxBytes in
        parseCounter.record(isMainThread: Thread.isMainThread)
        return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
      }
    )
    #expect(parseCounter.value == 0)
    #expect(oversizedBatch.candidates.isEmpty)
    #expect(!oversizedBatch.loadErrors.isEmpty)
  }

  @Test("Loader cancellation returns empty batch while keeping main actor responsive")
  func testCancellationResponsiveness() async throws {
    let bytes = Self.makeLargeTorrentData(fileCount: 20_000)
    let firstURL = try Self.makeTempTorrent(data: bytes, name: "cancel-first")
    let secondURL = try Self.makeTempTorrent(data: bytes, name: "cancel-second")
    defer {
      try? FileManager.default.removeItem(at: firstURL)
      try? FileManager.default.removeItem(at: secondURL)
    }

    let secondLoaded = LockedCounter()
    let gate = ParseGate()
    defer { gate.release() }
    let parseCounter = LockedCounter()

    let loadTask = Task { @MainActor in
      let secondProvider = NSItemProvider()
      secondProvider.registerDataRepresentation(
        forTypeIdentifier: "org.bittorrent.torrent",
        visibility: .all
      ) { completion in
        secondLoaded.record(isMainThread: Thread.isMainThread)
        completion(bytes, nil)
        return nil
      }

      let item = NSExtensionItem()
      item.attachments = [NSItemProvider(object: firstURL as NSURL), secondProvider]
      let context = MockExtensionContext()
      context.items = [item]

      return await ShareExtensionAttachmentLoader.load(
        from: context,
        parser: { input, maxBytes in
          parseCounter.record(isMainThread: Thread.isMainThread)
          gate.enterAndWait()
          return try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
        }
      )
    }

    guard await gate.waitUntilEntered(timeout: 30) else {
      Issue.record("Timed out waiting for parser to enter barrier")
      loadTask.cancel()
      gate.release()
      _ = await loadTask.value
      return
    }

    #expect(parseCounter.allOffMainThread)
    loadTask.cancel()
    // Main actor must execute immediately while the detached parser is still blocked.
    let responsive = await MainActor.run { true }
    #expect(responsive)

    gate.release()
    let batch = await loadTask.value
    #expect(batch.candidates.isEmpty)
    #expect(batch.loadErrors.isEmpty)
    #expect(parseCounter.value == 1)
    #expect(secondLoaded.value == 0)
  }
}
