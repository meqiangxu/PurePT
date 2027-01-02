import Foundation
import Observation
import PurePTCore
import SwiftUI

/// Primary navigation sections for the PurePT iPhone and iPad shell.
enum MobileShellSection: String, CaseIterable, Identifiable, Sendable {
  case transfers
  case safety
  case server
  case settings

  var id: String { rawValue }

  var title: String {
    switch self {
    case .transfers: return L10n.string("Transfers")
    case .safety: return L10n.string("Safety")
    case .server: return L10n.string("Server")
    case .settings: return L10n.string("Settings")
    }
  }

  var systemImage: String {
    switch self {
    case .transfers: return "arrow.up.arrow.down.circle"
    case .safety: return "lock.shield"
    case .server: return "server.rack"
    case .settings: return "gearshape"
    }
  }

  var accessibilityHint: String {
    switch self {
    case .transfers:
      return L10n.string("Browse, search, and manage remote transfers.")
    case .safety:
      return L10n.string("Review PT Safe Mode and Hit & Run protection rules.")
    case .server:
      return L10n.string("View and configure your connected server.")
    case .settings:
      return L10n.string("Adjust appearance, language, and diagnostics.")
    }
  }
}

/// Adaptive root shell navigation mode selected by device idiom and horizontal size class.
enum MobileShellLayoutMode: Equatable, Sendable {
  case tabs
  case splitView

  /// Resolves the navigation container for the active idiom and horizontal size class.
  static func resolve(
    isPad: Bool,
    horizontalSizeClass: UserInterfaceSizeClass?
  ) -> MobileShellLayoutMode {
    if isPad && horizontalSizeClass == .regular {
      return .splitView
    }
    return .tabs
  }
}

/// User-selectable color appearance for the iOS and iPadOS app.
enum MobileAppearanceMode: String, CaseIterable, Codable, Identifiable, Sendable {
  case system
  case light
  case dark

  var id: String { rawValue }

  var label: String {
    switch self {
    case .system: return L10n.string("Follow System")
    case .light: return L10n.string("Light")
    case .dark: return L10n.string("Dark")
    }
  }

  var subtitle: String {
    switch self {
    case .system:
      return L10n.string("Automatically matches your device appearance settings.")
    case .light:
      return L10n.string("Always uses the Light appearance across all screens.")
    case .dark:
      return L10n.string("Always uses the Dark appearance across all screens.")
    }
  }

  var symbolName: String {
    switch self {
    case .system: return "circle.lefthalf.filled"
    case .light: return "sun.max.fill"
    case .dark: return "moon.stars.fill"
    }
  }

  var colorScheme: ColorScheme? {
    switch self {
    case .system: return nil
    case .light: return .light
    case .dark: return .dark
    }
  }

  var diagnosticsLabel: String {
    switch self {
    case .system: return "Follow System"
    case .light: return "Light"
    case .dark: return "Dark"
    }
  }

  /// Resolves a persisted raw value safely, falling back to `.system`.
  static func fromPersisted(rawValue: String?) -> MobileAppearanceMode {
    guard let rawValue, let mode = MobileAppearanceMode(rawValue: rawValue) else {
      return .system
    }
    return mode
  }
}

/// Device-appropriate subtitle helper for language mode choices on iPhone and iPad.
func mobileLanguageSubtitle(for mode: AppLanguageMode) -> String {
  switch mode {
  case .system:
    return L10n.string("Automatically matches your device language settings.")
  case .english, .spanish, .simplifiedChinese:
    return mode.subtitle
  }
}

/// Actionable placeholder displayed in the iPad detail column when no transfer is selected.
enum MobileDetailPlaceholderState: Equatable, Sendable {
  case noServer
  case serverAttention(message: String)
  case selectTransfer

  /// Resolves the placeholder state, failing closed on storage or credential errors.
  static func resolve(
    hasSavedServers: Bool,
    configurationError: String?
  ) -> MobileDetailPlaceholderState {
    if let configurationError {
      let message =
        configurationError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? L10n.string("Server Attention Required")
        : configurationError
      return .serverAttention(message: message)
    }
    if hasSavedServers {
      return .selectTransfer
    }
    return .noServer
  }
}

/// Canonical navigation state shared between `TabView` and `NavigationSplitView` so active
/// section and inspected task survive rotation and iPad multitasking resizes.
@MainActor
@Observable
final class MobileShellNavigationState {
  var activeSection: MobileShellSection = .transfers
  // Show the content column (setup or transfer list) alongside detail on 3-column `.transfers`
  // split-view launch instead of letting `.automatic` collapse portrait iPad to Task Details alone.
  var columnVisibility: NavigationSplitViewVisibility = .doubleColumn
  // Keep 2-column sections (Safety/Server/Settings) on `.automatic` so portrait iPad displays
  // the selected destination unobstructed while wide iPad still shows sidebar + destination.
  var sectionColumnVisibility: NavigationSplitViewVisibility = .automatic
  private(set) var inspectedTask: ScopedTorrentID?

  /// Canonical torrent ID of the currently inspected task, if any.
  var inspectedTaskID: TorrentID? {
    inspectedTask?.torrentID
  }

  /// Whether the detail placeholder should offer an explicit button to reveal the transfer list.
  var shouldOfferShowTransfersAction: Bool {
    columnVisibility == .detailOnly || columnVisibility == .automatic
  }

  /// Whether the detail column should render the no-server setup prompt and Add Server action.
  func shouldShowDetailSetupPrompt(isDetailOnlyVisible: Bool?) -> Bool {
    if let isDetailOnlyVisible {
      return isDetailOnlyVisible
    }
    return columnVisibility == .detailOnly || columnVisibility == .automatic
  }

  private(set) var isPaywallPresented: Bool = false
  private(set) var paywallTriggerFeature: MobileProFeature?

  /// Opens the Mobile Pro upgrade sheet, optionally highlighting the triggering feature.
  func presentProUpgrade(for feature: MobileProFeature? = nil) {
    paywallTriggerFeature = feature
    isPaywallPresented = true
  }

  /// Dismisses the Mobile Pro upgrade sheet.
  func dismissProUpgrade() {
    isPaywallPresented = false
    paywallTriggerFeature = nil
  }

  /// Checks whether `feature` is unlocked, opening the upgrade sheet when locked.
  @discardableResult
  func requestProFeature(
    _ feature: MobileProFeature, entitlement: MobileProEntitlementSnapshot
  ) -> Bool {
    if entitlement.hasAccess(to: feature) {
      return true
    }
    presentProUpgrade(for: feature)
    return false
  }

  /// Selects a top-level section while preserving any inspected transfer selection.
  func selectSection(_ section: MobileShellSection) {
    if section != .transfers {
      sectionColumnVisibility = .automatic
    }
    activeSection = section
  }

  /// Reveals the transfer list column without toggling the sidebar or clearing selection.
  func showTransferList(isContentActuallyHidden: Bool = false) {
    if columnVisibility == .all {
      if isContentActuallyHidden {
        columnVisibility = .doubleColumn
      }
      return
    }
    if columnVisibility == .doubleColumn {
      if isContentActuallyHidden {
        columnVisibility = .all
      }
      return
    }
    columnVisibility = .doubleColumn
  }

  /// Records the server-scoped task currently open in the inspector or detail column.
  func selectTask(_ task: ScopedTorrentID?) {
    inspectedTask = task
  }

  /// Clears the inspected task selection explicitly.
  func clearInspectedTask() {
    inspectedTask = nil
  }

  /// Clears the inspected task only when a compact pushed detail pops in `.tabs` mode,
  /// avoiding spurious resets during `.tabs` <-> `.splitView` transitions.
  func handleCompactDetailDismiss(in layoutMode: MobileShellLayoutMode) {
    guard layoutMode == .tabs else { return }
    inspectedTask = nil
  }
}
