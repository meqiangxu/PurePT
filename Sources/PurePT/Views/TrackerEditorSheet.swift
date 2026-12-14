import PurePTCore
import SwiftUI

enum TrackerEditorRequest: Identifiable, Equatable, Sendable {
  case add(torrentID: TorrentID, torrentIdentityKey: String)
  case edit(
    torrentID: TorrentID,
    torrentIdentityKey: String,
    trackerID: Int,
    expectedAnnounce: String
  )

  var id: String {
    switch self {
    case .add(let torrentID, let identityKey):
      return "add-\(torrentID)-\(identityKey)"
    case .edit(let torrentID, let identityKey, let trackerID, _):
      return "edit-\(torrentID)-\(identityKey)-\(trackerID)"
    }
  }

  var torrentID: TorrentID {
    switch self {
    case .add(let torrentID, _), .edit(let torrentID, _, _, _):
      return torrentID
    }
  }

  var torrentIdentityKey: String {
    switch self {
    case .add(_, let identityKey), .edit(_, let identityKey, _, _):
      return identityKey
    }
  }
}

struct TrackerEditorSheet: View {
  let request: TrackerEditorRequest

  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var draftURL: String = ""
  @State private var isRawURLRevealed: Bool = false
  @State private var hasInitializedDraft: Bool = false
  @State private var isSubmitting: Bool = false
  @State private var errorMessage: String?

  private var liveTorrent: Torrent? {
    appState.torrents.first(where: {
      $0.id == request.torrentID && $0.stableIdentityKey == request.torrentIdentityKey
    })
  }

  private var liveTracker: TrackerStat? {
    guard case .edit(_, _, let trackerID, let expectedAnnounce) = request else { return nil }
    let expectedTrimmed = expectedAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
    return liveTorrent?.trackerStats.first(where: {
      $0.id == trackerID
        && $0.announce.trimmingCharacters(in: .whitespacesAndNewlines) == expectedTrimmed
    })
  }

  private var isEditMode: Bool {
    if case .edit = request { return true }
    return false
  }

  private var validationError: TrackerURLValidationError? {
    switch TrackerURLValidator.normalizeAndValidate(draftURL) {
    case .success(let normalized):
      guard let torrent = liveTorrent else { return nil }
      switch request {
      case .add:
        let exists = torrent.trackerStats.contains {
          $0.announce.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        }
        return exists ? .duplicateURL : nil
      case .edit(_, _, let trackerID, _):
        let exists = torrent.trackerStats.contains {
          $0.id != trackerID
            && $0.announce.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
        }
        return exists ? .duplicateURL : nil
      }
    case .failure(let error):
      return error
    }
  }

  private var isUnchangedEdit: Bool {
    guard case .edit = request, let tracker = liveTracker else { return false }
    let trimmedDraft = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedCurrent = tracker.announce.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmedDraft == trimmedCurrent
  }

  private var maskedPreview: String {
    let trimmed = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "—" }
    return SensitiveTextRedactor.redactTrackerURL(trimmed)
  }

  private var canSubmit: Bool {
    guard liveTorrent != nil else { return false }
    if isEditMode && liveTracker == nil {
      return false
    }
    return validationError == nil && !isUnchangedEdit
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      headerSection

      if liveTorrent == nil || (isEditMode && liveTracker == nil) {
        unavailableBanner
      } else {
        urlInputSection
        maskedPreviewSection
      }

      if let errorMessage {
        errorBanner(errorMessage)
      }

      actionButtonsRow
    }
    .padding(20)
    .frame(width: 500)
    .onAppear {
      initializeDraftIfNeeded()
    }
  }

  private var headerSection: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: isEditMode ? "pencil.circle.fill" : "plus.circle.fill")
        .font(.system(size: 26))
        .foregroundStyle(Color.accentColor)

      VStack(alignment: .leading, spacing: 2) {
        Text(isEditMode ? L10n.string("Edit Tracker") : L10n.string("Add Tracker"))
          .font(.title3.weight(.semibold))
        if let torrent = liveTorrent {
          Text(torrent.name)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }
      Spacer()
    }
  }

  private var urlInputSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Tracker Announce URL")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          isRawURLRevealed.toggle()
        } label: {
          Label(
            isRawURLRevealed ? L10n.string("Hide URL") : L10n.string("Reveal URL"),
            systemImage: isRawURLRevealed ? "eye.slash" : "eye"
          )
          .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .accessibilityLabel(
          isRawURLRevealed ? L10n.string("Hide URL") : L10n.string("Reveal URL")
        )
      }

      Group {
        if isRawURLRevealed {
          TextField("https://tracker.example/announce?passkey=...", text: $draftURL)
        } else {
          SecureField("https://tracker.example/announce?passkey=...", text: $draftURL)
        }
      }
      .textFieldStyle(.roundedBorder)
      .font(.system(size: 12, design: .monospaced))
      .onChange(of: draftURL) { _, _ in
        errorMessage = nil
      }

      if !draftURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        let validationError
      {
        Text(validationError.localizedDescription)
          .font(.caption2)
          .foregroundStyle(.red)
      }
    }
  }

  private var maskedPreviewSection: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Masked Preview")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      Text(maskedPreview)
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.secondary)
        .lineLimit(3)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }
  }

  private var unavailableBanner: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
      Text("Tracker is no longer available on this torrent.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
    }
    .padding(10)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
  }

  private func errorBanner(_ message: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.red)
      Text(message)
        .font(.caption)
        .foregroundStyle(.red)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
    }
    .padding(10)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.1)))
  }

  private var actionButtonsRow: some View {
    HStack {
      Spacer()
      Button("Cancel", role: .cancel) {
        closeSheet()
      }
      .keyboardShortcut(.cancelAction)

      Button {
        Task { await submit() }
      } label: {
        if isSubmitting {
          ProgressView()
            .controlSize(.small)
            .frame(width: 84)
        } else {
          Text(isEditMode ? L10n.string("Save Changes") : L10n.string("Add Tracker"))
        }
      }
      .buttonStyle(.borderedProminent)
      .disabled(!canSubmit || isSubmitting)
      .keyboardShortcut(.defaultAction)
    }
  }

  private func initializeDraftIfNeeded() {
    guard !hasInitializedDraft else { return }
    hasInitializedDraft = true
    switch request {
    case .add:
      draftURL = ""
      isRawURLRevealed = true
    case .edit:
      draftURL = liveTracker?.announce ?? ""
      isRawURLRevealed = false
    }
  }

  private func submit() async {
    guard let torrent = liveTorrent else { return }
    errorMessage = nil
    isSubmitting = true
    defer { isSubmitting = false }

    do {
      switch request {
      case .add:
        try await appState.addTracker(announce: draftURL, to: torrent)
      case .edit(_, _, let trackerID, let expectedAnnounce):
        try await appState.replaceTracker(
          trackerID: trackerID,
          expectedAnnounce: expectedAnnounce,
          newAnnounce: draftURL,
          in: torrent
        )
      }
      closeSheet()
    } catch {
      let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      errorMessage = SensitiveTextRedactor.redactSensitiveText(raw)
    }
  }

  private func closeSheet() {
    appState.trackerEditorRequest = nil
    dismiss()
  }
}
