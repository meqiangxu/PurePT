import Foundation
import PurePTCore
import PurePTFoundationModels
import Testing

@Suite("Issue #692 Read-Only Chinese Paused Queries")
struct Issue692ChinesePausedQueryTests {
  private static func makeScope(serverID: UUID = UUID()) -> AskPurePTConversationScope {
    AskPurePTConversationScope(
      serverScope: .server(serverID),
      authorizedServerIDs: [serverID],
      label: "NAS"
    )
  }

  private static func makePriorQueryTasksContext(
    scope: AskPurePTConversationScope,
    filter: AskPurePTTaskFilter,
    limit: Int = 15
  ) -> AskPurePTFollowUpContext {
    let request = AskPurePTQueryRequest(
      operation: AskPurePTQueryType.queryTasks.rawValue,
      scope: scope.serverScope,
      limit: limit,
      filter: filter
    )
    return AskPurePTFollowUpContext(
      scope: scope,
      previousRequest: request,
      previousQueryType: .queryTasks,
      previousObservedAt: Date(timeIntervalSince1970: 1_700_000_000),
      previousQuestion: "显示下载中的任务"
    )
  }

  @Test("Standalone Chinese paused-task queries route to query_tasks with paused status")
  func standaloneChinesePausedQueries() {
    let scope = Self.makeScope()
    let questions = [
      "显示已暂停的任务",
      "列出已暂停的种子",
      "查看已暂停的任务",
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
          request.operation == AskPurePTQueryType.queryTasks.rawValue,
          "Expected query_tasks for: \(question)"
        )
        #expect(request.scope == scope.serverScope)
        #expect(request.filter?.status == "paused")
        #expect(request.filter?.hasError == nil)
        #expect(request.filter?.hitAndRunStatus == nil)
      } else {
        Issue.record("Expected execute(query_tasks) for: \(question)")
      }
    }
  }

  @Test("Combined Chinese paused and error query preserves both filters")
  func combinedChinesePausedAndErrorQuery() {
    let scope = Self.makeScope()
    let plan = AskPurePTLocalFallbackPlanner.plan(
      question: "显示已暂停且报错的任务",
      previousContext: nil,
      scope: scope,
      locale: "zh-Hans"
    )
    if case .execute(let request) = plan {
      #expect(request.operation == AskPurePTQueryType.queryTasks.rawValue)
      #expect(request.scope == scope.serverScope)
      #expect(request.filter?.status == "paused")
      #expect(request.filter?.hasError == true)
    } else {
      Issue.record("Expected execute(query_tasks) for combined paused and error query.")
    }
  }

  @Test("Chinese paused follow-up refines prior query_tasks context without losing other filters")
  func chinesePausedFollowUpRefinesPriorContext() {
    let scope = Self.makeScope()
    let priorFilter = AskPurePTTaskFilter(
      tracker: "tracker.example.com",
      status: "downloading",
      hasError: true,
      hitAndRunStatus: "protected",
      minSizeBytes: 1_024,
      maxSizeBytes: 8_192,
      search: "ubuntu",
      limit: 12
    )
    let context = Self.makePriorQueryTasksContext(
      scope: scope,
      filter: priorFilter,
      limit: 15
    )
    let followUps = [
      "只看已暂停的任务",
      "仅查看已暂停的任务",
    ]
    for question in followUps {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: question,
        previousContext: context,
        scope: scope,
        locale: "zh-Hans"
      )
      if case .execute(let request) = plan {
        #expect(
          request.operation == AskPurePTQueryType.queryTasks.rawValue,
          "Expected query_tasks for follow-up: \(question)"
        )
        #expect(request.scope == scope.serverScope)
        #expect(request.limit == 15)
        #expect(request.filter?.status == "paused")
        #expect(request.filter?.tracker == "tracker.example.com")
        #expect(request.filter?.hasError == true)
        #expect(request.filter?.hitAndRunStatus == "protected")
        #expect(request.filter?.minSizeBytes == 1_024)
        #expect(request.filter?.maxSizeBytes == 8_192)
        #expect(request.filter?.search == "ubuntu")
        #expect(request.filter?.limit == 12)
      } else {
        Issue.record("Expected execute(query_tasks) for follow-up: \(question)")
      }
    }
  }

  @Test("Chinese paused follow-up without matching prior context clarifies instead of rejecting")
  func orphanAndMismatchedFollowUpsClarify() {
    let scope = Self.makeScope()
    let otherScope = Self.makeScope()
    let nonTaskPrior = AskPurePTFollowUpContext(
      scope: scope,
      previousRequest: AskPurePTQueryRequest(
        operation: AskPurePTQueryType.liveStatus.rawValue,
        scope: scope.serverScope,
        limit: AskPurePTQueryLimits.defaultLimit
      ),
      previousQueryType: .liveStatus,
      previousObservedAt: Date(timeIntervalSince1970: 1_700_000_000),
      previousQuestion: "查看实时状态"
    )
    let mismatchedScopePrior = Self.makePriorQueryTasksContext(
      scope: otherScope,
      filter: AskPurePTTaskFilter(status: "downloading")
    )

    let cases: [AskPurePTFollowUpContext?] = [nil, nonTaskPrior, mismatchedScopePrior]
    for context in cases {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: "只看已暂停的任务",
        previousContext: context,
        scope: scope,
        locale: "zh-Hans"
      )
      if case .clarify(let prompt, let options) = plan {
        #expect(!prompt.isEmpty)
        #expect(!options.isEmpty)
      } else {
        Issue.record("Expected clarify plan instead of unsupported or execute.")
      }
    }
  }

  @Test("Chinese pause and destructive mutations remain rejected even alongside 已暂停")
  func chineseMutationRequestsRemainUnsupported() {
    let scope = Self.makeScope()
    let mutations = [
      "暂停所有任务",
      "帮我暂停这个种子",
      "显示已暂停的任务并暂停所有任务",
      "暂停已暂停的任务",
      "删除已暂停的任务",
    ]
    for question in mutations {
      let plan = AskPurePTLocalFallbackPlanner.plan(
        question: question,
        previousContext: nil,
        scope: scope,
        locale: "zh-Hans"
      )
      if case .unsupported(let reason) = plan {
        #expect(!reason.isEmpty, "Expected non-empty reason for: \(question)")
      } else {
        Issue.record("Expected unsupported plan for mutation: \(question)")
      }
    }
  }
}
