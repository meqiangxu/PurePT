import CoreFoundation
import Foundation
import Testing

@testable import PurePT

final class InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: Any] = [:]
  private var registeredDefaults: [String: Any] = [:]
  private let suiteName: String

  override init?(suiteName: String?) {
    self.suiteName = suiteName ?? ""
    super.init(suiteName: nil)
  }

  override func object(forKey defaultName: String) -> Any? {
    lock.withLock {
      storage[defaultName] ?? registeredDefaults[defaultName]
    }
  }

  override func set(_ value: Any?, forKey defaultName: String) {
    lock.withLock {
      if let value {
        storage[defaultName] = value
      } else {
        storage[defaultName] = nil
      }
    }
  }

  override func set(_ value: Bool, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func set(_ value: Int, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func set(_ value: Double, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func set(_ value: Float, forKey defaultName: String) {
    set(value as Any, forKey: defaultName)
  }

  override func set(_ url: URL?, forKey defaultName: String) {
    lock.withLock {
      if let url {
        storage[defaultName] = url.absoluteString
      } else {
        storage[defaultName] = nil
      }
    }
  }

  override func url(forKey defaultName: String) -> URL? {
    let raw = lock.withLock {
      storage[defaultName] ?? registeredDefaults[defaultName]
    }
    if let url = raw as? URL {
      return url
    }
    if let string = raw as? String {
      return URL(string: string)
    }
    return nil
  }

  override func removeObject(forKey defaultName: String) {
    lock.withLock {
      storage[defaultName] = nil
    }
  }

  override func register(defaults registrationDictionary: [String: Any]) {
    lock.withLock {
      for (key, value) in registrationDictionary {
        registeredDefaults[key] = value
      }
    }
  }

  override func dictionaryRepresentation() -> [String: Any] {
    lock.withLock {
      registeredDefaults.merging(storage) { _, current in current }
    }
  }

  override func persistentDomain(forName domainName: String) -> [String: Any]? {
    guard domainName == suiteName else { return nil }
    return lock.withLock { storage }
  }

  override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
    guard domainName == suiteName else { return }
    lock.withLock {
      storage = domain
    }
  }

  override func removePersistentDomain(forName domainName: String) {
    guard domainName == suiteName else { return }
    lock.withLock {
      storage.removeAll()
    }
  }

  override func synchronize() -> Bool {
    true
  }
}

enum TestUserDefaults {
  static let sharedPrefix = "com.purept.tests"

  static var runPrefix: String {
    let envPrefix = ProcessInfo.processInfo.environment["PUREPT_TEST_DEFAULTS_PREFIX"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if let envPrefix, !envPrefix.isEmpty {
      return envPrefix
    }
    return "\(sharedPrefix).pid-\(ProcessInfo.processInfo.processIdentifier)"
  }

  static func makeSuiteName(scope: String) -> String {
    "\(runPrefix).\(scope).\(UUID().uuidString)"
  }

  static func makeIsolated(
    scope: String
  ) throws -> (defaults: UserDefaults, suiteName: String) {
    let suiteName = makeSuiteName(scope: scope)
    let defaults = try #require(InMemoryUserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
  }

  static func plistURL(forSuiteName suiteName: String) -> URL? {
    let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
    return libraryURL?
      .appendingPathComponent("Preferences", isDirectory: true)
      .appendingPathComponent("\(suiteName).plist", isDirectory: false)
  }

  static func cleanup(defaults: UserDefaults, suiteName: String) {
    defaults.removePersistentDomain(forName: suiteName)
    if !(defaults is InMemoryUserDefaults) {
      CFPreferencesAppSynchronize(suiteName as CFString)
      if let url = plistURL(forSuiteName: suiteName) {
        try? FileManager.default.removeItem(at: url)
      }
    }
  }
}

enum TestAsyncWait {
  static func waitUntil(
    timeoutNanoseconds: UInt64 = 2_000_000_000,
    stepNanoseconds: UInt64 = 10_000_000,
    description: String = "condition",
    condition: @Sendable () async -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .nanoseconds(Int64(timeoutNanoseconds))
    while !(await condition()) {
      if clock.now >= deadline {
        Issue.record("Timed out waiting for \(description)")
        return
      }
      try await Task.sleep(nanoseconds: stepNanoseconds)
    }
  }

  @MainActor
  static func waitUntil(
    timeoutNanoseconds: UInt64 = 2_000_000_000,
    stepNanoseconds: UInt64 = 10_000_000,
    description: String = "condition",
    condition: @MainActor () -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .nanoseconds(Int64(timeoutNanoseconds))
    while !condition() {
      if clock.now >= deadline {
        Issue.record("Timed out waiting for \(description)")
        return
      }
      try await Task.sleep(nanoseconds: stepNanoseconds)
    }
  }
}

@Suite("Test Hygiene & Isolation")
struct TestHygieneTests {
  @Test("TestUserDefaults.makeIsolated stays in memory and never creates plist files on disk")
  func testCleanupRemovesPlistFromDisk() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "hygiene")
    #expect(suiteName.hasPrefix("\(TestUserDefaults.sharedPrefix)."))

    defaults.set("value", forKey: "PurePT.hygieneCheck")
    #expect(defaults.string(forKey: "PurePT.hygieneCheck") == "value")
    #expect(defaults.synchronize())

    let plistURL = try #require(TestUserDefaults.plistURL(forSuiteName: suiteName))
    #expect(!FileManager.default.fileExists(atPath: plistURL.path))

    TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName)
    #expect(defaults.string(forKey: "PurePT.hygieneCheck") == nil)
    #expect(!FileManager.default.fileExists(atPath: plistURL.path))
  }

  @Test("AppState defaults notificationDeliverer to Noop when autoStartPolling is false")
  @MainActor
  func testAppStateDefaultsNotificationDelivererToNoop() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "notificationNoop")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    #expect(state.isSmokeIsolatedForTesting)

    await state.refreshNotificationAuthorizationState()
    #expect(state.notificationAuthorizationState == .unavailable)

    let granted = await state.requestNotificationAuthorization()
    #expect(!granted)
  }
}
