<div align="center">

<img src="Assets/AppIcon.png" alt="PurePT" width="112" />

<h1>PurePT</h1>

<p>
  <strong>The native macOS Private Tracker client for Transmission &amp; qBittorrent.</strong><br />
  <sub>100% whitelist compliant · Fail-closed PT Safe Mode · Multi-server Fleet Overview · <kbd>⌘</kbd> <kbd>K</kbd> Quick Switcher</sub>
</p>

<p>
  <a href="https://github.com/meqiangxu/PurePT/releases"><img src="https://img.shields.io/github/v/release/meqiangxu/PurePT?include_prereleases&label=Release&style=flat&labelColor=18181B&color=10B981" alt="Release" /></a>
  <a href="#install"><img src="https://img.shields.io/badge/macOS-14.0%2B-27272A?style=flat&labelColor=18181B&logo=apple&logoColor=white" alt="macOS 14.0+" /></a>
  <a href="#developer-guide"><img src="https://img.shields.io/badge/Swift-6.0%2B-27272A?style=flat&labelColor=18181B&logo=swift&logoColor=F05138" alt="Swift 6.0+" /></a>
  <a href="https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/meqiangxu/PurePT/ci.yml?label=CI&style=flat&labelColor=18181B&color=10B981" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-27272A?style=flat&labelColor=18181B" alt="MIT License" /></a>
  <a href="https://github.com/sponsors/meqiangxu"><img src="https://img.shields.io/badge/Sponsor-GitHub-DB2777?style=flat&labelColor=18181B&logo=githubsponsors&logoColor=white" alt="Sponsor" /></a>
</p>

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
  &nbsp;&nbsp;│&nbsp;&nbsp;
  <a href="#install">Install</a> · <a href="#features">Features</a> · <a href="#qbittorrent-setup">qBittorrent</a> · <a href="#shortcuts">Shortcuts</a> · <a href="CHANGELOG.md">Changelog</a>
</p>

<br />

<img src="Assets/readme/showcase-main.png" alt="PurePT Main Workspace" width="100%" />

<sub><b>Main Workspace</b> — Torrent cards, inline tracker error banner with 1-click Retry, H&amp;R guardrail badge, live throughput sparklines, piece map, and PT Safe + Port Open status bar.</sub>

</div>

<br />

## Why PurePT

Private trackers (NexusPHP, Gazelle, UNIT3D) strictly enforce client whitelists. Rather than re-implementing a BitTorrent engine, **PurePT** is a native **SwiftUI + Swift 6** frontend for stock **`transmission-daemon`** and **`qBittorrent` / `qbittorrent-nox`**—giving you a fast, refined macOS workspace with zero ban risk.

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>100% Whitelist Safe</strong><br />
      <sub>All peer traffic and tracker announces come directly from stock <code>transmission-daemon</code> or <code>qBittorrent</code>. Zero custom BT engine, zero ban risk.</sub>
    </td>
    <td width="50%" valign="top">
      <strong>PT Safe Mode by Default</strong><br />
      <sub>Fail-closed protection disables <code>DHT</code>, <code>PEX</code>, and <code>LPD</code> on connect, redacts passkeys &amp; <code>SID</code> cookies everywhere, and guards against H&amp;R mistakes.</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Multi-Server Fleet &amp; <kbd>⌘</kbd> <kbd>K</kbd></strong><br />
      <sub>Manage a local Mac daemon alongside remote NAS, Docker, and seedbox servers from one unified <b>Fleet Overview</b> with instant cross-server search.</sub>
    </td>
    <td width="50%" valign="top">
      <strong>Native SwiftUI · 120Hz</strong><br />
      <sub>Built on Swift 6, <code>@Observable</code>, and <code>PurePTCore</code> for silky 120Hz scrolling, Dark/Light Mode, Keychain credentials, and Sparkle 2 auto-updates.</sub>
    </td>
  </tr>
</table>

<br />

## Install

Requires **macOS 14.0 (Sonoma)+** on Apple Silicon (`arm64`), plus a local or remote **`transmission-daemon`** and/or **`qBittorrent` / `qbittorrent-nox`** (WebUI API v2).

### Homebrew Cask *(Recommended)*

```bash
brew install --cask meqiangxu/tap/purept
```

Upgrade later with `brew upgrade --cask purept`.

### Direct Download

Download `PurePT-<version>.dmg` (or `.zip`) from **[GitHub Releases](https://github.com/meqiangxu/PurePT/releases)**, optionally verify with `shasum -a 256 -c SHA256SUMS.txt --ignore-missing`, and drag **PurePT.app** into `/Applications`.

> [!IMPORTANT]
> **First-launch Gatekeeper warning (unsigned build):** PurePT is currently ad-hoc signed without a paid Apple Developer ID certificate, so macOS may display *"PurePT.app is damaged and can't be opened"* or *"Apple could not verify PurePT.app"*.
>
> - **Terminal *(recommended, fixes both warnings)*:**
>   ```bash
>   xattr -cr /Applications/PurePT.app
>   ```
>   *(Homebrew users can also skip quarantine on install: `brew install --cask --no-quarantine meqiangxu/tap/purept`.)*
> - **System Settings:** Open **System Settings → Privacy & Security → Security** and click **Open Anyway** next to PurePT.

> [!NOTE]
> The Homebrew Cask installs `transmission-cli` for optional local usage (`brew services start transmission-cli` or PurePT's First-Run Setup). If you only connect to remote Transmission or qBittorrent servers, no local daemon is needed.

<br />

## Seeding Analytics

<div align="center">

<img src="Assets/readme/showcase-analytics.png" alt="PurePT Seeding Statistics" width="100%" />

</div>

<table>
  <tr>
    <td width="33.3%" align="center" valign="top">
      <strong>Offline Transfer History</strong><br />
      <sub>72h hourly + 365d daily buckets per server across <code>24h</code>, <code>7d</code>, <code>30d</code>, and <code>All Time</code>.</sub>
    </td>
    <td width="33.3%" align="center" valign="top">
      <strong>Per-Tracker Breakdown</strong><br />
      <sub>Seeding footprint, lifetime &amp; session buffer, weighted share ratio, and 1-click main-window filtering.</sub>
    </td>
    <td width="33.3%" align="center" valign="top">
      <strong>Quota Alerts &amp; Export</strong><br />
      <sub>Opt-in quota &amp; ratio alerts plus redacted, formula-safe <code>CSV</code> and <code>JSON</code> exports.</sub>
    </td>
  </tr>
</table>

<br />

## Features

<table>
  <tr>
    <td width="50%" valign="top">
      <h4>Multi-Backend &amp; Fleet</h4>
      <ul>
        <li><b>Transmission &amp; qBittorrent</b> — JSON-RPC and WebUI API v2 with isolated <code>SID</code> cookie auth, auto 403 re-auth, and pseudo-tracker filtering.</li>
        <li><b>Fleet Overview &amp; <kbd>⌘</kbd> <kbd>K</kbd></b> — Opt-in background monitoring across servers with Spotlight-style cross-server search.</li>
        <li><b>Daemon &amp; Network Control</b> — Configure peer port, encryption, speed schedules, queues, and limits; credentials live exclusively in <b>macOS Keychain</b>.</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h4>PT Safety &amp; Diagnostics</h4>
      <ul>
        <li><b>PT Safe Mode (Fail-Closed)</b> — Auto-disables <code>DHT / PEX / LPD</code> on connect, paired with live <b>Port Reachability</b> &amp; disk free-space preflight.</li>
        <li><b>H&amp;R Guardrails &amp; Reclaimer</b> — Global and per-tracker H&amp;R rules, pre-pause/delete warnings, and an <b>H&amp;R-Safe Disk Reclaimer</b>.</li>
        <li><b>Tracker Error Dictionary</b> — Inline red error banners with actionable troubleshooting guidance and 1-click <b>Retry</b>.</li>
        <li><b>Privacy &amp; Hardlink Guard</b> — Redacts <code>passkey</code>, <code>token</code>, and <code>SID</code> everywhere, plus hardlink/cross-seed deletion protection.</li>
      </ul>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h4>Workspace &amp; Power Tools</h4>
      <ul>
        <li><b>Dual Views &amp; Inspector</b> — <b>Cards</b> vs. <b>Compact Table</b> (<kbd>⌘</kbd> <kbd>1</kbd> / <kbd>⌘</kbd> <kbd>2</kbd>), Tracker &amp; Label grouping, Files tree, Piece Map, and live Peers (<code>ENC</code> / <code>uTP</code>).</li>
        <li><b>Tracker &amp; Cross-Seed Tools</b> — Move Data, Tracker Editor, <b>Batch Passkey/Domain Replace</b>, and Cross-Seed directory matching.</li>
        <li><b>Live Telemetry &amp; Media</b> — 60-sample throughput sparklines, zero-jitter Menu Bar speed monitor, and quick open in IINA with remote path mapping.</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h4>Automation &amp; Ecosystem</h4>
      <ul>
        <li><b>PT RSS Watcher</b> — Keychain-only feed URLs, keyword/regex + size rules, first-poll baseline, and PT Safe Mode gating.</li>
        <li><b>PT Torrent Creator (<kbd>⌘</kbd> <kbd>N</kbd>)</b> — Native <code>.torrent</code> builder with BEP 27 <code>private=1</code> default, chunked SHA-1 hashing, and instant-seed handoff.</li>
        <li><b>Push &amp; Webhooks</b> — Bark, Telegram, ntfy, Pushover &amp; Generic Webhook (WeCom, Feishu, DingTalk, Discord, Home Assistant) with redacted payloads.</li>
        <li><b>Browser Extension &amp; macOS</b> — Chrome/Edge/Arc &amp; Safari <a href="Extensions/Browser/README.md">companion extension</a>, Watch Folder, Shortcuts/App Intents, <code>purept://</code> URLs, EN/ES/中文 UI, and Sparkle 2 updates.</li>
      </ul>
    </td>
  </tr>
</table>

<br />

## Architecture

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/readme/architecture-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="Assets/readme/architecture-light.svg" />
    <img alt="PurePT Multi-Backend Architecture" src="Assets/readme/architecture-dark.svg" width="100%" />
  </picture>
</div>

<br />

## qBittorrent Setup

PurePT connects natively to desktop **qBittorrent** and headless **`qbittorrent-nox`** over WebUI API v2:

1. **Enable Web UI** — In qBittorrent, open **Settings → Web UI**, enable **Web User Interface (Remote control)**, set a **Username** & **Password**, and note the port (default `8080`).
2. **Add Server in PurePT** — Open **First-Run Setup (Remote Server)** or **Settings (<kbd>⌘</kbd> <kbd>,</kbd>) → Servers → Add Server**, switch **Engine** to **qBittorrent** (auto-fills port `8080` and `/api/v2`), enter host & credentials, and optionally enable **Background Fleet Monitoring**. Use `/<prefix>/api/v2` behind a reverse proxy subpath.
3. **Automatic PT Safe Mode** — On connect, PurePT enforces `dht: false`, `pex: false`, `lsd: false` via `/api/v2/app/setPreferences` and filters `[DHT]` / `[PeX]` / `[LSD]` pseudo-trackers.

<details>
<summary><b>Transmission vs. qBittorrent capability differences</b></summary>
<br />

| Capability | Transmission | qBittorrent |
| :--- | :--- | :--- |
| **Move Data** | Move files or relink metadata only | Always moves files on disk |
| **File Priority** | Low / Normal / High + Skip | Normal / High + Skip |
| **Per-Torrent Bandwidth Priority & Session Limit Override** | Supported | Transmission-only |
| **Turtle Mode Schedule** | Custom weekday bitmask | Built-in presets (Every Day, Weekdays, Weekends, single day) |

</details>

<br />

## Shortcuts

| Keys | Action | Keys | Action |
| :--- | :--- | :--- | :--- |
| <kbd>⌘</kbd> <kbd>K</kbd> | Quick Switcher (Cross-Server) | <kbd>⌘</kbd> <kbd>F</kbd> | Focus Search |
| <kbd>⌘</kbd> <kbd>O</kbd> | Add Torrent / Magnet | <kbd>⌘</kbd> <kbd>1</kbd> / <kbd>2</kbd> | Cards / Compact Table View |
| <kbd>⌘</kbd> <kbd>N</kbd> | Create Torrent | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>S</kbd> | Seeding Statistics |
| <kbd>⌘</kbd> <kbd>I</kbd> | Toggle Inspector | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>T</kbd> | Toggle Turtle Mode |
| <kbd>Space</kbd> / <kbd>⌘</kbd> <kbd>P</kbd> | Start / Pause Selected | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>L</kbd> | Assign Labels |
| <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>R</kbd> | Reannounce to Tracker | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>M</kbd> | Move Data Location |
| <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>V</kbd> | Verify Local Data | <kbd>⌘</kbd> <kbd>⌫</kbd> | Remove Selected |
| <kbd>⌘</kbd> <kbd>R</kbd> | Refresh Now | <kbd>⌘</kbd> <kbd>,</kbd> | Settings |
| <kbd>⌘</kbd> <kbd>/</kbd> | Keyboard Shortcuts Sheet | | |

<br />

## Developer Guide

<details>
<summary><b><code>purept://</code> URL Scheme Reference</b></summary>
<br />

- `purept://open` (or `purept://`) — Activate the main window.
- `purept://create` (or `purept://create-torrent`) — Open PT Torrent Creator (<kbd>⌘</kbd> <kbd>N</kbd>).
- `purept://add` — Open the Add Torrent sheet prefilled with validated query parameters:
  - `url` | `uri` | `magnet`: `magnet:?`, `http://`, or `https://` target (max 16,384 chars, no control chars).
  - `dir` | `download-dir` | `downloadDir`: absolute POSIX path (no `..` traversal or control chars).
  - `labels` | `label`: comma-separated or repeated labels.
  - `paused`: `1`/`true`/`yes` or `0`/`false`/`no`.

</details>

<details>
<summary><b>Build from Source</b></summary>
<br />

**Prerequisites:**
- **macOS 14+ with full Xcode (Swift 6+)** is recommended (matches `macos-15` CI; required for `bundle_app.sh --require-appintents` and Safari Web Extension conversion).
- **Command Line Tools-only Macs (Swift 6+)** are supported for local development: `./Scripts/run_tests.sh` automatically falls back to direct `swiftc` when SwiftPM hits a `PackageDescription` manifest mismatch or cannot find the `Testing` module while `/Library/Developer/CommandLineTools`'s `Testing.framework`, runtime library directory, and testing plugin are present. Omit `--require-appintents` when running `./Scripts/bundle_app.sh` without Xcode.
- **Optional:** `transmission-cli` (and `qBittorrent` / `qbittorrent-nox`) for daemon-backed integration tests (`--require-integration` / `--require-qbittorrent-integration`), and Node.js / `npm` for `Extensions/Raycast`.

```bash
# 1. Install & start local transmission-daemon (optional for remote servers)
brew install transmission-cli
brew services start transmission-cli

# 2. Lint, test, and package PurePT.app
./Scripts/lint.sh          # Google Swift Style check (add --fix to auto-format)
./Scripts/run_tests.sh     # Run unit tests (+ integration if daemon installed; add --unit-only to skip)
./Scripts/bundle_app.sh    # Build release binary & bundle PurePT.app
open ./PurePT.app
```

</details>

<details>
<summary><b>v2.1 Ecosystem: MCP Server (<code>purept-mcp</code>), CLI (<code>purept</code>), WidgetKit &amp; Raycast</b></summary>
<br />

`PurePT.app` bundles two privacy-safe automation helpers inside `Contents/Helpers/`, backed by `PurePTAutomationService` with strict passkey/cookie redaction, fail-closed PT Safe Mode, and H&amp;R pause protection (`bundle_app.sh` embeds `--version` into both helpers via `__TEXT,__info_plist` in both SwiftPM and direct builds; standalone `swift build` binaries without embedded bundle metadata fall back to `PurePTBuildInfo.defaultVersion`, currently `2.1.0`):

- **`purept-mcp` (Local stdio MCP Server for Claude Desktop, Cursor &amp; Codex):**
  Exposes 7 privacy-safe tools (`purept_list_servers`, `purept_list_torrents`, `purept_diagnose_errors`, `purept_find_reclaimable_seeds`, `purept_reannounce`, `purept_toggle_turtle_mode`, `purept_pause_torrents`):
  ```json
  {
    "mcpServers": {
      "purept": {
        "command": "/Applications/PurePT.app/Contents/Helpers/purept-mcp"
      }
    }
  }
  ```
- **`purept` CLI (`Contents/Helpers/purept`):**
  Supports `servers`, `status`, `errors`, `turtle` (`status|on|off|toggle`), `add`, and `reannounce` with `--json` and `--server <name|uuid>` flags.
- **macOS WidgetKit (`PurePTWidget`):**
  Small &amp; medium desktop/Notification Center status widget sources displaying live speed, PT Safe badge, Turtle Mode state, error summary, and top H&amp;R timers from redacted `0o600` snapshots (`WidgetSnapshotStore`). **Distribution support:** live widget installation requires a Developer ID-signed build provisioned with matching `<TEAM_ID>.group.com.purept.shared` App Group profiles for both `com.purept.app` and `com.purept.app.widget` (`Contents/PlugIns/PurePTWidgetExtension.appex`). Ad-hoc and unprovisioned releases omit `PurePTWidgetExtension.appex`. Homebrew installs the same release DMG. For local snapshots, PurePT uses the App Group container when macOS returns a URL and falls back to Application Support only if no URL is returned. Ad-hoc packaging fixtures only validate compilation, metadata, and entitlements rendering — not live WidgetKit installation or clean-Mac App Group sharing. See [`Extensions/Widget/README.md`](Extensions/Widget/README.md).
- **Raycast Extension (`Extensions/Raycast`):**
  Control PurePT directly from Raycast (live status, torrent search, errors, Turtle Mode, and quick add) via the local `purept` CLI and `purept://` URL routing. See [`Extensions/Raycast/README.md`](Extensions/Raycast/README.md).

**Keychain Access &amp; Headless MCP Hosts:**
- **Provisioned Developer ID builds:** `KeychainCredentialStore` automatically detects an entitled `<TEAM_ID>.com.purept.shared` Keychain Access Group (or `PUREPT_KEYCHAIN_ACCESS_GROUP`) and stores credentials in the macOS Data Protection Keychain, allowing `PurePT.app`, `purept`, and `purept-mcp` to share credentials without per-binary ACL prompts.
- **Ad-hoc / self-built / Homebrew builds:** Credentials live in the login Keychain, where macOS binds per-item ACLs to the writing binary's CDHash. If a headless MCP host (Claude Desktop / Cursor) hits `errSecInteractionNotAllowed (-25308)` reading legacy items written by `PurePT.app`:
  1. Run `PurePT.app/Contents/Helpers/purept status` once in an interactive **Terminal** session and click **Always Allow** on the macOS Keychain prompt (or add `purept` / `purept-mcp` under **Keychain Access → `PurePT Server RPC Password` → Access Control**).
  2. Re-authorize once after upgrading an ad-hoc build (its CDHash changes on rebuild).

</details>

<details>
<summary><b>Release &amp; Signing Pipeline (Maintainers)</b></summary>
<br />

Tagged releases (`v*`) run `.github/workflows/release.yml` on `macos-15` to lint, test, bundle, optionally sign/notarize, and publish `.dmg`, `.zip`, `purept-companion-chrome-mv3.zip`, and `SHA256SUMS.txt` to GitHub Releases:

```bash
git tag v2.1.0
git push origin v2.1.0
```

Optional repository secrets (omitting them falls back cleanly to ad-hoc signing / GitHub Releases update prompts):
- **Signing:** `DEVELOPER_ID_APPLICATION`, `APPLE_DEVELOPER_ID_CERTIFICATE_BASE64`, `APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`
- **WidgetKit Provisioning (optional, requires Signing + Team ID):** `APPLE_HOST_PROVISION_PROFILE_BASE64`, `APPLE_WIDGET_PROVISION_PROFILE_BASE64` *(when configured with Developer ID signing, `release.yml` embeds `PurePTWidgetExtension.appex` and enforces `--require-widget-extension --require-widget-provisioning`; otherwise it enforces `--forbid-widget-extension` and notes the omission in release notes)*
- **Notarization:** `APPLE_NOTARY_KEY_BASE64`, `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID` *(or `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD`)*
- **Sparkle 2 Auto-Updates:** `SPARKLE_EDDSA_PRIVATE_KEY` (and optional `SPARKLE_EDDSA_PUBLIC_KEY`)
- **Homebrew Tap Sync:** `HOMEBREW_TAP_TOKEN` (fine-grained PAT on `meqiangxu/homebrew-tap`)

Local Apple Silicon (`arm64`) release packaging & manual tap sync:
```bash
./Scripts/bundle_app.sh --version 2.1.0 --build 1 --arch arm64 --output dist/PurePT.app
./Scripts/package_release.sh --app dist/PurePT.app --version 2.1.0 --output-dir dist --notarize
HOMEBREW_TAP_TOKEN=<pat> ./Scripts/sync_homebrew_tap.sh --version 2.1.0 --checksums dist/SHA256SUMS.txt --app dist/PurePT.app
```

</details>

<br />

---

<div align="center">

<img src="Assets/AppIcon.png" alt="PurePT" width="44" />

<h3>Support PurePT</h3>

<p>
  Contributions, issues, and feature requests are always welcome.<br />
  If <strong>PurePT</strong> helps your seeding setup, consider giving it a <strong>Star</strong> or supporting development.
</p>

<p>
  <a href="https://github.com/meqiangxu/PurePT"><img src="https://img.shields.io/badge/Star_on_GitHub-10B981?style=for-the-badge&logo=github&logoColor=white" alt="Star on GitHub" /></a>
  &nbsp;
  <a href="https://github.com/sponsors/meqiangxu"><img src="https://img.shields.io/badge/Sponsor_PurePT-DB2777?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="Sponsor PurePT" /></a>
  &nbsp;
  <a href="https://github.com/meqiangxu/PurePT/issues"><img src="https://img.shields.io/badge/Issues_%26_Ideas-27272A?style=for-the-badge&logo=github&logoColor=white" alt="Issues and Feature Requests" /></a>
</p>

<br />

<p>
  <a href="LICENSE">MIT License</a> · Copyright © PurePT Contributors
</p>

</div>
