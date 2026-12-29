import Foundation
import PurePTCore

extension AppState {
  /// Whether the active backend supports independent categories with save paths.
  var supportsCategories: Bool {
    backendCapabilities.supportsCategories
  }

  /// Toggles the sidebar filter to `name` (or resets to All if already active).
  func toggleCategoryFilter(_ name: String) {
    guard let normalized = TorrentCategoryUtility.normalizeName(name) else { return }
    if case .category(let active) = sidebarFilter, active == normalized {
      sidebarFilter = .status(.all)
    } else {
      sidebarFilter = .category(normalized)
    }
  }

  /// Toggles the sidebar filter to Uncategorized (or resets to All if already active).
  func toggleUncategorizedFilter() {
    if case .uncategorized = sidebarFilter {
      sidebarFilter = .status(.all)
    } else {
      sidebarFilter = .uncategorized
    }
  }

  /// Returns torrents currently assigned to the exact category `name`.
  func affectedTorrents(forCategory name: String) -> [Torrent] {
    guard let normalized = TorrentCategoryUtility.normalizeName(name) else { return [] }
    return torrents.filter { $0.hasCategory(normalized) }
  }

  /// Returns how many torrents in `name` currently have automatic torrent management enabled.
  func autoManagedCount(forCategory name: String) -> Int {
    affectedTorrents(forCategory: name).filter { $0.autoManaged == true }.count
  }

  /// Opens the Category Manager sheet, optionally focused on editing `categoryName`.
  func openCategoryManager(editing categoryName: String? = nil) {
    guard supportsCategories else { return }
    if isAnyModalSheetPresented && !isCategoryManagerPresented { return }
    categoryErrorMessage = nil
    categoryManagerEditingName = categoryName
    isCategoryManagerPresented = true
    Task { await refreshCategories() }
  }

  /// Updates `categoryGroups` only when category support, server metadata, membership, or a
  /// torrent's assigned category may have changed.
  func syncCategoryGroupsIfNeeded(reuseCategories: Bool) {
    guard supportsCategories else {
      if !categoryGroups.isEmpty { categoryGroups = [] }
      cachedCategoryGroupsState = nil
      return
    }
    let expectedState = CategoryGroupsCacheState(
      supportsCategories: true,
      serverCategories: serverCategories
    )
    if reuseCategories && cachedCategoryGroupsState == expectedState {
      return
    }
    recomputeCategoryGroups()
  }

  /// Recomputes `categoryGroups` from `serverCategories` and live torrent counts.
  func recomputeCategoryGroups() {
    guard supportsCategories else {
      if !categoryGroups.isEmpty { categoryGroups = [] }
      cachedCategoryGroupsState = nil
      return
    }
    categoryGroupsRecomputeCountForTesting += 1
    var countsByCategory: [String: Int] = [:]
    var uncategorizedCount = 0
    for torrent in torrents {
      if let cat = torrent.category {
        countsByCategory[cat, default: 0] += 1
      } else {
        uncategorizedCount += 1
      }
    }

    var savePathsByName: [String: String] = [:]
    savePathsByName.reserveCapacity(serverCategories.count)
    for cat in serverCategories {
      savePathsByName[cat.name] = cat.savePath
    }

    let allNames = Set(savePathsByName.keys).union(countsByCategory.keys)
    let namedGroups = allNames.sorted {
      $0.localizedStandardCompare($1) == .orderedAscending
    }.map { name in
      CategoryGroup(
        name: name,
        savePath: savePathsByName[name] ?? "",
        torrentCount: countsByCategory[name] ?? 0,
        isUncategorized: false
      )
    }

    var next: [CategoryGroup] = []
    next.reserveCapacity(namedGroups.count + 1)
    next.append(
      CategoryGroup(
        name: "",
        savePath: "",
        torrentCount: uncategorizedCount,
        isUncategorized: true
      )
    )
    next.append(contentsOf: namedGroups)
    if next != categoryGroups {
      categoryGroups = next
    }
    cachedCategoryGroupsState = CategoryGroupsCacheState(
      supportsCategories: true,
      serverCategories: serverCategories
    )
  }

  /// Fetches categories from the active backend without falling back to another profile.
  func refreshCategories() async {
    guard supportsCategories else {
      serverCategories = []
      categoryGroups = []
      cachedCategoryGroupsState = nil
      return
    }
    guard serverCredentialFailures[selectedProfileID] == nil else { return }
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard epoch == connectionEpoch else { return }
    do {
      let fetched = try await withBoundClient(for: epoch) { client in
        try await client.getCategories()
      }
      guard epoch == connectionEpoch else { return }
      serverCategories = fetched
      syncCategoryGroupsIfNeeded(reuseCategories: true)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) { return }
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      categoryErrorMessage = L10n.format("Could not load categories: %@", redacted)
    }
  }

  /// Creates a category on the active backend and refreshes server state.
  @discardableResult
  func createCategory(name: String, savePath: String) async -> Bool {
    guard ensureCategoriesSupported() else { return false }
    guard let normalizedName = TorrentCategoryUtility.normalizeName(name) else {
      categoryErrorMessage = L10n.string("Category name cannot be empty.")
      return false
    }
    let normalizedPath = TorrentCategoryUtility.normalizeSavePath(savePath)
    categoryErrorMessage = nil
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return false }
    guard epoch == connectionEpoch else { return false }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.createCategory(name: normalizedName, savePath: normalizedPath)
      }
      guard epoch == connectionEpoch else { return false }
      showNotice(L10n.format("Created category %@", normalizedName), style: .success)
      await refreshCategories()
      await refresh(forceSessionFetch: false)
      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) { return false }
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      let message = L10n.format("Could not create category: %@", redacted)
      categoryErrorMessage = message
      showNotice(message, style: .error)
      return false
    }
  }

  /// Edits an existing category's save path and refreshes server state.
  @discardableResult
  func editCategory(name: String, savePath: String) async -> Bool {
    guard ensureCategoriesSupported() else { return false }
    guard let normalizedName = TorrentCategoryUtility.normalizeName(name) else {
      categoryErrorMessage = L10n.string("Category name cannot be empty.")
      return false
    }
    let normalizedPath = TorrentCategoryUtility.normalizeSavePath(savePath)
    categoryErrorMessage = nil
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return false }
    guard epoch == connectionEpoch else { return false }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.editCategory(name: normalizedName, savePath: normalizedPath)
      }
      guard epoch == connectionEpoch else { return false }
      showNotice(L10n.format("Updated category %@", normalizedName), style: .success)
      await refreshCategories()
      await refresh(forceSessionFetch: false)
      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) { return false }
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      let message = L10n.format("Could not update category: %@", redacted)
      categoryErrorMessage = message
      showNotice(message, style: .error)
      return false
    }
  }

  /// Removes categories on the active backend and refreshes server state.
  @discardableResult
  func removeCategories(_ names: [String]) async -> Bool {
    guard ensureCategoriesSupported() else { return false }
    let normalized = names.compactMap { TorrentCategoryUtility.normalizeName($0) }
    guard !normalized.isEmpty else { return false }
    categoryErrorMessage = nil
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return false }
    guard epoch == connectionEpoch else { return false }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.removeCategories(names: normalized)
      }
      guard epoch == connectionEpoch else { return false }
      let removedSet = Set(normalized)
      if case .category(let active) = sidebarFilter, removedSet.contains(active) {
        sidebarFilter = .status(.all)
      }
      if normalized.count == 1 {
        showNotice(L10n.format("Removed category %@", normalized[0]), style: .info)
      } else {
        showNotice(L10n.format("Removed %lld categories", normalized.count), style: .info)
      }
      await refreshCategories()
      await refresh(forceSessionFetch: false)
      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) { return false }
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      let message = L10n.format("Could not remove category: %@", redacted)
      categoryErrorMessage = message
      showNotice(message, style: .error)
      return false
    }
  }

  /// Assigns or clears (`nil`) a category for `targets`, preserving tags and only changing
  /// automatic torrent management when `autoManaged` is explicitly provided.
  func setCategory(
    _ category: String?,
    for targets: [Torrent],
    autoManaged: Bool? = nil
  ) async {
    guard ensureCategoriesSupported() else { return }
    let liveTargets = deduplicatedTorrents(targets).compactMap { torrentsByID[$0.id] }
    guard !liveTargets.isEmpty else { return }
    let normalizedCategory: String?
    if let category {
      let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        normalizedCategory = nil
      } else {
        guard let valid = TorrentCategoryUtility.normalizeName(trimmed) else {
          let message = L10n.string("Category name cannot contain line breaks.")
          categoryErrorMessage = message
          showNotice(message, style: .error)
          return
        }
        normalizedCategory = valid
      }
    } else {
      normalizedCategory = nil
    }
    let ids = liveTargets.map(\.id)
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard epoch == connectionEpoch else { return }
    var categoryUpdated = false
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentCategory(ids: ids, category: normalizedCategory)
      }
      guard epoch == connectionEpoch else { return }
      categoryUpdated = true
      applyOptimisticCategory(normalizedCategory, autoManaged: nil, toIDs: ids)

      if let autoManaged {
        try await withBoundClient(for: epoch) { client in
          try await client.setTorrentAutoManagement(ids: ids, enabled: autoManaged)
        }
        guard epoch == connectionEpoch else { return }
        applyOptimisticCategory(normalizedCategory, autoManaged: autoManaged, toIDs: ids)
      }

      if let normalizedCategory {
        if liveTargets.count == 1 {
          showNotice(
            L10n.format("Assigned %@ to category %@", liveTargets[0].name, normalizedCategory),
            style: .success
          )
        } else {
          showNotice(
            L10n.format(
              "Assigned %lld torrents to category %@", liveTargets.count, normalizedCategory),
            style: .success
          )
        }
      } else if liveTargets.count == 1 {
        showNotice(L10n.format("Cleared category on %@", liveTargets[0].name), style: .info)
      } else {
        showNotice(
          L10n.format("Cleared category on %lld torrents", liveTargets.count), style: .info)
      }

      await refreshCategories()
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) { return }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      if categoryUpdated {
        showNotice(
          L10n.format(
            "Updated category, but failed to update automatic management: %@",
            redacted
          ),
          style: .error
        )
        await refreshCategories()
        await refresh(forceSessionFetch: false)
      } else {
        showNotice(L10n.format("Could not update category: %@", redacted), style: .error)
      }
    }
  }

  /// Explicitly enables or disables automatic torrent management on `targets`.
  func setAutoManagement(_ enabled: Bool, for targets: [Torrent]) async {
    guard ensureCategoriesSupported() else { return }
    let liveTargets = deduplicatedTorrents(targets).compactMap { torrentsByID[$0.id] }
    guard !liveTargets.isEmpty else { return }
    let ids = liveTargets.map(\.id)
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard epoch == connectionEpoch else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentAutoManagement(ids: ids, enabled: enabled)
      }
      guard epoch == connectionEpoch else { return }
      applyOptimisticCategory(nil, autoManaged: enabled, updateCategory: false, toIDs: ids)
      showNotice(
        enabled
          ? L10n.string("Enabled automatic torrent management.")
          : L10n.string("Disabled automatic torrent management."),
        style: .success
      )
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) { return }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update automatic management: %@", redacted),
        style: .error
      )
    }
  }

  private func ensureCategoriesSupported() -> Bool {
    guard supportsCategories else {
      showNotice(
        L10n.string("Categories are not supported by this backend."),
        style: .error
      )
      return false
    }
    return true
  }

  private func applyOptimisticCategory(
    _ category: String?,
    autoManaged: Bool?,
    updateCategory: Bool = true,
    toIDs ids: [TorrentID]
  ) {
    var updated = torrents
    var didChange = false
    let idSet = Set(ids)
    for index in updated.indices where idSet.contains(updated[index].id) {
      updated[index] = updated[index].updatingOptimisticFields(
        category: updateCategory ? .some(category) : nil,
        autoManaged: autoManaged.map { .some($0) }
      )
      didChange = true
    }
    if didChange {
      torrents = updated
    }
  }
}
