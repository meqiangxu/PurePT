import Foundation
import PurePTCore
import PurePTFoundationModels
import Testing

@Suite("Issue #691 Fallback Server Scope Routing")
struct Issue691FallbackServerScopeRoutingTests {
  private static func makeScope() -> AskPurePTConversationScope {
    let serverID = UUID()
    return AskPurePTConversationScope(
      serverScope: .server(serverID),
      authorizedServerIDs: [serverID],
      label: "NAS"
    )
  }

  @Test("English status, speed, and safety questions scoped to a server route to live_status")
  func englishServerScopedLiveStatusQueries() {
    let scope = Self.makeScope()
    let questions = [
      "Show live status on this server",
      "What is the speed on this server?",
      "Check PT safe mode on this server",
      "Show server safety",
    ]
    for question in questions {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: question,
        previousContext: nil,
        scope: scope,
        locale: "en"
      )
      if case .execute(let request) = plan {
        #expect(
          request.operation == AskPurePTQueryType.liveStatus.rawValue,
          "Expected live_status for: \(question)"
        )
        #expect(request.scope == scope.serverScope)
      } else {
        Issue.record("Expected execute(live_status) for: \(question)")
      }
    }
  }

  @Test("Chinese status, speed, and safety questions scoped to a server route to live_status")
  func chineseServerScopedLiveStatusQueries() {
    let scope = Self.makeScope()
    let questions = [
      "这台服务器的速度如何？",
      "查看这台服务器的实时状态",
      "这台服务器安全吗？",
    ]
    for question in questions {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: question,
        previousContext: nil,
        scope: scope,
        locale: "zh-Hans"
      )
      if case .execute(let request) = plan {
        #expect(
          request.operation == AskPurePTQueryType.liveStatus.rawValue,
          "Expected live_status for: \(question)"
        )
        #expect(request.scope == scope.serverScope)
      } else {
        Issue.record("Expected execute(live_status) for: \(question)")
      }
    }
  }

  @Test("English task questions scoped to a server route to query_tasks with matching filters")
  func englishServerScopedTaskQueries() {
    let scope = Self.makeScope()
    let cases: [(String, String?, String?)] = [
      ("Which tasks are seeding on this server?", "seeding", nil),
      ("Show paused tasks on this server", "paused", nil),
      ("Show H&R protected tasks on this server", nil, "protected"),
    ]
    for (question, expectedStatus, expectedHitAndRun) in cases {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: question,
        previousContext: nil,
        scope: scope,
        locale: "en"
      )
      if case .execute(let request) = plan {
        #expect(
          request.operation == AskPurePTQueryType.queryTasks.rawValue,
          "Expected query_tasks for: \(question)"
        )
        #expect(request.scope == scope.serverScope)
        #expect(request.filter?.status == expectedStatus)
        #expect(request.filter?.hitAndRunStatus == expectedHitAndRun)
      } else {
        Issue.record("Expected execute(query_tasks) for: \(question)")
      }
    }
  }

  @Test("Chinese task questions scoped to a server route to query_tasks with matching filters")
  func chineseServerScopedTaskQueries() {
    let scope = Self.makeScope()
    let cases: [(String, String?, String?)] = [
      ("这台服务器有哪些正在做种的任务？", "seeding", nil),
      ("这台服务器有已暂停的任务吗？", "paused", nil),
      ("这台服务器受保护的任务有哪些？", nil, "protected"),
    ]
    for (question, expectedStatus, expectedHitAndRun) in cases {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: question,
        previousContext: nil,
        scope: scope,
        locale: "zh-Hans"
      )
      if case .execute(let request) = plan {
        #expect(
          request.operation == AskPurePTQueryType.queryTasks.rawValue,
          "Expected query_tasks for: \(question)"
        )
        #expect(request.scope == scope.serverScope)
        #expect(request.filter?.status == expectedStatus)
        #expect(request.filter?.hitAndRunStatus == expectedHitAndRun)
      } else {
        Issue.record("Expected execute(query_tasks) for: \(question)")
      }
    }
  }

  @Test("Explicit English and Chinese requests to list servers still route to list_servers")
  func explicitListServerQueriesStillRouteToListServers() {
    let scope = Self.makeScope()
    let cases: [(String, String)] = [
      ("List authorized servers", "en"),
      ("Which servers are configured?", "en"),
      ("列出已授权服务器", "zh-Hans"),
      ("有哪些服务器？", "zh-Hans"),
    ]
    for (question, locale) in cases {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: question,
        previousContext: nil,
        scope: scope,
        locale: locale
      )
      if case .execute(let request) = plan {
        #expect(
          request.operation == AskPurePTQueryType.listServers.rawValue,
          "Expected list_servers for: \(question)"
        )
        #expect(request.scope == scope.serverScope)
      } else {
        Issue.record("Expected execute(list_servers) for: \(question)")
      }
    }
  }

  @Test("Ambiguous non-server question still requests clarification")
  func ambiguousQuestionStillClarifies() {
    let scope = Self.makeScope()
    let plan = AskPurePTLocalFallbackPlanner.plan(
      question: "Tell me something useful",
      previousContext: nil,
      scope: scope,
      locale: "en"
    )
    if case .clarify(let prompt, let options) = plan {
      #expect(!prompt.isEmpty)
      #expect(!options.isEmpty)
    } else {
      Issue.record("Expected clarify plan for ambiguous question.")
    }
  }

  @Test("Chinese pause mutation request scoped to a server remains unsupported")
  func chinesePauseMutationRemainsUnsupported() {
    let scope = Self.makeScope()
    let plan = AskPurePTLocalFallbackPlanner.plan(
      question: "暂停这台服务器上的所有任务",
      previousContext: nil,
      scope: scope,
      locale: "zh-Hans"
    )
    if case .unsupported(let reason) = plan {
      #expect(!reason.isEmpty)
    } else {
      Issue.record("Expected unsupported plan for Chinese pause mutation request.")
    }
  }
}
