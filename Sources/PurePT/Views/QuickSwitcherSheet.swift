import AppKit
import PurePTCore
import SwiftUI

/// Pure navigation, key-handling, and query matching policy for `QuickSwitcherSheet`.
enum QuickSwitcherNavigationPolicy: Sendable {
  static func nextIndex(current: Int, delta: Int, count: Int) -> Int {
    guard count > 0 else { return 0 }
    return ((current + delta) % count + count) % count
  }

  static func clampedIndex(_ index: Int, count: Int) -> Int {
    guard count > 0 else { return 0 }
    return min(max(index, 0), count - 1)
  }

  static func shouldHandleKeyEvent(
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags,
    hasMarkedText: Bool
  ) -> Bool {
    guard !hasMarkedText else { return false }
    let disallowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
    guard modifiers.intersection(disallowedModifiers).isEmpty else { return false }
    // 126 = Up Arrow, 125 = Down Arrow, 36 = Return, 76 = Numpad Enter, 53 = Escape
    return keyCode == 126 || keyCode == 125 || keyCode == 36 || keyCode == 76 || keyCode == 53
  }

  static func matchesFleetOverviewEntry(query: String, locale: String? = nil) -> Bool {
    let resolvedLocale = Locale(identifier: locale ?? L10n.currentLocale)
    let foldedQuery = FleetSearchEngine.fold(
      query.trimmingCharacters(in: .whitespacesAndNewlines),
      locale: resolvedLocale
    )
    guard !foldedQuery.isEmpty else { return false }

    let candidates = [
      "fleet",
      "all servers",
      L10n.string("Fleet", locale: locale),
      L10n.string("All Servers", locale: locale),
    ]
    return candidates.contains { candidate in
      FleetSearchEngine.fold(candidate, locale: resolvedLocale).contains(foldedQuery)
    }
  }
}

/// Entry rendered in the `QuickSwitcherSheet` results list.
enum QuickSwitcherEntry: Identifiable, Equatable, Sendable {
  case fleetOverview
  case server(FleetServerTelemetry)
  case torrent(FleetSearchMatch)

  var id: String {
    switch self {
    case .fleetOverview:
      return "fleet-overview"
    case .server(let telemetry):
      return "server-\(telemetry.id.uuidString)"
    case .torrent(let match):
      return "torrent-\(match.id)"
    }
  }
}

/// Search request identity covering query text, filters, and fleet revision.
struct QuickSwitcherRequestKey: Equatable, Sendable {
  let query: String
  let serverFilterID: UUID?
  let errorsOnly: Bool
  let revision: UInt64
  var activityRevision: UInt64 = 0

  @MainActor
  static func current(
    in state: AppState, query: String, serverFilterID: UUID?, errorsOnly: Bool
  ) -> Self {
    let includesActive = serverFilterID == nil || serverFilterID == state.selectedProfileID
    return Self(
      query: query, serverFilterID: serverFilterID, errorsOnly: errorsOnly,
      revision: state.fleetSearchRevision,
      activityRevision: includesActive ? state.fleetActivityRevision : 0
    )
  }
}

/// Computed off-main-actor payload produced for a `QuickSwitcherRequestKey`.
struct QuickSwitcherSearchResult: Sendable {
  let entries: [QuickSwitcherEntry]
  let aggregate: FleetAggregateSummary
  let builtActiveSummaries: [FleetTorrentSummary]?
}

/// Coordinates debounced, cancellable, latest-only off-main-actor Quick Switcher searches.
@MainActor
@Observable
final class QuickSwitcherSearchCoordinator {
  typealias SearchRunner =
    @Sendable (QuickSwitcherRequestKey, AppState.FleetSearchInput) async ->
    QuickSwitcherSearchResult?

  private(set) var entries: [QuickSwitcherEntry] = []
  private(set) var aggregate: FleetAggregateSummary = .empty
  private(set) var publishedKey: QuickSwitcherRequestKey?
  private(set) var requestCount = 0

  @ObservationIgnored private var latestGeneration: UInt64 = 0
  private var latestRequestedKey: QuickSwitcherRequestKey?
  @ObservationIgnored private var lastEvaluatedQuery: String?

  private static let defaultDebounceNanoseconds: UInt64 = 80_000_000

  nonisolated static func computeResult(
    key: QuickSwitcherRequestKey,
    input: AppState.FleetSearchInput,
    limit: Int = 50
  ) -> QuickSwitcherSearchResult? {
    guard !Task.isCancelled else { return nil }
    guard let built = AppState.buildFleetSnapshots(from: input) else { return nil }
    guard !Task.isCancelled else { return nil }

    let locale = Locale(identifier: input.localeIdentifier)
    let trimmed = key.query.trimmingCharacters(in: .whitespacesAndNewlines)
    var result: [QuickSwitcherEntry] = []

    if input.profileCount > 1 && !key.errorsOnly && key.serverFilterID == nil
      && (trimmed.isEmpty
        || QuickSwitcherNavigationPolicy.matchesFleetOverviewEntry(
          query: trimmed,
          locale: input.localeIdentifier
        ))
    {
      result.append(.fleetOverview)
    }

    if !key.errorsOnly && key.serverFilterID == nil {
      if trimmed.isEmpty {
        result.append(contentsOf: input.telemetryList.map(QuickSwitcherEntry.server))
      } else {
        let foldedQuery = FleetSearchEngine.fold(trimmed, locale: locale)
        let matchingServers = input.telemetryList.filter {
          FleetSearchEngine.fold($0.profileName, locale: locale).contains(foldedQuery)
            || FleetSearchEngine.fold($0.displayAddress, locale: locale).contains(foldedQuery)
        }
        result.append(contentsOf: matchingServers.map(QuickSwitcherEntry.server))
      }
    }

    let matchingTorrents = FleetSearchEngine.search(
      query: key.query,
      in: built.snapshots,
      serverFilterID: key.serverFilterID,
      errorsOnly: key.errorsOnly,
      limit: limit,
      locale: locale
    )
    guard !Task.isCancelled else { return nil }

    result.append(contentsOf: matchingTorrents.map(QuickSwitcherEntry.torrent))
    return QuickSwitcherSearchResult(
      entries: result,
      aggregate: input.aggregate,
      builtActiveSummaries: built.builtActiveSummaries
    )
  }

  func performSearch(
    key: QuickSwitcherRequestKey,
    makeInput: () -> AppState.FleetSearchInput,
    debounceNanoseconds: UInt64 = defaultDebounceNanoseconds,
    isCurrent: () -> Bool = { true },
    onBuiltActiveSummaries: (([FleetTorrentSummary], UInt64, UInt64, UUID) -> Void)? = nil,
    runner: SearchRunner? = nil
  ) async {
    guard !Task.isCancelled, isCurrent() else { return }
    latestGeneration &+= 1
    let generation = latestGeneration
    latestRequestedKey = key
    requestCount += 1

    let trimmed = key.query.trimmingCharacters(in: .whitespacesAndNewlines)
    let isTextEdit = lastEvaluatedQuery != nil && key.query != lastEvaluatedQuery

    if isTextEdit && !trimmed.isEmpty && debounceNanoseconds > 0 {
      try? await Task.sleep(nanoseconds: debounceNanoseconds)
      guard !Task.isCancelled, generation == latestGeneration, isCurrent() else {
        return
      }
    }
    lastEvaluatedQuery = key.query
    let input = makeInput()

    let result: QuickSwitcherSearchResult?
    if let runner {
      result = await runner(key, input)
    } else {
      let worker = Task.detached(priority: .userInitiated) {
        Self.computeResult(key: key, input: input)
      }
      result = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
    }

    guard !Task.isCancelled,
      generation == latestGeneration,
      isCurrent(),
      let result
    else {
      return
    }

    if let builtSummaries = result.builtActiveSummaries {
      onBuiltActiveSummaries?(
        builtSummaries,
        input.revision,
        input.summariesGeneration,
        input.activeProfileID
      )
    }
    aggregate = result.aggregate
    entries = result.entries
    publishedKey = key
  }

  func canActivate(for currentKey: QuickSwitcherRequestKey) -> Bool {
    publishedKey == currentKey && latestRequestedKey == currentKey && !entries.isEmpty
  }

  func entryForActivation(
    at index: Int, for currentKey: QuickSwitcherRequestKey, expected: QuickSwitcherEntry? = nil
  ) -> QuickSwitcherEntry? {
    guard canActivate(for: currentKey), entries.indices.contains(index) else { return nil }
    let entry = entries[index]
    guard expected == nil || expected == entry else { return nil }
    return entry
  }
}

/// Spotlight-style `⌘K` Quick Switcher for jumping to any server or torrent across the fleet.
struct QuickSwitcherSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme
  @FocusState private var isSearchFocused: Bool

  @State private var query = ""
  @State private var serverFilterID: UUID?
  @State private var errorsOnly = false
  @State private var highlightedIndex = 0
  @State private var coordinator = QuickSwitcherSearchCoordinator()
  @State private var sheetWindow: NSWindow?
  @State private var keyMonitor: Any?

  private var switcherTaskKey: QuickSwitcherRequestKey {
    .current(
      in: appState, query: query, serverFilterID: serverFilterID, errorsOnly: errorsOnly
    )
  }

  private var cachedEntries: [QuickSwitcherEntry] {
    coordinator.entries
  }

  private var cachedAggregate: FleetAggregateSummary {
    coordinator.aggregate
  }

  var body: some View {
    VStack(spacing: 0) {
      searchBar
      Divider()
      filterBar
      Divider()
      resultsList
      Divider()
      footerBar
    }
    .frame(minWidth: 580, idealWidth: 640, minHeight: 420, idealHeight: 500)
    .background(
      QuickSwitcherWindowAccessor { window in
        sheetWindow = window
      }
    )
    .onAppear {
      isSearchFocused = true
      highlightedIndex = 0
      installKeyMonitor()
    }
    .onDisappear {
      removeKeyMonitor()
    }
    .task(id: switcherTaskKey) { [key = switcherTaskKey] in
      await coordinator.performSearch(
        key: key,
        makeInput: { appState.makeFleetSearchInput(serverFilterID: key.serverFilterID) },
        isCurrent: { switcherTaskKey == key },
        onBuiltActiveSummaries: { summaries, revision, summariesGeneration, profileID in
          appState.cacheActiveFleetSummariesIfCurrent(
            summaries,
            revision: revision,
            summariesGeneration: summariesGeneration,
            profileID: profileID
          )
        }
      )
      guard !Task.isCancelled, switcherTaskKey == key else { return }
      highlightedIndex = QuickSwitcherNavigationPolicy.clampedIndex(
        highlightedIndex,
        count: coordinator.entries.count
      )
    }
    .onChange(of: query) { _, _ in
      highlightedIndex = 0
    }
    .onChange(of: serverFilterID) { _, _ in
      highlightedIndex = 0
    }
    .onChange(of: errorsOnly) { _, _ in
      highlightedIndex = 0
    }
    .onChange(of: appState.profiles) { _, newProfiles in
      if let serverFilterID, !newProfiles.contains(where: { $0.id == serverFilterID }) {
        self.serverFilterID = nil
      }
    }
  }

  private var searchBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)

      TextField("Jump to server or search torrents across fleet...", text: $query)
        .textFieldStyle(.plain)
        .font(.system(size: 15))
        .focused($isSearchFocused)
        .onSubmit {
          activate(at: highlightedIndex)
        }
        .accessibilityLabel(L10n.string("Quick Switcher search"))

      if !query.isEmpty {
        Button {
          query = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.string("Clear search"))
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
  }

  private var filterBar: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        filterPill(
          title: L10n.string("All"),
          isSelected: serverFilterID == nil && !errorsOnly
        ) {
          serverFilterID = nil
          errorsOnly = false
        }

        filterPill(
          title: L10n.string("Errors Only"),
          isSelected: errorsOnly
        ) {
          errorsOnly.toggle()
        }

        if appState.profiles.count > 1 {
          ForEach(appState.profiles) { profile in
            filterPill(
              title: profile.name,
              isSelected: serverFilterID == profile.id
            ) {
              serverFilterID = serverFilterID == profile.id ? nil : profile.id
            }
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
    }
  }

  private func filterPill(
    title: String,
    isSelected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Text(title)
        .font(.caption.weight(isSelected ? .semibold : .regular))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
          Capsule()
            .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
        )
        .foregroundStyle(isSelected ? Color.accentColor : .primary)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private var resultsList: some View {
    Group {
      if cachedEntries.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "magnifyingglass")
            .font(.title2)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
          Text("No matching servers or torrents")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 4) {
              ForEach(Array(cachedEntries.enumerated()), id: \.element.id) { index, entry in
                Button {
                  activate(at: index, expected: entry)
                } label: {
                  entryRow(entry, isHighlighted: index == highlightedIndex)
                }
                .buttonStyle(.plain)
                .id(entry.id)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(entryAccessibilityLabel(entry))
                .accessibilityValue(entryAccessibilityValue(entry))
                .accessibilityHint(entryAccessibilityHint(entry))
                .accessibilityAddTraits(index == highlightedIndex ? .isSelected : [])
              }
            }
            .padding(8)
            .disabled(!coordinator.canActivate(for: switcherTaskKey))
          }
          .onChange(of: highlightedIndex) { _, newIndex in
            guard cachedEntries.indices.contains(newIndex) else { return }
            proxy.scrollTo(cachedEntries[newIndex].id, anchor: .center)
          }
        }
      }
    }
  }

  @ViewBuilder
  private func entryRow(_ entry: QuickSwitcherEntry, isHighlighted: Bool) -> some View {
    HStack(spacing: 10) {
      switch entry {
      case .fleetOverview:
        Image(systemName: "square.grid.2x2.fill")
          .foregroundStyle(Color.accentColor)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text("All Servers")
            .font(.body.weight(.medium))
          Text(
            L10n.format(
              "%lld of %lld servers connected",
              cachedAggregate.connectedServerCount,
              cachedAggregate.totalServerCount
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
        Text("Fleet")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)

      case .server(let telemetry):
        Circle()
          .fill(healthColor(telemetry.health))
          .frame(width: 8, height: 8)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(telemetry.profileName)
            .font(.body.weight(.medium))
          Text(telemetry.displayAddress)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        Spacer()
        if telemetry.isConnected {
          let down = Formatters.speed(telemetry.downloadSpeed)
          let up = Formatters.speed(telemetry.uploadSpeed)
          Text("↓ \(down)  ↑ \(up)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        } else if !telemetry.isMonitoringEnabled && !telemetry.isSelected {
          Text("Unmonitored")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }

      case .torrent(let match):
        Image(systemName: match.torrent.status.symbolName)
          .foregroundStyle(match.torrent.hasError ? .red : .secondary)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(match.torrent.name)
            .font(.body.weight(.medium))
            .lineLimit(1)
          HStack(spacing: 6) {
            Text(match.profileName)
              .font(.caption2.weight(.semibold))
            if let host = match.torrent.primaryTrackerHost {
              Text(host)
                .font(.caption2)
            }
            if let error = match.torrent.redactedErrorMessage, !error.isEmpty {
              Text(error)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(1)
            }
          }
          .foregroundStyle(.secondary)
        }
        Spacer()
        Text(Formatters.bytes(match.torrent.totalSize))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(
          isHighlighted
            ? Color.accentColor.opacity(colorScheme == .dark ? 0.28 : 0.16)
            : Color.clear
        )
    )
    .contentShape(Rectangle())
  }

  private var footerBar: some View {
    HStack {
      Text("↑↓ Navigate   ↩ Open   Esc Close")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
      Button("Close") {
        dismiss()
      }
      .controlSize(.small)
      .keyboardShortcut(.cancelAction)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }

  private func installKeyMonitor() {
    guard keyMonitor == nil else { return }
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      guard let sheetWindow, event.window === sheetWindow else {
        return event
      }
      let hasMarkedText = (sheetWindow.firstResponder as? NSTextView)?.hasMarkedText() ?? false
      guard
        QuickSwitcherNavigationPolicy.shouldHandleKeyEvent(
          keyCode: event.keyCode,
          modifiers: event.modifierFlags,
          hasMarkedText: hasMarkedText
        )
      else {
        return event
      }

      switch event.keyCode {
      case 126:
        moveHighlight(delta: -1)
        return nil
      case 125:
        moveHighlight(delta: 1)
        return nil
      case 36, 76:
        activate(at: highlightedIndex)
        return nil
      case 53:
        dismiss()
        return nil
      default:
        return event
      }
    }
  }

  private func removeKeyMonitor() {
    if let keyMonitor {
      NSEvent.removeMonitor(keyMonitor)
      self.keyMonitor = nil
    }
  }

  private func moveHighlight(delta: Int) {
    highlightedIndex = QuickSwitcherNavigationPolicy.nextIndex(
      current: highlightedIndex,
      delta: delta,
      count: cachedEntries.count
    )
  }

  private func activate(at index: Int, expected: QuickSwitcherEntry? = nil) {
    guard
      let entry = coordinator.entryForActivation(
        at: index, for: switcherTaskKey, expected: expected
      )
    else { return }
    switch entry {
    case .fleetOverview:
      dismiss()
      appState.openFleetOverview()
    case .server(let telemetry):
      dismiss()
      appState.selectProfile(telemetry.id)
    case .torrent(let match):
      dismiss()
      appState.jumpToFleetTorrent(profileID: match.profileID, torrentID: match.torrent.id)
    }
  }

  private func entryAccessibilityLabel(_ entry: QuickSwitcherEntry) -> String {
    switch entry {
    case .fleetOverview:
      return L10n.string("All Servers")
    case .server(let telemetry):
      return telemetry.profileName
    case .torrent(let match):
      return "\(match.torrent.name), \(match.profileName)"
    }
  }

  private func entryAccessibilityValue(_ entry: QuickSwitcherEntry) -> String {
    switch entry {
    case .fleetOverview:
      return L10n.format(
        "%lld of %lld servers connected",
        cachedAggregate.connectedServerCount,
        cachedAggregate.totalServerCount
      )
    case .server(let telemetry):
      return AccessibilityFormatter.fleetServerStatusValue(telemetry: telemetry)
    case .torrent(let match):
      return Formatters.bytes(match.torrent.totalSize)
    }
  }

  private func entryAccessibilityHint(_ entry: QuickSwitcherEntry) -> String {
    switch entry {
    case .fleetOverview:
      return L10n.string("Opens Fleet Overview")
    case .server:
      return L10n.string("Switches to server")
    case .torrent:
      return L10n.string("Opens torrent in server view")
    }
  }

  private func healthColor(_ health: FleetHealthStatus) -> Color {
    switch health {
    case .unmonitored: return Color.secondary.opacity(0.4)
    case .connecting: return .orange
    case .healthy: return .green
    case .warning: return .orange
    case .error: return .red
    }
  }
}

private struct QuickSwitcherWindowAccessor: NSViewRepresentable {
  let onResolve: @MainActor (NSWindow?) -> Void

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      onResolve(view.window)
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    DispatchQueue.main.async {
      onResolve(nsView.window)
    }
  }
}
