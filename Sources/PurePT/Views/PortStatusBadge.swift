import SwiftUI

struct PortStatusBadge: View {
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
      if let peerPort {
        return "Port \(peerPort) · Closed"
      }
      return "Port Closed"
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
      return .green
    case .closed:
      return .orange
    case .testing, .unknown, .failed:
      return .secondary
    }
  }

  private var backgroundColor: Color {
    switch reachability {
    case .open:
      return Color.green.opacity(0.13)
    case .closed:
      return Color.orange.opacity(0.15)
    case .testing, .unknown, .failed:
      return Color.primary.opacity(0.06)
    }
  }

  private var borderColor: Color {
    switch reachability {
    case .open:
      return Color.green.opacity(0.28)
    case .closed:
      return Color.orange.opacity(0.35)
    case .testing, .unknown, .failed:
      return Color.primary.opacity(0.1)
    }
  }

  private var tooltipText: String {
    let portNumber = peerPort ?? 51413
    let base: String
    switch reachability {
    case .open:
      base =
        "Incoming peer port \(portNumber) is reachable from the internet (Connectable: Yes). "
        + "Remote peers can connect directly to help build seeding ratio."
    case .closed:
      base =
        "Incoming peer port \(portNumber) is unreachable from outside (Connectable: No). "
        + "Forward TCP/UDP port \(portNumber) on your router, enable UPnP/NAT-PMP, or check for "
        + "double-NAT / CGNAT."
    case .testing:
      base = "Testing external reachability of incoming peer port \(portNumber)…"
    case .unknown:
      base =
        "Click Test Port to verify whether incoming peer port \(portNumber) is reachable from "
        + "external peers."
    case .failed(let reason):
      base = "Could not verify port \(portNumber) reachability: \(reason)"
    }

    guard let lastTestedAt else { return base }
    let timestamp = Formatters.absoluteDate(lastTestedAt.timeIntervalSince1970)
    return "\(base)\nLast checked: \(timestamp)"
  }
}
