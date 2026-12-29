import PurePTCore
import SwiftUI

struct CategoryManagerSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var selectedName: String?
  @State private var newName: String = ""
  @State private var newSavePath: String = ""
  @State private var editSavePath: String = ""
  @State private var lastSyncedSavePath: String = ""
  @State private var isEditSavePathDirty: Bool = false
  @State private var isSubmitting: Bool = false
  @State private var pendingRemovalCategory: CategoryGroup?
  @State private var pendingSavePathEdit: (name: String, oldPath: String, newPath: String)?

  private var namedGroups: [CategoryGroup] {
    appState.categoryGroups.filter { !$0.isUncategorized }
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
          Text("Categories and save paths are managed separately from tags.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("Refresh") {
          Task {
            await appState.refreshCategories()
            if let group = selectedGroup {
              editSavePath = group.savePath
              lastSyncedSavePath = group.savePath
              isEditSavePathDirty = false
            }
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
      .padding(16)

      Divider()

      if !appState.supportsCategories {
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
      } else {
        HSplitView {
          categoryListPane
            .frame(minWidth: 210, idealWidth: 240, maxWidth: 300)

          categoryDetailPane
            .frame(minWidth: 280, maxWidth: .infinity)
        }
        .frame(minHeight: 280)
      }

      if let errorMessage = appState.categoryErrorMessage {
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
            appState.categoryErrorMessage = nil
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
      if let initial = appState.categoryManagerEditingName {
        selectedName = initial
        if let group = namedGroups.first(where: { $0.name == initial }) {
          editSavePath = group.savePath
          lastSyncedSavePath = group.savePath
          isEditSavePathDirty = false
        }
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
            isSubmitting = true
            defer { isSubmitting = false }
            let removed = await appState.removeCategories([group.name])
            if removed && selectedName == group.name {
              selectedName = nil
            }
            pendingRemovalCategory = nil
          }
        }
      }
      Button("Cancel", role: .cancel) {
        pendingRemovalCategory = nil
      }
    } message: {
      if let group = pendingRemovalCategory {
        Text(
          L10n.format(
            "Removing \"%@\" will leave %lld torrent(s) uncategorized. Tags are preserved.",
            group.name,
            group.torrentCount
          )
        )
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
            isSubmitting = true
            defer { isSubmitting = false }
            let updated = await appState.editCategory(name: edit.name, savePath: edit.newPath)
            if updated {
              lastSyncedSavePath = TorrentCategoryUtility.normalizeSavePath(edit.newPath)
              isEditSavePathDirty = false
            }
            pendingSavePathEdit = nil
          }
        }
      }
      Button("Cancel", role: .cancel) {
        pendingSavePathEdit = nil
      }
    } message: {
      if let edit = pendingSavePathEdit {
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
            Text("\(group.torrentCount)")
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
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
                isSubmitting = true
                defer { isSubmitting = false }
                let created = await appState.createCategory(name: name, savePath: path)
                if created {
                  let normalized = TorrentCategoryUtility.normalizeName(name)
                  newName = ""
                  newSavePath = ""
                  selectedName = normalized
                }
              }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isSubmitting || !TorrentCategoryUtility.isValidName(newName))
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
              Text(L10n.format("%lld torrent(s)", group.torrentCount))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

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

            Text("Save Path")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)

            TextField("Default server save path", text: $editSavePath)
              .textFieldStyle(.roundedBorder)

            HStack {
              Button("Remove Category", role: .destructive) {
                pendingRemovalCategory = group
              }
              .disabled(isSubmitting)

              Spacer()

              Button("Save Path") {
                if group.torrentCount > 0,
                  TorrentCategoryUtility.savePathChanged(from: group.savePath, to: editSavePath)
                {
                  pendingSavePathEdit = (
                    name: group.name,
                    oldPath: group.savePath,
                    newPath: editSavePath
                  )
                } else {
                  Task {
                    isSubmitting = true
                    defer { isSubmitting = false }
                    let updated = await appState.editCategory(
                      name: group.name, savePath: editSavePath)
                    if updated {
                      lastSyncedSavePath = TorrentCategoryUtility.normalizeSavePath(editSavePath)
                      isEditSavePathDirty = false
                    }
                  }
                }
              }
              .buttonStyle(.borderedProminent)
              .disabled(
                isSubmitting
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
}
