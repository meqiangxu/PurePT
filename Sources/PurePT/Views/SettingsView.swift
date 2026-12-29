import AppKit
import PurePTCore
import SwiftUI

@MainActor
struct SettingsTabDirtyRegistration {
  let isDirty: Bool
  let subjectName: String
  let commit: (@escaping @MainActor () -> Void) -> Void
  let discard: () -> Void
}

enum PendingSettingsNavigation: Equatable {
  case switchTab(SettingsTab)
  case closeWindow
}

@MainActor
final class SettingsWindowCloseDelegate: NSObject, NSWindowDelegate {
  nonisolated(unsafe) weak var originalDelegate: (any NSWindowDelegate)?
  var shouldAllowClose: () -> Bool = { true }
  var allowNextClose: Bool = false

  override func responds(to aSelector: Selector!) -> Bool {
    if super.responds(to: aSelector) {
      return true
    }
    return originalDelegate?.responds(to: aSelector) ?? false
  }

  override func forwardingTarget(for aSelector: Selector!) -> Any? {
    if super.responds(to: aSelector) {
      return nil
    }
    return originalDelegate
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if allowNextClose {
      allowNextClose = false
      return originalDelegate?.windowShouldClose?(sender) ?? true
    }
    if !shouldAllowClose() {
      return false
    }
    return originalDelegate?.windowShouldClose?(sender) ?? true
  }

  func allowNextCloseAndClose(_ window: NSWindow?) {
    guard let window else {
      allowNextClose = false
      return
    }
    allowNextClose = true
    window.performClose(nil)
  }
}

struct SettingsView: View {
  @Environment(AppState.self) private var appState
  @State private var dirtyRegistrations: [SettingsTab: SettingsTabDirtyRegistration] = [:]
  @State private var pendingUnsavedNavigation: PendingSettingsNavigation?
  @State private var settingsWindow: NSWindow?
  @State private var closeDelegate = SettingsWindowCloseDelegate()

  private var activeDirtyRegistration: SettingsTabDirtyRegistration? {
    guard let reg = dirtyRegistrations[appState.selectedSettingsTab], reg.isDirty else {
      return nil
    }
    return reg
  }

  private var isActiveTabDirty: Bool {
    activeDirtyRegistration != nil
  }

  private var unsavedAlertTitle: String {
    switch appState.selectedSettingsTab {
    case .servers:
      return L10n.string("Unsaved Server Changes")
    case .trackers:
      return L10n.string("Unsaved Tracker Profile Changes")
    case .daemon:
      return L10n.string("Unsaved Daemon Settings")
    case .bandwidth:
      return L10n.string("Unsaved Bandwidth Settings")
    default:
      return L10n.string("Unsaved Changes")
    }
  }

  private var unsavedSaveButtonTitle: String {
    switch pendingUnsavedNavigation {
    case .closeWindow:
      return L10n.string("Save & Close")
    case .switchTab, nil:
      return L10n.string("Save & Switch")
    }
  }

  private var unsavedAlertMessage: String {
    let subject = activeDirtyRegistration?.subjectName ?? appState.selectedProfile.name
    let resolvedSubject = subject.isEmpty ? appState.selectedProfile.name : subject
    switch pendingUnsavedNavigation {
    case .closeWindow:
      return L10n.format(
        "You have unsaved changes to %@. Would you like to save them before closing?",
        resolvedSubject
      )
    case .switchTab, nil:
      return L10n.format(
        "You have unsaved changes to %@. Would you like to save them before switching?",
        resolvedSubject
      )
    }
  }

  var body: some View {
    let languageMode = appState.languageMode

    TabView(selection: tabSelectionBinding) {
      settingsTabItem(.servers, languageMode: languageMode) {
        ServersSettingsTab(
          onDirtyStateChanged: { registration in
            dirtyRegistrations[.servers] = registration
          }
        )
      }

      settingsTabItem(.trackers, languageMode: languageMode) {
        TrackersSettingsTab(
          onDirtyStateChanged: { registration in
            dirtyRegistrations[.trackers] = registration
          }
        )
      }

      settingsTabItem(.daemon, languageMode: languageMode) {
        DaemonSettingsTab(
          onDirtyStateChanged: { registration in
            dirtyRegistrations[.daemon] = registration
          }
        )
      }

      settingsTabItem(.bandwidth, languageMode: languageMode) {
        BandwidthSettingsTab(
          onDirtyStateChanged: { registration in
            dirtyRegistrations[.bandwidth] = registration
          }
        )
      }

      settingsTabItem(.ptSafety, languageMode: languageMode) {
        PTSafetySettingsTab()
      }

      settingsTabItem(.general, languageMode: languageMode) {
        GeneralSettingsTab()
      }
    }
    .frame(width: 660, height: 580)
    .background(
      SettingsWindowAccessor(
        closeDelegate: closeDelegate,
        shouldAllowClose: {
          if !appState.isSmokeIsolatedForTesting && isActiveTabDirty {
            pendingUnsavedNavigation = .closeWindow
            return false
          }
          return true
        },
        onWindowResolved: { window in
          if settingsWindow !== window {
            settingsWindow = window
          }
          window?.isDocumentEdited = isActiveTabDirty
        }
      )
    )
    .onChange(of: isActiveTabDirty) { _, isDirty in
      settingsWindow?.isDocumentEdited = isDirty
    }
    .onChange(of: appState.selectedSettingsTab) { _, _ in
      settingsWindow?.isDocumentEdited = isActiveTabDirty
    }
    .alert(
      unsavedAlertTitle,
      isPresented: Binding(
        get: { pendingUnsavedNavigation != nil },
        set: { isPresented in
          if !isPresented {
            pendingUnsavedNavigation = nil
          }
        }
      )
    ) {
      Button(unsavedSaveButtonTitle) {
        guard let registration = activeDirtyRegistration else {
          pendingUnsavedNavigation = nil
          return
        }
        let navigation = pendingUnsavedNavigation
        pendingUnsavedNavigation = nil
        registration.commit {
          executeNavigation(navigation)
        }
      }
      Button(L10n.string("Discard Changes"), role: .destructive) {
        let navigation = pendingUnsavedNavigation
        pendingUnsavedNavigation = nil
        activeDirtyRegistration?.discard()
        executeNavigation(navigation)
      }
      Button(L10n.string("Cancel"), role: .cancel) {
        pendingUnsavedNavigation = nil
      }
    } message: {
      Text(unsavedAlertMessage)
    }
  }

  private func executeNavigation(_ navigation: PendingSettingsNavigation?) {
    switch navigation {
    case .switchTab(let target):
      appState.selectedSettingsTab = target
    case .closeWindow:
      closeDelegate.allowNextCloseAndClose(settingsWindow)
    case nil:
      break
    }
  }

  private var tabSelectionBinding: Binding<SettingsTab> {
    Binding(
      get: { appState.selectedSettingsTab },
      set: { newTab in
        guard newTab != appState.selectedSettingsTab else { return }
        if isActiveTabDirty {
          pendingUnsavedNavigation = .switchTab(newTab)
          return
        }
        appState.selectedSettingsTab = newTab
      }
    )
  }

  private func settingsTabItem<Content: View>(
    _ tab: SettingsTab,
    languageMode: AppLanguageMode,
    @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    LocalizedSettingsTabContent(languageMode: languageMode, content: content)
      .environment(appState)
      .tabItem {
        Label(tab.localizedTitle(for: languageMode), systemImage: tab.symbolName)
      }
      .tag(tab)
  }
}

/// Shields a Settings tab subtree from leaking `.id(languageMode)` to `TabView`.
///
/// Wrapping the tab content in a non-flattening `VStack` keeps distinct toolbar
/// item identities in macOS `Settings` while rebuilding inner controls on language change.
private struct LocalizedSettingsTabContent<Content: View>: View {
  let languageMode: AppLanguageMode
  @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(spacing: 0) {
      content()
        .id(languageMode)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

// MARK: - Servers Tab

private struct SettingsWindowAccessor: NSViewRepresentable {
  let closeDelegate: SettingsWindowCloseDelegate
  let shouldAllowClose: () -> Bool
  let onWindowResolved: (NSWindow?) -> Void

  @MainActor
  final class Coordinator {
    weak var attachedWindow: NSWindow?
    let closeDelegate: SettingsWindowCloseDelegate

    init(closeDelegate: SettingsWindowCloseDelegate) {
      self.closeDelegate = closeDelegate
    }

    func attach(to window: NSWindow?, shouldAllowClose: @escaping () -> Bool) {
      closeDelegate.shouldAllowClose = shouldAllowClose
      guard let window else { return }
      if attachedWindow !== window {
        restoreOriginalDelegate()
        attachedWindow = window
      }
      if window.delegate !== closeDelegate {
        closeDelegate.originalDelegate = window.delegate
        window.delegate = closeDelegate
      }
    }

    func restoreOriginalDelegate() {
      if let window = attachedWindow, window.delegate === closeDelegate {
        window.delegate = closeDelegate.originalDelegate
      }
      attachedWindow = nil
    }
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(closeDelegate: closeDelegate)
  }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    DispatchQueue.main.async {
      context.coordinator.attach(to: view.window, shouldAllowClose: shouldAllowClose)
      onWindowResolved(view.window)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    DispatchQueue.main.async {
      context.coordinator.attach(to: nsView.window, shouldAllowClose: shouldAllowClose)
      onWindowResolved(nsView.window)
    }
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.restoreOriginalDelegate()
  }
}
