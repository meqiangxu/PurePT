import Foundation
import PurePTCore
import Security
import Testing

@testable import PurePT

private actor Issue428RecordingRPCTransport: RPCTransport {
  struct RecordedRequest: Sendable, Equatable {
    let url: String
    let host: String?
    let authorization: String?
  }

  private var recordedRequests: [RecordedRequest] = []

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    recordedRequests.append(
      RecordedRequest(
        url: request.url?.absoluteString ?? "",
        host: request.url?.host,
        authorization: request.value(forHTTPHeaderField: "Authorization")
      )
    )
    guard
      let response = HTTPURLResponse(
        url: request.url ?? URL(fileURLWithPath: "/"),
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data("{\"result\":\"success\",\"arguments\":{}}".utf8), response)
  }

  func requests() -> [RecordedRequest] {
    recordedRequests
  }
}

@Suite("Issue #428 Endpoint and Credential Pairing Tests")
struct Issue428EndpointCredentialPairingTests {
  private func makeProfile(
    id: UUID = UUID(),
    name: String = "Server A",
    host: String = "a.example",
    port: Int = 9091,
    username: String = "alice",
    password: String = ""
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: host,
      port: port,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: username,
      password: password,
      fleetMonitoringEnabled: false,
      engine: .transmission
    )
  }

  @Test("Denied password update on endpoint change keeps old server paired across relaunch")
  @MainActor
  func deniedEndpointAndPasswordChangeKeepsOldEndpoint() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue428-endpoint-pw")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Server A", host: "a.example", username: "alice")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(initialPasswords: [profileA.id: "secret-a"])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([profileA])

    let initialState = AppState(
      transport: Issue428RecordingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    #expect(!initialState.hasFailedCredentialLoad(for: profileA.id))
    #expect(initialState.profiles.first?.host == "a.example")
    #expect(initialState.profiles.first?.password == "secret-a")

    credentials.setForcedSaveError(denied)
    var draftB = try #require(initialState.profiles.first)
    draftB.name = "Server B"
    draftB.host = "b.example"
    draftB.password = "secret-b"

    let status = initialState.updateProfile(draftB)
    #expect(status.isFailure)
    #expect(initialState.profiles.first?.host == "a.example")
    #expect(initialState.profiles.first?.name == "Server A")
    #expect(initialState.profiles.first?.password == "secret-a")
    #expect(!initialState.hasPendingCredentialSave(for: profileA.id))
    #expect(credentials.snapshot()[profileA.id] == "secret-a")

    // Simulate quit and relaunch with Keychain access restored.
    initialState.persistProfiles()
    credentials.setForcedSaveError(nil)

    let relaunchTransport = Issue428RecordingRPCTransport()
    let relaunchedState = AppState(
      transport: relaunchTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    let reloaded = try #require(relaunchedState.profiles.first)
    #expect(reloaded.id == profileA.id)
    #expect(reloaded.host == "a.example")
    #expect(reloaded.username == "alice")
    #expect(reloaded.password == "secret-a")

    _ = await relaunchedState.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    let sent = await relaunchTransport.requests()
    #expect(!sent.isEmpty)
    #expect(sent.allSatisfy { $0.host == "a.example" })
    #expect(sent.allSatisfy { !$0.url.contains("b.example") })
    var expectedProfileA = profileA
    expectedProfileA.password = "secret-a"
    #expect(sent.allSatisfy { $0.authorization == expectedProfileA.basicAuthHeaderValue })

    // Once Keychain accepts the update, the new endpoint and password commit together.
    #expect(relaunchedState.updateProfile(draftB) == .saved)
    #expect(relaunchedState.profiles.first?.host == "b.example")
    #expect(relaunchedState.profiles.first?.password == "secret-b")
    #expect(credentials.snapshot()[profileA.id] == "secret-b")

    let postCommitState = AppState(
      transport: Issue428RecordingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    #expect(postCommitState.profiles.first?.host == "b.example")
    #expect(postCommitState.profiles.first?.password == "secret-b")
  }

  @Test("Denied password clear on endpoint change keeps old server paired across relaunch")
  @MainActor
  func deniedEndpointChangeWithClearKeepsOldEndpoint() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue428-endpoint-clear")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Server A", host: "a.example", username: "alice")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(initialPasswords: [profileA.id: "secret-a"])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([profileA])

    let state = AppState(
      transport: Issue428RecordingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    #expect(state.profiles.first?.password == "secret-a")

    credentials.setForcedSaveError(denied)
    var draftB = try #require(state.profiles.first)
    draftB.host = "b.example"
    draftB.password = ""

    #expect(state.updateProfile(draftB, clearStoredPasswordIfEmpty: true).isFailure)
    #expect(state.profiles.first?.host == "a.example")
    #expect(state.profiles.first?.password == "secret-a")
    #expect(!state.hasPendingCredentialSave(for: profileA.id))
    #expect(credentials.snapshot()[profileA.id] == "secret-a")

    credentials.setForcedSaveError(nil)
    let relaunchTransport = Issue428RecordingRPCTransport()
    let relaunched = AppState(
      transport: relaunchTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    #expect(relaunched.profiles.first?.host == "a.example")
    #expect(relaunched.profiles.first?.password == "secret-a")

    _ = await relaunched.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    let sent = await relaunchTransport.requests()
    #expect(!sent.isEmpty)
    #expect(sent.allSatisfy { $0.host == "a.example" })
    var expectedProfileA = profileA
    expectedProfileA.password = "secret-a"
    #expect(sent.allSatisfy { $0.authorization == expectedProfileA.basicAuthHeaderValue })
  }

  @Test("Denied password update on account change keeps old username paired across relaunch")
  @MainActor
  func deniedUsernameAndPasswordChangeKeepsOldAccount() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue428-account-pw")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Server A", host: "a.example", username: "alice")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(initialPasswords: [profileA.id: "secret-a"])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([profileA])

    let state = AppState(
      transport: Issue428RecordingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )

    credentials.setForcedSaveError(denied)
    var draftBob = try #require(state.profiles.first)
    draftBob.username = "bob"
    draftBob.password = "secret-bob"

    #expect(state.updateProfile(draftBob).isFailure)
    #expect(state.profiles.first?.username == "alice")
    #expect(state.profiles.first?.password == "secret-a")
    #expect(!state.hasPendingCredentialSave(for: profileA.id))
    #expect(credentials.snapshot()[profileA.id] == "secret-a")

    credentials.setForcedSaveError(nil)
    let relaunchTransport = Issue428RecordingRPCTransport()
    let relaunched = AppState(
      transport: relaunchTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    #expect(relaunched.profiles.first?.username == "alice")
    #expect(relaunched.profiles.first?.password == "secret-a")

    _ = await relaunched.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: true
    )
    let sent = await relaunchTransport.requests()
    #expect(!sent.isEmpty)
    var expectedAlice = profileA
    expectedAlice.password = "secret-a"
    #expect(sent.allSatisfy { $0.authorization == expectedAlice.basicAuthHeaderValue })
  }

  @Test("Denied save on endpoint change keeping password keeps old endpoint")
  @MainActor
  func deniedEndpointChangeKeepingPasswordKeepsOldEndpoint() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue428-keep-pw")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Server A", host: "a.example", username: "alice")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(initialPasswords: [profileA.id: "secret-a"])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([profileA])

    let state = AppState(
      transport: Issue428RecordingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    credentials.setForcedSaveError(denied)
    var draftB = try #require(state.profiles.first)
    draftB.host = "b.example"

    #expect(state.updateProfile(draftB).isFailure)
    #expect(state.profiles.first?.host == "a.example")
    #expect(state.profiles.first?.password == "secret-a")
    #expect(!state.hasPendingCredentialSave(for: profileA.id))
    #expect(credentials.snapshot()[profileA.id] == "secret-a")
  }

  @Test("Onboarding returns notApplied when endpoint and password update is denied")
  @MainActor
  func deniedOnboardingEndpointChangeReturnsNotApplied() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue428-onboarding")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Server A", host: "a.example", username: "alice")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(initialPasswords: [profileA.id: "secret-a"])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([profileA])

    let state = AppState(
      transport: Issue428RecordingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )
    credentials.setForcedSaveError(denied)
    var draftB = profileA
    draftB.host = "b.example"
    draftB.password = "secret-b"

    let status = state.applyOnboardingServerProfile(draftB, isRemote: true)
    guard case .notApplied = status else {
      Issue.record("Expected onboarding save to report .notApplied when Keychain denies update")
      return
    }
    #expect(state.selectedProfile.host == "a.example")
    #expect(state.selectedProfile.password == "secret-a")
    #expect(!state.hasPendingCredentialSave(for: profileA.id))
    #expect(credentials.snapshot()[profileA.id] == "secret-a")
  }

  @Test("Pending password retry remains paired with old endpoint after denied endpoint change")
  @MainActor
  func pendingPasswordRetryStaysPairedWithOldEndpoint() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue428-pending-retry")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Server A", host: "a.example", username: "alice")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(initialPasswords: [profileA.id: "secret-a"])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([profileA])

    let state = AppState(
      transport: Issue428RecordingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )

    // First, a password-only update on server A remains retryable.
    credentials.setForcedSaveError(denied)
    var updatedPasswordA = try #require(state.profiles.first)
    updatedPasswordA.password = "pending-a"
    #expect(state.updateProfile(updatedPasswordA).isFailure)
    #expect(state.hasPendingCredentialSave(for: profileA.id))
    #expect(state.profiles.first?.host == "a.example")
    #expect(state.profiles.first?.password == "pending-a")

    // A subsequent denied edit to server B must not replace A or overwrite the pending password.
    var draftB = updatedPasswordA
    draftB.host = "b.example"
    draftB.password = "secret-b"
    #expect(state.updateProfile(draftB).isFailure)
    #expect(state.hasPendingCredentialSave(for: profileA.id))
    #expect(state.profiles.first?.host == "a.example")
    #expect(state.profiles.first?.password == "pending-a")

    credentials.setForcedSaveError(nil)
    #expect(state.retryPendingCredentialSaves())
    #expect(state.profiles.first?.host == "a.example")
    #expect(credentials.snapshot()[profileA.id] == "pending-a")
  }
}
