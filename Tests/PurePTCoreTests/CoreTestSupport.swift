import Foundation
import PurePTCore
import Testing

// These barriers measure simultaneous requests, not latency. A contended simulator
// can take over two minutes to schedule the gated tasks in the full core suite.
#if targetEnvironment(simulator)
  let qBitRequestBarrierTimeout: Duration = .seconds(240)
#else
  let qBitRequestBarrierTimeout: Duration = .seconds(60)
#endif

final class CoreInMemoryUserDefaults: UserDefaults, @unchecked Sendable {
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

enum CoreTestUserDefaults {
  static func makeIsolated(
    scope: String
  ) throws -> (defaults: UserDefaults, suiteName: String) {
    let suiteName = "com.purept.core-tests.\(scope).\(UUID().uuidString)"
    let defaults = try #require(CoreInMemoryUserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
  }

  static func cleanup(defaults: UserDefaults, suiteName: String) {
    defaults.removePersistentDomain(forName: suiteName)
  }
}

enum CoreMockTransportError: LocalizedError {
  case stubError(String)

  var errorDescription: String? {
    switch self {
    case .stubError(let message):
      return message
    }
  }
}

final class CoreMockRPCTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let method: String
    let arguments: [String: AnySendable]
    let sessionIDHeader: String?
  }

  private let lock = NSLock()
  private var recordedCalls: [RecordedCall] = []
  private let handler:
    @Sendable (
      _ callIndex: Int,
      _ request: URLRequest,
      _ method: String,
      _ arguments: [String: Any]
    ) throws -> (Data, HTTPURLResponse)

  init(
    handler:
      @escaping @Sendable (
        _ callIndex: Int,
        _ request: URLRequest,
        _ method: String,
        _ arguments: [String: Any]
      ) throws -> (Data, HTTPURLResponse)
  ) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyData = request.httpBody ?? Data()
    let jsonObject =
      (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] ?? [:]
    let method = jsonObject["method"] as? String ?? ""
    let arguments = jsonObject["arguments"] as? [String: Any] ?? [:]
    let sessionHeader = request.value(forHTTPHeaderField: "X-Transmission-Session-Id")

    let wrappedArgs = arguments.mapValues { AnySendable($0) }
    let callIndex: Int = lock.withLock {
      let index = recordedCalls.count
      recordedCalls.append(
        RecordedCall(
          method: method,
          arguments: wrappedArgs,
          sessionIDHeader: sessionHeader
        )
      )
      return index
    }

    return try handler(callIndex, request, method, arguments)
  }

  var calls: [RecordedCall] {
    lock.withLock { recordedCalls }
  }
}

struct AnySendable: @unchecked Sendable {
  let value: Any

  init(_ value: Any) {
    self.value = value
  }
}

let defaultRPCURL: URL = {
  guard let url = URL(string: "http://127.0.0.1:9091/transmission/rpc") else {
    preconditionFailure("Invalid static RPC URL")
  }
  return url
}()

func makeHTTPResponse(
  url: URL = defaultRPCURL,
  statusCode: Int = 200,
  headers: [String: String] = [:]
) -> HTTPURLResponse {
  guard
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )
  else {
    preconditionFailure("Failed to construct HTTPURLResponse")
  }
  return response
}
