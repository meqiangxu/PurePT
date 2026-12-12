import AppIntents
import Foundation

/// Toggles PurePT Turtle Mode (Alt-Speed bandwidth limits) on the active server.
struct ToggleTurtleModeIntent: AppIntent {
  static var title: LocalizedStringResource { "Toggle Turtle Mode" }

  static var description: IntentDescription {
    IntentDescription("Toggle PurePT Turtle Mode (Alt-Speed bandwidth limits) on or off.")
  }

  static var openAppWhenRun: Bool { false }

  func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
    let outcome = try await PurePTIntentRuntime.resolvedService().setTurtleMode(.toggle)
    return .result(value: outcome.isEnabled, dialog: IntentDialog("\(outcome.dialogText)"))
  }
}

/// Explicitly enables, disables, or toggles PurePT Turtle Mode (Alt-Speed).
struct SetTurtleModeIntent: AppIntent {
  static var title: LocalizedStringResource { "Set Turtle Mode" }

  static var description: IntentDescription {
    IntentDescription(
      "Enable, disable, or toggle PurePT Turtle Mode (Alt-Speed bandwidth limits)."
    )
  }

  static var openAppWhenRun: Bool { false }

  @Parameter(title: "Action", default: .toggle)
  var action: TurtleModeAction

  static var parameterSummary: some ParameterSummary {
    Summary("\(\.$action) Turtle Mode")
  }

  init() {}

  init(action: TurtleModeAction) {
    self.action = action
  }

  func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
    let outcome = try await PurePTIntentRuntime.resolvedService().setTurtleMode(action)
    return .result(value: outcome.isEnabled, dialog: IntentDialog("\(outcome.dialogText)"))
  }
}

/// Pauses all active torrents on the active server, optionally sparing H&R-protected torrents.
struct PauseAllTorrentsIntent: AppIntent {
  static var title: LocalizedStringResource { "Pause All Torrents" }

  static var description: IntentDescription {
    IntentDescription("Pause all active torrents on the active PurePT server.")
  }

  static var openAppWhenRun: Bool { false }

  @Parameter(title: "Skip H&R-Protected Torrents", default: false)
  var skipHitAndRunProtected: Bool

  static var parameterSummary: some ParameterSummary {
    Summary("Pause all torrents") {
      \.$skipHitAndRunProtected
    }
  }

  init() {}

  init(skipHitAndRunProtected: Bool) {
    self.skipHitAndRunProtected = skipHitAndRunProtected
  }

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let outcome = try await PurePTIntentRuntime.resolvedService().pauseAllTorrents(
      skipHitAndRunProtected: skipHitAndRunProtected
    )
    return .result(dialog: IntentDialog("\(outcome.dialogText)"))
  }
}

/// Resumes all paused torrents on the active PurePT server.
struct ResumeAllTorrentsIntent: AppIntent {
  static var title: LocalizedStringResource { "Resume All Torrents" }

  static var description: IntentDescription {
    IntentDescription("Resume all paused torrents on the active PurePT server.")
  }

  static var openAppWhenRun: Bool { false }

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let outcome = try await PurePTIntentRuntime.resolvedService().resumeAllTorrents()
    return .result(dialog: IntentDialog("\(outcome.dialogText)"))
  }
}

/// Returns live transfer speeds, torrent counts, Turtle Mode, and PT Safe Mode status.
struct GetTransferStatusIntent: AppIntent {
  static var title: LocalizedStringResource { "Get Transfer Status" }

  static var description: IntentDescription {
    IntentDescription(
      "Check live upload and download speeds, active torrent count, and PT Safe Mode status."
    )
  }

  static var openAppWhenRun: Bool { false }

  func perform() async throws
    -> some IntentResult & ReturnsValue<TransferStatusEntity> & ProvidesDialog
  {
    let outcome = try await PurePTIntentRuntime.resolvedService().getTransferStatus()
    return .result(value: outcome.entity, dialog: IntentDialog("\(outcome.dialogText)"))
  }
}

/// Switches the active Transmission server profile persisted by PurePT.
struct SwitchServerProfileIntent: AppIntent {
  static var title: LocalizedStringResource { "Switch Server Profile" }

  static var description: IntentDescription {
    IntentDescription("Select the active PurePT Transmission server profile.")
  }

  static var openAppWhenRun: Bool { false }

  @Parameter(
    title: "Server Profile",
    description: "The saved server profile to activate."
  )
  var profile: ServerProfileEntity

  static var parameterSummary: some ParameterSummary {
    Summary("Switch PurePT server to \(\.$profile)")
  }

  init() {}

  init(profile: ServerProfileEntity) {
    self.profile = profile
  }

  func perform() async throws
    -> some IntentResult & ReturnsValue<ServerProfileEntity> & ProvidesDialog
  {
    let outcome = try await PurePTIntentRuntime.resolvedService().switchServerProfile(
      id: profile.id,
      fallbackName: profile.name
    )
    return .result(value: outcome.entity, dialog: IntentDialog("\(outcome.dialogText)"))
  }
}

/// Registers PurePT's Siri, Spotlight, and Shortcuts actions.
struct PurePTAppShortcuts: AppShortcutsProvider {
  static var shortcutTileColor: ShortcutTileColor { .blue }

  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: ToggleTurtleModeIntent(),
      phrases: [
        "Toggle Turtle Mode in \(.applicationName)",
        "Switch Turtle Mode in \(.applicationName)",
      ],
      shortTitle: "Toggle Turtle Mode",
      systemImageName: "tortoise"
    )

    AppShortcut(
      intent: SetTurtleModeIntent(),
      phrases: [
        "\(\.$action) Turtle Mode in \(.applicationName)"
      ],
      shortTitle: "Set Turtle Mode",
      systemImageName: "tortoise.fill"
    )

    AppShortcut(
      intent: PauseAllTorrentsIntent(),
      phrases: [
        "Pause all torrents in \(.applicationName)",
        "Pause \(.applicationName) downloads",
      ],
      shortTitle: "Pause All Torrents",
      systemImageName: "pause.circle"
    )

    AppShortcut(
      intent: ResumeAllTorrentsIntent(),
      phrases: [
        "Resume all torrents in \(.applicationName)",
        "Start all torrents in \(.applicationName)",
      ],
      shortTitle: "Resume All Torrents",
      systemImageName: "play.circle"
    )

    AppShortcut(
      intent: GetTransferStatusIntent(),
      phrases: [
        "Check \(.applicationName) status",
        "Get \(.applicationName) transfer status",
      ],
      shortTitle: "Get Transfer Status",
      systemImageName: "arrow.up.arrow.down.circle"
    )

    AppShortcut(
      intent: SwitchServerProfileIntent(),
      phrases: [
        "Switch \(.applicationName) server to \(\.$profile)",
        "Use \(\.$profile) in \(.applicationName)",
      ],
      shortTitle: "Switch Server Profile",
      systemImageName: "server.rack"
    )
  }
}
