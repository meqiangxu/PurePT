import PurePTCore
import PurePTFoundationModels
import SwiftUI

/// Review sheet allowing Pro users to inspect and approve or decline an external AI share.
struct MobileExternalShareReviewSheet: View {
  @Environment(\.colorScheme) private var colorScheme

  let pending: AskPurePTPendingExternalShare
  let isSending: Bool
  let onApprove: () -> Void
  let onDecline: () -> Void

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          destinationCard
          excludedCategoriesCard
          payloadCard
          digestCard
        }
        .padding()
      }
      .background(Color(.systemGroupedBackground))
      .navigationTitle(L10n.string("Review External AI Share"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Decline")) {
            onDecline()
          }
          .disabled(isSending)
        }
      }
      .safeAreaInset(edge: .bottom) {
        actionBar
      }
    }
    .interactiveDismissDisabled(isSending)
  }

  private var destinationCard: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(L10n.string("Destination"), systemImage: "network")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      Text(pending.configurationSnapshot.effectiveDisplayName)
        .font(.subheadline.weight(.semibold))
      Text(pending.configurationSnapshot.redactedEndpointLabel)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Text(L10n.format("Model: %@", pending.configurationSnapshot.modelName))
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
  }

  private var excludedCategoriesCard: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(L10n.string("Excluded Sensitive Data"), systemImage: "lock.shield")
        .font(.caption.weight(.semibold))
        .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))

      Text(
        pending.preview.excludedFieldCategories
          .map { $0.replacingOccurrences(of: "_", with: " ") }
          .joined(separator: ", ")
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
  }

  private var payloadCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label(L10n.string("Minimized Payload Preview"), systemImage: "doc.plaintext")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      Text(pending.preview.sanitizedQuestion)
        .font(.caption.weight(.medium))
        .fixedSize(horizontal: false, vertical: true)

      ScrollView(.horizontal, showsIndicators: true) {
        Text(pending.preview.sanitizedPayloadJSON)
          .font(.system(.caption2, design: .monospaced))
          .textSelection(.enabled)
          .padding(8)
      }
      .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
  }

  private var digestCard: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(L10n.string("Approval Payload Digest (SHA-256)"))
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
      Text(pending.preview.payloadDigestSHA256)
        .font(.system(.caption2, design: .monospaced))
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
  }

  private var actionBar: some View {
    VStack(spacing: 8) {
      Button {
        onApprove()
      } label: {
        if isSending {
          HStack(spacing: 8) {
            ProgressView()
              .controlSize(.small)
            Text(L10n.string("Sending Approved Request…"))
          }
          .frame(maxWidth: .infinity, alignment: .center)
        } else {
          Label(L10n.string("Approve & Send"), systemImage: "paperplane.fill")
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, alignment: .center)
        }
      }
      .mobilePrimaryProminentButton()
      .disabled(isSending)

      Button(role: .cancel) {
        onDecline()
      } label: {
        Text(L10n.string("Decline & Keep Local"))
          .frame(maxWidth: .infinity, alignment: .center)
      }
      .buttonStyle(.bordered)
      .disabled(isSending)
    }
    .padding()
    .background(.bar)
  }
}
