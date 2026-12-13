import SwiftUI

struct TrackerMonogramBadge: View {
  let identity: TrackerMonogramIdentity
  var size: CGFloat = 16

  @Environment(\.colorScheme) private var colorScheme

  init(identity: TrackerMonogramIdentity, size: CGFloat = 16) {
    self.identity = identity
    self.size = size
  }

  init(host: String, size: CGFloat = 16) {
    self.identity = TrackerMonogramUtility.identity(for: host)
    self.size = size
  }

  var body: some View {
    let foreground =
      (colorScheme == .dark ? identity.palette.darkForeground : identity.palette.lightForeground)
      .swiftUIColor
    let fill =
      (colorScheme == .dark ? identity.palette.darkBadgeFill : identity.palette.lightBadgeFill)
      .swiftUIColor

    Text(identity.monogram)
      .font(.system(size: max(7, size * 0.48), weight: .bold, design: .rounded))
      .foregroundStyle(foreground)
      .lineLimit(1)
      .minimumScaleFactor(0.65)
      .frame(width: size, height: size)
      .background(
        RoundedRectangle(cornerRadius: max(3, size * 0.28), style: .continuous)
          .fill(fill)
      )
      .overlay(
        RoundedRectangle(cornerRadius: max(3, size * 0.28), style: .continuous)
          .strokeBorder(foreground.opacity(0.28), lineWidth: 0.5)
      )
      .accessibilityLabel(identity.displayHost)
  }
}

struct TrackerMonogramPill: View {
  let host: String
  var compact: Bool = false

  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let identity = TrackerMonogramUtility.identity(for: host)
    let foreground =
      (colorScheme == .dark ? identity.palette.darkForeground : identity.palette.lightForeground)
      .swiftUIColor
    let fill =
      (colorScheme == .dark ? identity.palette.darkBadgeFill : identity.palette.lightBadgeFill)
      .swiftUIColor

    HStack(spacing: compact ? 4 : 5) {
      TrackerMonogramBadge(identity: identity, size: compact ? 13 : 15)

      Text(identity.displayHost)
        .font(.system(size: compact ? 10 : 11, weight: .medium))
        .foregroundStyle(foreground)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .padding(.leading, compact ? 2.5 : 3)
    .padding(.trailing, compact ? 6 : 7)
    .padding(.vertical, compact ? 1.5 : 2)
    .background(Capsule().fill(fill))
    .overlay(
      Capsule()
        .strokeBorder(foreground.opacity(colorScheme == .dark ? 0.32 : 0.22), lineWidth: 0.5)
    )
    .help(identity.displayHost)
  }
}
