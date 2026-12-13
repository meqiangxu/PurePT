<div align="center">

<img src="Assets/AppIcon.png" alt="PurePT App Icon" width="116" />

# PurePT

**A clean, native macOS BitTorrent client & Transmission GUI built for Private Trackers (PT).**

Powered by `transmission-daemon` JSON-RPC for **100% tracker whitelist compliance**, with built-in **PT Safe Mode**, **H&R guardrails**, **live throughput sparklines**, and **native Dark & Light Mode**.

[![CI](https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml/badge.svg)](https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/meqiangxu/PurePT?include_prereleases&label=Release&color=blue)](https://github.com/meqiangxu/PurePT/releases)
[![Platform](https://img.shields.io/badge/macOS-14.0%2B-0A84FF?logo=apple&logoColor=white)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-F05138?logo=swift&logoColor=white)](#build-from-source)
[![License: MIT](https://img.shields.io/badge/License-MIT-34C759.svg)](LICENSE)
[![Sponsor](https://img.shields.io/badge/Sponsor-GitHub%20Sponsors-EA4AAA?logo=githubsponsors&logoColor=white)](https://github.com/sponsors/meqiangxu)

[English](#-english) · [简体中文](#-中文说明) · [Screenshots](#-screenshots) · [Installation](#-installation) · [Shortcuts](#-keyboard-shortcuts)

</div>

---

## 📸 Screenshots

<p align="center">
  <img src="Assets/screenshots/purept-main-dark.png" alt="PurePT Main Workspace" width="100%" />
</p>
<p align="center">
  <sub><b>Main Workspace (Dark Mode)</b> — Rich torrent cards, inline tracker error banner with 1-click Retry, H&R guardrail badge, domain-tinted tracker pills, live throughput sparklines, piece map, and PT Safe + Port Open status footer.</sub>
</p>

<details>
<summary>📊 <b>View Seeding Analytics Dashboard (Lifetime &amp; Per-Tracker Breakdown)</b></summary>
<br />
<p align="center">
  <img src="Assets/screenshots/purept-analytics-dark.png" alt="PurePT Seeding Statistics" width="92%" />
</p>
</details>

---

## 🌍 English

### 💡 Why PurePT?

Private trackers (NexusPHP, Gazelle, UNIT3D) strictly enforce client whitelists and ban modified or unverified BitTorrent engines. Instead of re-implementing a BT engine, **PurePT** is a **native SwiftUI + Swift 6** frontend for **`transmission-daemon`** over its official JSON-RPC API (with **Sparkle 2** as its sole SwiftPM dependency for EdDSA-signed in-app auto-updates):

- **100% Whitelist Safe:** All peer wire traffic and tracker announces come from stock `transmission-daemon` — zero ban risk.
- **Zero-Blocker Native Performance:** Pure SwiftUI + `@Observable` + `actor` concurrency (~85 MB RAM, instant Dark/Light/Follow System switching, `.monospacedDigit()` telemetry).
- **Local & Remote Ready:** Manage a local Homebrew daemon on your Mac, or switch seamlessly between remote seedboxes, NAS, and Mac mini servers with passwords stored in **macOS Keychain**.

```mermaid
flowchart LR
  UI["🖥️ PurePT.app\nSwiftUI · Keychain · Sparklines"]
  RPC["🔐 Transmission JSON-RPC\n409 Session-ID + Basic Auth"]
  Daemon["⚙️ transmission-daemon\nLocal Mac · NAS · Seedbox"]
  PT["🛡️ Private Trackers\nDHT/PEX/LPD Off · Whitelisted"]

  UI <--> RPC <--> Daemon <--> PT
```

### ✨ Key Features

| Area | Capabilities |
| :--- | :--- |
| 🛡️ **PT Compliance & Safety** | **PT Safe Mode** auto-disables `DHT`, `PEX`, and `LPD` on connect with a live green/amber shield; automatic `passkey` / `authkey` / `token` redaction in UI; live **Port Reachability (`port-test`)** badge & disk **free-space** preflight. |
| ⏳ **H&R Guardrails** | Tracks per-torrent seeding duration & share ratio with configurable default and per-tracker rules, warning before pausing or removing H&R-protected torrents. |
| 🚨 **Tracker Error Diagnostics** | High-visibility inline red error banner directly on affected torrent rows (`error != 0` or `errorString`) with a **Static Tracker Error Dictionary** providing actionable guidance and one-click **Reannounce (Retry)**. |
| 📊 **Analytics & Sparklines** | Live 60-sample Swift Charts throughput sparklines, **Seeding Statistics** window (`⌘⇧S`) with lifetime/session totals & per-tracker seeding footprint, and a **zero-jitter** Menu Bar speed monitor. |
| 🗂️ **Power Organization** | Dynamic **Trackers** & **Labels** sidebar auto-grouping, **Cards** vs. **Compact Table** view (`⌘1` / `⌘2`), multi-select batch actions (`⌘A`, `⇧`-click, `⌘`-click), **Move Data** (`torrent-set-location`), **Tracker Editor**, **Batch Passkey/Domain Replacement**, and **Cross-Seed Directory Matching**. |
| 🔍 **Rich Inspector** | Collapsible hierarchical **Files** tree with priority & wanted toggles, **Piece Map** completion bar, **Trackers** health cards, and live **Peers** list (`ENC` / `uTP`). |
| ⚙️ **Daemon & Disk Safety** | **Daemon & Network Preferences** (peer port, encryption, speed schedules, queue & bandwidth caps), **H&R-Safe Seeding Disk Reclaimer**, and **Hardlink & Cross-Seed Deletion Guardrail**. |
| ⚡ **Automation & Polish** | Drag & drop `.torrent` parsing with pre-add file selection & directory presets, optional **Watch Folder** auto-import, **macOS Shortcuts / App Intents**, native **macOS Notifications**, **Turtle Mode** (`⌘⇧T`), **EN / ES / 简体中文** localization, and **Sparkle 2** EdDSA-signed in-app auto-updates (with GitHub Releases fallback). |

### 📋 Requirements

- **macOS 14.0 (Sonoma)** or later (Apple Silicon `arm64`)
- **`transmission-daemon`** (local via Homebrew or remote NAS / Linux / Docker)

### 📦 Installation

#### Option A: Download Release (DMG / ZIP)
1. Download `PurePT-<version>.dmg` (or `PurePT-<version>-macOS.zip`) and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/meqiangxu/PurePT/releases).
2. *(Optional)* Verify checksum:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. Open the `.dmg` and drag `PurePT.app` into `/Applications`.

#### Option B: Homebrew Cask
```bash
brew install --cask meqiangxu/tap/purept
```
To upgrade to the latest release later:
```bash
brew upgrade --cask purept
```
> Installs `transmission-cli` as a dependency. If using a local daemon, start it with `brew services start transmission-cli` (or use PurePT's built-in **First-Run Setup**).

> **Note on unsigned builds:** Releases built without Apple Developer ID notarization may trigger macOS Gatekeeper on first launch. Run `xattr -cr /Applications/PurePT.app` if prompted.

### 🛠️ Build from Source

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

### ⌨️ Keyboard Shortcuts

| Shortcut | Action | Shortcut | Action |
| :--- | :--- | :--- | :--- |
| `⌘O` | Add Torrent / Magnet | `⌘1` / `⌘2` | Cards / Compact Table View |
| `⌘I` | Toggle Inspector | `⌘⇧S` | Seeding Statistics |
| `Space` / `⌘P` | Start / Pause Selected | `⌘⇧T` | Toggle Turtle Mode |
| `⌘⇧R` | Reannounce to Tracker | `⌘⇧L` | Assign Labels |
| `⌘⇧V` | Verify Local Data | `⌘⇧M` | Move Data Location |
| `⌘R` | Refresh Now | `⌘⌫` | Remove Selected |

<details>
<summary>🚀 <b>Release &amp; Signing Pipeline (Maintainers)</b></summary>

Tagged releases (`v*`) run `.github/workflows/release.yml` on `macos-15` to lint, test, bundle, optionally sign/notarize, and publish `.dmg`, `.zip`, and `SHA256SUMS.txt` to GitHub Releases:

```bash
git tag v1.3.0
git push origin v1.3.0
```

Configure these repository secrets to enable Developer ID signing & Apple notarization (omitting them falls back to ad-hoc signing):
- **Signing:** `DEVELOPER_ID_APPLICATION`, `APPLE_DEVELOPER_ID_CERTIFICATE_BASE64`, `APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`
- **Notarization (API Key):** `APPLE_NOTARY_KEY_BASE64`, `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID` *(or Apple ID: `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD`)*
- **Sparkle 2 In-App Auto-Updates (optional):** `SPARKLE_EDDSA_PRIVATE_KEY` (base64 Ed25519 private key used to sign the release `.zip` and generate `appcast.xml`, plus derive `SUPublicEDKey` for `Info.plist`) and optional `SPARKLE_EDDSA_PUBLIC_KEY` (cross-checked against the private key when set). Omitting them falls back cleanly to GitHub Releases in-browser update prompts.
- **Homebrew Tap Sync (optional):** `HOMEBREW_TAP_TOKEN` — fine-grained PAT with `Contents: Read and write` (and `Pull requests: Read and write` if using `--mode pr`) on `meqiangxu/homebrew-tap`. Non-prerelease GitHub Releases automatically sync `Casks/purept.rb`; omitting the secret skips the sync step cleanly.

Local Apple Silicon (`arm64`) release packaging:
```bash
./Scripts/bundle_app.sh --version 1.3.0 --build 1 --arch arm64 --output dist/PurePT.app
./Scripts/package_release.sh --app dist/PurePT.app --version 1.3.0 --output-dir dist --notarize
```

Manual Homebrew Tap sync (after publishing a release):
```bash
HOMEBREW_TAP_TOKEN=<pat> ./Scripts/sync_homebrew_tap.sh --version 1.3.0 --checksums dist/SHA256SUMS.txt
```

</details>

---

## 🇨🇳 中文说明

### 💡 为什么选择 PurePT？

为了避免自研或魔改 BT 内核在私有站点被识别为非白名单客户端甚至封号，**PurePT** 选择作为 `transmission-daemon` 官方 **JSON-RPC API** 的纯原生 macOS SwiftUI 前端：

- **100% 过白名单：** 底层完全由原版 `transmission-daemon` 负责做种与汇报，通用于 NexusPHP、Gazelle、UNIT3D 等各大私有站点。
- **原生轻量体验：** 纯 Swift 6 + SwiftUI + Observation 构建，零自定义 BT 内核依赖（仅引入 **Sparkle 2** 用于 EdDSA 签名应用内自动更新），支持 **跟随系统 / 浅色 / 深色模式** 即时切换与等宽数字排版。
- **本地与远程统一管理：** 支持一键检测/启动本机 Homebrew 守护进程，也可管理多台远程 NAS / Seedbox / Mac mini，密码安全存储于 **macOS 钥匙串（Keychain）**。

### ✨ 核心特性

- **🛡️ PT 合规保护锁（PT Safe Mode）**：默认开启，连接后自动下发 `session-set` 关闭 `DHT / PEX / LPD`；侧边栏底部实时展示绿色安全盾牌、公网端口连通性检测（`port-test`）及目标磁盘可用空间预检。
- **⏳ H&R（Hit & Run）防误删保护**：自动统计做种时长与分享率，支持全局及分站 H&R 规则配置，在暂停或删除未达标种子前弹出明确风险提示。
- **🚨 行内 Tracker 错误强提示与静态错误字典**：一旦发生连接数超限、未注册种子等异常，直接在任务行内弹出高可见度红色横幅，内置常见 PT Tracker 错误字典提供可操作排查建议，并支持一键重新汇报（Retry）。
- **📊 实时速率折线图与做种统计**：侧边栏、菜单栏与检查器均内嵌 60 采样实时吞吐 Sparkline；独立「做种统计」窗口（`⌘⇧S`）按站点汇总做种体积、上传量与加权分享率；顶部菜单栏采用零抖动固定宽度速率图标。
- **🗂️ 多维度组织与双视图**：支持按 Tracker 域名与自定义标签（Labels）自动分组，支持 **卡片视图 / 紧凑表格视图**（`⌘1` / `⌘2`）一键切换、多选批量操作、**迁移数据目录（Move Data）**、**Tracker 编辑器**、**批量替换 Passkey/域名** 及 **辅种目录智能匹配（Cross-Seed）**。
- **⚙️ 守护进程与磁盘安全护栏**：支持 **守护进程与网络偏好设置**（对等端口、加密策略、分时段限速计划、队列与带宽上限）、**H&R 安全的做种空间回收器（Seeding Disk Reclaimer）** 以及 **硬链接与辅种删除防误删护栏**。
- **🔍 深度检查器**：支持树形折叠文件列表与优先级调节、分块分布图（Piece Map）、自动脱敏（`passkey=REDACTED`）的 Tracker 详情以及实时 Peer 列表。
- **⚡ 效率与本地化**：支持拖拽 `.torrent` 预选文件、监控目录自动导入、**macOS 快捷指令（Shortcuts / App Intents）**、原生 macOS 通知、限速龟速模式（`⌘⇧T`）、**英文 / 西班牙语 / 简体中文** 三语界面，以及基于 **Sparkle 2** 的 EdDSA 签名应用内自动更新（支持 GitHub Releases 回退）。

### 📦 安装使用

#### 方式一：GitHub Releases 下载（DMG / ZIP）
1. 前往 [GitHub Releases](https://github.com/meqiangxu/PurePT/releases) 下载 `PurePT-<version>.dmg`（或 `PurePT-<version>-macOS.zip`）及 `SHA256SUMS.txt`。
2. （可选）校验完整性：
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. 打开 `.dmg` 并拖入 `/Applications`。

#### 方式二：Homebrew Cask
```bash
brew install --cask meqiangxu/tap/purept
```
后续升级到最新版本：
```bash
brew upgrade --cask purept
```
> 该 Cask 会自动安装 `transmission-cli`；若使用本机守护进程，可执行 `brew services start transmission-cli` 或通过 PurePT 首次启动引导一键启动。

> **关于未签名构建：** 若构建未经 Apple Developer ID 签名与公证，首次打开可能触发 Gatekeeper 提示，可执行 `xattr -cr /Applications/PurePT.app` 后启动。

### 🛠️ 从源码构建

```bash
brew install transmission-cli
brew services start transmission-cli

./Scripts/lint.sh          # 代码规范检查（加 --fix 自动格式化）
./Scripts/run_tests.sh     # 运行单元测试
./Scripts/bundle_app.sh    # 编译 Release 版本并打包 PurePT.app
open ./PurePT.app
```

---

## 🤝 Contributing & Sponsorship

Contributions, issues, and feature requests are welcome!

If you find **PurePT** useful, consider giving it a **Star ⭐** or supporting development via **[GitHub Sponsors](https://github.com/sponsors/meqiangxu)**.

## 📄 License

Distributed under the [MIT License](LICENSE).
