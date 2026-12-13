import SwiftUI

struct BatchTrackerReplaceSheet: View {
  private struct TrackerFingerprint: Equatable {
    let id: Int
    let announce: String
    let tier: Int
  }

  private struct TargetTrackerFingerprint: Equatable {
    let torrentID: Int
    let name: String
    let trackers: [TrackerFingerprint]
  }

  private struct PreviewInputs: Equatable {
    let targets: [TargetTrackerFingerprint]
    let findText: String
    let replaceText: String
    let caseInsensitive: Bool
  }

  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var findText: String = ""
  @State private var replaceText: String = ""
  @State private var caseInsensitive: Bool = false
  @State private var maskFindInput: Bool = false
  @State private var maskReplaceInput: Bool = false
  @State private var isSubmitting: Bool = false
  @State private var errorMessage: String?
  @State private var cachedAvailableHosts: [String] = []
  @State private var cachedPreview = BatchTrackerReplacePreview(
    totalSelectedTorrents: 0,
    matchedTorrentCount: 0,
    matchedTrackerCount: 0,
    invalidReplacementCount: 0,
    entries: [],
    torrentPlans: []
  )
  @State private var cachedPreviewInputs: PreviewInputs?

  private static func fingerprints(for torrents: [Torrent]) -> [TargetTrackerFingerprint] {
    torrents.map { torrent in
      TargetTrackerFingerprint(
        torrentID: torrent.id,
        name: torrent.name,
        trackers: torrent.trackerStats.map {
          TrackerFingerprint(id: $0.id, announce: $0.announce, tier: $0.tier)
        }
      )
    }
  }

  var body: some View {
    let currentTargets = appState.batchTrackerReplaceTargetTorrents
    let currentFingerprints = Self.fingerprints(for: currentTargets)
    let currentInputs = PreviewInputs(
      targets: currentFingerprints,
      findText: findText,
      replaceText: replaceText,
      caseInsensitive: caseInsensitive
    )

    VStack(alignment: .leading, spacing: 14) {
      headerSection(targets: currentTargets)

      if !cachedAvailableHosts.isEmpty {
        detectedHostsSection(hosts: cachedAvailableHosts)
      }

      inputFieldsSection

      previewSection(preview: cachedPreview)

      if let errorMessage {
        errorBanner(errorMessage)
      }

      actionButtonsRow(preview: cachedPreview, targets: currentTargets, inputs: currentInputs)
    }
    .padding(20)
    .frame(width: 580)
    .onChange(of: currentFingerprints, initial: true) { _, _ in
      cachedAvailableHosts = BatchTrackerReplacePlanner.availableHosts(in: currentTargets)
    }
    .onChange(of: currentInputs, initial: true) { _, newInputs in
      cachedPreview = BatchTrackerReplacePlanner.preview(
        torrents: currentTargets,
        find: newInputs.findText,
        replace: newInputs.replaceText,
        caseInsensitive: newInputs.caseInsensitive
      )
      cachedPreviewInputs = newInputs
    }
  }

  private func headerSection(targets: [Torrent]) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
        .font(.system(size: 26))
        .foregroundStyle(Color.accentColor)

      VStack(alignment: .leading, spacing: 2) {
        Text("Batch Replace Tracker URL")
          .font(.title3.weight(.semibold))
        Text(
          targets.count == 1
            ? (targets.first?.name ?? L10n.format("%lld torrents selected", targets.count))
            : L10n.format("%lld torrents selected", targets.count)
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
      }
      Spacer()
    }
  }

  private func detectedHostsSection(hosts: [String]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Detected Trackers")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(hosts, id: \.self) { host in
            let isSelected = findText == host
            Button {
              findText = host
              errorMessage = nil
            } label: {
              HStack(spacing: 5) {
                TrackerMonogramBadge(host: host, size: 13)
                Text(host)
                  .font(.caption)
                  .lineLimit(1)
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(
                Capsule().fill(
                  isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)
                )
              )
              .overlay(
                Capsule().strokeBorder(
                  isSelected ? Color.accentColor : Color.clear,
                  lineWidth: 0.75
                )
              )
              .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
  }

  private var inputFieldsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text("Find")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          Button {
            maskFindInput.toggle()
          } label: {
            Image(systemName: maskFindInput ? "eye.slash" : "eye")
              .font(.caption)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel(
            maskFindInput ? L10n.string("Show input") : L10n.string("Mask input")
          )
        }

        Group {
          if maskFindInput {
            SecureField(L10n.string("Old domain, path, or passkey"), text: $findText)
          } else {
            TextField(L10n.string("Old domain, path, or passkey"), text: $findText)
          }
        }
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 12, design: .monospaced))
        .onChange(of: findText) { _, _ in
          errorMessage = nil
        }
      }

      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text("Replace with")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Spacer()
          Button {
            maskReplaceInput.toggle()
          } label: {
            Image(systemName: maskReplaceInput ? "eye.slash" : "eye")
              .font(.caption)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel(
            maskReplaceInput ? L10n.string("Show input") : L10n.string("Mask input")
          )
        }

        Group {
          if maskReplaceInput {
            SecureField(L10n.string("New domain, path, or passkey"), text: $replaceText)
          } else {
            TextField(L10n.string("New domain, path, or passkey"), text: $replaceText)
          }
        }
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 12, design: .monospaced))
        .onChange(of: replaceText) { _, _ in
          errorMessage = nil
        }
      }

      Toggle("Case-insensitive match", isOn: $caseInsensitive)
        .toggleStyle(.checkbox)
        .font(.caption)
    }
  }

  private func previewSection(preview: BatchTrackerReplacePreview) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Dry-Run Preview")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        if !findText.isEmpty && preview.matchedTrackerCount > 0 {
          Text(summaryText(for: preview))
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(preview.invalidReplacementCount > 0 ? Color.orange : Color.secondary)
        }
      }

      if preview.invalidReplacementCount > 0 {
        HStack(spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
          Text(
            L10n.format(
              "%lld replacements produce invalid URLs. Fix before applying.",
              preview.invalidReplacementCount
            )
          )
          .font(.caption)
          .foregroundStyle(.red)
        }
      }

      if findText.isEmpty {
        Text("Enter a domain, path, or passkey above to preview tracker updates.")
          .font(.caption)
          .foregroundStyle(.tertiary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
          .background(previewCardBackground)
      } else if preview.entries.isEmpty {
        Text("No matching tracker URLs found in selected torrents.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
          .background(previewCardBackground)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(preview.entries) { entry in
              previewEntryRow(entry)
            }
          }
          .padding(10)
        }
        .frame(maxHeight: 210)
        .background(previewCardBackground)
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
      }
    }
  }

  private func summaryText(for preview: BatchTrackerReplacePreview) -> String {
    if preview.matchedTrackerCount == 1 {
      return L10n.format(
        "Will update %lld tracker across %lld of %lld torrents",
        preview.matchedTrackerCount,
        preview.matchedTorrentCount,
        preview.totalSelectedTorrents
      )
    }
    return L10n.format(
      "Will update %lld trackers across %lld of %lld torrents",
      preview.matchedTrackerCount,
      preview.matchedTorrentCount,
      preview.totalSelectedTorrents
    )
  }

  private var previewCardBackground: some View {
    RoundedRectangle(cornerRadius: 8, style: .continuous)
      .fill(Color(nsColor: .controlBackgroundColor))
  }

  private func previewEntryRow(_ entry: BatchTrackerReplacePreview.Entry) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Text(entry.torrentName)
          .font(.caption.weight(.semibold))
          .lineLimit(1)
        Spacer()
        if entry.validationError == nil && entry.isSameRedactedPreview {
          Text("Redacted secret / passkey changed")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
        }
      }

      Text(entry.redactedOriginal)
        .font(.system(size: 10.5, design: .monospaced))
        .foregroundStyle(.secondary)
        .lineLimit(2)

      HStack(alignment: .top, spacing: 4) {
        Image(systemName: "arrow.turn.down.right")
          .font(.caption2)
          .foregroundStyle(entry.validationError != nil ? Color.red : Color.green)
        Text(entry.redactedUpdated)
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(entry.validationError != nil ? Color.red : Color.primary)
          .lineLimit(2)
      }

      if let validationError = entry.validationError {
        Text(validationError)
          .font(.caption2)
          .foregroundStyle(.red)
      }
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .fill(Color(nsColor: .textBackgroundColor))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .strokeBorder(
          entry.validationError != nil
            ? Color.red.opacity(0.35) : Color.primary.opacity(0.06),
          lineWidth: 0.75
        )
    )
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

  private func actionButtonsRow(
    preview: BatchTrackerReplacePreview,
    targets: [Torrent],
    inputs: PreviewInputs
  ) -> some View {
    HStack {
      Spacer()
      Button("Cancel", role: .cancel) {
        closeSheet()
      }
      .keyboardShortcut(.cancelAction)

      Button {
        Task { await submit(targets: targets, inputs: inputs) }
      } label: {
        if isSubmitting {
          ProgressView()
            .controlSize(.small)
            .frame(width: 110)
        } else {
          Text(applyButtonTitle(for: preview))
        }
      }
      .buttonStyle(.borderedProminent)
      .disabled(!preview.canApply || isSubmitting)
      .keyboardShortcut(.defaultAction)
    }
  }

  private func applyButtonTitle(for preview: BatchTrackerReplacePreview) -> String {
    guard preview.matchedTorrentCount > 0 else {
      return L10n.string("Apply Changes")
    }
    if preview.matchedTorrentCount == 1 {
      return L10n.string("Apply to 1 Torrent")
    }
    return L10n.format("Apply to %lld Torrents", preview.matchedTorrentCount)
  }

  private func submit(targets: [Torrent], inputs: PreviewInputs) async {
    errorMessage = nil
    isSubmitting = true
    defer { isSubmitting = false }

    let resolvedPreview: BatchTrackerReplacePreview
    if cachedPreviewInputs == inputs {
      resolvedPreview = cachedPreview
    } else {
      resolvedPreview = BatchTrackerReplacePlanner.preview(
        torrents: targets,
        find: inputs.findText,
        replace: inputs.replaceText,
        caseInsensitive: inputs.caseInsensitive
      )
      cachedPreview = resolvedPreview
      cachedPreviewInputs = inputs
    }

    let outcome = await appState.applyBatchTrackerReplacement(resolvedPreview)
    if outcome.failedTorrentCount == 0 && outcome.updatedTorrentCount > 0 {
      closeSheet()
    } else if let firstError = outcome.firstErrorMessage {
      errorMessage = SensitiveTextRedactor.redactSensitiveText(firstError)
    }
  }

  private func closeSheet() {
    appState.isBatchTrackerReplaceSheetPresented = false
    appState.batchTrackerReplaceTargetIDs = []
    dismiss()
  }
}
