import PurePTCore
import SwiftUI

struct CategoryManagerSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  let boundTarget: ServerCategoryTarget?
  let initialEditingName: String?
  let initialCategories: [TorrentCategory]
  let onCategoriesUpdated: ((ServerCategoryTarget, [TorrentCategory]) -> Void)?

  @State private var boundCategories: [TorrentCategory]
  @State private var boundErrorMessage: String?
  @State private var refreshGeneration: UInt64 = 0
  @State private var selectedName: String?
  @State private var newName: String = ""
  @State private var newSavePath: String = ""
  @State private var editSavePath: String = ""
  @State private var lastSyncedSavePath: String = ""
  @State private var isEditSavePathDirty: Bool = false
  @State private var isSubmitting: Bool = false
  @State private var pendingRemovalCategory: CategoryGroup?
  @State private var pendingSavePathEdit: (name: String, oldPath: String, newPath: String)?

  init(
    boundTarget: ServerCategoryTarget? = nil,
    initialEditingName: String? = nil,
    initialCategories: [TorrentCategory] = [],
    onCategoriesUpdated: ((ServerCategoryTarget, [TorrentCategory]) -> Void)? = nil
  ) {
    self.boundTarget = boundTarget
    self.initialEditingName = initialEditingName
    self.initialCategories = initialCategories
    self.onCategoriesUpdated = onCategoriesUpdated
    _boundCategories = State(initialValue: initialCategories)
  }

  private var isTargetSupported: Bool {
    guard let boundTarget else { return appState.supportsCategories }
    return boundTarget.supportsCategories
  }

  private var isTargetAddressable: Bool {
    guard let boundTarget else { return appState.supportsCategories }
    return appState.canAddressCategories(for: boundTarget)
  }

  private var isSelectedBoundTarget: Bool {
    guard let boundTarget else { return true }
    return boundTarget.profileID == appState.selectedProfileID && isTargetAddressable
  }

  private var hasLiveTorrentCounts: Bool {
    isSelectedBoundTarget
  }

  private var targetProfileForDisplay: ServerProfile? {
    guard let boundTarget else { return nil }
    // Read observed `profiles` so SwiftUI updates when a bound profile changes or is deleted.
    return appState.profiles.first(where: { $0.id == boundTarget.profileID })
  }

  private var targetDisplayName: String? {
    guard let profile = targetProfileForDisplay else { return nil }
    return SensitiveTextRedactor.redactSensitiveText(profile.name)
  }

  private var activeErrorMessage: String? {
    boundTarget == nil ? appState.categoryErrorMessage : boundErrorMessage
  }

  private var namedGroups: [CategoryGroup] {
    if isSelectedBoundTarget {
      return appState.categoryGroups.filter { !$0.isUncategorized }
    }
    guard isTargetAddressable else { return [] }
    return boundCategories.sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }.map { category in
      CategoryGroup(
        name: category.name,
        savePath: category.savePath,
        torrentCount: 0,
        isUncategorized: false
      )
    }
  }

  private var selectedGroup: CategoryGroup? {
    guard let selectedName else { return nil }
    return namedGroups.first(where: { $0.name == selectedName })
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Manage Categories")
            .font(.title3.weight(.semibold))
          if boundTarget != nil, let profile = targetProfileForDisplay {
            Text(
              L10n.format(
                "Target server: %@ (%@)",
                SensitiveTextRedactor.redactSensitiveText(profile.name),
                SensitiveTextRedactor.redactSensitiveText(profile.displayAddress)
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          } else {
            Text("Categories and save paths are managed separately from tags.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        Spacer()
        Button("Refresh") {
          Task {
            await performRefresh()
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isSubmitting || !isTargetAddressable)
      }
      .padding(16)

      Divider()

      if !isTargetSupported {
        VStack(spacing: 8) {
          Image(systemName: "folder.badge.questionmark")
            .font(.system(size: 28))
            .foregroundStyle(.secondary)
          Text("Categories are not supported by this backend.")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
      } else if !isTargetAddressable {
        VStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle")
            .font(.system(size: 28))
            .foregroundStyle(.secondary)
          Text("The target server changed or is no longer available for category management.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
      } else {
        HSplitView {
          categoryListPane
            .frame(minWidth: 210, idealWidth: 240, maxWidth: 300)

          categoryDetailPane
            .frame(minWidth: 280, maxWidth: .infinity)
        }
        .frame(minHeight: 280)
      }

      if let errorMessage = activeErrorMessage {
        Divider()
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
          Text(errorMessage)
            .font(.caption)
            .foregroundStyle(.red)
            .textSelection(.enabled)
          Spacer()
          Button("Dismiss") {
            setErrorMessage(nil)
          }
          .buttonStyle(.plain)
          .font(.caption)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.08))
      }

      Divider()

      HStack {
        Spacer()
        Button("Done") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)
        .buttonStyle(.borderedProminent)
      }
      .padding(14)
    }
    .frame(minWidth: 560, minHeight: 420)
    .onAppear {
      let initial = boundTarget == nil ? appState.categoryManagerEditingName : initialEditingName
      if let initial {
        selectedName = initial
        if let group = namedGroups.first(where: { $0.name == initial }) {
          editSavePath = group.savePath
          lastSyncedSavePath = group.savePath
          isEditSavePathDirty = false
        }
      }
      if boundTarget != nil {
        Task { await performRefresh(preserveDirtyEditPath: true) }
      }
    }
    .onChange(of: selectedName) { _, next in
      if let next, let group = namedGroups.first(where: { $0.name == next }) {
        editSavePath = group.savePath
        lastSyncedSavePath = group.savePath
      } else {
        editSavePath = ""
        lastSyncedSavePath = ""
      }
      isEditSavePathDirty = false
    }
    .onChange(of: selectedGroup?.savePath) { _, nextPath in
      guard let nextPath, !isEditSavePathDirty else { return }
      editSavePath = nextPath
      lastSyncedSavePath = nextPath
    }
    .onChange(of: editSavePath) { _, next in
      isEditSavePathDirty = (next != lastSyncedSavePath)
    }
    .confirmationDialog(
      L10n.string("Remove Category?"),
      isPresented: Binding(
        get: { pendingRemovalCategory != nil },
        set: { if !$0 { pendingRemovalCategory = nil } }
      ),
      titleVisibility: .visible
    ) {
      if let group = pendingRemovalCategory {
        Button("Remove", role: .destructive) {
          Task {
            await performRemove(group.name)
            pendingRemovalCategory = nil
          }
        }
        .disabled(isSubmitting || !isTargetAddressable)
      }
      Button("Cancel", role: .cancel) {
        pendingRemovalCategory = nil
      }
    } message: {
      if let group = pendingRemovalCategory {
        if hasLiveTorrentCounts {
          Text(
            L10n.format(
              "Removing \"%@\" will leave %lld torrent(s) uncategorized. Tags are preserved.",
              group.name,
              group.torrentCount
            )
          )
        } else {
          Text(
            L10n.format(
              "Removing \"%@\" on %@ will leave any assigned torrents uncategorized. "
                + "Tags are preserved.",
              group.name,
              targetDisplayName ?? L10n.string("the target server")
            )
          )
        }
      }
    }
    .confirmationDialog(
      L10n.string("Change Category Save Path?"),
      isPresented: Binding(
        get: { pendingSavePathEdit != nil },
        set: { if !$0 { pendingSavePathEdit = nil } }
      ),
      titleVisibility: .visible
    ) {
      if let edit = pendingSavePathEdit {
        Button("Update Save Path") {
          Task {
            await performEdit(name: edit.name, savePath: edit.newPath)
            pendingSavePathEdit = nil
          }
        }
        .disabled(isSubmitting || !isTargetAddressable)
      }
      Button("Cancel", role: .cancel) {
        pendingSavePathEdit = nil
      }
    } message: {
      if let edit = pendingSavePathEdit {
        if hasLiveTorrentCounts {
          let affected = appState.affectedTorrents(forCategory: edit.name).count
          let autoCount = appState.autoManagedCount(forCategory: edit.name)
          Text(
            L10n.format(
              "Changing the save path for \"%@\" affects %lld torrent(s) (%lld automatically "
                + "managed). qBittorrent may move data on disk for automatically managed torrents.",
              edit.name,
              affected,
              autoCount
            )
          )
        } else {
          Text(
            L10n.format(
              "Changing the save path for \"%@\" on %@ may affect assigned torrents. "
                + "qBittorrent may move data on disk for automatically managed torrents.",
              edit.name,
              targetDisplayName ?? L10n.string("the target server")
            )
          )
        }
      }
    }
  }

  private var categoryListPane: some View {
    List(selection: $selectedName) {
      if namedGroups.isEmpty {
        Text("No categories configured")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.vertical, 6)
      } else {
        ForEach(namedGroups) { group in
          HStack(spacing: 8) {
            Image(systemName: "folder.fill")
              .font(.system(size: 12))
              .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
              Text(group.name)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
              if !group.savePath.isEmpty {
                Text(group.savePath)
                  .font(.caption2)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
            }
            Spacer()
            if hasLiveTorrentCounts {
              Text("\(group.torrentCount)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
          .tag(group.name)
        }
      }
    }
    .listStyle(.inset)
  }

  private var categoryDetailPane: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        // Create section
        VStack(alignment: .leading, spacing: 8) {
          Text("Create Category")
            .font(.headline)

          TextField("Category name (e.g. Movies)", text: $newName)
            .textFieldStyle(.roundedBorder)

          TextField("Save path (optional, uses default if empty)", text: $newSavePath)
            .textFieldStyle(.roundedBorder)

          HStack {
            Spacer()
            Button("Create") {
              let name = newName
              let path = newSavePath
              Task {
                await performCreate(name: name, savePath: path)
              }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
              isSubmitting
                || !isTargetAddressable
                || !TorrentCategoryUtility.isValidName(newName)
            )
          }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))

        if let group = selectedGroup {
          Divider()

          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text(group.name)
                .font(.headline)
              Spacer()
              if hasLiveTorrentCounts {
                Text(L10n.format("%lld torrent(s)", group.torrentCount))
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(.secondary)
              }
            }

            if hasLiveTorrentCounts {
              let autoCount = appState.autoManagedCount(forCategory: group.name)
              if group.torrentCount > 0 {
                HStack(alignment: .top, spacing: 6) {
                  Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                  Text(
                    L10n.format(
                      "%lld automatically managed torrent(s) may move on disk if the save path "
                        + "changes.",
                      autoCount
                    )
                  )
                  .font(.caption)
                  .foregroundStyle(.secondary)
                }
              }
            } else {
              HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                  .foregroundStyle(.orange)
                  .font(.caption)
                Text("Automatically managed torrents may move on disk if the save path changes.")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }

            Text("Save Path")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            TextField("Default server save path", text: $editSavePath)
              .textFieldStyle(.roundedBorder)

            HStack {
              Button("Remove Category", role: .destructive) {
                pendingRemovalCategory = group
              }
              .disabled(isSubmitting || !isTargetAddressable)

              Spacer()

              Button("Save Path") {
                if group.torrentCount > 0 || !hasLiveTorrentCounts,
                  TorrentCategoryUtility.savePathChanged(from: group.savePath, to: editSavePath)
                {
                  pendingSavePathEdit = (
                    name: group.name,
                    oldPath: group.savePath,
                    newPath: editSavePath
                  )
                } else {
                  Task {
                    await performEdit(name: group.name, savePath: editSavePath)
                  }
                }
              }
              .buttonStyle(.borderedProminent)
              .disabled(
                isSubmitting
                  || !isTargetAddressable
                  || !TorrentCategoryUtility.savePathChanged(from: group.savePath, to: editSavePath)
              )
            }
          }
          .padding(12)
          .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        }
      }
      .padding(16)
    }
  }

  private func setErrorMessage(_ message: String?) {
    if boundTarget == nil {
      appState.categoryErrorMessage = message
    } else {
      boundErrorMessage = message
    }
  }

  private func syncEditPathToSelectedGroup() {
    if let group = selectedGroup {
      editSavePath = group.savePath
      lastSyncedSavePath = group.savePath
      isEditSavePathDirty = false
    }
  }

  private func applyMutationOutcome(
    _ outcome: CategoryMutationOutcome, for target: ServerCategoryTarget
  ) {
    if let categories = outcome.categories {
      boundCategories = categories
      onCategoriesUpdated?(target, categories)
    }
    boundErrorMessage = outcome.refreshErrorMessage
  }

  private func handleBoundError(_ error: Error, prefixKey: String, for target: ServerCategoryTarget)
  {
    if AppState.isCancellationOrProfileChange(error) || !appState.canAddressCategories(for: target)
    {
      boundErrorMessage = nil
      return
    }
    let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
    boundErrorMessage = L10n.format(prefixKey, redacted)
  }

  private func performRefresh(preserveDirtyEditPath: Bool = false) async {
    refreshGeneration &+= 1
    let currentGeneration = refreshGeneration
    guard let boundTarget else {
      await appState.refreshCategories()
      guard refreshGeneration == currentGeneration else { return }
      if !preserveDirtyEditPath || !isEditSavePathDirty {
        syncEditPathToSelectedGroup()
      }
      return
    }
    guard appState.canAddressCategories(for: boundTarget) else {
      boundCategories = []
      boundErrorMessage = nil
      return
    }
    do {
      let fetched = try await appState.refreshCategories(for: boundTarget)
      guard refreshGeneration == currentGeneration,
        appState.canAddressCategories(for: boundTarget)
      else {
        return
      }
      boundCategories = fetched
      boundErrorMessage = nil
      onCategoriesUpdated?(boundTarget, fetched)
      if !preserveDirtyEditPath || !isEditSavePathDirty {
        syncEditPathToSelectedGroup()
      }
    } catch {
      guard refreshGeneration == currentGeneration else { return }
      handleBoundError(error, prefixKey: "Could not load categories: %@", for: boundTarget)
    }
  }

  private func performCreate(name: String, savePath: String) async {
    guard isTargetAddressable else { return }
    refreshGeneration &+= 1
    let currentGeneration = refreshGeneration
    isSubmitting = true
    defer { isSubmitting = false }
    let normalized = TorrentCategoryUtility.normalizeName(name)
    guard let boundTarget else {
      let created = await appState.createCategory(name: name, savePath: savePath)
      if created {
        newName = ""
        newSavePath = ""
        selectedName = normalized
      }
      return
    }
    do {
      boundErrorMessage = nil
      let outcome = try await appState.createCategory(
        name: name, savePath: savePath, for: boundTarget
      )
      guard refreshGeneration == currentGeneration else { return }
      newName = ""
      newSavePath = ""
      selectedName = normalized
      applyMutationOutcome(outcome, for: boundTarget)
    } catch {
      guard refreshGeneration == currentGeneration else { return }
      handleBoundError(error, prefixKey: "Could not create category: %@", for: boundTarget)
    }
  }

  private func performEdit(name: String, savePath: String) async {
    guard isTargetAddressable else { return }
    refreshGeneration &+= 1
    let currentGeneration = refreshGeneration
    isSubmitting = true
    defer { isSubmitting = false }
    let normalizedPath = TorrentCategoryUtility.normalizeSavePath(savePath)
    guard let boundTarget else {
      let updated = await appState.editCategory(name: name, savePath: savePath)
      if updated {
        lastSyncedSavePath = normalizedPath
        isEditSavePathDirty = false
      }
      return
    }
    do {
      boundErrorMessage = nil
      let outcome = try await appState.editCategory(
        name: name, savePath: savePath, for: boundTarget
      )
      guard refreshGeneration == currentGeneration else { return }
      lastSyncedSavePath = normalizedPath
      isEditSavePathDirty = false
      applyMutationOutcome(outcome, for: boundTarget)
    } catch {
      guard refreshGeneration == currentGeneration else { return }
      handleBoundError(error, prefixKey: "Could not update category: %@", for: boundTarget)
    }
  }

  private func performRemove(_ name: String) async {
    guard isTargetAddressable else { return }
    refreshGeneration &+= 1
    let currentGeneration = refreshGeneration
    isSubmitting = true
    defer { isSubmitting = false }
    guard let boundTarget else {
      let removed = await appState.removeCategories([name])
      if removed && selectedName == name {
        selectedName = nil
      }
      return
    }
    do {
      boundErrorMessage = nil
      let outcome = try await appState.removeCategories([name], for: boundTarget)
      guard refreshGeneration == currentGeneration else { return }
      if selectedName == name {
        selectedName = nil
      }
      applyMutationOutcome(outcome, for: boundTarget)
    } catch {
      guard refreshGeneration == currentGeneration else { return }
      handleBoundError(error, prefixKey: "Could not remove category: %@", for: boundTarget)
    }
  }
}
