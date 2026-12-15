<div align="center">

<img src="Assets/AppIcon.png" alt="PurePT App Icon" width="120" />

# PurePT

**A native macOS Private Tracker client for Transmission & qBittorrent.**

100% whitelist compliant · Fail-closed PT Safe Mode · Multi-server Fleet Overview · `⌘K` Quick Switcher

[![Release](https://img.shields.io/github/v/release/meqiangxu/PurePT?include_prereleases&label=Release&color=0A84FF&style=flat)](https://github.com/meqiangxu/PurePT/releases)
[![macOS](https://img.shields.io/badge/macOS-14.0%2B-1D1D1F?logo=apple&logoColor=white&style=flat)](#installation)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-F05138?logo=swift&logoColor=white&style=flat)](#developer-guide)
[![CI](https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml/badge.svg)](https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-34C759?style=flat)](LICENSE)
[![Sponsor](https://img.shields.io/badge/Sponsor-GitHub%20Sponsors-EA4AAA?logo=githubsponsors&logoColor=white&style=flat)](https://github.com/sponsors/meqiangxu)

**English** · [简体中文](README.zh-CN.md) &nbsp;|&nbsp; [Installation](#installation) · [Features](#features) · [qBittorrent Setup](#connecting-to-qbittorrent) · [Shortcuts](#keyboard-shortcuts) · [Changelog](CHANGELOG.md)

<br />

<img src="Assets/screenshots/purept-main-dark.png" alt="PurePT Main Workspace in Dark Mode" width="100%" />

<sub><b>Main Workspace (Dark Mode)</b> — Rich torrent cards, inline tracker error banner with 1-click Retry, H&R guardrail badge, domain-tinted tracker pills, live throughput sparklines, piece map, and PT Safe + Port Open status footer.</sub>

</div>

<br />

## Why PurePT?

Private trackers (NexusPHP, Gazelle, UNIT3D) enforce strict client whitelists and ban modified or unverified BitTorrent engines. PurePT is a native **SwiftUI + Swift 6** frontend for stock **`transmission-daemon`** and **`qBittorrent` / `qbittorrent-nox`**—giving you a modern macOS experience without ever touching the peer wire protocol.

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🛡️ 100% Whitelist Safe</h3>
      All peer traffic and tracker announces come from stock <code>transmission-daemon</code> or <code>qBittorrent</code>. Zero custom BT engine, zero ban risk.
    </td>
    <td width="50%" valign="top">
      <h3>🔒 PT Safe Mode by Default</h3>
      Fail-closed protection disables <code>DHT</code>, <code>PEX</code>, and <code>LPD</code> on connect, redacts passkeys &amp; <code>SID</code> cookies everywhere, and warns before H&amp;R violations.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🛰️ Multi-Server Fleet &amp; <code>⌘K</code></h3>
      Manage a local Mac daemon alongside remote NAS, Docker, and seedbox servers from one unified <b>Fleet Overview</b> with instant cross-server <code>⌘K</code> search.
    </td>
    <td width="50%" valign="top">
      <h3>⚡ Native SwiftUI · 120Hz</h3>
      Built with Swift 6, <code>@Observable</code>, and <code>PurePTCore</code> for silky 120Hz scrolling, instant Dark/Light Mode, Keychain credentials, and Sparkle 2 auto-updates.
    </td>
  </tr>
</table>

<br />

## Installation

**Requirements:** macOS 14.0 (Sonoma) or later on Apple Silicon (`arm64`), plus a local or remote **`transmission-daemon`** and/or **`qBittorrent` / `qbittorrent-nox`** (WebUI API v2).

### Homebrew Cask *(Recommended)*

```bash
brew install --cask meqiangxu/tap/purept
```

To upgrade later:

```bash
brew upgrade --cask purept
```

### Direct Download

1. Download `PurePT-<version>.dmg` (or `PurePT-<version>-macOS.zip`) from [GitHub Releases](https://github.com/meqiangxu/PurePT/releases).
2. *(Optional)* Verify the checksum with `SHA256SUMS.txt`:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. Open the `.dmg` and drag **PurePT.app** into `/Applications`.

> [!NOTE]
> **Local daemon:** The Homebrew Cask installs `transmission-cli` for optional local use. Start it with `brew services start transmission-cli` or PurePT's First-Run Setup. If you only connect to remote Transmission or qBittorrent servers, no local daemon is needed.

> [!IMPORTANT]
> **First-launch Gatekeeper warning (unsigned build):** PurePT is currently ad-hoc signed without a paid Apple Developer ID certificate, so macOS may display *"PurePT.app is damaged and can't be opened"* or *"Apple could not verify PurePT.app"*. To allow it to run:
>
> - **Option 1 — Terminal *(recommended, works for both warnings)*:**
>   ```bash
>   xattr -cr /Applications/PurePT.app
>   ```
>   *(If installing via Homebrew, you can also skip quarantine directly: `brew install --cask --no-quarantine meqiangxu/tap/purept`.)*
> - **Option 2 — System Settings:** Open **System Settings → Privacy & Security**, scroll down to **Security**, and click **Open Anyway** next to PurePT.

<br />

## Seeding Analytics

<div align="center">
  <img src="Assets/screenshots/purept-analytics-dark.png" alt="PurePT Seeding Statistics Dashboard" width="96%" />
  <br />
  <sub><b>Seeding Statistics (<code>⌘⇧S</code>)</b> — Lifetime &amp; session totals, per-tracker seeding footprint, offline transfer history charts (<code>24h</code> / <code>7d</code> / <code>30d</code> / <code>All Time</code>), quota alerts, and redacted CSV/JSON export.</sub>
</div>

<br />

## Features

### Multi-Backend & Fleet
- **Transmission & qBittorrent** — Unified `TorrentBackend` engine supporting Transmission JSON-RPC and qBittorrent WebUI API v2 (isolated ephemeral `SID` cookie auth, automatic 403 re-auth, and pseudo-tracker filtering).
- **Fleet Overview & `⌘K` Quick Switcher** — Opt-in background Fleet Monitoring aggregates live throughput, task states, and disk space across servers, with Spotlight-style `⌘K` cross-server search and navigation.
- **Daemon & Network Preferences** — Configure peer port, encryption, speed schedules, queue limits, and bandwidth caps directly from PurePT, with credentials stored exclusively in **macOS Keychain**.

### PT Safety & Diagnostics
- **PT Safe Mode (Fail-Closed)** — Automatically enforces `DHT / PEX / LPD = off` on connect for both Transmission and qBittorrent, paired with live **Port Reachability** and **free-space** preflight checks.
- **H&R Guardrails & Disk Reclaimer** — Tracks seeding duration and share ratio with global and per-tracker H&R rules, warns before pausing/deleting protected torrents, and includes an **H&R-Safe Seeding Disk Reclaimer**.
- **Inline Tracker Error Diagnostics** — Highlights tracker errors directly on affected torrent rows with a built-in **Tracker Error Dictionary** and one-click **Reannounce (Retry)**.
- **Privacy & Hardlink Protection** — Centralized redaction of `passkey`, `authkey`, `token`, and `SID` across UI, logs, notifications, and exports, plus a **Hardlink & Cross-Seed Deletion Guardrail**.

### Analytics & Power Organization
- **Live Telemetry & Offline History** — 60-sample throughput sparklines, zero-jitter Menu Bar speed monitor, persistent local transfer history viewable offline, opt-in quota/ratio alerts, and formula-safe **CSV / JSON export**.
- **Flexible Workspace & Inspector** — Dynamic Tracker & Label sidebar grouping, **Cards** vs. **Compact Table** views (`⌘1` / `⌘2`), multi-select batch actions, hierarchical **Files** tree, **Piece Map**, **Trackers** health cards, and live **Peers** (`ENC` / `uTP`).
- **PT Power Tools** — **Move Data**, **Tracker Editor**, **Batch Passkey/Domain Replacement**, **Cross-Seed Directory Matching**, and quick open in IINA / default media player with remote path mapping.

### Automation & Ecosystem
- **PT RSS Watcher** — Keychain-only feed URLs, keyword & regex (`include`/`exclude`) + size rules, per-rule directory/label/paused overrides, first-poll baseline (no retroactive downloads), and fail-closed PT Safe Mode checks.
- **PT Torrent Creator (`⌘N`)** — Native `.torrent` builder with **BEP 27 `private=1`** enabled by default, streaming chunked SHA-1 hashing, optional `source` tag, hidden-file filtering, and instant-seed handoff.
- **Push & Webhook Engine** — 5 providers (**Bark**, **Telegram**, **ntfy**, **Pushover**, **Generic Webhook**) and 6 presets (**Standard JSON**, **WeCom**, **Feishu**, **DingTalk**, **Discord**, **Home Assistant**) with Keychain secrets and redacted payloads.
- **Browser Companion Extension** — Manifest V3 extension for Chrome / Edge / Brave / Arc & Safari 16.4+ supporting zero-credential local handoff and remote HTTPS Transmission RPC. See [Browser Extension Guide](Extensions/Browser/README.md).
- **macOS Native Polish** — Drag & drop `.torrent` pre-add sheet, Watch Folder auto-import, **macOS Shortcuts / App Intents**, `purept://` URL scheme, **Turtle Mode** (`⌘⇧T`), **EN / ES / 简体中文** localization, and **Sparkle 2** EdDSA-signed auto-updates.

<br />

## Architecture

```mermaid
flowchart LR
  UI["PurePT.app\nSwiftUI · PurePTCore · Keychain"]
  TR["Transmission JSON-RPC\n/transmission/rpc · 409 Session-ID"]
  QB["qBittorrent WebUI API v2\n/api/v2 · Isolated SID Cookie"]
  Daemon["Stock Daemons\nLocal Mac · NAS · Seedbox · Docker"]
  PT["Private Trackers\nDHT/PEX/LPD Off · Whitelisted"]

  UI <--> TR <--> Daemon
  UI <--> QB <--> Daemon
  Daemon <--> PT
```

<br />

## Connecting to qBittorrent

PurePT natively connects to desktop **qBittorrent** and headless **`qbittorrent-nox`** over WebUI API v2:

1. **Enable Web UI in qBittorrent** — Open **Settings → Web UI**, enable **Web User Interface (Remote control)**, set a **Username** and **Password**, and note the listening port (default `8080`).
2. **Add the Server in PurePT** — Open **First-Run Setup (Remote Server)** or **Settings (`⌘,`) → Servers → Add Server**, switch **Engine** to **qBittorrent** (auto-fills port `8080` and path `/api/v2`), enter your host and credentials, and optionally enable **Background Fleet Monitoring**. Use `/<prefix>/api/v2` if behind a reverse proxy subpath.
3. **Automatic PT Safe Mode** — On connect, PurePT enforces `dht: false`, `pex: false`, `lsd: false` via `/api/v2/app/setPreferences` and filters `[DHT]` / `[PeX]` / `[LSD]` pseudo-trackers.

<details>
<summary><b>Engine capability differences (Transmission vs. qBittorrent)</b></summary>

- **Move Data:** qBittorrent always moves files on disk (metadata-only relinking without moving is Transmission-only).
- **File Priority:** qBittorrent supports **Normal** and **High** (plus skip/unwanted); per-torrent bandwidth priority and `honorsSessionLimits` are Transmission-only.
- **Turtle Mode Schedule:** qBittorrent uses its built-in day presets (Every Day, Weekdays, Weekends, or a single weekday) and shared queue toggle.

</details>

<br />

## Keyboard Shortcuts

| Shortcut | Action | Shortcut | Action |
| :--- | :--- | :--- | :--- |
| `⌘K` | Quick Switcher (Cross-Server Search) | `⌘F` | Focus Search |
| `⌘O` | Add Torrent / Magnet | `⌘1` / `⌘2` | Cards / Compact Table View |
| `⌘N` | Create Torrent | `⌘⇧S` | Seeding Statistics |
| `⌘I` | Toggle Inspector | `⌘⇧T` | Toggle Turtle Mode |
| `Space` / `⌘P` | Start / Pause Selected | `⌘⇧L` | Assign Labels |
| `⌘⇧R` | Reannounce to Tracker | `⌘⇧M` | Move Data Location |
| `⌘⇧V` | Verify Local Data | `⌘⌫` | Remove Selected |
| `⌘R` | Refresh Now | `⌘,` | Settings |
| `⌘/` | Keyboard Shortcuts Cheat Sheet | | |

<br />

## Developer Guide

<details>
<summary><b><code>purept://</code> URL Scheme Reference</b></summary>

- `purept://open` (or `purept://`) — Activate the main window.
- `purept://create` (or `purept://create-torrent`) — Open PT Torrent Creator (`⌘N`).
- `purept://add` — Open the Add Torrent sheet prefilled with validated query parameters:
  - `url` | `uri` | `magnet`: `magnet:?`, `http://`, or `https://` target (max 16,384 chars, no control chars).
  - `dir` | `download-dir` | `downloadDir`: absolute POSIX path (no `..` traversal or control chars).
  - `labels` | `label`: comma-separated or repeated labels.
  - `paused`: `1`/`true`/`yes` or `0`/`false`/`no`.

</details>

<details>
<summary><b>Build from Source</b></summary>

```bash
# 1. Install & start local transmission-daemon (optional if connecting to a remote server)
brew install transmission-cli
brew services start transmission-cli

# 2. Lint, test, and package PurePT.app
./Scripts/lint.sh          # Google Swift Style check (add --fix to auto-format)
./Scripts/run_tests.sh     # Run Swift Testing unit suite
./Scripts/bundle_app.sh    # Build release binary & bundle PurePT.app
open ./PurePT.app
```

</details>

<details>
<summary><b>Release &amp; Signing Pipeline (Maintainers)</b></summary>

Tagged releases (`v*`) trigger `.github/workflows/release.yml` on `macos-15` to lint, test, bundle, optionally sign/notarize, and publish `.dmg`, `.zip`, `purept-companion-chrome-mv3.zip`, and `SHA256SUMS.txt` to GitHub Releases:

```bash
git tag v2.0.0
git push origin v2.0.0
```

Optional repository secrets (omitting them falls back cleanly to ad-hoc signing / GitHub Releases update prompts):
- **Signing:** `DEVELOPER_ID_APPLICATION`, `APPLE_DEVELOPER_ID_CERTIFICATE_BASE64`, `APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`
- **Notarization:** `APPLE_NOTARY_KEY_BASE64`, `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID` *(or `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD`)*
- **Sparkle 2 Auto-Updates:** `SPARKLE_EDDSA_PRIVATE_KEY` (and optional `SPARKLE_EDDSA_PUBLIC_KEY`)
- **Homebrew Tap Sync:** `HOMEBREW_TAP_TOKEN` (fine-grained PAT on `meqiangxu/homebrew-tap`)

Local Apple Silicon (`arm64`) release packaging:
```bash
./Scripts/bundle_app.sh --version 2.0.0 --build 1 --arch arm64 --output dist/PurePT.app
./Scripts/package_release.sh --app dist/PurePT.app --version 2.0.0 --output-dir dist --notarize
```

Manual Homebrew Tap sync:
```bash
HOMEBREW_TAP_TOKEN=<pat> ./Scripts/sync_homebrew_tap.sh --version 2.0.0 --checksums dist/SHA256SUMS.txt
```

</details>

---

<div align="center">

Contributions, issues, and feature requests are welcome.  
If **PurePT** helps your seeding setup, consider giving it a **Star ⭐** or supporting development via **[GitHub Sponsors](https://github.com/sponsors/meqiangxu)**.

Distributed under the [MIT License](LICENSE).

</div>
