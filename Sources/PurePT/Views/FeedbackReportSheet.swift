import PurePTCore
import SwiftUI

struct FeedbackReportSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  let initialKind: FeedbackReportKind

  @State private var selectedKind: FeedbackReportKind
  @State private var includeDiagnosticsInFeatureRequest: Bool = false
  @State private var didCopyDiagnostics: Bool = false
  @State private var errorMessage: String?

  init(initialKind: FeedbackReportKind = .bugReport) {
    self.initialKind = initialKind
    _selectedKind = State(initialValue: initialKind)
  }

  var body: some View {
    let diagnostics = appState.buildSanitizedDiagnostics()

    VStack(alignment: .leading, spacing: 14) {
      headerView

      Picker("Report Type", selection: $selectedKind) {
        ForEach(FeedbackReportKind.allCases) { kind in
          Label(kind.title, systemImage: kind.symbolName).tag(kind)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .accessibilityLabel(L10n.string("Report Type"))

      privacyBanner

      if selectedKind == .featureRequest {
        Toggle(
          "Include sanitized environment summary in GitHub issue",
          isOn: $includeDiagnosticsInFeatureRequest
        )
        .font(.callout)
      }

      diagnosticsPreviewBox(diagnostics: diagnostics)

      if let errorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack(spacing: 10) {
        Button {
          if appState.copySanitizedDiagnostics() {
            didCopyDiagnostics = true
            errorMessage = nil
          } else {
            didCopyDiagnostics = false
            errorMessage = L10n.string("Could not copy diagnostics to the clipboard.")
          }
        } label: {
          Label(
            didCopyDiagnostics
              ? L10n.string("Copied")
              : L10n.string("Copy Diagnostics"),
            systemImage: didCopyDiagnostics ? "checkmark" : "doc.on.doc"
          )
        }
        .buttonStyle(.bordered)

        Spacer()

        Button("Cancel") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button {
          let opened = appState.openFeedbackIssueInBrowser(
            kind: selectedKind,
            includeDiagnosticsInFeatureRequest: includeDiagnosticsInFeatureRequest
          )
          if opened {
            errorMessage = nil
            dismiss()
          } else {
            errorMessage = L10n.string(
              "Could not open GitHub in your browser. You can copy diagnostics instead."
            )
          }
        } label: {
          Label("Open GitHub Issue...", systemImage: "arrow.up.right.square")
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 540)
    .onChange(of: initialKind) { _, newKind in
      selectedKind = newKind
      didCopyDiagnostics = false
      errorMessage = nil
    }
    .onChange(of: selectedKind) { _, _ in
      errorMessage = nil
    }
  }

  private var headerView: some View {
    HStack(spacing: 12) {
      Image(systemName: selectedKind.symbolName)
        .font(.system(size: 24))
        .foregroundStyle(selectedKind == .bugReport ? Color.orange : Color.accentColor)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 2) {
        Text("Feedback & Diagnostics")
          .font(.headline)
        Text("Review the sanitized environment summary before opening GitHub.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer()
    }
  }

  private var privacyBanner: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "checkmark.shield.fill")
        .foregroundStyle(.green)
        .font(.system(size: 14))
        .padding(.top, 1)
        .accessibilityHidden(true)

      Text(
        L10n.string(
          "PT-Safe Privacy Guarantee: Server hosts, IPs, credentials, local paths, "
            + "torrent names, and tracker URLs are never included."
        )
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(Color.green.opacity(0.25), lineWidth: 1)
    )
  }

  private func diagnosticsPreviewBox(diagnostics: SanitizedDiagnostics) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Sanitized Diagnostics Preview")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        if selectedKind == .featureRequest && !includeDiagnosticsInFeatureRequest {
          Text("Not attached to URL")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      ScrollView {
        Text(diagnostics.formattedSummary)
          .font(.system(size: 11.5, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
      }
      .frame(height: 155)
      .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
      .overlay(
        RoundedRectangle(cornerRadius: 8)
          .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
      )
      .opacity(selectedKind == .featureRequest && !includeDiagnosticsInFeatureRequest ? 0.65 : 1)
    }
  }
}
