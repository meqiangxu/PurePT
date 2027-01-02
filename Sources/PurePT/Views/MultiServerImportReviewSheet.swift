import PurePTCore
import SwiftUI

/// Explicit interactive sheet reviewing one `.torrent` or magnet across selected servers (#340).
struct MultiServerImportReviewSheet: View {
  @Environment(AppState.self) private var appState
  @FocusState private var focusedPathServerID: UUID?

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      content
      Divider()
      footer
    }
    .frame(minWidth: 720, minHeight: 540)
    .onChange(of: focusedPathServerID) { previousServerID, newServerID in
      if let previousServerID, previousServerID != newServerID {
        appState.commitMultiServerImportDownloadDir(for: previousServerID)
      }
    }
  }

  private var header: some View {
    let sourceName =
      appState.multiServerImportSource?.redactedDisplayName
      ?? L10n.string("Multi-Server Import Review")
    let title =
      appState.multiServerImportResult != nil
      ? L10n.string("Multi-Server Import Results")
      : L10n.string("Review Import Across Servers")
    let subtitle =
      appState.multiServerImportResult != nil
      ? L10n.format(
        "%@ · Active server was not changed. Failed targets were not resubmitted.",
        sourceName
      )
      : L10n.format(
        "%@ · Ordinary imports stay single-target. Additional copies default to paused.",
        sourceName
      )

    return HStack(alignment: .top, spacing: 12) {
      Image(systemName: "server.rack")
        .font(.title2)
        .foregroundStyle(Color.accentColor)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 4) {
        Text(title)
          .font(.title3.weight(.semibold))
        Text(subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }

      Spacer()

      if appState.isMultiServerImportProbing || appState.isMultiServerImportExecuting {
        ProgressView()
          .controlSize(.small)
      }
    }
    .padding(16)
  }

  @ViewBuilder
  private var content: some View {
    if let result = appState.multiServerImportResult {
      resultsView(result)
    } else if let plan = appState.multiServerImportPlan {
      reviewContent(plan)
    } else {
      emptyView
    }
  }

  private var emptyView: some View {
    VStack(spacing: 8) {
      Image(systemName: "tray")
        .font(.system(size: 28))
        .foregroundStyle(.tertiary)
        .accessibilityHidden(true)
      Text(L10n.string("No torrent source selected for multi-server review."))
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func reviewContent(_ plan: MultiServerImportReviewPlan) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        serverSelectorSection(plan)

        if !plan.globalWarnings.isEmpty {
          globalWarningsSection(plan.globalWarnings)
        }

        let activeTargets = plan.targets.filter { $0.disposition != .excludedByUser }
        if activeTargets.isEmpty {
          Text(L10n.string("Select at least one server profile above to review this import."))
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 24)
        } else {
          ForEach(activeTargets) { target in
            targetCard(target)
          }
        }
      }
      .padding(16)
    }
  }

  private func serverSelectorSection(_ plan: MultiServerImportReviewPlan) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(L10n.string("Explicitly Selected Servers"))
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Text(
          L10n.format(
            "%lld ready · %lld review · %lld skipped · %lld blocked",
            plan.readyCount,
            plan.needsReviewCount,
            plan.skippedCount,
            plan.blockedCount
          )
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
        .monospacedDigit()
      }

      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 180), spacing: 8)],
        alignment: .leading,
        spacing: 8
      ) {
        ForEach(plan.targets) { target in
          let isSelected = target.disposition != .excludedByUser
          Toggle(
            isOn: Binding(
              get: { isSelected },
              set: { appState.setMultiServerImportIncluded($0, for: target.serverID) }
            )
          ) {
            HStack(spacing: 4) {
              Text(target.serverName)
                .font(.caption.weight(.medium))
                .lineLimit(1)
              Text(target.engine.shortBadge)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            }
          }
          .toggleStyle(.checkbox)
          .disabled(appState.isMultiServerImportExecuting)
        }
      }
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
    )
  }

  private func globalWarningsSection(_ warnings: [MultiServerImportWarning]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: iconName(for: warning.severity))
            .foregroundStyle(color(for: warning.severity))
          Text(warning.localizedDescription)
            .font(.caption)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(Color.orange.opacity(0.1))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
    )
  }

  private func targetCard(_ target: MultiServerImportTargetReview) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 8) {
        Text(target.serverName)
          .font(.headline)
        Text(target.engine.displayName)
          .font(.caption2.weight(.semibold))
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Capsule().fill(Color.secondary.opacity(0.14)))
        Text(target.displayAddress)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        dispositionBadge(target.disposition)
      }

      HStack(spacing: 12) {
        statusPill(
          label: target.ptSafeStatus.localizedLabel,
          color: ptSafeColor(target.ptSafeStatus),
          symbol: ptSafeSymbol(target.ptSafeStatus)
        )
        statusPill(
          label: target.identityStatus.localizedLabel,
          color: identityColor(target.identityStatus),
          symbol: "person.badge.shield.checkmark"
        )
        if target.isAdditionalCopy {
          statusPill(
            label: L10n.string("Additional Copy (Paused Default)"),
            color: .secondary,
            symbol: "pause.circle"
          )
        }
      }

      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
        GridRow {
          Text(L10n.string("Target Path"))
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField(
            target.localizedTargetPathSummary,
            text: Binding(
              get: { appState.multiServerImportDownloadDirDraft(for: target.serverID) },
              set: { appState.setMultiServerImportDownloadDir($0, for: target.serverID) }
            )
          )
          .textFieldStyle(.roundedBorder)
          .font(.system(.caption, design: .monospaced))
          .disabled(appState.isMultiServerImportExecuting)
          .focused($focusedPathServerID, equals: target.serverID)
          .onSubmit {
            appState.commitMultiServerImportDownloadDir(for: target.serverID)
          }
        }

        GridRow {
          Text(L10n.string("Available Space"))
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(target.availableSpace.localizedSummary)
            .font(.caption.monospacedDigit())
        }

        GridRow {
          Text(L10n.string("Category Support"))
            .font(.caption)
            .foregroundStyle(.secondary)
          categorySummaryView(target)
        }

        GridRow {
          Text(L10n.string("Labels"))
            .font(.caption)
            .foregroundStyle(.secondary)
          labelsSummaryView(target)
        }

        GridRow {
          Text(L10n.string("File Selection"))
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(target.fileSelectionSummary)
            .font(.caption)
        }

        GridRow {
          Text(L10n.string("Start State"))
            .font(.caption)
            .foregroundStyle(.secondary)
          Toggle(
            L10n.string("Add paused"),
            isOn: Binding(
              get: { target.proposedPaused },
              set: { appState.setMultiServerImportPaused($0, for: target.serverID) }
            )
          )
          .toggleStyle(.switch)
          .controlSize(.small)
          .disabled(appState.isMultiServerImportExecuting)
        }
      }

      if !target.warnings.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(Array(target.warnings.enumerated()), id: \.offset) { _, warning in
            HStack(alignment: .top, spacing: 6) {
              Image(systemName: iconName(for: warning.severity))
                .font(.caption)
                .foregroundStyle(color(for: warning.severity))
              Text(warning.localizedDescription)
                .font(.caption)
                .foregroundStyle(color(for: warning.severity))
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      }

      if target.requiresReviewAcknowledgement
        && target.disposition != .skippedDuplicate
        && target.disposition != .skippedDuplicateEndpoint
      {
        Toggle(
          L10n.string("I reviewed these warnings and confirm submitting to this server"),
          isOn: Binding(
            get: { target.reviewAcknowledged },
            set: { appState.setMultiServerImportReviewAcknowledged($0, for: target.serverID) }
          )
        )
        .toggleStyle(.checkbox)
        .font(.caption.weight(.medium))
        .disabled(appState.isMultiServerImportExecuting)
      }
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(borderColor(for: target.disposition), lineWidth: 0.9)
    )
  }

  /// Resolved picker state for a target server's category selector.
  struct CategoryPickerOptions: Equatable {
    /// Whether the category picker should be shown for the target.
    let shouldShowPicker: Bool
    /// Exact selection tag matching the effective category, or empty when unset.
    let selectedTag: String
    /// Inherited or effective category absent from the server's loaded list.
    let missingEffectiveCategory: String?
    /// Unique server-provided category names available for selection.
    let availableCategoryNames: [String]
  }

  /// Builds category picker options while keeping inherited values editable.
  nonisolated static func categoryPickerOptions(
    for target: MultiServerImportTargetReview
  ) -> CategoryPickerOptions {
    guard target.supportsCategories else {
      return CategoryPickerOptions(
        shouldShowPicker: false,
        selectedTag: "",
        missingEffectiveCategory: nil,
        availableCategoryNames: []
      )
    }
    let trimmedEffective = target.effectiveCategory?.trimmingCharacters(
      in: .whitespacesAndNewlines
    )
    let effective = (trimmedEffective?.isEmpty == false) ? trimmedEffective : nil
    var seenNames = Set<String>()
    var loadedNames: [String] = []
    if target.categoriesLoaded {
      for category in target.availableCategories where seenNames.insert(category.name).inserted {
        loadedNames.append(category.name)
      }
    }
    let missingEffective = effective.flatMap { name in
      seenNames.contains(name) ? nil : name
    }
    let shouldShowPicker = !loadedNames.isEmpty || effective != nil
    return CategoryPickerOptions(
      shouldShowPicker: shouldShowPicker,
      selectedTag: effective ?? "",
      missingEffectiveCategory: missingEffective,
      availableCategoryNames: loadedNames
    )
  }

  @ViewBuilder
  private func categorySummaryView(_ target: MultiServerImportTargetReview) -> some View {
    if target.supportsCategories {
      let options = Self.categoryPickerOptions(for: target)
      HStack(spacing: 8) {
        Text(L10n.string("Supported"))
          .font(.caption.weight(.medium))
          .foregroundStyle(.green)
        if options.shouldShowPicker {
          Picker(
            "",
            selection: Binding(
              get: { options.selectedTag },
              set: { appState.setMultiServerImportCategory($0, for: target.serverID) }
            )
          ) {
            Text(L10n.string("None")).tag("")
            if let missingCategory = options.missingEffectiveCategory {
              Text(missingCategory).tag(missingCategory)
            }
            ForEach(options.availableCategoryNames, id: \.self) { name in
              Text(name).tag(name)
            }
          }
          .labelsHidden()
          .controlSize(.small)
          .frame(maxWidth: 180)
          .disabled(appState.isMultiServerImportExecuting)
        }
      }
    } else {
      Text(L10n.string("Unsupported"))
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  @ViewBuilder
  private func labelsSummaryView(_ target: MultiServerImportTargetReview) -> some View {
    if target.supportsLabels {
      Text(target.localizedLabelsSummary)
        .font(.caption)
        .foregroundStyle(target.effectiveLabels.isEmpty ? .secondary : .primary)
        .lineLimit(2)
    } else {
      let hasDroppedLabels = target.warnings.contains {
        if case .labelsUnsupported = $0 { return true }
        return false
      }
      Text(target.localizedLabelsSummary)
        .font(.caption.weight(hasDroppedLabels ? .medium : .regular))
        .foregroundStyle(hasDroppedLabels ? .orange : .secondary)
    }
  }

  private func resultsView(_ result: MultiServerImportExecutionResult) -> some View {
    List {
      Section {
        ForEach(result.targetOutcomes) { outcome in
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: outcomeSymbol(for: outcome.status))
              .foregroundStyle(outcomeColor(for: outcome.status))
            VStack(alignment: .leading, spacing: 2) {
              HStack {
                Text(outcome.serverName)
                  .font(.subheadline.weight(.semibold))
                Text(outcome.displayAddress)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                Spacer()
                Text(outcome.status.localizedLabel)
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(outcomeColor(for: outcome.status))
              }
              Text(outcome.redactedMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
              Text(
                L10n.format("Submissions sent: %lld", outcome.submissionAttemptCount)
              )
              .font(.caption2)
              .foregroundStyle(.tertiary)
              .monospacedDigit()
            }
          }
          .padding(.vertical, 3)
        }
      } header: {
        let counts = result.totalCounts
        Text(
          L10n.format(
            "Confirmed: %lld · Skipped: %lld · Failed: %lld · Unknown: %lld",
            counts.confirmed,
            counts.skipped,
            counts.failed,
            counts.unknown
          )
        )
        .font(.caption.weight(.semibold))
      }
    }
  }

  private var footer: some View {
    HStack {
      if appState.multiServerImportResult != nil {
        Button(L10n.string("Open Operation History")) {
          appState.openOperationHistoryFromMultiServerImport()
        }
        .buttonStyle(.bordered)
        Spacer()
        Button(L10n.string("Done")) {
          appState.dismissMultiServerImportSheet()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      } else {
        Button(L10n.string("Cancel"), role: .cancel) {
          appState.dismissMultiServerImportSheet()
        }
        .keyboardShortcut(.cancelAction)
        .disabled(appState.isMultiServerImportExecuting)

        Button(L10n.string("Refresh Checks")) {
          Task { await appState.refreshMultiServerImportProbes() }
        }
        .buttonStyle(.bordered)
        .disabled(appState.isMultiServerImportProbing || appState.isMultiServerImportExecuting)

        Spacer()

        let readyCount = appState.multiServerImportPlan?.readyCount ?? 0
        Button {
          Task { await appState.executeMultiServerImportReview() }
        } label: {
          if appState.isMultiServerImportExecuting {
            ProgressView()
              .controlSize(.small)
              .frame(width: 120)
          } else {
            Text(L10n.format("Add to %lld Ready Server(s)", readyCount))
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(
          readyCount == 0
            || appState.isMultiServerImportProbing
            || appState.isMultiServerImportExecuting
        )
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(16)
  }

  private func dispositionBadge(_ disposition: MultiServerImportTargetDisposition) -> some View {
    Text(disposition.localizedLabel)
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 7)
      .padding(.vertical, 3)
      .background(Capsule().fill(borderColor(for: disposition).opacity(0.16)))
      .foregroundStyle(borderColor(for: disposition))
  }

  private func statusPill(label: String, color: Color, symbol: String) -> some View {
    HStack(spacing: 4) {
      Image(systemName: symbol)
        .font(.system(size: 10))
      Text(label)
        .font(.caption2.weight(.medium))
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 2)
    .background(Capsule().fill(color.opacity(0.12)))
    .foregroundStyle(color)
  }

  private func borderColor(for disposition: MultiServerImportTargetDisposition) -> Color {
    switch disposition {
    case .ready: return .green
    case .needsReview: return .orange
    case .skippedDuplicate, .skippedDuplicateEndpoint, .excludedByUser: return .secondary
    case .blocked: return .red
    }
  }

  private func ptSafeColor(_ status: MultiServerImportPTSafeStatus) -> Color {
    switch status {
    case .verifiedSafe: return .green
    case .unsafe: return .red
    case .unverified: return .orange
    }
  }

  private func ptSafeSymbol(_ status: MultiServerImportPTSafeStatus) -> String {
    switch status {
    case .verifiedSafe: return "checkmark.shield.fill"
    case .unsafe: return "exclamationmark.shield.fill"
    case .unverified: return "questionmark.diamond"
    }
  }

  private func identityColor(_ status: MultiServerImportIdentityStatus) -> Color {
    switch status {
    case .verified: return .green
    case .noBaseline: return .secondary
    case .uncertain: return .orange
    case .mismatch: return .red
    }
  }

  private func iconName(for severity: MultiServerImportWarningSeverity) -> String {
    switch severity {
    case .info: return "info.circle.fill"
    case .warning: return "exclamationmark.triangle.fill"
    case .requiresReview: return "hand.raised.fill"
    case .blocking: return "xmark.octagon.fill"
    }
  }

  private func color(for severity: MultiServerImportWarningSeverity) -> Color {
    switch severity {
    case .info: return .secondary
    case .warning: return .orange
    case .requiresReview: return .orange
    case .blocking: return .red
    }
  }

  private func outcomeSymbol(for status: BatchOutcomeStatus) -> String {
    switch status {
    case .confirmed: return "checkmark.circle.fill"
    case .skipped: return "arrow.uturn.right.circle.fill"
    case .failed: return "xmark.circle.fill"
    case .unknown, .requested: return "questionmark.circle.fill"
    }
  }

  private func outcomeColor(for status: BatchOutcomeStatus) -> Color {
    switch status {
    case .confirmed: return .green
    case .skipped: return .secondary
    case .failed: return .red
    case .unknown, .requested: return .orange
    }
  }
}
