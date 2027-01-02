import PurePTCore
import SwiftUI

struct HitAndRunForecastSheet: View {
  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss

  @State private var selectedBucket: HitAndRunForecastBucket?

  private func makeSnapshot(now: Date) -> HitAndRunForecastSnapshot {
    // Depend on policy, tracker profiles, torrents, fleet snapshots, and reclaim revision.
    _ = appState.hitAndRunPolicy
    _ = appState.trackerProfiles
    _ = appState.torrents
    _ = appState.connectionState
    _ = appState.selectedProfile.name
    _ = appState.cachedReclaimReportRevision
    _ = appState.backgroundFleetSnapshots
    return appState.buildHitAndRunForecastSnapshot(now: now)
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 60)) { context in
      let current = makeSnapshot(now: context.date)
      VStack(spacing: 0) {
        headerBar(snapshot: current)
        Divider()

        if !current.isPolicyEnabled {
          disabledProtectionState
        } else {
          VStack(alignment: .leading, spacing: 14) {
            disclaimerBanner
            byteSummaryStrip(snapshot: current)
            bucketCardsRow(snapshot: current)
          }
          .padding(.horizontal, 20)
          .padding(.top, 14)
          .padding(.bottom, 12)

          Divider()

          forecastTaskList(snapshot: current)
        }

        Divider()
        footerBar(snapshot: current)
      }
      .frame(width: 780, height: 600)
      .background(Color(nsColor: .windowBackgroundColor))
    }
  }

  private func headerBar(snapshot: HitAndRunForecastSnapshot) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "calendar.badge.clock")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(Color.accentColor)

      VStack(alignment: .leading, spacing: 2) {
        Text("H&R Milestone Forecast")
          .font(.headline)
        Text(
          L10n.format(
            "Local clock: %@ · %lld pending tasks",
            snapshot.timeZoneIdentifier,
            snapshot.totalCount
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      Spacer()

      Button("Done") {
        dismiss()
      }
      .keyboardShortcut(.cancelAction)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }

  private var disclaimerBanner: some View {
    HStack(spacing: 8) {
      Image(systemName: "info.circle.fill")
        .foregroundStyle(.orange)
      Text(
        "Local estimates only. Projections are not site-confirmed credit or permission to delete."
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      Spacer()
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(Color.orange.opacity(0.10))
    )
  }

  private func byteSummaryStrip(snapshot: HitAndRunForecastSnapshot) -> some View {
    HStack(spacing: 12) {
      summaryMetricCard(
        title: L10n.string("Logical Bytes"),
        value: Formatters.bytes(snapshot.totalLogicalBytes),
        subtitle: L10n.string("Total payload reaching local rules")
      )

      summaryMetricCard(
        title: L10n.string("Reclaimable Bytes"),
        value: snapshot.hasAnyReclaimableEstimate
          ? Formatters.bytes(snapshot.totalKnownReclaimableBytes)
          : L10n.string("Not verified"),
        subtitle: snapshot.unverifiedReclaimableCount > 0
          ? L10n.format("%lld unverified", snapshot.unverifiedReclaimableCount)
          : L10n.string("From latest reclaim safety scan")
      )
    }
  }

  private func summaryMetricCard(title: String, value: String, subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 16, weight: .semibold).monospacedDigit())
      Text(subtitle)
        .font(.caption2)
        .foregroundStyle(.tertiary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(Color.secondary.opacity(0.08))
    )
  }

  private func bucketCardsRow(snapshot: HitAndRunForecastSnapshot) -> some View {
    HStack(spacing: 10) {
      ForEach(snapshot.groups) { group in
        let isSelected = selectedBucket == group.bucket
        VStack(alignment: .leading, spacing: 6) {
          Button {
            selectedBucket = isSelected ? nil : group.bucket
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Image(systemName: group.bucket.symbolName)
                  .foregroundStyle(bucketColor(group.bucket))
                Text(group.bucket.localizedTitle)
                  .font(.caption.weight(.semibold))
                Spacer()
                Text("\(group.items.count)")
                  .font(.system(size: 14, weight: .bold).monospacedDigit())
              }
              Text(L10n.format("Logical: %@", Formatters.bytes(group.totalLogicalBytes)))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
              Text(reclaimableGroupLabel(group))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)

          Button {
            appState.applyHitAndRunForecastFilter(for: group.bucket, snapshot: snapshot)
          } label: {
            Text("View Tasks")
              .font(.caption2.weight(.medium))
          }
          .buttonStyle(.link)
          .disabled(!group.items.contains { $0.serverID == appState.selectedProfile.id })
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 9)
            .fill(
              isSelected ? bucketColor(group.bucket).opacity(0.14) : Color.secondary.opacity(0.07))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 9)
            .stroke(
              isSelected ? bucketColor(group.bucket).opacity(0.6) : Color.clear,
              lineWidth: 1.5
            )
        )
      }
    }
  }

  private func forecastTaskList(snapshot: HitAndRunForecastSnapshot) -> some View {
    let visibleGroups = snapshot.groups.filter { group in
      if let selectedBucket {
        return group.bucket == selectedBucket
      }
      return !group.items.isEmpty
    }

    return Group {
      if snapshot.totalCount == 0 {
        VStack(spacing: 8) {
          Image(systemName: "checkmark.shield")
            .font(.system(size: 32))
            .foregroundStyle(.secondary)
          Text("No pending H&R milestones")
            .font(.headline)
          Text("All tracked torrents are currently satisfied or exempt from local H&R rules.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if visibleGroups.isEmpty || visibleGroups.allSatisfy({ $0.items.isEmpty }) {
        VStack(spacing: 8) {
          Image(systemName: "calendar")
            .font(.system(size: 30))
            .foregroundStyle(.secondary)
          Text("No tasks in this bucket")
            .font(.headline)
          Button("Show All Buckets") {
            selectedBucket = nil
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(visibleGroups) { group in
              VStack(alignment: .leading, spacing: 8) {
                HStack {
                  Image(systemName: group.bucket.symbolName)
                    .foregroundStyle(bucketColor(group.bucket))
                  Text(group.bucket.localizedTitle)
                    .font(.subheadline.weight(.semibold))
                  Text("(\(group.items.count))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                  Spacer()
                  Button("View Tasks") {
                    appState.applyHitAndRunForecastFilter(for: group.bucket, snapshot: snapshot)
                  }
                  .buttonStyle(.link)
                  .font(.caption)
                  .disabled(!group.items.contains { $0.serverID == appState.selectedProfile.id })
                }

                ForEach(group.items) { item in
                  forecastItemRow(item)
                }
              }
            }
          }
          .padding(20)
        }
      }
    }
  }

  private func forecastItemRow(_ item: HitAndRunForecastItem) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(item.torrentName)
          .font(.callout.weight(.medium))
          .lineLimit(1)
        Spacer()
        if let projected = item.projectedDate {
          Text(projected.formatted(date: .abbreviated, time: .shortened))
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(bucketColor(item.bucket))
        } else {
          Text("Uncertain")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.orange)
        }
      }

      HStack(spacing: 12) {
        Label(item.serverName, systemImage: "server.rack")
          .font(.caption)
          .foregroundStyle(.secondary)
        if let siteHost = item.siteHost, !siteHost.isEmpty {
          Label(siteHost, systemImage: "globe")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Text("\(item.ruleSourceLabel) (\(item.matchedRuleSummary))")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        Text(observationLabel(for: item))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(item.isTelemetryStale ? .orange : .secondary)
      }

      HStack(spacing: 14) {
        Label(item.remainingSeedTimeText, systemImage: "clock")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)

        HStack(spacing: 6) {
          Text(item.ratioProgressText)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
          if let ratioProgress = item.ratioProgress {
            ProgressView(value: ratioProgress)
              .frame(width: 60)
          }
        }

        Spacer()

        Text(L10n.format("Logical: %@", Formatters.bytes(item.logicalBytes)))
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.secondary)

        if let reclaimable = item.reclaimableBytes {
          Text(L10n.format("Reclaim: %@", Formatters.bytes(reclaimable)))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        } else {
          Text("Reclaim: Unverified")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
      }

      if !item.uncertaintyReasons.isEmpty {
        HStack(spacing: 6) {
          ForEach(item.uncertaintyReasons, id: \.self) { reason in
            Text(reason.localizedTitle)
              .font(.caption2.weight(.medium))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Capsule().fill(Color.orange.opacity(0.14)))
              .foregroundStyle(.orange)
          }
        }
      }
    }
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(Color.secondary.opacity(0.06))
    )
  }

  private var disabledProtectionState: some View {
    VStack(spacing: 10) {
      Image(systemName: "shield.slash")
        .font(.system(size: 36))
        .foregroundStyle(.orange)
      Text("H&R protection is disabled")
        .font(.headline)
      Text("Enable H&R protection in Settings to forecast local seeding milestones.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(24)
  }

  private func footerBar(snapshot: HitAndRunForecastSnapshot) -> some View {
    HStack {
      if selectedBucket != nil {
        Button("Show All Buckets") {
          selectedBucket = nil
        }
        .buttonStyle(.link)
      }
      Spacer()
      Text(
        L10n.format(
          "Updated %@",
          snapshot.generatedAt.formatted(date: .omitted, time: .shortened)
        )
      )
      .font(.caption2.monospacedDigit())
      .foregroundStyle(.tertiary)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 10)
  }

  private func reclaimableGroupLabel(_ group: HitAndRunForecastGroup) -> String {
    guard group.hasAnyReclaimableEstimate else {
      return L10n.string("Reclaim: Unverified")
    }
    return L10n.format("Reclaim: %@", Formatters.bytes(group.knownReclaimableBytes))
  }

  private func observationLabel(for item: HitAndRunForecastItem) -> String {
    guard let observedAt = item.observedAt else {
      return L10n.string("Observed: Unknown")
    }
    let formatted = observedAt.formatted(date: .omitted, time: .shortened)
    if item.isTelemetryStale {
      return L10n.format("Observed: %@ (stale)", formatted)
    }
    return L10n.format("Observed: %@", formatted)
  }

  private func bucketColor(_ bucket: HitAndRunForecastBucket) -> Color {
    switch bucket {
    case .today: return .green
    case .tomorrow: return .blue
    case .nextSevenDays: return .indigo
    case .unknown: return .orange
    }
  }
}
