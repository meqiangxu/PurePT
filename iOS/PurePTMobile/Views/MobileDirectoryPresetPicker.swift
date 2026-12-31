import PurePTCore
import SwiftUI

/// Reusable remote directory preset picker shared by `AddTorrentSheet` and Share Extension
/// (`#350`).
///
/// Always retains manual remote directory entry for Free users while exposing saved presets and
/// missing-preset warnings for Mobile Pro users.
struct MobileDirectoryPresetPicker: View {
  @Environment(\.colorScheme) private var colorScheme

  let model: MobileDirectoryPresetPickerModel
  @Binding var destinationText: String
  let maskedPlaceholder: String?
  let usesCategoryRouting: Bool
  let ruleRequestedPreset: String?
  let secrets: [String]
  let onSelectPath: (String) -> Void
  let onResetToDefault: () -> Void
  let onManagePresets: (() -> Void)?
  let onRequestPro: (() -> Void)?

  init(
    model: MobileDirectoryPresetPickerModel,
    destinationText: Binding<String>,
    maskedPlaceholder: String? = nil,
    usesCategoryRouting: Bool = false,
    ruleRequestedPreset: String? = nil,
    secrets: [String] = [],
    onSelectPath: @escaping (String) -> Void,
    onResetToDefault: @escaping () -> Void,
    onManagePresets: (() -> Void)? = nil,
    onRequestPro: (() -> Void)? = nil
  ) {
    self.model = model
    self._destinationText = destinationText
    self.maskedPlaceholder = maskedPlaceholder
    self.usesCategoryRouting = usesCategoryRouting
    self.ruleRequestedPreset = ruleRequestedPreset
    self.secrets = secrets
    self.onSelectPath = onSelectPath
    self.onResetToDefault = onResetToDefault
    self.onManagePresets = onManagePresets
    self.onRequestPro = onRequestPro
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      TextField(
        maskedPlaceholder
          ?? (usesCategoryRouting
            ? L10n.string("Server chooses directory by category")
            : L10n.string("Server default directory")),
        text: $destinationText
      )
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .font(.callout.monospaced())

      if maskedPlaceholder != nil {
        Button(L10n.string("Server default directory"), action: onResetToDefault)
          .font(.caption)
      }

      if let missingNotice = model.missingPresetNotice {
        Label(missingNotice, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(MobileTheme.warningForeground.color(for: colorScheme))
          .fixedSize(horizontal: false, vertical: true)
      }

      if model.hasProAccess {
        if !model.savedPresetOptions.isEmpty {
          VStack(alignment: .leading, spacing: 4) {
            Text(L10n.string("Saved Presets"))
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 8) {
                ForEach(model.savedPresetOptions) { option in
                  let isSelected = normalizedDestination == option.path
                  presetChip(option: option, isSelected: isSelected)
                }
              }
            }
          }
        }
      } else if let onRequestPro {
        Button(action: onRequestPro) {
          Label(
            L10n.string("Unlock Saved Directory Presets (Pro)"),
            systemImage: "folder.badge.gearshape"
          )
          .font(.caption)
        }
      }

      if !model.discoveredOptions.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          Text(L10n.string("Recent Server Directories"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
              ForEach(model.discoveredOptions.prefix(6)) { option in
                let isSelected = normalizedDestination == option.path
                presetChip(option: option, isSelected: isSelected)
              }
            }
          }
        }
      }

      if let onManagePresets, model.hasProAccess {
        Button(action: onManagePresets) {
          Label(L10n.string("Manage Presets"), systemImage: "slider.horizontal.3")
            .font(.caption)
        }
      }
    }
  }

  private var normalizedDestination: String? {
    DownloadDirectoryCatalog.normalizePath(destinationText)
  }

  private func presetChip(option: MobileDirectoryPresetOption, isSelected: Bool) -> some View {
    let label = MobileTorrentImporter.displayText(option.shortLabel, secrets: secrets)
    let fillColor =
      isSelected
      ? MobileTheme.activeFilterFill.color(for: colorScheme)
      : MobileTheme.inactiveFilterSurface.color(for: colorScheme)
    let textColor =
      isSelected
      ? MobileTheme.activeFilterForeground.color(for: colorScheme)
      : Color.primary
    return Button {
      onSelectPath(option.path)
    } label: {
      HStack(spacing: 4) {
        if option.source == .savedPreset {
          Image(systemName: "folder.fill")
            .font(.caption2)
            .accessibilityHidden(true)
        }
        Text(label)
          .font(.caption)
          .lineLimit(1)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(fillColor, in: Capsule())
      .foregroundStyle(textColor)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
  }
}
