import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

enum KeyboardEventPolicy {
  static func relevantModifiers(from rawFlags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
    rawFlags
      .intersection(.deviceIndependentFlagsMask)
      .intersection([.command, .option, .control, .shift])
  }

  static func isEscapeKey(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Bool {
    keyCode == 53 && relevantModifiers(from: modifierFlags).isEmpty
  }

  static func isSelectAll(
    charactersIgnoringModifiers: String?,
    modifierFlags: NSEvent.ModifierFlags
  ) -> Bool {
    relevantModifiers(from: modifierFlags) == .command
      && charactersIgnoringModifiers?.lowercased() == "a"
  }

  static func isSpaceKey(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Bool {
    keyCode == 49 && relevantModifiers(from: modifierFlags).isEmpty
  }

  static func shouldIgnoreSpace(for firstResponder: NSResponder?) -> Bool {
    if firstResponder is NSTextView || firstResponder is NSTextField
      || firstResponder is NSOutlineView
    {
      return true
    }
    if firstResponder is NSControl, !(firstResponder is NSTableView) {
      return true
    }
    return false
  }
}

struct ContentView: View {
  @Environment(AppState.self) private var appState
  @Environment(\.openWindow) private var openWindow
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var isDropTargeted = false
  @State private var hostWindow: NSWindow?
  @State private var keyMonitor: Any?

  var body: some View {
    @Bindable var state = appState

    NavigationSplitView {
      SidebarView()
    } detail: {
      VStack(spacing: 0) {
        KeychainRecoveryBanner()
        ZStack(alignment: .bottom) {
          if appState.isFleetOverviewActive {
            FleetOverviewView()
          } else {
            TorrentListView()
          }

          if let notice = appState.actionNotice {
            noticeToast(notice)
              .padding(.bottom, 16)
              .transition(
                MotionPolicy.usesSlideToastTransition(reduceMotion: reduceMotion)
                  ? .move(edge: .bottom).combined(with: .opacity) : .opacity
              )
          }
        }
      }
      .animation(
        MotionPolicy.toastAnimation(reduceMotion: reduceMotion), value: appState.actionNotice)
    }
    .inspector(isPresented: $state.isInspectorPresented) {
      TorrentInspectorView()
        .inspectorColumnWidth(min: 280, ideal: 330, max: 460)
    }
    .toolbar {
      MainWindowToolbar()
    }
    .overlay {
      if isDropTargeted {
        dropTargetOverlay
      }
    }
    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
      handleFileDrop(providers: providers)
    }
    .sheet(
      isPresented: $state.isOnboardingPresented,
      onDismiss: {
        appState.dismissOnboarding()
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      OnboardingWizardView()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isAddTorrentSheetPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleAddTorrentSheetDismissed()
        }
      }
    ) {
      AddTorrentSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isLabelEditorPresented,
      onDismiss: {
        appState.labelEditorTargetIDs = []
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      LabelAssignmentSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isCategoryManagerPresented,
      onDismiss: {
        appState.categoryManagerEditingName = nil
        appState.categoryErrorMessage = nil
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      CategoryManagerSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isMoveDataSheetPresented,
      onDismiss: {
        appState.moveDataTargetIDs = []
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      MoveDataSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isDiskReclaimerPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      DiskReclaimerSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isHitAndRunForecastPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      HitAndRunForecastSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isAskPurePTSheetPresented,
      onDismiss: {
        Task { @MainActor in
          appState.dismissAskPurePTSheet()
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      AskPurePTSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isTrackerFailureGroupsSheetPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      TrackerFailureGroupsSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .interactiveDismissDisabled(appState.isTrackerCleanupRunning)
    }
    .sheet(
      isPresented: $state.isCreateTorrentSheetPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      CreateTorrentSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isKeychainRecoverySheetPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      KeychainRecoverySheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isRSSManagerPresented,
      onDismiss: {
        Task { @MainActor in
          appState.clearRSSPreviewCache()
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      RSSManagerSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      item: $state.trackerEditorRequest,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) { request in
      TrackerEditorSheet(request: request)
        .id(request.id)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isBatchTrackerReplaceSheetPresented,
      onDismiss: {
        appState.batchTrackerReplaceTargetIDs = []
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      BatchTrackerReplaceSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isBatchHistorySheetPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      BatchOperationHistorySheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isFleetBatchSheetPresented,
      onDismiss: {
        appState.dismissFleetBatchSheet()
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      FleetBatchActionSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .interactiveDismissDisabled(appState.isFleetBatchRunning)
    }
    .sheet(
      isPresented: $state.isMultiServerImportSheetPresented,
      onDismiss: {
        appState.dismissMultiServerImportSheet()
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      MultiServerImportReviewSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
        .interactiveDismissDisabled(appState.isMultiServerImportExecuting)
    }
    .sheet(
      isPresented: $state.isUpdateSheetPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      UpdateCheckSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isKeyboardShortcutsPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      KeyboardShortcutsSheet()
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      isPresented: $state.isQuickSwitcherPresented,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) {
      QuickSwitcherSheet()
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      item: $state.feedbackSheetKind,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) { kind in
      FeedbackReportSheet(initialKind: kind)
        .id(kind)
        .environment(appState)
        .environment(\.locale, appState.languageMode.effectiveLocale)
        .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      item: $state.pendingRemoval,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) { request in
      let initialWarning = appState.liveTorrents(for: request).contains {
        appState.hitAndRunEvaluation(for: $0).requiresRemovalWarning
      }
      RemoveTorrentConfirmationSheet(
        request: request,
        initialRequiresRemovalWarning: initialWarning,
        onCancel: {
          appState.pendingRemoval = nil
        },
        onConfirm: { deleteFiles, key in
          let liveTargets = appState.liveTorrents(for: request)
          appState.pendingRemoval = nil
          guard !liveTargets.isEmpty else { return }
          Task {
            await appState.removeTorrents(
              liveTargets, deleteLocalData: deleteFiles, verifiedKey: key)
          }
        }
      )
      .id(request.id)
      .environment(appState)
      .environment(\.locale, appState.languageMode.effectiveLocale)
      .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .sheet(
      item: $state.pendingPauseConfirmation,
      onDismiss: {
        Task { @MainActor in
          appState.handleModalSheetDismissed()
        }
      }
    ) { pending in
      PauseHitAndRunConfirmationSheet(
        pending: pending,
        onCancel: {
          appState.pendingPauseConfirmation = nil
        },
        onPauseAnyway: {
          let liveTargets = appState.resolvePauseConfirmation(pending).runningTargets
          appState.pendingPauseConfirmation = nil
          switch pending {
          case .single, .batch:
            guard !liveTargets.isEmpty else { return }
            Task {
              await appState.pauseTorrents(liveTargets, bypassHitAndRunConfirmation: true)
            }
          case .all:
            Task { await appState.pauseAllTorrents(bypassHitAndRunConfirmation: true) }
          }
        },
        onPauseNonProtectedOnly: {
          let liveTargets = appState.resolvePauseConfirmation(pending).runningTargets
          appState.pendingPauseConfirmation = nil
          switch pending {
          case .batch:
            guard !liveTargets.isEmpty else { return }
            Task { await appState.pauseNonProtectedTorrents(from: liveTargets) }
          case .all:
            Task { await appState.pauseNonProtectedTorrents() }
          case .single:
            break
          }
        }
      )
      .environment(appState)
      .environment(\.locale, appState.languageMode.effectiveLocale)
      .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .background(
      MainWindowAccessor(
        onResolve: { window in
          if hostWindow !== window {
            hostWindow = window
          }
        },
        onWindowStateChanged: { isOpen in
          appState.setMainWindowOpen(isOpen)
        }
      )
    )
    .onAppear {
      appState.registerMainWindowOpener {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
      }
      installKeyboardMonitor()
    }
    .onDisappear {
      removeKeyboardMonitor()
    }
    .onChange(of: appState.torrentViewMode) { _, _ in
      if let hostWindow, !(hostWindow.firstResponder is NSTextView) {
        hostWindow.makeFirstResponder(nil)
      }
    }
    .frame(minWidth: 820, minHeight: 520)
  }

  private func installKeyboardMonitor() {
    guard keyMonitor == nil else { return }
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard let hostWindow, event.window === hostWindow, !hostWindow.isSheet else {
        return event
      }
      guard !appState.isAnyModalSheetPresented, !appState.isFleetOverviewActive else {
        return event
      }

      let relevantModifiers = KeyboardEventPolicy.relevantModifiers(from: event.modifierFlags)

      if KeyboardEventPolicy.isEscapeKey(
        keyCode: event.keyCode, modifierFlags: event.modifierFlags),
        appState.isSearchFieldFocused
      {
        _ = appState.dismissSearchField()
        hostWindow.makeFirstResponder(nil)
        return nil
      }

      if hostWindow.firstResponder is NSTextView {
        return event
      }

      if KeyboardEventPolicy.isSpaceKey(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
      {
        if KeyboardEventPolicy.shouldIgnoreSpace(for: hostWindow.firstResponder) {
          return event
        }
        guard !appState.selectedTorrents.isEmpty else {
          return event
        }
        Task { @MainActor in
          await appState.toggleStartPauseSelected()
        }
        return nil
      }
      if event.keyCode == 36 || event.keyCode == 76, relevantModifiers.isEmpty {
        if appState.toggleInspectorForSelection() {
          return nil
        }
      }
      if event.keyCode == 126 || event.keyCode == 125 {
        if hostWindow.firstResponder is NSTableView {
          return event
        }
        if relevantModifiers.isEmpty || relevantModifiers == .shift {
          let direction: SelectionMoveDirection = event.keyCode == 126 ? .up : .down
          appState.moveSelection(direction, extendSelection: relevantModifiers == .shift)
          return nil
        }
        return event
      }
      if KeyboardEventPolicy.isSelectAll(
        charactersIgnoringModifiers: event.charactersIgnoringModifiers,
        modifierFlags: event.modifierFlags
      ) {
        appState.selectAllFilteredTorrents()
        return nil
      }
      if KeyboardEventPolicy.isEscapeKey(
        keyCode: event.keyCode, modifierFlags: event.modifierFlags),
        !appState.selectedTorrents.isEmpty
      {
        appState.clearSelection()
        return nil
      }
      return event
    }
  }

  private func removeKeyboardMonitor() {
    if let monitor = keyMonitor {
      NSEvent.removeMonitor(monitor)
      keyMonitor = nil
    }
  }

  private var dropTargetOverlay: some View {
    ZStack {
      Color.accentColor.opacity(0.12)
        .ignoresSafeArea()
      VStack(spacing: 10) {
        Image(systemName: "arrow.down.doc.fill")
          .font(.system(size: 38))
          .foregroundStyle(Color.accentColor)
        Text("Drop .torrent File to Add")
          .font(.title3.weight(.semibold))
        Text("Opens Add Torrent with parsed metadata & download path presets")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding(28)
      .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
      )
    }
  }

  private func noticeToast(_ notice: ActionNotice) -> some View {
    let icon: String
    let tint: Color
    switch notice.style {
    case .info:
      icon = "info.circle.fill"
      tint = .blue
    case .success:
      icon = "checkmark.circle.fill"
      tint = .green
    case .warning:
      icon = "exclamationmark.triangle.fill"
      tint = .orange
    case .error:
      icon = "xmark.octagon.fill"
      tint = .red
    }

    return HStack(spacing: 8) {
      Image(systemName: icon)
        .foregroundStyle(tint)
      Text(notice.message)
        .font(.system(size: 12, weight: .medium))
        .lineLimit(2)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(.regularMaterial, in: Capsule())
    .overlay(Capsule().strokeBorder(tint.opacity(0.3), lineWidth: 0.75))
    .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
    .accessibilityElement(children: .combine)
  }

  private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
    let matching = providers.filter {
      $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }
    guard !matching.isEmpty else { return false }

    Task { @MainActor in
      let urls = await DroppedTorrentFileLoader.loadTorrentURLs(from: matching)
      if !urls.isEmpty {
        _ = appState.handleDroppedFileURLs(urls)
      }
    }
    return true
  }
}

@MainActor
enum DroppedTorrentFileLoader {
  static func loadTorrentURLs(from providers: [NSItemProvider]) async -> [URL] {
    var urls: [URL] = []
    for provider in providers {
      if let url = await loadTorrentURL(from: provider) {
        urls.append(url)
      }
    }
    return urls
  }

  private static func loadTorrentURL(from provider: NSItemProvider) async -> URL? {
    await withCheckedContinuation { continuation in
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        let url: URL?
        if let data = item as? Data {
          url = URL(dataRepresentation: data, relativeTo: nil)
        } else if let directURL = item as? URL {
          url = directURL
        } else if let str = item as? String {
          url = URL(string: str)
        } else {
          url = nil
        }

        if let url, url.pathExtension.lowercased() == "torrent" {
          continuation.resume(returning: url)
        } else {
          continuation.resume(returning: nil)
        }
      }
    }
  }
}

struct MainWindowAccessor: NSViewRepresentable {
  let onResolve: (NSWindow?) -> Void
  let onWindowStateChanged: @MainActor (Bool) -> Void

  @MainActor
  final class Coordinator: NSObject {
    var onWindowStateChanged: @MainActor (Bool) -> Void
    private weak var observedWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var isClosingWindow: Bool = false

    init(onWindowStateChanged: @escaping @MainActor (Bool) -> Void) {
      self.onWindowStateChanged = onWindowStateChanged
    }

    func attach(to view: NSView) {
      let window = view.window
      if observedWindow !== window {
        removeObservers()
        observedWindow = window
        isClosingWindow = false
        if let window {
          let center = NotificationCenter.default
          let callback = onWindowStateChanged
          let closeObserver = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
          ) { [weak self] _ in
            MainActor.assumeIsolated {
              self?.isClosingWindow = true
              callback(false)
            }
          }
          observers.append(closeObserver)

          let showNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
          ]
          for name in showNames {
            let observer = center.addObserver(
              forName: name,
              object: window,
              queue: .main
            ) { [weak self, weak window] _ in
              MainActor.assumeIsolated {
                guard let window, window.isVisible else { return }
                self?.isClosingWindow = false
                callback(true)
              }
            }
            observers.append(observer)
          }
        }
      }

      if let window {
        if window.isVisible && !isClosingWindow {
          onWindowStateChanged(true)
        } else {
          onWindowStateChanged(false)
        }
      }
    }

    func removeObservers() {
      let center = NotificationCenter.default
      for observer in observers {
        center.removeObserver(observer)
      }
      observers.removeAll()
    }
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.removeObservers()
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(onWindowStateChanged: onWindowStateChanged)
  }

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      onResolve(view.window)
      context.coordinator.attach(to: view)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.onWindowStateChanged = onWindowStateChanged
    DispatchQueue.main.async {
      onResolve(nsView.window)
      context.coordinator.attach(to: nsView)
    }
  }
}

private struct PauseHitAndRunConfirmationSheet: View {
  @Environment(AppState.self) private var appState

  let pending: PendingPauseConfirmation
  let onCancel: () -> Void
  let onPauseAnyway: () -> Void
  let onPauseNonProtectedOnly: () -> Void

  private func showsPauseNonProtectedButton(for resolved: ResolvedPauseConfirmation) -> Bool {
    switch pending {
    case .single:
      return false
    case .batch, .all:
      return !resolved.nonProtectedTargets.isEmpty
    }
  }

  var body: some View {
    let resolved = appState.resolvePauseConfirmation(pending)
    let hasProtected = !resolved.protectedTargets.isEmpty

    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(systemName: "pause.circle.fill")
          .font(.system(size: 28))
          .foregroundStyle(hasProtected ? Color.orange : Color.accentColor)
        VStack(alignment: .leading, spacing: 2) {
          Text(title(for: resolved))
            .font(.headline)
          Text(subtitle(for: resolved))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }

      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          Image(
            systemName: hasProtected
              ? "exclamationmark.triangle.fill" : "checkmark.shield.fill"
          )
          .foregroundStyle(hasProtected ? .orange : .green)
          Text(
            hasProtected
              ? L10n.string("H&R Guardrail Active") : L10n.string("H&R Requirements Satisfied")
          )
          .font(.callout.weight(.semibold))
          .foregroundStyle(hasProtected ? .orange : .green)
        }
        Text(detailMessage(for: resolved))
          .font(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 9)
          .fill((hasProtected ? Color.orange : Color.green).opacity(0.12))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 9)
          .strokeBorder((hasProtected ? Color.orange : Color.green).opacity(0.38), lineWidth: 0.9)
      )

      HStack(spacing: 8) {
        Spacer()
        Button("Cancel", role: .cancel, action: onCancel)
          .keyboardShortcut(.cancelAction)

        if showsPauseNonProtectedButton(for: resolved) {
          Button("Pause Non-H&R Only", action: onPauseNonProtectedOnly)
            .buttonStyle(.bordered)
        }

        Button(confirmButtonTitle, action: onPauseAnyway)
          .buttonStyle(.borderedProminent)
          .tint(hasProtected ? .orange : .accentColor)
          .keyboardShortcut(.defaultAction)
          .disabled(resolved.runningTargets.isEmpty)
      }
    }
    .padding(20)
    .frame(width: 440)
  }

  private func title(for resolved: ResolvedPauseConfirmation) -> String {
    switch pending {
    case .single:
      return L10n.string("Pause H&R-Protected Torrent?")
    case .batch:
      return L10n.format("Pause %lld Selected Torrents?", resolved.runningTargets.count)
    case .all:
      return L10n.string("Pause All Torrents?")
    }
  }

  private func subtitle(for resolved: ResolvedPauseConfirmation) -> String {
    let protectedCount = resolved.protectedTargets.count
    if protectedCount == 0 {
      return L10n.string("All targeted torrents have now satisfied H&R requirements.")
    }
    switch pending {
    case .single:
      return resolved.runningTargets.first?.name ?? ""
    case .batch, .all:
      let key =
        protectedCount == 1
        ? "%lld active H&R-protected torrent will stop accumulating seeding time."
        : "%lld active H&R-protected torrents will stop accumulating seeding time."
      return L10n.format(key, protectedCount)
    }
  }

  private func detailMessage(for resolved: ResolvedPauseConfirmation) -> String {
    let protectedCount = resolved.protectedTargets.count
    if protectedCount == 0 {
      return L10n.string(
        "All targeted running torrents now satisfy configured H&R requirements and can be paused "
          + "safely."
      )
    }
    switch pending {
    case .single:
      if let target = resolved.runningTargets.first {
        let eval = appState.hitAndRunEvaluation(for: target)
        return L10n.format(
          "Pausing stops seeding time accrual. %@",
          eval.detailedRemainingDescription
        )
      }
      return ""
    case .batch:
      let totalCount = resolved.runningTargets.count
      if !resolved.nonProtectedTargets.isEmpty {
        let key =
          protectedCount == 1
          ? "%lld of %lld selected running torrent has not yet met configured H&R requirements. "
            + "You can pause only non-H&R torrents to keep required seeds active."
          : "%lld of %lld selected running torrents have not yet met configured H&R requirements. "
            + "You can pause only non-H&R torrents to keep required seeds active."
        return L10n.format(key, protectedCount, totalCount)
      }
      let key =
        protectedCount == 1
        ? "%lld selected running torrent has not yet met configured H&R requirements. Pausing "
          + "will stop seeding time accrual."
        : "%lld selected running torrents have not yet met configured H&R requirements. Pausing "
          + "will stop seeding time accrual."
      return L10n.format(key, protectedCount)
    case .all:
      if !resolved.nonProtectedTargets.isEmpty {
        let key =
          protectedCount == 1
          ? "%lld running torrent has not yet met configured H&R requirements. You can pause "
            + "only non-H&R torrents to keep required seeds active."
          : "%lld running torrents have not yet met configured H&R requirements. You can pause "
            + "only non-H&R torrents to keep required seeds active."
        return L10n.format(key, protectedCount)
      }
      let key =
        protectedCount == 1
        ? "%lld running torrent has not yet met configured H&R requirements. Pausing will stop "
          + "seeding time accrual."
        : "%lld running torrents have not yet met configured H&R requirements. Pausing will stop "
          + "seeding time accrual."
      return L10n.format(key, protectedCount)
    }
  }

  private var confirmButtonTitle: String {
    switch pending {
    case .single:
      return L10n.string("Pause Anyway")
    case .batch:
      return L10n.string("Pause Selected Anyway")
    case .all:
      return L10n.string("Pause All Anyway")
    }
  }
}

private struct MainWindowToolbar: ToolbarContent {
  @Environment(AppState.self) private var appState
  @Environment(\.openWindow) private var openWindow

  var body: some ToolbarContent {
    @Bindable var state = appState

    ToolbarItem(placement: .primaryAction) {
      Button {
        appState.openAddTorrentSheet()
      } label: {
        Label("Add Torrent", systemImage: "plus")
      }
      .help("Add Torrent or Magnet Link (⌘O)")
    }

    SelectionToolbarContent()

    ToolbarItemGroup(placement: .primaryAction) {
      if let availableUpdate = appState.visibleAvailableUpdate {
        Button {
          appState.presentAvailableUpdateSheet()
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "arrow.down.circle.fill")
            Text("Update Available")
          }
          .font(.caption.weight(.semibold))
          .foregroundStyle(Color.accentColor)
          .padding(.horizontal, 9)
          .padding(.vertical, 4)
          .background(
            Capsule()
              .fill(Color.accentColor.opacity(0.14))
          )
          .overlay(
            Capsule()
              .strokeBorder(Color.accentColor.opacity(0.3), lineWidth: 1)
          )
        }
        .buttonStyle(.plain)
        .help(
          L10n.format(
            "PurePT %@ is available. Click to view release notes or download.",
            availableUpdate.latestVersion.description
          )
        )
        .accessibilityLabel(
          L10n.format(
            "Update Available: PurePT %@",
            availableUpdate.latestVersion.description
          )
        )
      }

      Picker("View Mode", selection: $state.torrentViewMode) {
        ForEach(TorrentViewMode.allCases) { mode in
          Label(mode.shortLabel, systemImage: mode.symbolName)
            .tag(mode)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .help("Switch between Cards (⌘1) and Compact Table (⌘2) views")
      .accessibilityLabel("View Mode")
      .accessibilityValue(appState.torrentViewMode.label)

      Button {
        appState.openQuickSwitcher()
      } label: {
        Label("Quick Switcher", systemImage: "magnifyingglass")
      }
      .help("Quick Switcher (⌘K)")

      Button {
        appState.refreshNow()
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }
      .help("Refresh Now (⌘R)")

      Button {
        openWindow(id: "statistics")
      } label: {
        Label("Statistics", systemImage: "chart.bar.xaxis")
      }
      .help("Seeding Statistics (⌘⇧S)")

      DiskReclaimerToolbarButton()

      Button {
        appState.openTrackerFailureGroupsSheet()
      } label: {
        Label(
          L10n.string("Grouped Tracker Failures"),
          systemImage: "antenna.radiowaves.left.and.right.slash"
        )
      }
      .help(L10n.string("Grouped Tracker Failures"))

      Button {
        appState.openHitAndRunForecastSheet()
      } label: {
        Label("H&R Forecast", systemImage: "calendar.badge.clock")
      }
      .help("H&R Milestone Forecast")
      .disabled(appState.isAnyModalSheetPresented && !appState.isHitAndRunForecastPresented)

      Button {
        appState.openAskPurePTSheet()
      } label: {
        Label(L10n.string("Ask PurePT"), systemImage: "sparkles.rectangle.stack")
      }
      .help(L10n.string("Ask PurePT (⌘⇧A)"))
      .disabled(appState.isAnyModalSheetPresented && !appState.isAskPurePTSheetPresented)

      Button {
        appState.openRSSManagerSheet()
      } label: {
        Label("RSS Watcher", systemImage: "dot.radiowaves.up.forward")
      }
      .help("RSS Watcher")
      .disabled(appState.isAnyModalSheetPresented)

      Button {
        appState.openBatchHistorySheet()
      } label: {
        Label(
          L10n.string("History"),
          systemImage: appState.pendingBatchReconciliationCount > 0
            ? "exclamationmark.arrow.circlepath"
            : "clock.arrow.circlepath"
        )
      }
      .help(L10n.string("Operation History"))
      .disabled(appState.isAnyModalSheetPresented && !appState.isBatchHistorySheetPresented)

      Button {
        appState.isInspectorPresented.toggle()
      } label: {
        Label("Inspector", systemImage: "sidebar.right")
      }
      .help("Toggle Inspector (⌘I)")
    }
  }
}

private struct SelectionToolbarContent: ToolbarContent {
  @Environment(AppState.self) private var appState

  var body: some ToolbarContent {
    if !appState.isFleetOverviewActive && appState.hasSelectedTorrents {
      let selected = appState.selectedTorrents
      ToolbarItemGroup(placement: .primaryAction) {
        if selected.count == 1, let single = selected.first {
          Button {
            Task { await appState.toggleStartPause(for: single) }
          } label: {
            Label(
              single.status.isPaused ? L10n.string("Resume") : L10n.string("Pause"),
              systemImage: single.status.isPaused ? "play.fill" : "pause.fill"
            )
          }
          .help(
            single.status.isPaused
              ? L10n.string("Resume Selected (Space)") : L10n.string("Pause Selected (Space)")
          )

          Button {
            Task { await appState.reannounceTorrent(single) }
          } label: {
            Label("Reannounce", systemImage: "antenna.radiowaves.left.and.right")
          }
          .help("Reannounce Selected Torrent to Tracker")

          Button {
            Task { await appState.verifyTorrent(single) }
          } label: {
            Label("Verify", systemImage: "checkmark.seal")
          }
          .help("Verify Local Data")

          SelectionLabelsToolbarMenuView(
            revision: appState.selectedLabelsRevision,
            titleKey: "Labels",
            includeHelpTooltip: true
          )

          Button(role: .destructive) {
            appState.requestRemoveTorrent(single)
          } label: {
            Label("Remove", systemImage: "trash")
          }
          .help("Remove Selected Torrent")
        } else {
          let hasPaused = selected.contains { $0.status.isPaused }
          let hasRunning = selected.contains { !$0.status.isPaused }

          if hasPaused {
            Button {
              Task { await appState.startTorrents(selected) }
            } label: {
              Label("Resume", systemImage: "play.fill")
            }
            .help("Resume Selected Torrents")
          }

          if hasRunning {
            Button {
              Task { await appState.pauseTorrents(selected) }
            } label: {
              Label("Pause", systemImage: "pause.fill")
            }
            .help("Pause Selected Torrents")
          }

          Button {
            Task { await appState.reannounceTorrents(selected) }
          } label: {
            Label("Reannounce", systemImage: "antenna.radiowaves.left.and.right")
          }
          .help(L10n.format("Reannounce %lld Selected Torrents", selected.count))

          Button {
            Task { await appState.verifyTorrents(selected) }
          } label: {
            Label("Verify", systemImage: "checkmark.seal")
          }
          .help(L10n.format("Verify Local Data for %lld Torrents", selected.count))

          SelectionLabelsToolbarMenuView(
            revision: appState.selectedLabelsRevision,
            titleKey: "Labels",
            includeHelpTooltip: true
          )

          Button(role: .destructive) {
            appState.requestRemoveTorrents(selected)
          } label: {
            Label("Remove", systemImage: "trash")
          }
          .help(L10n.format("Remove %lld Selected Torrents", selected.count))
        }
      }
    }
  }
}

private struct DiskReclaimerToolbarButton: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    Button {
      appState.openDiskReclaimerSheet()
    } label: {
      Label("Disk Reclaimer", systemImage: "externaldrive.badge.minus")
    }
    .help("Disk Reclaimer")
    .disabled(
      appState.isAnyModalSheetPresented
        || (!appState.connectionState.isConnected && !appState.hasAnyTorrents)
    )
  }
}
