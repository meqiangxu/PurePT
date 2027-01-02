import Foundation
import PurePTCore

/// Deterministic local planner used when the on-device model is unavailable or disabled.
public enum AskPurePTLocalFallbackPlanner: Sendable {
  /// Returns ordinary structured filter presets for the given scope and locale.
  public static func defaultFallbackFilters(
    scope: AskPurePTServerScope,
    locale: String = "en"
  ) -> [AskPurePTFallbackFilter] {
    let isChinese = locale.lowercased().hasPrefix("zh")
    return [
      AskPurePTFallbackFilter(
        id: "stalled_tasks",
        title: isChinese ? "下载中 / 停滞候选" : "Downloading / stalled candidates",
        request: AskPurePTQueryRequest(
          operation: AskPurePTQueryType.queryTasks.rawValue,
          scope: scope,
          limit: AskPurePTQueryLimits.defaultLimit,
          filter: AskPurePTTaskFilter(
            status: "downloading",
            limit: AskPurePTQueryLimits.defaultLimit
          )
        )
      ),
      AskPurePTFallbackFilter(
        id: "tracker_errors",
        title: isChinese ? "Tracker 错误任务" : "Tasks with tracker errors",
        request: AskPurePTQueryRequest(
          operation: AskPurePTQueryType.queryTasks.rawValue,
          scope: scope,
          limit: AskPurePTQueryLimits.defaultLimit,
          filter: AskPurePTTaskFilter(
            hasError: true,
            limit: AskPurePTQueryLimits.defaultLimit
          )
        )
      ),
      AskPurePTFallbackFilter(
        id: "stalled_tracker_errors",
        title: isChinese ? "下载中且有错误" : "Downloading with errors",
        request: AskPurePTQueryRequest(
          operation: AskPurePTQueryType.queryTasks.rawValue,
          scope: scope,
          limit: AskPurePTQueryLimits.defaultLimit,
          filter: AskPurePTTaskFilter(
            status: "downloading",
            hasError: true,
            limit: AskPurePTQueryLimits.defaultLimit
          )
        )
      ),
      AskPurePTFallbackFilter(
        id: "live_status",
        title: isChinese ? "实时状态与安全" : "Live status and safety",
        request: AskPurePTQueryRequest(
          operation: AskPurePTQueryType.liveStatus.rawValue,
          scope: scope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      ),
      AskPurePTFallbackFilter(
        id: "grouped_diagnostics",
        title: isChinese ? "错误诊断分组" : "Grouped error diagnostics",
        request: AskPurePTQueryRequest(
          operation: AskPurePTQueryType.groupedDiagnostics.rawValue,
          scope: scope,
          limit: AskPurePTQueryLimits.defaultLimit,
          locale: isChinese ? "zh-Hans" : "en"
        )
      ),
      AskPurePTFallbackFilter(
        id: "reclaim_candidates",
        title: isChinese ? "可回收空间候选" : "Reclaim candidates",
        request: AskPurePTQueryRequest(
          operation: AskPurePTQueryType.reclaimCandidates.rawValue,
          scope: scope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      ),
      AskPurePTFallbackFilter(
        id: "list_servers",
        title: isChinese ? "已授权服务器" : "Authorized servers",
        request: AskPurePTQueryRequest(
          operation: AskPurePTQueryType.listServers.rawValue,
          scope: scope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      ),
    ]
  }

  /// Translates a question into a bounded read-only plan without calling any model.
  public static func plan(
    question: String,
    previousContext: AskPurePTFollowUpContext?,
    scope: AskPurePTConversationScope,
    locale: String = "en"
  ) -> AskPurePTLocalToolPlan {
    let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    let isChinese = locale.lowercased().hasPrefix("zh") || containsCJK(trimmed)

    if isUnsupportedMutationRequest(lower: lower, raw: trimmed) {
      let reason =
        isChinese
        ? "Ask PurePT 仅支持只读查询，不会执行删除、暂停、添加或修改操作。"
        : "Ask PurePT is read-only and cannot delete, pause, add, or modify tasks."
      return .unsupported(reason: reason)
    }

    let mentionsTrackerError =
      lower.contains("tracker error")
      || lower.contains("with error")
      || lower.contains("has error")
      || lower.contains("error")
      || trimmed.contains("报错")
      || trimmed.contains("错误")
    let mentionsStalled =
      lower.contains("stalled")
      || lower.contains("stuck")
      || trimmed.contains("卡住")
      || trimmed.contains("停滞")
    let mentionsSeeding = lower.contains("seeding") || trimmed.contains("做种")
    let mentionsPaused = lower.contains("paused") || trimmed.contains("已暂停")
    let mentionsProtected =
      lower.contains("h&r")
      || lower.contains("hit and run")
      || lower.contains("protected")
      || trimmed.contains("保种规则")
      || trimmed.contains("保护")
    let mentionsOnlyFollowUp =
      lower.hasPrefix("only ")
      || lower.hasPrefix("just ")
      || lower.contains("the ones with")
      || trimmed.hasPrefix("只")
      || trimmed.hasPrefix("仅")

    if mentionsOnlyFollowUp {
      guard let previousContext,
        previousContext.scope.matches(scope),
        previousContext.previousQueryType == .queryTasks
      else {
        return ambiguousFilterClarification(isChinese: isChinese)
      }
      if mentionsTrackerError || mentionsStalled || mentionsSeeding || mentionsPaused
        || mentionsProtected
      {
        let prior = previousContext.previousRequest.filter ?? AskPurePTTaskFilter()
        let refined = AskPurePTTaskFilter(
          tracker: prior.tracker,
          status: mentionsStalled
            ? "downloading"
            : mentionsSeeding
              ? "seeding"
              : mentionsPaused ? "paused" : prior.status,
          hasError: mentionsTrackerError ? true : prior.hasError,
          hitAndRunStatus: mentionsProtected ? "protected" : prior.hitAndRunStatus,
          minSizeBytes: prior.minSizeBytes,
          maxSizeBytes: prior.maxSizeBytes,
          search: prior.search,
          limit: prior.limit
        )
        return .execute(
          AskPurePTQueryRequest(
            operation: AskPurePTQueryType.queryTasks.rawValue,
            scope: scope.serverScope,
            limit: previousContext.previousRequest.limit,
            filter: refined
          )
        )
      }
      return ambiguousFilterClarification(isChinese: isChinese)
    }

    let isDiagnosticQuery =
      lower.contains("group")
      || lower.contains("diagnostic")
      || trimmed.contains("诊断")
      || trimmed.contains("分组")

    if mentionsStalled || (mentionsTrackerError && !isDiagnosticQuery) {
      let status: String? =
        mentionsStalled
        ? "downloading"
        : mentionsSeeding
          ? "seeding"
          : mentionsPaused ? "paused" : nil
      let filter = AskPurePTTaskFilter(
        status: status,
        hasError: mentionsTrackerError ? true : nil,
        hitAndRunStatus: mentionsProtected ? "protected" : nil,
        limit: AskPurePTQueryLimits.defaultLimit
      )
      return .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.queryTasks.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit,
          filter: filter
        )
      )
    }

    if isDiagnosticQuery {
      return .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.groupedDiagnostics.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit,
          locale: isChinese ? "zh-Hans" : "en"
        )
      )
    }

    if lower.contains("reclaim")
      || lower.contains("free space")
      || lower.contains("cleanup")
      || trimmed.contains("回收")
      || trimmed.contains("释放")
      || trimmed.contains("清理")
    {
      return .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.reclaimCandidates.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      )
    }

    if lower.contains("status")
      || lower.contains("speed")
      || lower.contains("safety")
      || lower.contains("pt safe")
      || trimmed.contains("状态")
      || trimmed.contains("速度")
      || trimmed.contains("安全")
    {
      return .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.liveStatus.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      )
    }

    if mentionsSeeding || mentionsPaused || mentionsProtected {
      let status: String? =
        mentionsSeeding ? "seeding" : mentionsPaused ? "paused" : nil
      return .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.queryTasks.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit,
          filter: AskPurePTTaskFilter(
            status: status,
            hitAndRunStatus: mentionsProtected ? "protected" : nil,
            limit: AskPurePTQueryLimits.defaultLimit
          )
        )
      )
    }

    // Check generic server wording after specific intents so phrases like
    // "on this server" act as scope rather than forcing list_servers.
    if lower.contains("server") || trimmed.contains("服务器") {
      return .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.listServers.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      )
    }

    return ambiguousFilterClarification(isChinese: isChinese)
  }

  private static func isUnsupportedMutationRequest(lower: String, raw: String) -> Bool {
    let englishTokens = [
      "delete ",
      "remove ",
      "pause ",
      "stop ",
      "resume ",
      "start ",
      "add torrent",
      "edit tracker",
      "reannounce",
      "send to openai",
      "send to cloud",
      "upload to external",
    ]
    if englishTokens.contains(where: { lower.contains($0) }) {
      return true
    }
    let chineseTokens = [
      "删除",
      "移除",
      "暂停",
      "停止",
      "恢复",
      "添加种子",
      "修改tracker",
      "发送给云端",
      "外部模型",
    ]
    // Exclude the read-only state phrase "已暂停" when matching "暂停" so
    // queries for already-paused tasks remain reachable (matching "pause ").
    let rawForPauseCheck = raw.replacingOccurrences(of: "已暂停", with: "")
    return chineseTokens.contains { token in
      token == "暂停" ? rawForPauseCheck.contains(token) : raw.contains(token)
    }
  }

  private static func ambiguousFilterClarification(isChinese: Bool) -> AskPurePTLocalToolPlan {
    if isChinese {
      return .clarify(
        prompt: "请明确要查看的筛选条件。",
        options: ["停滞的任务", "Tracker 错误任务", "实时状态与安全", "可回收空间候选"]
      )
    }
    return .clarify(
      prompt: "Please clarify which filter you want to apply.",
      options: [
        "Stalled tasks",
        "Tasks with tracker errors",
        "Live status and safety",
        "Reclaim candidates",
      ]
    )
  }

  private static func containsCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in
      (0x4E00...0x9FFF).contains(scalar.value)
    }
  }
}
