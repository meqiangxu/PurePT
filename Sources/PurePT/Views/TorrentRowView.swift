import PurePTCore
import SwiftUI

/// Pure presentation helpers for torrent card rows and passkey-safe error banners.
enum TorrentRowPresentation: Sendable {
  fileprivate struct ErrorCacheKey: Hashable, Sendable {
    let error: Int
    let errorString: String
    let locale: String
  }

  final class ErrorPresentationCache: @unchecked Sendable {
    private static let maxEntries = 512
    private let lock = NSLock()
    private var bannerCache: [ErrorCacheKey: String] = [:]
    private var diagnosisCache: [ErrorCacheKey: TrackerErrorDiagnosis?] = [:]

    init() {}

    fileprivate func bannerText(for key: ErrorCacheKey, compute: () -> String) -> String {
      lock.lock()
      if let cached = bannerCache[key] {
        lock.unlock()
        return cached
      }
      lock.unlock()

      let computed = compute()
      lock.lock()
      if bannerCache.count >= Self.maxEntries {
        bannerCache.removeAll(keepingCapacity: true)
      }
      bannerCache[key] = computed
      lock.unlock()
      return computed
    }

    fileprivate func diagnosis(
      for key: ErrorCacheKey,
      compute: () -> TrackerErrorDiagnosis?
    ) -> TrackerErrorDiagnosis? {
      lock.lock()
      if let cached = diagnosisCache[key] {
        lock.unlock()
        return cached
      }
      lock.unlock()

      let computed = compute()
      lock.lock()
      if diagnosisCache.count >= Self.maxEntries {
        diagnosisCache.removeAll(keepingCapacity: true)
      }
      diagnosisCache[key] = computed
      lock.unlock()
      return computed
    }

    var bannerCount: Int {
      lock.lock()
      defer { lock.unlock() }
      return bannerCache.count
    }

    var diagnosisCount: Int {
      lock.lock()
      defer { lock.unlock() }
      return diagnosisCache.count
    }
  }

  private static let sharedCache = ErrorPresentationCache()

  static func errorBannerText(for torrent: Torrent) -> String? {
    errorBannerText(for: torrent, cache: sharedCache)
  }

  static func errorBannerText(
    for torrent: Torrent,
    cache: ErrorPresentationCache
  ) -> String? {
    guard torrent.hasError, let message = torrent.displayErrorMessage else {
      return nil
    }
    let key = ErrorCacheKey(
      error: torrent.error,
      errorString: message,
      locale: L10n.currentLocale
    )
    return cache.bannerText(for: key) {
      let sanitized = SensitiveTextRedactor.redactSensitiveText(message)
      return "\(torrent.errorCategoryLabel): \(sanitized)"
    }
  }

  static func errorDiagnosis(
    for torrent: Torrent,
    dictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale
  ) -> TrackerErrorDiagnosis? {
    errorDiagnosis(
      for: torrent,
      dictionary: dictionary,
      locale: locale,
      cache: sharedCache
    )
  }

  static func errorDiagnosis(
    for torrent: Torrent,
    dictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale,
    cache: ErrorPresentationCache
  ) -> TrackerErrorDiagnosis? {
    guard torrent.hasError, let message = torrent.displayErrorMessage else {
      return nil
    }
    guard dictionary === TrackerErrorDictionary.shared else {
      return dictionary.diagnose(rawError: message, locale: locale)
    }
    let key = ErrorCacheKey(
      error: torrent.error,
      errorString: message,
      locale: locale
    )
    return cache.diagnosis(for: key) {
      dictionary.diagnose(rawError: message, locale: locale)
    }
  }
}

struct CapsuleProgressFillShape: Shape {
  let progress: Double
  let minVisibleWidth: CGFloat

  init(progress: Double, minVisibleWidth: CGFloat = 4) {
    self.progress = progress
    self.minVisibleWidth = minVisibleWidth
  }

  func path(in rect: CGRect) -> Path {
    let clamped = min(max(progress, 0), 1)
    guard clamped > 0, rect.width > 0, rect.height > 0 else {
      return Path()
    }
    let targetWidth = min(rect.width, max(minVisibleWidth, rect.width * clamped))
    let fillRect = CGRect(x: rect.minX, y: rect.minY, width: targetWidth, height: rect.height)
    let radius = min(fillRect.width, fillRect.height) * 0.5
    return Path(roundedRect: fillRect, cornerRadius: radius)
  }
}

struct TorrentRowView: View, Equatable {
  @Environment(\.colorScheme) private var colorScheme

  let torrent: Torrent
  let hitAndRunEvaluation: HitAndRunEvaluation
  let isSelected: Bool
  var isContextMenuTargeted: Bool = false
  var density: CardDensity = .comfortable
  var activeSidebarFilter: SidebarFilter = .status(.all)
  let onToggleStartPause: () -> Void
  let onReannounce: () -> Void
  var onFilterTracker: ((String) -> Void)? = nil
  var onFilterLabel: ((String) -> Void)? = nil
  var onSelect: (() -> Void)? = nil

  nonisolated static func == (lhs: TorrentRowView, rhs: TorrentRowView) -> Bool {
    lhs.torrent == rhs.torrent
      && lhs.hitAndRunEvaluation == rhs.hitAndRunEvaluation
      && lhs.isSelected == rhs.isSelected
      && lhs.isContextMenuTargeted == rhs.isContextMenuTargeted
      && lhs.density == rhs.density
      && lhs.activeSidebarFilter == rhs.activeSidebarFilter
  }

  @State private var isHovered = false

  private var isCompact: Bool {
    density == .compact
  }

  var body: some View {
    VStack(alignment: .leading, spacing: isCompact ? 4 : 7) {
      // Top line: status icon, title, ratio pill, quick action
      HStack(alignment: .center, spacing: isCompact ? 6 : 8) {
        Image(
          systemName: torrent.hasError ? "exclamationmark.circle.fill" : torrent.status.symbolName
        )
        .font(.system(size: isCompact ? 12.5 : 14, weight: .semibold))
        .foregroundStyle(accentTint)

        Text(torrent.name)
          .font(.system(size: isCompact ? 12.5 : 13.5, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(torrent.name)

        if torrent.isPrivate {
          Image(systemName: "lock.fill")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .help("Private Torrent")
            .accessibilityLabel(L10n.string("Private Torrent"))
        }

        if torrent.bandwidthPriority != .normal {
          let isHigh = torrent.bandwidthPriority == .high
          let priorityTooltip = L10n.format(
            "Bandwidth Priority: %@",
            torrent.bandwidthPriority.label
          )
          Image(systemName: isHigh ? "chevron.up.circle.fill" : "chevron.down.circle.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isHigh ? Color.orange : Color.secondary)
            .help(priorityTooltip)
            .accessibilityLabel(priorityTooltip)
        }

        if torrent.hasCustomSpeedLimit {
          Image(systemName: "speedometer")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.teal)
            .help(customSpeedLimitTooltip)
            .accessibilityLabel(customSpeedLimitTooltip)
        }

        Spacer(minLength: 8)

        if hitAndRunEvaluation.isProtected {
          hitAndRunPill
        }

        ratioPill

        Button(action: onToggleStartPause) {
          Image(systemName: torrent.status.isPaused ? "play.fill" : "pause.fill")
            .font(.system(size: isCompact ? 9.5 : 10.5, weight: .semibold))
            .frame(width: isCompact ? 19 : 22, height: isCompact ? 19 : 22)
            .background(
              Circle()
                .fill(Color.primary.opacity(isHovered ? 0.1 : 0.05))
            )
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(
          torrent.status.isPaused ? L10n.string("Resume Torrent") : L10n.string("Pause Torrent")
        )
        .accessibilityLabel(
          AccessibilityFormatter.torrentPauseResumeLabel(
            isPaused: torrent.status.isPaused,
            torrentName: torrent.name
          )
        )
      }

      // Progress bar
      ZStack(alignment: .leading) {
        Capsule()
          .fill(ThemePalette.subtleTrackFill(for: colorScheme))

        CapsuleProgressFillShape(progress: torrent.displayedProgress, minVisibleWidth: 4)
          .fill(progressGradient)
      }
      .frame(height: isCompact ? 3.0 : 4.5)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(L10n.string("Progress"))
      .accessibilityValue(
        AccessibilityFormatter.progressValue(percentDone: torrent.displayedProgress))

      // Bottom metrics line
      HStack(spacing: isCompact ? 9 : 12) {
        sizeAndStatusText

        if torrent.rateDownload > 0 || torrent.status == .download {
          HStack(spacing: 2.5) {
            Image(systemName: "arrow.down")
              .font(.system(size: isCompact ? 8.5 : 9.5, weight: .bold))
            Text(Formatters.compactSpeed(torrent.rateDownload))
          }
          .font(.system(size: isCompact ? 10.5 : 11.5, weight: .medium).monospacedDigit())
          .foregroundStyle(torrent.rateDownload > 0 ? Color.blue : Color.secondary)
        }

        if torrent.rateUpload > 0 || torrent.status == .seed {
          HStack(spacing: 2.5) {
            Image(systemName: "arrow.up")
              .font(.system(size: isCompact ? 8.5 : 9.5, weight: .bold))
            Text(Formatters.compactSpeed(torrent.rateUpload))
          }
          .font(.system(size: isCompact ? 10.5 : 11.5, weight: .medium).monospacedDigit())
          .foregroundStyle(torrent.rateUpload > 0 ? Color.green : Color.secondary)
        }

        if torrent.status == .download && torrent.eta > 0 {
          HStack(spacing: 3) {
            Image(systemName: "clock")
              .font(.system(size: isCompact ? 8.5 : 9.5))
            Text(Formatters.eta(torrent.eta))
          }
          .font(.system(size: isCompact ? 10.5 : 11.5).monospacedDigit())
          .foregroundStyle(.secondary)
        }

        if torrent.status.isSeedingGroup || (torrent.isCompleted && torrent.secondsSeeding > 0) {
          HStack(spacing: 3) {
            Image(
              systemName: hitAndRunEvaluation.status == .satisfied
                ? "checkmark.circle.fill" : "clock"
            )
            .font(.system(size: isCompact ? 8.5 : 9.5))
            .foregroundStyle(
              hitAndRunEvaluation.status == .satisfied ? Color.green : Color.secondary
            )
            Text(Formatters.duration(torrent.secondsSeeding))
          }
          .font(.system(size: isCompact ? 10.5 : 11.5).monospacedDigit())
          .foregroundStyle(.secondary)
          .help(L10n.format("Seeded %@", Formatters.hoursDuration(torrent.secondsSeeding)))
        }

        Spacer(minLength: 6)

        if let host = torrent.primaryTrackerHost {
          let isActiveTracker: Bool = {
            if case .tracker(let activeHost) = activeSidebarFilter {
              return activeHost.caseInsensitiveCompare(host) == .orderedSame
            }
            return false
          }()
          TrackerMonogramPill(
            host: host,
            compact: isCompact,
            isActiveFilter: isActiveTracker,
            onTap: onFilterTracker.map { callback in { callback(host) } }
          )
        }
      }

      if !torrent.labels.isEmpty {
        let maxLabels = isCompact ? 3 : 6
        HStack(spacing: isCompact ? 4 : 5) {
          ForEach(Array(torrent.labels.prefix(maxLabels)), id: \.self) { label in
            let isActiveLabel: Bool = {
              if case .label(let activeLabel) = activeSidebarFilter {
                return activeLabel.caseInsensitiveCompare(label) == .orderedSame
              }
              return false
            }()
            TorrentLabelChip(
              label: label,
              compact: true,
              isActiveFilter: isActiveLabel,
              onTap: onFilterLabel.map { callback in { callback(label) } }
            )
          }
          if torrent.labels.count > maxLabels {
            Text("+\(torrent.labels.count - maxLabels)")
              .font(.system(size: 10, weight: .semibold).monospacedDigit())
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5.5)
              .padding(.vertical, 2)
              .background(Capsule().fill(Color.primary.opacity(0.06)))
          }
          Spacer(minLength: 0)
        }
      }

      // High-visibility inline Tracker Error Banner
      if let bannerText = TorrentRowPresentation.errorBannerText(for: torrent) {
        let diagnosis = TorrentRowPresentation.errorDiagnosis(for: torrent)
        VStack(alignment: .leading, spacing: 4) {
          HStack(alignment: .center, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: isCompact ? 10.5 : 11.5, weight: .semibold))
              .foregroundStyle(.white)

            Text(bannerText)
              .font(.system(size: isCompact ? 10.5 : 11.5, weight: .medium))
              .foregroundStyle(.white)
              .lineLimit(isCompact ? 1 : 2)
              .textSelection(.enabled)

            Spacer(minLength: 6)

            Button(action: onReannounce) {
              HStack(spacing: 3) {
                Image(systemName: "arrow.clockwise")
                  .font(.system(size: 10, weight: .bold))
                Text("Retry")
                  .font(.system(size: 10.5, weight: .semibold))
              }
              .padding(.horizontal, 7)
              .padding(.vertical, isCompact ? 2 : 2.5)
              .background(Capsule().fill(Color.white.opacity(0.2)))
              .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .help("Reannounce to tracker now")
            .accessibilityLabel(L10n.string("Retry"))
            .accessibilityHint(L10n.string("Reannounce to tracker now"))
          }

          if !isCompact, let diagnosis {
            HStack(alignment: .top, spacing: 5) {
              Image(systemName: "lightbulb.fill")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.9))
              Text("\(diagnosis.title) — \(diagnosis.action)")
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
            }
          }
        }
        .padding(.horizontal, isCompact ? 8 : 10)
        .padding(.vertical, isCompact ? 4 : 6)
        .background(
          RoundedRectangle(cornerRadius: isCompact ? 6 : 8, style: .continuous)
            .fill(ThemePalette.criticalBannerFill(for: colorScheme))
        )
        .overlay(
          RoundedRectangle(cornerRadius: isCompact ? 6 : 8, style: .continuous)
            .strokeBorder(ThemePalette.criticalBannerBorder(for: colorScheme), lineWidth: 0.75)
        )
        .help(diagnosis.map { "\($0.title): \($0.explanation)\n\($0.action)" } ?? bannerText)
        .padding(.top, isCompact ? 1 : 2)
      }
    }
    .padding(.horizontal, isCompact ? 10 : 12)
    .padding(.vertical, isCompact ? 6 : 10)
    .background(
      RoundedRectangle(cornerRadius: isCompact ? 8 : 10, style: .continuous)
        .fill(rowBackground)
    )
    .overlay(
      RoundedRectangle(cornerRadius: isCompact ? 8 : 10, style: .continuous)
        .strokeBorder(
          rowBorder,
          lineWidth: (isSelected || isContextMenuTargeted) ? 1.5 : 0.75
        )
    )
    .contentShape(RoundedRectangle(cornerRadius: isCompact ? 8 : 10, style: .continuous))
    .onHover { hovering in
      if isHovered != hovering {
        isHovered = hovering
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(torrent.name)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .accessibilityAction(named: L10n.string("Select")) {
      onSelect?()
    }
  }

  private var customSpeedLimitTooltip: String {
    var parts: [String] = []
    if torrent.downloadLimited {
      parts.append("↓ \(Formatters.speedLimitKBps(torrent.downloadLimit))")
    }
    if torrent.uploadLimited {
      parts.append("↑ \(Formatters.speedLimitKBps(torrent.uploadLimit))")
    }
    return L10n.format("Custom Speed Limit: %@", parts.joined(separator: " · "))
  }

  private var sizeAndStatusText: some View {
    Group {
      if torrent.isCompleted {
        Text("\(Formatters.bytes(torrent.effectiveTotalBytes)) · \(torrent.status.label)")
      } else {
        let completed = Formatters.bytes(torrent.completedBytes)
        let total = Formatters.bytes(torrent.effectiveTotalBytes)
        let pct = Formatters.percent(torrent.displayedProgress)
        Text("\(completed) / \(total) · \(pct)")
      }
    }
    .font(.system(size: isCompact ? 10.5 : 11.5).monospacedDigit())
    .foregroundStyle(.secondary)
    .lineLimit(1)
  }

  private var hitAndRunPill: some View {
    let isCritical = torrent.status.isPaused
    let foreground =
      isCritical
      ? ThemePalette.dangerForeground(for: colorScheme)
      : ThemePalette.warningForeground(for: colorScheme)
    let fill =
      isCritical
      ? ThemePalette.dangerFill(for: colorScheme)
      : ThemePalette.warningFill(for: colorScheme)
    let border =
      isCritical
      ? ThemePalette.dangerBorder(for: colorScheme)
      : ThemePalette.warningBorder(for: colorScheme)
    let symbol = isCritical ? "exclamationmark.triangle.fill" : "hourglass"

    return HStack(spacing: 3.5) {
      Image(systemName: symbol)
        .font(.system(size: 9.5, weight: .semibold))
      Text(hitAndRunEvaluation.compactBadgeLabel)
        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
        .lineLimit(1)
    }
    .foregroundStyle(foreground)
    .padding(.horizontal, 6.5)
    .padding(.vertical, 2)
    .background(Capsule().fill(fill))
    .overlay(Capsule().strokeBorder(border, lineWidth: 0.5))
    .help(hitAndRunEvaluation.tooltipText)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(L10n.string("H&R Guardrail"))
    .accessibilityValue(hitAndRunEvaluation.compactBadgeLabel)
  }

  private var ratioPill: some View {
    let formatted = Formatters.ratio(torrent.uploadRatio)
    let isHealthy = torrent.uploadRatio >= 1.0 || torrent.uploadRatio == -2
    let isModerate = !isHealthy && torrent.uploadRatio >= 0.5
    let foreground: Color = {
      if isHealthy { return ThemePalette.successForeground(for: colorScheme) }
      if isModerate { return .blue }
      return .secondary
    }()
    let fill: Color = {
      if isHealthy { return ThemePalette.successFill(for: colorScheme) }
      if isModerate { return Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.11) }
      return ThemePalette.subtleTrackFill(for: colorScheme)
    }()

    return HStack(spacing: 3) {
      Text("R")
        .font(.system(size: 9.5, weight: .bold))
        .foregroundStyle(foreground.opacity(0.85))
      Text(formatted)
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .foregroundStyle(foreground)
    }
    .padding(.horizontal, 6.5)
    .padding(.vertical, 2)
    .background(Capsule().fill(fill))
    .help(L10n.format("Share Ratio (Uploaded %@)", Formatters.bytes(torrent.uploadedEver)))
    .accessibilityElement(children: .combine)
    .accessibilityLabel(L10n.string("Share Ratio"))
    .accessibilityValue(formatted)
  }

  private var accentTint: Color {
    if torrent.hasError { return .red }
    switch torrent.status {
    case .stopped: return .secondary
    case .checkWait, .check: return .orange
    case .downloadWait, .download: return .blue
    case .seedWait, .seed: return .green
    }
  }

  private var progressGradient: LinearGradient {
    let color = accentTint
    return LinearGradient(
      colors: [color.opacity(0.8), color],
      startPoint: .leading,
      endPoint: .trailing
    )
  }

  private var rowBackground: Color {
    if isSelected {
      return ThemePalette.selectedCardFill(for: colorScheme)
    }
    if torrent.hasError {
      return isHovered
        ? ThemePalette.hoveredErrorCardFill(for: colorScheme)
        : ThemePalette.errorCardFill(for: colorScheme)
    }
    if isHovered {
      return ThemePalette.hoveredCardFill(for: colorScheme)
    }
    return ThemePalette.cardFill(for: colorScheme)
  }

  private var rowBorder: Color {
    if isContextMenuTargeted {
      return Color.accentColor
    }
    if isSelected {
      return ThemePalette.selectedCardBorder(for: colorScheme)
    }
    if torrent.hasError {
      return ThemePalette.errorCardBorder(for: colorScheme)
    }
    return ThemePalette.cardBorder(for: colorScheme)
  }
}
