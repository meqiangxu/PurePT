import PurePTCore
import SwiftUI

struct PortStatusBadge: View {
  @Environment(\.colorScheme) private var colorScheme

  let reachability: PortReachability
  let peerPort: Int?
  var lastTestedAt: Date?

  var body: some View {
    HStack(spacing: 5) {
      if reachability.isTesting {
        ProgressView()
          .controlSize(.mini)
      } else {
        Image(systemName: symbolName)
          .font(.system(size: 10.5, weight: .semibold))
      }

      Text(labelText)
        .font(.system(size: 11, weight: .semibold).monospacedDigit())
        .lineLimit(1)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 3.5)
    .background(Capsule().fill(backgroundColor))
    .overlay(
      Capsule()
        .strokeBorder(borderColor, lineWidth: 0.5)
    )
    .foregroundStyle(foregroundColor)
    .help(tooltipText)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(L10n.string("Port Reachability"))
    .accessibilityValue(labelText)
    .accessibilityHint(tooltipText)
  }

  private var portLabel: String {
    if let peerPort {
      return L10n.format("Port %lld", peerPort)
    }
    return L10n.string("Peer Port")
  }

  private var symbolName: String {
    switch reachability {
    case .open:
      return "checkmark.circle.fill"
    case .closed:
      return "exclamationmark.triangle.fill"
    case .testing:
      return "network"
    case .unknown:
      return "network"
    case .failed:
      return "questionmark.circle"
    }
  }

  private var labelText: String {
    switch reachability {
    case .open:
      return L10n.format("%@ · Open", portLabel)
    case .closed:
      return L10n.format("%@ · Closed", portLabel)
    case .testing:
      return L10n.format("%@ · Testing…", portLabel)
    case .unknown:
      return L10n.format("%@ · Untested", portLabel)
    case .failed:
      return L10n.format("%@ · Check Failed", portLabel)
    }
  }

  private var foregroundColor: Color {
    switch reachability {
    case .open:
      return ThemePalette.successForeground(for: colorScheme)
    case .closed:
      return ThemePalette.warningForeground(for: colorScheme)
    case .testing, .unknown, .failed:
      return .secondary
    }
  }

  private var backgroundColor: Color {
    switch reachability {
    case .open:
      return ThemePalette.successFill(for: colorScheme)
    case .closed:
      return ThemePalette.warningFill(for: colorScheme)
    case .testing, .unknown, .failed:
      return ThemePalette.subtleTrackFill(for: colorScheme)
    }
  }

  private var borderColor: Color {
    switch reachability {
    case .open:
      return ThemePalette.successBorder(for: colorScheme)
    case .closed:
      return ThemePalette.warningBorder(for: colorScheme)
    case .testing, .unknown, .failed:
      return ThemePalette.cardBorder(for: colorScheme)
    }
  }

  var tooltipText: String {
    let targetPort =
      peerPort.map { L10n.format("incoming peer port %lld", $0) }
      ?? L10n.string("the incoming peer port")
    let capitalizedPort =
      peerPort.map { L10n.format("Incoming peer port %lld", $0) }
      ?? L10n.string("Incoming peer port")
    let routerPort =
      peerPort.map { L10n.format("TCP/UDP port %lld", $0) }
      ?? L10n.string("your configured TCP/UDP peer port")
    let base: String
    switch reachability {
    case .open:
      base = L10n.format(
        "%@ is reachable from the internet (Connectable: Yes). Remote peers can connect directly "
          + "to help build seeding ratio.",
        capitalizedPort
      )
    case .closed:
      base = L10n.format(
        "%@ is unreachable from outside (Connectable: No). Forward %@ on your router, enable "
          + "UPnP/NAT-PMP, or check for double-NAT / CGNAT.",
        capitalizedPort,
        routerPort
      )
    case .testing:
      base = L10n.format("Testing external reachability of %@…", targetPort)
    case .unknown:
      base = L10n.format(
        "External reachability of %@ has not been verified yet. PurePT checks automatically on "
          + "connect, or click Test Port to check now.",
        targetPort
      )
    case .failed(let reason):
      base = L10n.format(
        "Could not verify reachability of %@: %@",
        targetPort,
        SensitiveTextRedactor.redactSensitiveText(reason)
      )
    }

    guard let lastTestedAt else { return base }
    let timestamp = Formatters.absoluteDate(lastTestedAt.timeIntervalSince1970)
    return L10n.format("%@\nLast checked: %@", base, timestamp)
  }
}
