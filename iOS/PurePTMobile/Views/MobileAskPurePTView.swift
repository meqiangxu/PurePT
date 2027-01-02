import PurePTCore
import SwiftUI

/// Adaptive Ask PurePT experience for iPhone sheets and iPad side-by-side panels.
struct MobileAskPurePTView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  @Bindable var controller: MobileAskPurePTController
  let layoutMode: MobileAskPurePTLayoutMode
  let onPerformAction: (MobileAskPurePTCardAction) -> Void
  let onRequestUpgrade: () -> Void
  let onClose: () -> Void

  var body: some View {
    Group {
      if controller.hasProAccess {
        unlockedContent
      } else {
        lockedProView
      }
    }
    .navigationTitle(L10n.string("Ask PurePT"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button(L10n.string("Done")) {
          controller.clearActionError()
          onClose()
        }
      }
      if controller.hasProAccess && !controller.cards.isEmpty {
        ToolbarItem(placement: .primaryAction) {
          Button(L10n.string("Clear")) {
            controller.clearSession()
          }
          .accessibilityHint(L10n.string("Clears Ask PurePT results and follow-up context."))
        }
      }
    }
    .onAppear {
      controller.refreshModelAvailability()
    }
    .sheet(
      isPresented: externalReviewSheetBinding,
      onDismiss: {
        if controller.pendingExternalShare != nil {
          controller.declinePendingExternalShare()
        }
      },
      content: {
        if let pending = controller.pendingExternalShare {
          MobileExternalShareReviewSheet(
            pending: pending,
            isSending: controller.isSendingExternalShare,
            onApprove: {
              Task {
                await controller.approvePendingExternalShare()
              }
            },
            onDecline: {
              controller.declinePendingExternalShare()
            }
          )
        }
      }
    )
  }

  private var externalReviewSheetBinding: Binding<Bool> {
    Binding(
      get: { controller.pendingExternalShare != nil },
      set: { isPresented in
        if !isPresented && controller.pendingExternalShare != nil {
          controller.declinePendingExternalShare()
        }
      }
    )
  }

  private var unlockedContent: some View {
    VStack(spacing: 0) {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          scopeHeaderCard
          if let fallbackNotice = controller.fallbackNotice {
            fallbackBanner(notice: fallbackNotice)
          }
          if let invalidationNotice = controller.invalidationNotice {
            invalidationBanner(notice: invalidationNotice)
          }
          if let actionError = controller.actionErrorMessage {
            invalidationBanner(notice: actionError)
          }
          if let externalError = controller.externalShareErrorMessage {
            invalidationBanner(notice: externalError)
          }
          suggestedQuestionsSection
          if controller.isRunning {
            HStack(spacing: 8) {
              ProgressView()
                .controlSize(.small)
              Text(L10n.string("Checking local server data…"))
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
          }
          if controller.cards.isEmpty {
            emptyStateCard
          } else {
            ForEach(controller.cards) { card in
              MobileAskPurePTResultCardView(
                card: card,
                canRequestExternalSummary: controller.canRequestExternalSummary(for: card),
                isExternalRequestBusy:
                  controller.isPreparingExternalShare || controller.isSendingExternalShare,
                onTapAction: {
                  if let action = controller.resolveAction(for: card) {
                    onPerformAction(action)
                  }
                },
                onTapFollowUp: { suggestion in
                  Task {
                    await controller.submitSuggestion(suggestion)
                  }
                },
                onTapRequestExternalSummary: {
                  Task {
                    await controller.prepareExternalShare(for: card.id)
                  }
                }
              )
            }
          }
        }
        .padding()
      }
      Divider()
      inputBar
    }
    .background(Color(.systemGroupedBackground))
  }

  private var lockedProView: some View {
    ContentUnavailableView {
      Label(L10n.string("Ask PurePT Requires Pro"), systemImage: "sparkles")
    } description: {
      Text(
        L10n.string(
          "Unlock Ask PurePT with the one-time PurePT Mobile Pro purchase for iPhone and iPad. "
            + "All four Shortcuts, PT Safe Mode, H&R rules, basic filters, and manual controls "
            + "remain free."
        )
      )
    } actions: {
      Button(L10n.string("View Pro Options")) {
        onRequestUpgrade()
      }
      .mobilePrimaryProminentButton()
    }
  }

  private var scopeHeaderCard: some View {
    VStack(alignment: .leading, spacing: 6) {
      MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 8) {
        Label(
          L10n.format("Scope: %@", controller.activeScopeLabel),
          systemImage: controller.isCombinedScope ? "square.stack.3d.up" : "server.rack"
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)

        Spacer(minLength: 0)

        Label(
          controller.isModelUnavailableFallback
            ? L10n.string("Standard Fallback")
            : L10n.string("On-Device"),
          systemImage: controller.isModelUnavailableFallback ? "magnifyingglass" : "cpu"
        )
        .font(.caption2.weight(.semibold))
        .foregroundStyle(
          controller.isModelUnavailableFallback
            ? MobileTheme.warningForeground.color(for: colorScheme)
            : MobileTheme.successForeground.color(for: colorScheme)
        )
      }

      Text(
        layoutMode == .sideBySide
          ? L10n.string(
            "Side-by-side read-only assistant. Cards never modify transfers."
          )
          : L10n.string("Compact read-only assistant. Cards never modify transfers.")
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    .accessibilityElement(children: .combine)
  }

  private func fallbackBanner(notice: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Label {
        Text(notice)
          .font(.caption)
          .fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: "info.circle.fill")
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
      }

      Button {
        onPerformAction(.applyStandardSearch(query: controller.inputText))
      } label: {
        Label(L10n.string("Use Standard Search"), systemImage: "magnifyingglass")
          .font(.caption.weight(.semibold))
      }
      .buttonStyle(.bordered)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      MobileTheme.warningSurface.color(for: colorScheme),
      in: RoundedRectangle(cornerRadius: 12)
    )
  }

  private func invalidationBanner(notice: String) -> some View {
    Label {
      Text(notice)
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      MobileTheme.dangerSurface.color(for: colorScheme),
      in: RoundedRectangle(cornerRadius: 12)
    )
  }

  private var suggestedQuestionsSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(L10n.string("Suggested Questions"))
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(controller.suggestedQuestions()) { suggestion in
            let blockedByCombinedScope =
              suggestion.isSingleServerOnly && controller.isCombinedScope
            Button {
              Task {
                await controller.submitSuggestion(suggestion)
              }
            } label: {
              Label(suggestion.title, systemImage: suggestion.symbolName)
                .font(.caption.weight(.medium))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            }
            .buttonStyle(.bordered)
            .disabled(controller.isRunning || blockedByCombinedScope)
            .accessibilityHint(
              blockedByCombinedScope
                ? L10n.string("Switch to a single server to review reclaim candidates.")
                : suggestion.question
            )
          }
        }
      }
    }
  }

  private var emptyStateCard: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(L10n.string("Ask About Transfers"), systemImage: "sparkles")
        .font(.subheadline.weight(.semibold))
      Text(
        L10n.string(
          "Ask about transfer status, tracker errors, H&R protection, advanced filters, or "
            + "single-server reclaim candidates. All eligibility decisions stay local."
        )
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
  }

  private var inputBar: some View {
    HStack(spacing: 8) {
      TextField(
        L10n.string("Ask a question or follow-up…"),
        text: $controller.inputText,
        axis: .vertical
      )
      .lineLimit(1...3)
      .textFieldStyle(.roundedBorder)
      .submitLabel(.send)
      .onSubmit {
        submitCurrentInput()
      }
      .accessibilityLabel(L10n.string("Ask PurePT question input"))

      Button {
        submitCurrentInput()
      } label: {
        Image(systemName: "arrow.up.circle.fill")
          .font(.title2)
      }
      .disabled(
        controller.isRunning
          || controller.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      )
      .accessibilityLabel(L10n.string("Send question"))
    }
    .padding()
    .background(Color(.secondarySystemGroupedBackground))
  }

  private func submitCurrentInput() {
    let query = controller.inputText
    guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    Task {
      await controller.ask(query)
    }
  }
}

/// Accessible, strictly read-only Ask PurePT result card.
struct MobileAskPurePTResultCardView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let card: MobileAskPurePTResultCard
  var canRequestExternalSummary: Bool = false
  var isExternalRequestBusy: Bool = false
  let onTapAction: () -> Void
  let onTapFollowUp: (MobileAskPurePTSuggestion) -> Void
  var onTapRequestExternalSummary: (() -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      headerRow
      Text(card.summary)
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)

      metadataGrid

      if !card.facts.isEmpty {
        Divider()
        factsSection
      }

      if let explanation = card.explanation, !explanation.isEmpty {
        VStack(alignment: .leading, spacing: 2) {
          Label(card.provenance.explanationHeading, systemImage: card.provenance.symbolName)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(
              card.provenance.isExternal
                ? MobileTheme.infoForeground.color(for: colorScheme)
                : .secondary
            )
          Text(explanation)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      if let externalNote = card.externalProviderNote, !externalNote.isEmpty {
        Label {
          Text(externalNote)
            .font(.caption2)
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "exclamationmark.triangle")
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        }
      }

      if let limitation = card.limitationNote, !limitation.isEmpty {
        Label {
          Text(limitation)
            .font(.caption2)
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "exclamationmark.circle")
            .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
        }
      }

      if card.isInvalidated, let reason = card.invalidationReason, !reason.isEmpty {
        Label {
          Text(reason)
            .font(.caption2.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
            .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
        }
      }

      if canRequestExternalSummary, let onTapRequestExternalSummary, !card.isInvalidated {
        Button {
          onTapRequestExternalSummary()
        } label: {
          if isExternalRequestBusy {
            HStack(spacing: 6) {
              ProgressView()
                .controlSize(.small)
              Text(L10n.string("Preparing Preview…"))
            }
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .center)
          } else {
            Label(
              L10n.string("Review & Share with External AI…"),
              systemImage: "network"
            )
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .center)
          }
        }
        .buttonStyle(.bordered)
        .disabled(isExternalRequestBusy)
        .accessibilityHint(
          L10n.string("Prepares a redacted payload preview for explicit approval before sending.")
        )
      }

      if let action = card.reviewAction, !card.isInvalidated {
        Button {
          onTapAction()
        } label: {
          Label(action.buttonTitle, systemImage: action.symbolName)
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityHint(action.accessibilityHint)
      }

      if !card.followUpSuggestions.isEmpty && !card.isInvalidated {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(card.followUpSuggestions) { suggestion in
              Button {
                onTapFollowUp(suggestion)
              } label: {
                Label(suggestion.title, systemImage: suggestion.symbolName)
                  .font(.caption2.weight(.medium))
              }
              .buttonStyle(.bordered)
              .accessibilityHint(suggestion.question)
            }
          }
        }
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    .opacity(card.isInvalidated ? 0.72 : 1.0)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(card.voiceOverSummary)
  }

  private var headerRow: some View {
    MobileAdaptiveStack(horizontalAlignment: .leading, verticalAlignment: .center, spacing: 6) {
      Label(card.title, systemImage: card.kind.symbolName)
        .font(.headline)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      Label(card.evidenceQuality.title, systemImage: card.evidenceQuality.symbolName)
        .font(.caption2.weight(.semibold))
        .foregroundStyle(card.evidenceQuality.foregroundColor.color(for: colorScheme))
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var metadataGrid: some View {
    VStack(alignment: .leading, spacing: 4) {
      metadataRow(
        label: L10n.string("Scope"),
        value: card.serverScopeLabel,
        systemImage: "server.rack"
      )
      metadataRow(
        label: L10n.string("Units"),
        value: card.unitsLabel,
        systemImage: "ruler"
      )
      metadataRow(
        label: L10n.string("Observed"),
        value: card.formattedObservedAt,
        systemImage: "clock"
      )
      metadataRow(
        label: L10n.string("Source"),
        value: card.provenance.badgeTitle,
        systemImage: card.provenance.symbolName
      )
    }
    .font(.caption2)
    .foregroundStyle(.secondary)
  }

  private func metadataRow(label: String, value: String, systemImage: String) -> some View {
    Group {
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 1) {
          Label(label, systemImage: systemImage)
            .fontWeight(.semibold)
          Text(value)
            .fixedSize(horizontal: false, vertical: true)
        }
      } else {
        HStack(spacing: 4) {
          Label(label, systemImage: systemImage)
            .fontWeight(.semibold)
          Text(value)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private var factsSection: some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(card.facts, id: \.key) { fact in
        if dynamicTypeSize.isAccessibilitySize {
          VStack(alignment: .leading, spacing: 1) {
            Text(fact.label)
              .font(.caption2)
              .foregroundStyle(.secondary)
            Text(fact.value)
              .font(.caption.weight(.semibold))
          }
        } else {
          HStack(spacing: 8) {
            Text(fact.label)
              .font(.caption2)
              .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(fact.value)
              .font(.caption.weight(.semibold))
              .multilineTextAlignment(.trailing)
          }
        }
      }
    }
  }
}
