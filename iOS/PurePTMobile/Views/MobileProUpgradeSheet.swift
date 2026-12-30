import PurePTCore
import SwiftUI

/// Modal upgrade and status screen for the one-time PurePT Mobile Pro purchase.
struct MobileProUpgradeSheet: View {
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  let model: MobileShellModel

  private var entitlement: MobileProEntitlementController {
    model.proEntitlement
  }

  var body: some View {
    NavigationStack {
      List {
        headlineSection

        if let triggerFeature = model.paywallTriggerFeature, !entitlement.isProUnlocked {
          Section {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(triggerFeature.title)
                  .font(.subheadline.weight(.semibold))
                Text(triggerFeature.summary)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
            } icon: {
              Image(systemName: triggerFeature.symbolName)
                .foregroundStyle(MobileTheme.infoForeground.color(for: colorScheme))
            }
          } header: {
            Text(L10n.string("Pro Feature"))
          }
        }

        statusSection
        feedbackSection
        shippedBenefitsSection
        alwaysFreeSection
        actionsSection
      }
      .navigationTitle(L10n.string("PurePT Mobile Pro"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Close")) {
            model.dismissProUpgrade()
            dismiss()
          }
        }
      }
      .task(id: scenePhase) {
        if scenePhase == .active {
          await entitlement.loadProduct()
        }
      }
    }
  }

  private var headlineSection: some View {
    Section {
      VStack(alignment: .leading, spacing: 8) {
        Label(L10n.string("One-Time Purchase for iPhone & iPad"), systemImage: "sparkles")
          .font(.headline)
          .foregroundStyle(MobileTheme.infoForeground.color(for: colorScheme))
        Text(
          L10n.string(
            "Unlock PurePT Mobile Pro once. No ads, no subscription, no mandatory cloud service, "
              + "and no PurePT account. Launch purchases keep Pro after price changes and include "
              + "future Mobile Pro additions."
          )
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.vertical, 4)
    }
  }

  @ViewBuilder
  private var statusSection: some View {
    switch entitlement.snapshot.status {
    case .pro:
      Section {
        statusBanner(
          title: L10n.string("Pro Unlocked"),
          detail: L10n.string(
            "Thank you for supporting PurePT. Your one-time purchase remains honored across future "
              + "price changes and Mobile Pro additions."
          ),
          symbol: "checkmark.seal.fill",
          foreground: MobileTheme.successForeground,
          surface: MobileTheme.successSurface
        )
      }
    case .pendingApproval:
      Section {
        statusBanner(
          title: L10n.string("Pending Approval"),
          detail: L10n.string(
            "Your purchase is waiting for approval (for example Ask to Buy). PurePT will unlock "
              + "automatically once approved."
          ),
          symbol: "clock.badge.questionmark",
          foreground: MobileTheme.warningForeground,
          surface: MobileTheme.warningSurface
        )
      }
    case .revoked:
      Section {
        statusBanner(
          title: L10n.string("Access Revoked"),
          detail: L10n.string(
            "StoreKit reported a refund or revocation for Mobile Pro. All saved server profiles "
              + "are preserved, and you can choose one Free server in the Server tab."
          ),
          symbol: "exclamationmark.triangle.fill",
          foreground: MobileTheme.warningForeground,
          surface: MobileTheme.warningSurface
        )
      }
    case .free:
      EmptyView()
    }

    if case .unavailable(let message) = entitlement.storeAvailability {
      Section {
        statusBanner(
          title: L10n.string("App Store Unavailable"),
          detail: message,
          symbol: "wifi.slash",
          foreground: MobileTheme.infoForeground,
          surface: MobileTheme.infoSurface
        )
      }
    }
  }

  @ViewBuilder
  private var feedbackSection: some View {
    if entitlement.feedback.message != nil {
      Section {
        MobileProFeedbackLabel(feedback: entitlement.feedback)
      }
    }
    if let persistenceWarning = entitlement.persistenceWarning {
      Section {
        Label(persistenceWarning, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var shippedBenefitsSection: some View {
    Section {
      ForEach(entitlement.shippedBenefits) { feature in
        HStack(alignment: .top, spacing: 10) {
          Image(systemName: feature.symbolName)
            .foregroundStyle(MobileTheme.infoForeground.color(for: colorScheme))
            .frame(width: 22)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text(feature.title)
              .font(.subheadline.weight(.medium))
            Text(feature.summary)
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(.vertical, 2)
      }
    } header: {
      Text(L10n.string("Included in Mobile Pro"))
    } footer: {
      Text(
        L10n.string(
          "Only features available in this release are listed above. Future Mobile Pro additions "
            + "will unlock automatically with the same purchase."
        )
      )
    }
  }

  private var alwaysFreeSection: some View {
    Section {
      ForEach(entitlement.freeCapabilities) { capability in
        Label {
          Text(capability.title)
            .font(.subheadline)
        } icon: {
          Image(systemName: capability.symbolName)
            .foregroundStyle(MobileTheme.successForeground.color(for: colorScheme))
        }
      }
    } header: {
      Text(L10n.string("Always Free"))
    } footer: {
      Text(
        L10n.string(
          "PT safety checks, H&R protection, manual import, and single-server management are never "
            + "locked behind Pro."
        )
      )
    }
  }

  private var actionsSection: some View {
    Section {
      if !entitlement.isProUnlocked {
        if let product = entitlement.product {
          Button {
            Task {
              await entitlement.purchase(displaying: product)
            }
          } label: {
            MobileAdaptiveStack(spacing: 8) {
              if entitlement.isPurchasing {
                ProgressView()
                  .tint(MobileTheme.primaryActionForeground.color(for: colorScheme))
              }
              Text(L10n.format("Unlock Mobile Pro — %@", product.displayPrice))
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.vertical, 4)
          }
          .mobilePrimaryProminentButton()
          // Keep Purchase enabled during pendingApproval so a declined Ask to Buy never locks out
          // retry without forcing an Apple Account Restore sync.
          .disabled(entitlement.isPurchasing || entitlement.isRestoring)
        } else if entitlement.isLoadingProduct {
          HStack(spacing: 8) {
            ProgressView()
            Text(L10n.string("Loading App Store price..."))
              .foregroundStyle(.secondary)
          }
        } else {
          Button {
            Task {
              await entitlement.loadProduct()
            }
          } label: {
            Label(L10n.string("Retry Loading Price"), systemImage: "arrow.clockwise")
              .frame(maxWidth: .infinity, alignment: .center)
          }
        }
      }

      Button {
        Task {
          await entitlement.restorePurchases()
        }
      } label: {
        HStack(spacing: 8) {
          if entitlement.isRestoring {
            ProgressView()
          }
          Text(L10n.string("Restore Purchases"))
            .frame(maxWidth: .infinity, alignment: .center)
        }
      }
      .disabled(entitlement.isPurchasing || entitlement.isRestoring)
    } footer: {
      if let product = entitlement.product {
        Text(
          L10n.format(
            "Displayed price (%@) comes directly from the App Store for your current storefront.",
            product.displayPrice
          )
        )
      } else {
        Text(L10n.string("Prices are loaded directly from the App Store when available."))
      }
    }
  }

  private func statusBanner(
    title: String,
    detail: String,
    symbol: String,
    foreground: MobileAdaptiveColor,
    surface: MobileAdaptiveColor
  ) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: symbol)
        .foregroundStyle(foreground.color(for: colorScheme))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(foreground.color(for: colorScheme))
        Text(detail)
          .font(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.vertical, 6)
    .listRowBackground(surface.color(for: colorScheme))
  }
}

/// Shared accessible status label displaying StoreKit purchase and restore feedback.
struct MobileProFeedbackLabel: View {
  @Environment(\.colorScheme) private var colorScheme

  let feedback: MobileProActionFeedback

  var body: some View {
    if let message = feedback.message {
      Label(message, systemImage: symbolName)
        .font(.footnote)
        .foregroundStyle(foregroundColor)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var symbolName: String {
    switch feedback {
    case .purchased, .restored:
      return "checkmark.circle.fill"
    case .pendingApproval:
      return "clock.fill"
    case .revoked:
      return "exclamationmark.triangle.fill"
    case .storeUnavailable:
      return "wifi.slash"
    case .cancelled, .restoreNothingFound, .none:
      return "info.circle.fill"
    case .failed:
      return "xmark.octagon.fill"
    }
  }

  private var foregroundColor: Color {
    switch feedback {
    case .purchased, .restored:
      return MobileTheme.successForeground.color(for: colorScheme)
    case .pendingApproval, .revoked:
      return MobileTheme.warningForeground.color(for: colorScheme)
    case .failed:
      return MobileTheme.dangerForeground.color(for: colorScheme)
    case .storeUnavailable, .cancelled, .restoreNothingFound, .none:
      return MobileTheme.infoForeground.color(for: colorScheme)
    }
  }
}
