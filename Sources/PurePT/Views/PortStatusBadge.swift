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
  }

  private var portLabel: String {
    if let peerPort {
      return "Port \(peerPort)"
    }
    return "Peer Port"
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
      return "\(portLabel) · Open"
    case .closed:
      return "\(portLabel) · Closed"
    case .testing:
      return "\(portLabel) · Testing…"
    case .unknown:
      return "\(portLabel) · Untested"
    case .failed:
      return "\(portLabel) · Check Failed"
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

  private var tooltipText: String {
    let targetPort = peerPort.map { "incoming peer port \($0)" } ?? "the incoming peer port"
    let capitalizedPort = peerPort.map { "Incoming peer port \($0)" } ?? "Incoming peer port"
    let routerPort = peerPort.map { "TCP/UDP port \($0)" } ?? "your configured TCP/UDP peer port"
    let base: String
    switch reachability {
    case .open:
      base =
        "\(capitalizedPort) is reachable from the internet (Connectable: Yes). "
        + "Remote peers can connect directly to help build seeding ratio."
    case .closed:
      base =
        "\(capitalizedPort) is unreachable from outside (Connectable: No). "
        + "Forward \(routerPort) on your router, enable UPnP/NAT-PMP, or check for "
        + "double-NAT / CGNAT."
    case .testing:
      base = "Testing external reachability of \(targetPort)…"
    case .unknown:
      base =
        "External reachability of \(targetPort) has not been verified yet. "
        + "PurePT checks automatically on connect, or click Test Port to check now."
    case .failed(let reason):
      base = "Could not verify reachability of \(targetPort): \(reason)"
    }

    guard let lastTestedAt else { return base }
    let timestamp = Formatters.absoluteDate(lastTestedAt.timeIntervalSince1970)
    return "\(base)\nLast checked: \(timestamp)"
  }
}
