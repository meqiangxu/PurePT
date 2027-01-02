import PurePTCore
import PurePTFoundationModels
import SwiftUI

/// Free, read-only Ask PurePT assistant sheet for macOS.
struct AskPurePTSheet: View {
  @Environment(AppState.self) private var appState
  @FocusState private var isQuestionFocused: Bool

  private var store: AskPurePTStore { appState.askPurePT }

  private var scopeBinding: Binding<AskPurePTScopeChoice> {
    Binding(
      get: { store.scopeChoice },
      set: { store.setScopeChoice($0) }
    )
  }

  private var modelEnabledBinding: Binding<Bool> {
    Binding(
      get: { store.isLocalModelEnabled },
      set: { store.isLocalModelEnabled = $0 }
    )
  }

  private var questionBinding: Binding<String> {
    Binding(
      get: { store.draftQuestion },
      set: { store.draftQuestion = $0 }
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      Divider()
      modelStatusBanner
      scopeAndReviewBar
      Divider()
      conversationArea
      Divider()
      composerBar
    }
    .frame(width: 780, height: 640)
    .background(Color(nsColor: .windowBackgroundColor))
    .onAppear {
      store.refreshModelAvailability()
      isQuestionFocused = true
    }
  }

  private var headerBar: some View {
    HStack(spacing: 12) {
      Image(systemName: "sparkles.rectangle.stack")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(Color.accentColor)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 2) {
        Text(L10n.string("Ask PurePT"))
          .font(.headline)
        Text(L10n.string("Local read-only queries. No model action can change a task."))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer()

      Toggle(L10n.string("Local Model"), isOn: modelEnabledBinding)
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityLabel(L10n.string("Use local on-device model"))

      Button(L10n.string("Done")) {
        appState.dismissAskPurePTSheet()
      }
      .keyboardShortcut(.cancelAction)
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 12)
  }

  @ViewBuilder
  private var modelStatusBanner: some View {
    if !store.isLocalModelEnabled {
      bannerRow(
        symbol: "slider.horizontal.3",
        color: .secondary,
        text: L10n.string(
          "Local model assistance is disabled. "
            + "Structured filters and review views remain available."
        )
      )
    } else if case .unavailable(let reason) = store.modelAvailability {
      bannerRow(
        symbol: "info.circle.fill",
        color: .orange,
        text: reason.localizedDescription(locale: L10n.currentLocale)
      )
    }
  }

  private func bannerRow(symbol: String, color: Color, text: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: symbol)
        .foregroundStyle(color)
        .accessibilityHidden(true)
      Text(text)
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 8)
    .background(color.opacity(0.08))
    .overlay(alignment: .bottom) { Divider() }
  }

  private var scopeAndReviewBar: some View {
    HStack(spacing: 10) {
      Picker(L10n.string("Scope"), selection: scopeBinding) {
        Text(L10n.string("Active Server"))
          .tag(AskPurePTScopeChoice.activeServer)
        Text(L10n.string("All Authorized Servers"))
          .tag(AskPurePTScopeChoice.allAuthorized)
        if appState.profiles.count > 1 {
          Divider()
          ForEach(appState.profiles) { profile in
            Text(SensitiveTextRedactor.redactSensitiveText(profile.name))
              .tag(AskPurePTScopeChoice.server(profile.id))
          }
        }
      }
      .pickerStyle(.menu)
      .frame(maxWidth: 260)
      .accessibilityLabel(L10n.string("Query scope"))
      .accessibilityHint(L10n.string("Changing scope resets the current conversation."))

      Text(store.currentConversationScope().label)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)

      Spacer()

      Button {
        appState.openTrackerFailureGroupsFromAskPurePT()
      } label: {
        Label(
          L10n.string("Tracker Failures"),
          systemImage: "antenna.radiowaves.left.and.right.slash"
        )
      }
      .buttonStyle(.bordered)
      .controlSize(.small)

      Button {
        appState.openHitAndRunForecastFromAskPurePT()
      } label: {
        Label(L10n.string("H&R Forecast"), systemImage: "calendar.badge.clock")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 10)
  }

  private var conversationArea: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        if let notice = store.statusNotice, !notice.isEmpty {
          noticeStrip(text: notice, isError: false)
        }
        if let error = store.lastErrorMessage, !error.isEmpty {
          noticeStrip(text: error, isError: true)
        }

        if store.turns.isEmpty {
          emptyStateView
        } else {
          quickFiltersStrip
          ForEach(store.turns) { turn in
            turnCard(turn)
          }
        }

        if store.isQueryInFlight {
          HStack(spacing: 8) {
            ProgressView()
              .controlSize(.small)
            Text(L10n.string("Querying authorized servers..."))
              .font(.caption)
              .foregroundStyle(.secondary)
            Spacer()
            Button(L10n.string("Cancel")) {
              store.cancelActiveQuery()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
          .padding(12)
          .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
      }
      .padding(18)
    }
  }

  private func noticeStrip(text: String, isError: Bool) -> some View {
    HStack(spacing: 8) {
      Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
        .foregroundStyle(isError ? .orange : .secondary)
        .accessibilityHidden(true)
      Text(SensitiveTextRedactor.redactSensitiveText(text))
        .font(.caption)
      Spacer()
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      (isError ? Color.orange : Color.secondary).opacity(0.10),
      in: RoundedRectangle(cornerRadius: 8)
    )
  }

  private var emptyStateView: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.string("Ask about your downloads, errors, safety, or H&R timers"))
          .font(.subheadline.weight(.semibold))
        Text(
          L10n.string(
            "Ask a follow-up to refine results, or use ordinary structured filters below."
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      VStack(alignment: .leading, spacing: 8) {
        Text(L10n.string("Suggested Questions"))
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: 150), spacing: 8)],
          alignment: .leading,
          spacing: 8
        ) {
          ForEach(store.suggestedQuestions()) { item in
            Button(item.title) {
              store.submitQuestion(item.prompt)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityHint(item.prompt)
          }
        }
      }

      quickFiltersStrip
    }
    .padding(16)
    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
  }

  private var quickFiltersStrip: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(L10n.string("Structured Filters"))
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 170), spacing: 8)],
        alignment: .leading,
        spacing: 8
      ) {
        ForEach(store.fallbackFilters(), id: \.id) { filter in
          Button(filter.title) {
            store.applyFallbackFilter(filter)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
    }
  }

  private func turnCard(_ turn: AskPurePTTurn) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(turn.question)
          .font(.subheadline.weight(.semibold))
        Spacer()
        if let coverage = turn.response.coverage {
          coverageBadge(coverage: coverage, isPartial: turn.isPartialOrLimited)
        }
        if let observedAt = turn.observedAt {
          Text(formatObservedTime(observedAt))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityLabel(
              L10n.format("Observed at %@", formatObservedTime(observedAt))
            )
        }
      }

      if turn.isPartialOrLimited {
        noticeStrip(
          text: L10n.string(
            "Partial or limited data: verify offline servers, truncated counts, or missing rules."
          ),
          isError: true
        )
      }

      if !turn.serverFailures.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(turn.serverFailures, id: \.serverID) { failure in
            let text =
              "\(failure.serverName): \(failure.availability.rawValue) — \(failure.message)"
            Text(SensitiveTextRedactor.redactSensitiveText(text))
              .font(.caption2)
              .foregroundStyle(.orange)
          }
        }
      }

      if let unsupported = turn.response.unsupportedReason {
        noticeStrip(text: unsupported, isError: true)
      }

      if let prompt = turn.response.clarificationPrompt {
        VStack(alignment: .leading, spacing: 6) {
          Text(prompt)
            .font(.caption)
          if !turn.response.clarificationOptions.isEmpty {
            HStack(spacing: 6) {
              ForEach(turn.response.clarificationOptions, id: \.self) { option in
                Button(option) {
                  store.submitQuestion(option)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
              }
            }
          }
        }
      }

      if !turn.response.authoritativeFacts.isEmpty {
        factsSection(turn.response.authoritativeFacts)
      }

      if let detail = turn.localDetail {
        localDetailSection(detail, turn: turn)
      }

      if let explanation = turn.response.generatedExplanation, !explanation.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          Text(L10n.string("Likely Cause / Model Summary (Unverified)"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
          Text(SensitiveTextRedactor.redactSensitiveText(explanation))
            .font(.caption)
            .foregroundStyle(.primary)
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
      }

      if let notice = turn.notice {
        Text(notice)
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
    .padding(14)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
    )
  }

  private func coverageBadge(coverage: AskPurePTCoverage, isPartial: Bool) -> some View {
    let color: Color = isPartial ? .orange : .green
    return Text(coverage.rawValue.uppercased())
      .font(.caption2.weight(.semibold))
      .foregroundStyle(color)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.12), in: Capsule())
  }

  private func factsSection(_ facts: [AskPurePTFactItem]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(L10n.string("Measured Facts"))
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 140), spacing: 8)],
        alignment: .leading,
        spacing: 6
      ) {
        ForEach(facts, id: \.key) { fact in
          VStack(alignment: .leading, spacing: 1) {
            Text(fact.label)
              .font(.caption2)
              .foregroundStyle(.secondary)
            Text(fact.value)
              .font(.caption.monospacedDigit().weight(.medium))
          }
          .padding(6)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
        }
      }
    }
  }

  @ViewBuilder
  private func localDetailSection(
    _ detail: AskPurePTLocalDetailSnapshot,
    turn: AskPurePTTurn
  ) -> some View {
    switch detail {
    case .servers(let targets):
      VStack(alignment: .leading, spacing: 6) {
        ForEach(targets) { target in
          linkedTargetRow(target)
        }
      }

    case .liveStatus(let statuses):
      VStack(alignment: .leading, spacing: 8) {
        ForEach(statuses) { status in
          liveStatusRow(status)
        }
      }

    case .tasks(let targets), .reclaim(let targets):
      VStack(alignment: .leading, spacing: 6) {
        if !targets.isEmpty {
          HStack {
            Text(L10n.string("Linked Tasks"))
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.secondary)
            Spacer()
            Button(L10n.string("Open Filtered Table")) {
              Task { await appState.openAskPurePTFilteredTable(for: turn) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
          }
        }
        ForEach(targets.prefix(12)) { target in
          linkedTargetRow(target)
        }
      }

    case .diagnostics(let groups):
      VStack(alignment: .leading, spacing: 8) {
        if !turn.taskTargets.isEmpty {
          HStack {
            Text(L10n.string("Error Groups"))
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.secondary)
            Spacer()
            Button(L10n.string("Open Filtered Table")) {
              Task { await appState.openAskPurePTFilteredTable(for: turn) }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          }
        }
        ForEach(groups) { group in
          errorGroupRow(group)
        }
      }
    }
  }

  private func liveStatusRow(_ status: AskPurePTLiveStatusPresentation) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(status.serverName)
          .font(.caption.weight(.semibold))
        Text(status.engine.displayName)
          .font(.caption2)
          .foregroundStyle(.secondary)
        Text(formatObservedTime(status.observedAt))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
          .accessibilityLabel(
            L10n.format("Observed at %@", formatObservedTime(status.observedAt))
          )
        Spacer()
        safetyBadge(status.ptSafetyStatus, unsafeProtocols: status.unsafeProtocols)
      }

      HStack(spacing: 12) {
        let down = ByteCountFormatter.string(
          fromByteCount: status.downloadSpeedBytesPerSecond,
          countStyle: .file
        )
        let up = ByteCountFormatter.string(
          fromByteCount: status.uploadSpeedBytesPerSecond,
          countStyle: .file
        )
        Text("↓ \(down)/s")
        Text("↑ \(up)/s")
        Text(L10n.format("%lld active", status.activeTaskCount))
        Text(L10n.format("%lld seeding", status.seedingTaskCount))
        Text(L10n.format("%lld errors", status.errorTaskCount))
      }
      .font(.caption2.monospacedDigit())
      .foregroundStyle(.secondary)

      if status.hitAndRunRuleStatus == .unknown {
        Text(L10n.string("H&R rules unverified or unavailable for this server."))
          .font(.caption2)
          .foregroundStyle(.orange)
      } else if !status.topHitAndRunTimers.isEmpty {
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.string("H&R Countdowns"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
          ForEach(status.topHitAndRunTimers.prefix(3), id: \.id) { timer in
            Text(
              SensitiveTextRedactor.redactSensitiveText(
                "\(timer.torrentName): \(timer.remainingSummary)"
              )
            )
            .font(.caption2.monospacedDigit())
          }
        }
      }
    }
    .padding(8)
    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
  }

  private func safetyBadge(
    _ status: MobilePTSafetyStatus,
    unsafeProtocols: [String]
  ) -> some View {
    let isSafe = status == .verifiedSafe
    let color: Color = isSafe ? .green : .orange
    let label: String
    if !unsafeProtocols.isEmpty {
      label = "\(status.rawValue): \(unsafeProtocols.joined(separator: ", "))"
    } else {
      label = "PT Safe: \(status.rawValue)"
    }
    return Text(label)
      .font(.caption2.weight(.semibold))
      .foregroundStyle(color)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.12), in: Capsule())
  }

  private func errorGroupRow(_ group: AskPurePTErrorGroupPresentation) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Text(group.title)
          .font(.caption.weight(.semibold))
        Text(
          group.isVerifiedDictionaryMatch
            ? L10n.string("Verified Error")
            : L10n.string("Unclassified Error")
        )
        .font(.caption2.weight(.semibold))
        .foregroundStyle(group.isVerifiedDictionaryMatch ? .red : .orange)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
          (group.isVerifiedDictionaryMatch ? Color.red : Color.orange).opacity(0.12),
          in: Capsule()
        )
        Spacer()
        Text(L10n.format("%lld affected", group.affectedTaskCount))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)
      }

      if let explanation = group.likelyCauseExplanation, !explanation.isEmpty {
        Text(L10n.format("Likely cause: %@", explanation))
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      if let action = group.recommendedAction, !action.isEmpty {
        Text(L10n.format("Suggested review: %@", action))
          .font(.caption2)
          .foregroundStyle(.secondary)
      }

      ForEach(group.sampleTargets) { target in
        linkedTargetRow(target)
      }
    }
    .padding(8)
    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
  }

  private func linkedTargetRow(_ target: AskPurePTLinkedTarget) -> some View {
    Button {
      Task { await appState.openAskPurePTLink(target) }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: target.hasError ? "exclamationmark.circle" : "arrow.up.right.square")
          .font(.caption)
          .foregroundStyle(target.hasError ? .orange : Color.accentColor)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(target.displayTitle)
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Text(target.subtitle)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer()
        if let status = target.statusTag {
          Text(status)
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
    .accessibilityLabel(target.displayTitle)
    .accessibilityHint(L10n.string("Opens this item using a locally resolved reference."))
  }

  private var composerBar: some View {
    HStack(spacing: 8) {
      TextField(
        L10n.string("Ask a question or follow up..."),
        text: questionBinding
      )
      .textFieldStyle(.roundedBorder)
      .focused($isQuestionFocused)
      .onSubmit {
        if !store.isQueryInFlight {
          store.submitQuestion()
        }
      }
      .accessibilityLabel(L10n.string("Ask PurePT question"))

      if store.isQueryInFlight {
        Button(L10n.string("Cancel")) {
          store.cancelActiveQuery()
        }
        .buttonStyle(.bordered)
      } else {
        Button(L10n.string("Ask")) {
          store.submitQuestion()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(store.draftQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }

      Button(L10n.string("Clear")) {
        store.clearConversation()
      }
      .buttonStyle(.bordered)
      .disabled(store.turns.isEmpty && store.draftQuestion.isEmpty && !store.isQueryInFlight)
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 12)
  }

  private func formatObservedTime(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .none
    formatter.timeStyle = .medium
    return formatter.string(from: date)
  }
}
