import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

/// Mode for `HitAndRunTemplateSheet`.
enum HitAndRunTemplateSheetMode: Equatable {
  case importTemplate
  case exportTemplate
}

struct HitAndRunTemplateSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  let mode: HitAndRunTemplateSheetMode

  // Import state
  @State private var preview: HitAndRunTemplatePreview?
  @State private var selectedItemIDs: Set<String> = []
  @State private var acknowledgedReductionIDs: Set<String> = []
  @State private var importedFileName: String?

  // Export state
  @State private var exportName = ""
  @State private var exportSource = ""
  @State private var exportNotes = ""
  @State private var exportRevision = 1
  @State private var exportIncludeVerificationDate = false
  @State private var exportVerifiedDate = Date()
  @State private var exportSelectedHosts: Set<String> = []

  // Shared state
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      headerView

      switch mode {
      case .importTemplate:
        importBodyView
      case .exportTemplate:
        exportBodyView
      }

      if let errorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
          .padding(8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
      }

      footerButtons
    }
    .padding(20)
    .frame(width: 640)
    .onAppear {
      if mode == .exportTemplate {
        exportSelectedHosts = Set(appState.hitAndRunPolicy.trackerOverrides.map(\.trackerHost))
      }
    }
  }

  private var headerView: some View {
    HStack(spacing: 10) {
      Image(
        systemName: mode == .importTemplate
          ? "square.and.arrow.down.on.square"
          : "square.and.arrow.up.on.square"
      )
      .font(.title2)
      .foregroundStyle(.tint)
      VStack(alignment: .leading, spacing: 2) {
        Text(
          mode == .importTemplate
            ? L10n.string("Import H&R Rule Template")
            : L10n.string("Export Shareable H&R Template")
        )
        .font(.headline)
        Text(
          mode == .importTemplate
            ? L10n.string(
              "Inspect rules, conflicts, and protection changes locally. "
                + "Only checked hosts are applied."
            )
            : L10n.string(
              "Exports normalized hosts and rules only. "
                + "Server IDs, accounts, passkeys, paths, and private URLs are excluded."
            )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
    }
  }

  // MARK: - Import View

  @ViewBuilder
  private var importBodyView: some View {
    if let preview {
      VStack(alignment: .leading, spacing: 10) {
        templateMetadataCard(preview.document)

        if preview.hasUnverifiedOrStaleGuidance {
          Label(
            L10n.string(
              "Some guidance in this template is unverified, stale, or future-dated. "
                + "Confirm requirements directly with each tracker before applying."
            ),
            systemImage: "clock.badge.exclamationmark"
          )
          .font(.caption)
          .foregroundStyle(.orange)
          .padding(8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        if !preview.duplicateHostConflicts.isEmpty {
          Label(
            L10n.format(
              "Conflicting template entries target: %@. Select at most one rule per host.",
              preview.duplicateHostConflicts.joined(separator: ", ")
            ),
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.caption)
          .foregroundStyle(.red)
          .padding(8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        HStack {
          Text(L10n.string("Select hosts to apply:"))
            .font(.caption.weight(.semibold))
          Spacer()
          Button(L10n.string("Select Non-Reducing")) {
            let safeIDs = preview.items
              .filter {
                !$0.reducesProtection
                  && $0.actionKind != .unchanged
                  && $0.conflictingEntryIDs.isEmpty
              }
              .map(\.id)
            selectedItemIDs = Set(safeIDs)
            acknowledgedReductionIDs.removeAll()
            errorMessage = nil
          }
          .buttonStyle(.link)
          .font(.caption)

          Button(L10n.string("Clear Selection")) {
            selectedItemIDs.removeAll()
            acknowledgedReductionIDs.removeAll()
            errorMessage = nil
          }
          .buttonStyle(.link)
          .font(.caption)
        }

        ScrollView {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(preview.items) { item in
              previewItemRow(item)
            }
          }
          .padding(.vertical, 2)
        }
        .frame(minHeight: 200, maxHeight: 320)
      }
    } else {
      VStack(spacing: 12) {
        Image(systemName: "doc.text.magnifyingglass")
          .font(.system(size: 32))
          .foregroundStyle(.secondary)
        Text(L10n.string("Choose a local JSON H&R rule template file (schema v1)."))
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Button(L10n.string("Choose Template File…")) {
          openTemplateFile()
        }
        .buttonStyle(.borderedProminent)
      }
      .frame(maxWidth: .infinity, minHeight: 180)
      .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
  }

  private func templateMetadataCard(_ document: HitAndRunRuleTemplateDocument) -> some View {
    let freshness = document.freshness()
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(document.name)
          .font(.subheadline.weight(.semibold))
        if let importedFileName {
          Text("(\(importedFileName))")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Text(
          L10n.format(
            "Schema v%lld · Rev %lld",
            Int64(document.schemaVersion),
            Int64(document.ruleRevision)
          )
        )
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
      }
      HStack(spacing: 8) {
        Text(L10n.format("Source: %@", document.provenance.source))
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Text(freshness.badgeLabel)
          .font(.caption2.weight(.semibold))
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(
            (freshness.needsCaution ? Color.orange : Color.green).opacity(0.16),
            in: Capsule()
          )
          .foregroundStyle(freshness.needsCaution ? .orange : .green)
      }
      if let notes = document.provenance.notes, !notes.isEmpty {
        Text(notes)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(10)
    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
  }

  private func previewItemRow(_ item: HitAndRunTemplateChangeItem) -> some View {
    let isSelected = selectedItemIDs.contains(item.id)
    let isAcked = acknowledgedReductionIDs.contains(item.id)

    return VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .top, spacing: 8) {
        Toggle(
          "",
          isOn: Binding(
            get: { isSelected },
            set: { checked in
              if checked {
                selectedItemIDs.insert(item.id)
              } else {
                selectedItemIDs.remove(item.id)
                acknowledgedReductionIDs.remove(item.id)
              }
              errorMessage = nil
            }
          )
        )
        .labelsHidden()
        .toggleStyle(.checkbox)

        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            Text(item.trackerHost)
              .font(.system(size: 12, weight: .semibold, design: .monospaced))
            Text(item.actionKind.badgeLabel)
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Color.accentColor.opacity(0.12), in: Capsule())
            if item.freshness.needsCaution {
              Text(item.freshness.badgeLabel)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.orange.opacity(0.15), in: Capsule())
                .foregroundStyle(.orange)
            }
            if item.reducesProtection {
              Text(L10n.string("Reduces Protection"))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.red.opacity(0.15), in: Capsule())
                .foregroundStyle(.red)
            }
          }

          HStack(spacing: 8) {
            Text(
              L10n.format(
                "Current: %@",
                item.previousEffectiveRule?.summaryLabel ?? L10n.string("None")
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Image(systemName: "arrow.right")
              .font(.caption2)
              .foregroundStyle(.secondary)
            Text(L10n.format("Template: %@", item.newRule.summaryLabel))
              .font(.caption.weight(.medium))
          }

          if !item.affectedProfileNames.isEmpty {
            Text(
              L10n.format(
                "Affected profiles: %@",
                item.affectedProfileNames.joined(separator: ", ")
              )
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
          }

          if !item.overlappingHosts.isEmpty {
            Text(
              L10n.format(
                "Overlaps existing overrides: %@",
                item.overlappingHosts.joined(separator: ", ")
              )
            )
            .font(.caption2)
            .foregroundStyle(.orange)
          }

          if !item.conflictingEntryIDs.isEmpty {
            Text(
              L10n.format(
                "Conflicts with template entries: %@",
                item.conflictingEntryIDs.joined(separator: ", ")
              )
            )
            .font(.caption2)
            .foregroundStyle(.red)
          }

          if isSelected && item.reducesProtection {
            Toggle(
              L10n.string("I understand this weakens H&R protection for this host."),
              isOn: Binding(
                get: { isAcked },
                set: { checked in
                  if checked {
                    acknowledgedReductionIDs.insert(item.id)
                  } else {
                    acknowledgedReductionIDs.remove(item.id)
                  }
                  errorMessage = nil
                }
              )
            )
            .font(.caption)
            .foregroundStyle(.red)
          }
        }
        Spacer()
      }
    }
    .padding(8)
    .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
  }

  // MARK: - Export View

  private var exportBodyView: some View {
    VStack(alignment: .leading, spacing: 10) {
      Form {
        TextField(L10n.string("Template Name"), text: $exportName)
        TextField(L10n.string("Provenance Source"), text: $exportSource)
        TextField(L10n.string("Notes (optional)"), text: $exportNotes)
        Stepper(
          L10n.format("Rule Revision: %lld", Int64(exportRevision)),
          value: $exportRevision,
          in: 1...999
        )
        Toggle(
          L10n.string("Include Last Verification Date"),
          isOn: $exportIncludeVerificationDate
        )
        if exportIncludeVerificationDate {
          DatePicker(
            L10n.string("Last Verified"),
            selection: $exportVerifiedDate,
            displayedComponents: [.date]
          )
        }
      }
      .formStyle(.grouped)

      Text(L10n.string("Select tracker overrides to include:"))
        .font(.caption.weight(.semibold))

      if appState.hitAndRunPolicy.trackerOverrides.isEmpty {
        Text(L10n.string("No per-tracker H&R overrides configured yet."))
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(appState.hitAndRunPolicy.trackerOverrides) { item in
              Toggle(
                isOn: Binding(
                  get: { exportSelectedHosts.contains(item.trackerHost) },
                  set: { checked in
                    if checked {
                      exportSelectedHosts.insert(item.trackerHost)
                    } else {
                      exportSelectedHosts.remove(item.trackerHost)
                    }
                  }
                )
              ) {
                HStack {
                  Text(item.trackerHost)
                    .font(.system(size: 12, design: .monospaced))
                  Spacer()
                  Text(item.rule.summaryLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              .toggleStyle(.checkbox)
            }
          }
          .padding(4)
        }
        .frame(maxHeight: 160)
      }
    }
  }

  // MARK: - Footer

  private var footerButtons: some View {
    HStack {
      Button(L10n.string("Cancel")) {
        dismiss()
      }
      .keyboardShortcut(.cancelAction)

      Spacer()

      if mode == .importTemplate {
        if preview != nil {
          Button(L10n.string("Choose Another File…")) {
            openTemplateFile()
          }
          Button(L10n.string("Apply Selected")) {
            applySelectedChanges()
          }
          .buttonStyle(.borderedProminent)
          .disabled(selectedItemIDs.isEmpty)
        }
      } else {
        Button(L10n.string("Export JSON…")) {
          exportTemplateFile()
        }
        .buttonStyle(.borderedProminent)
        .disabled(exportSelectedHosts.isEmpty)
      }
    }
  }

  // MARK: - Actions

  private func openTemplateFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let maxBytes = HitAndRunRuleTemplateDocument.maxPayloadBytes
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      guard let data = try handle.read(upToCount: maxBytes + 1) else {
        throw HitAndRunTemplateError.malformedDocument("Could not read template file.")
      }
      if data.count > maxBytes {
        throw HitAndRunTemplateError.fileTooLarge(maxBytes: maxBytes)
      }
      let document = try HitAndRunRuleTemplateDocument.decodeStrict(from: data)
      preview = appState.previewHitAndRunTemplate(document)
      importedFileName = url.lastPathComponent
      selectedItemIDs.removeAll()
      acknowledgedReductionIDs.removeAll()
      errorMessage = nil
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      errorMessage = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      preview = nil
      selectedItemIDs.removeAll()
      acknowledgedReductionIDs.removeAll()
    }
  }

  private func applySelectedChanges() {
    guard let preview else { return }
    switch appState.applyHitAndRunTemplate(
      preview: preview,
      selectedItemIDs: selectedItemIDs,
      acknowledgedReductionIDs: acknowledgedReductionIDs
    ) {
    case .success:
      dismiss()
    case .failure(let error):
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      errorMessage = SensitiveTextRedactor.redactSensitiveText(rawDetail)
    }
  }

  private func exportTemplateFile() {
    do {
      let document = try appState.makeShareableHitAndRunTemplate(
        name: exportName,
        ruleRevision: exportRevision,
        source: exportSource,
        notes: exportNotes.isEmpty ? nil : exportNotes,
        lastVerifiedAt: exportIncludeVerificationDate ? exportVerifiedDate : nil,
        selectedHosts: exportSelectedHosts
      )
      let data = try document.encodeShareable()
      let panel = NSSavePanel()
      panel.allowedContentTypes = [.json]
      panel.nameFieldStringValue = "purept-hr-template.json"
      guard panel.runModal() == .OK, let url = panel.url else { return }
      try data.write(to: url, options: [.atomic])
      errorMessage = nil
      dismiss()
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      errorMessage = SensitiveTextRedactor.redactSensitiveText(rawDetail)
    }
  }
}
