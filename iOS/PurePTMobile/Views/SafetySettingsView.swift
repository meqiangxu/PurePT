import PurePTCore
import SwiftUI

/// Always-free Safety screen configuring PT Safe Mode, default H&R rules, and tracker overrides.
struct SafetySettingsView: View {
  @Environment(\.colorScheme) private var colorScheme

  let model: MobileShellModel

  @State private var editingOverride: OverrideEditorState?

  fileprivate struct OverrideEditorState: Identifiable {
    let id = UUID()
    var existingID: UUID?
    var hostText: String
    var isEnabled: Bool
    var hoursText: String
    var ratioText: String
    var conditionMode: HitAndRunRule.ConditionMode
  }

  private var ptSafeBinding: Binding<Bool> {
    Binding(
      get: { model.ptSafeModeEnabled },
      set: { model.setPTSafeModeEnabled($0) }
    )
  }

  private var hrEnabledBinding: Binding<Bool> {
    Binding(
      get: { model.hitAndRunPolicy.isEnabled },
      set: { newValue in
        var next = model.hitAndRunPolicy
        next.isEnabled = newValue
        model.updateHitAndRunPolicy(next)
      }
    )
  }

  private var privateOnlyBinding: Binding<Bool> {
    Binding(
      get: { model.hitAndRunPolicy.privateTorrentsOnly },
      set: { newValue in
        var next = model.hitAndRunPolicy
        next.privateTorrentsOnly = newValue
        model.updateHitAndRunPolicy(next)
      }
    )
  }

  private var confirmPauseBinding: Binding<Bool> {
    Binding(
      get: { model.hitAndRunPolicy.confirmBeforePausingProtected },
      set: { newValue in
        var next = model.hitAndRunPolicy
        next.confirmBeforePausingProtected = newValue
        model.updateHitAndRunPolicy(next)
      }
    )
  }

  var body: some View {
    List {
      Section {
        Toggle(isOn: ptSafeBinding) {
          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.string("PT Safe Mode (Recommended)"))
            Text(
              L10n.string(
                "Blocks active transfers unless DHT, PEX, and LPD are verified disabled."
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
        }

        if let active = model.savedServer {
          HStack(spacing: 6) {
            Image(systemName: "server.rack")
              .font(.caption)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text(active.profile.redactedDisplayName)
              .font(.caption.weight(.medium))
            Text(active.profile.engine.shortBadge)
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Color.secondary.opacity(0.15), in: Capsule())
            Spacer()
            Text(active.redactedEndpoint)
              .font(.caption2.monospaced())
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }

        PTSafeModeStatusCard(
          assessment: model.ptSafeAssessment,
          isChecking: model.isCheckingPTSafeMode,
          isEnforcing: model.isEnforcingPTSafeMode,
          onRecheck: {
            Task {
              await model.refreshPTSafeMode(enforceIfPolicyEnabled: model.ptSafeModeEnabled)
            }
          },
          onEnforce: {
            Task {
              await model.enforcePTSafeModeNow()
            }
          }
        )
      } header: {
        Text(L10n.string("PT Safe Mode"))
      } footer: {
        Text(
          L10n.string(
            "PT safety checks, H&R protection, and passkey redaction are always free."
          )
        )
      }

      Section {
        Toggle(L10n.string("H&R Seeding Guardrails (Recommended)"), isOn: hrEnabledBinding)

        if model.hitAndRunPolicy.isEnabled {
          Menu {
            ForEach(HitAndRunPreset.builtInPresets) { preset in
              Button {
                model.applyHitAndRunPreset(preset)
              } label: {
                if preset.matches(model.hitAndRunPolicy.defaultRule) {
                  Label(preset.title, systemImage: "checkmark")
                } else {
                  Text(preset.title)
                }
              }
            }
          } label: {
            LabeledContent(
              L10n.string("Default Rule"),
              value: model.hitAndRunPolicy.defaultRule.summaryLabel
            )
          }

          Toggle(L10n.string("Private torrents only"), isOn: privateOnlyBinding)
          Toggle(L10n.string("Confirm before pausing protected tasks"), isOn: confirmPauseBinding)
        }
      } header: {
        Text(L10n.string("Hit & Run Protection"))
      }

      if model.hitAndRunPolicy.isEnabled {
        Section {
          if model.hitAndRunPolicy.trackerOverrides.isEmpty {
            Text(L10n.string("No per-tracker rules configured."))
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            ForEach(model.hitAndRunPolicy.trackerOverrides) { override in
              Button {
                editingOverride = OverrideEditorState(
                  existingID: override.id,
                  hostText: override.trackerHost,
                  isEnabled: override.rule.isEnabled,
                  hoursText: override.rule.minimumSeedHours.map {
                    TrackerOverrideInputParser.formatHours($0)
                  } ?? "",
                  ratioText: override.rule.targetRatio.map {
                    TrackerOverrideInputParser.formatRatio($0)
                  } ?? "",
                  conditionMode: override.rule.conditionMode
                )
              } label: {
                HStack {
                  VStack(alignment: .leading, spacing: 2) {
                    Text(override.trackerHost)
                      .font(.subheadline.weight(.medium))
                      .foregroundStyle(.primary)
                      .fixedSize(horizontal: false, vertical: true)
                    Text(override.rule.summaryLabel)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .fixedSize(horizontal: false, vertical: true)
                  }
                  Spacer()
                  Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                }
              }
              .swipeActions(edge: .trailing) {
                Button(role: .destructive) {
                  model.removeHitAndRunOverride(id: override.id)
                } label: {
                  Label(L10n.string("Delete"), systemImage: "trash")
                }
              }
            }
          }

          Button {
            editingOverride = OverrideEditorState(
              existingID: nil,
              hostText: "",
              isEnabled: true,
              hoursText: "120",
              ratioText: TrackerOverrideInputParser.formatRatio(1),
              conditionMode: .either
            )
          } label: {
            Label(L10n.string("Add Tracker Rule"), systemImage: "plus.circle")
          }
        } header: {
          Text(L10n.string("Per-Tracker H&R Rules"))
        } footer: {
          Text(
            L10n.string(
              "Stored locally on this device. Pasted announce URLs are automatically stripped to "
                + "their hostname so passkeys are never saved."
            )
          )
        }
      }
    }
    .navigationTitle(L10n.string("Safety"))
    .sheet(item: $editingOverride) { state in
      TrackerOverrideEditorSheet(
        initialState: state,
        onSave: { existingID, hostText, rule in
          model.upsertHitAndRunOverride(
            trackerHost: hostText,
            rule: rule,
            existingID: existingID
          )
        }
      )
    }
  }
}

/// Locale-aware decimal parser and validator for per-tracker H&R override inputs.
enum TrackerOverrideInputParser {
  static func parsePositiveDecimal(_ text: String, locale: Locale = .current) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let separator = locale.decimalSeparator ?? "."
    var normalized = trimmed
    if separator != "." {
      normalized = normalized.replacingOccurrences(of: separator, with: ".")
    }
    guard let value = Double(normalized), value.isFinite, value > 0 else {
      return nil
    }
    return value
  }

  static func formatHours(_ hours: Double, locale: Locale = .current) -> String {
    let clamped = min(max(hours, 0), HitAndRunRule.maxSeedHours)
    let raw: String
    if clamped.rounded() == clamped {
      raw = String(format: "%.0f", clamped)
    } else {
      raw = String(format: "%g", clamped)
    }
    let separator = locale.decimalSeparator ?? "."
    return separator == "." ? raw : raw.replacingOccurrences(of: ".", with: separator)
  }

  static func formatRatio(_ ratio: Double, locale: Locale = .current) -> String {
    let clamped = min(max(ratio, 0), HitAndRunRule.maxTargetRatio)
    let raw: String
    if abs((clamped * 100).rounded() - (clamped * 100)) < 0.0001 {
      raw = String(format: "%.2f", clamped)
    } else {
      raw = String(format: "%g", clamped)
    }
    let separator = locale.decimalSeparator ?? "."
    return separator == "." ? raw : raw.replacingOccurrences(of: ".", with: separator)
  }

  static func resolveRule(
    isEnabled: Bool,
    hoursText: String,
    ratioText: String,
    conditionMode: HitAndRunRule.ConditionMode,
    locale: Locale = .current
  ) -> (rule: HitAndRunRule?, errorMessage: String?) {
    guard isEnabled else {
      return (
        HitAndRunRule(
          isEnabled: false,
          minimumSeedHours: nil,
          targetRatio: nil,
          conditionMode: conditionMode
        ),
        nil
      )
    }

    let trimmedHours = hoursText.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedRatio = ratioText.trimmingCharacters(in: .whitespacesAndNewlines)

    var cleanHours: Double?
    if !trimmedHours.isEmpty {
      guard let parsed = parsePositiveDecimal(trimmedHours, locale: locale),
        let sanitized = HitAndRunRule.sanitizeHours(parsed)
      else {
        return (
          nil,
          L10n.string("Enter a positive number of hours or leave it blank.")
        )
      }
      cleanHours = sanitized
    }

    var cleanRatio: Double?
    if !trimmedRatio.isEmpty {
      guard let parsed = parsePositiveDecimal(trimmedRatio, locale: locale),
        let sanitized = HitAndRunRule.sanitizeRatio(parsed)
      else {
        return (
          nil,
          L10n.string("Enter a positive target ratio or leave it blank.")
        )
      }
      cleanRatio = sanitized
    }

    guard cleanHours != nil || cleanRatio != nil else {
      return (
        nil,
        L10n.string("Specify minimum hours, target ratio, or both.")
      )
    }

    return (
      HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: cleanHours,
        targetRatio: cleanRatio,
        conditionMode: conditionMode
      ),
      nil
    )
  }
}

private struct TrackerOverrideEditorSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var colorScheme

  @State private var hostText: String
  @State private var isEnabled: Bool
  @State private var hoursText: String
  @State private var ratioText: String
  @State private var conditionMode: HitAndRunRule.ConditionMode

  private let existingID: UUID?
  private let onSave: (UUID?, String, HitAndRunRule) -> Bool

  init(
    initialState: SafetySettingsView.OverrideEditorState,
    onSave: @escaping (UUID?, String, HitAndRunRule) -> Bool
  ) {
    self.existingID = initialState.existingID
    self.onSave = onSave
    _hostText = State(initialValue: initialState.hostText)
    _isEnabled = State(initialValue: initialState.isEnabled)
    _hoursText = State(initialValue: initialState.hoursText)
    _ratioText = State(initialValue: initialState.ratioText)
    _conditionMode = State(initialValue: initialState.conditionMode)
  }

  private var normalizedHost: String {
    TrackerHitAndRunOverride.normalizeHost(hostText)
  }

  private var ruleResolution: (rule: HitAndRunRule?, errorMessage: String?) {
    TrackerOverrideInputParser.resolveRule(
      isEnabled: isEnabled,
      hoursText: hoursText,
      ratioText: ratioText,
      // Match the draft formatters and decimal keyboard even with an app language override.
      conditionMode: conditionMode,
      locale: .current
    )
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField(L10n.string("tracker.example.org"), text: $hostText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          if !normalizedHost.isEmpty && normalizedHost != hostText.lowercased() {
            Text(L10n.format("Normalized host: %@", normalizedHost))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        } header: {
          Text(L10n.string("Tracker Host"))
        }

        Section {
          Toggle(L10n.string("Enforce H&R rule"), isOn: $isEnabled)
          if isEnabled {
            TextField(L10n.string("Minimum hours (optional)"), text: $hoursText)
              .keyboardType(.decimalPad)
            TextField(L10n.string("Target ratio (optional)"), text: $ratioText)
              .keyboardType(.decimalPad)
            Picker(L10n.string("Condition"), selection: $conditionMode) {
              ForEach(HitAndRunRule.ConditionMode.allCases) { mode in
                Text(mode.shortLabel).tag(mode)
              }
            }
            if let errorMessage = ruleResolution.errorMessage {
              Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(MobileTheme.dangerForeground.color(for: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        } header: {
          Text(L10n.string("Rule"))
        }
      }
      .navigationTitle(
        existingID == nil ? L10n.string("Add Tracker Rule") : L10n.string("Edit Tracker Rule")
      )
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.string("Cancel")) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.string("Save")) {
            if let rule = ruleResolution.rule, onSave(existingID, hostText, rule) {
              dismiss()
            }
          }
          .disabled(normalizedHost.isEmpty || ruleResolution.rule == nil)
        }
      }
    }
  }
}
