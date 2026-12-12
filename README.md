# PurePT

> A clean, modern native macOS (14.0+) Private Tracker (PT) client built with SwiftUI & Swift Concurrency, powered by `transmission-daemon` JSON-RPC for 100% tracker whitelist compliance.

[![License: MIT](https://img.shields.io/badge/License-MIT-emerald.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/Platform-macOS%2014.0%2B-blue.svg)](#requirements)
[![Swift: 6+](https://img.shields.io/badge/Swift-6%2B-orange.svg)](#quick-start)

[English](#english) | [中文说明](#中文说明)

---

## English

### Why PurePT?
Instead of bundling an unverified BitTorrent engine, **PurePT** acts as a lightweight, zero-dependency native SwiftUI frontend for `transmission-daemon` via its official JSON-RPC API. That means **100% tracker whitelist compliance** across NexusPHP, Gazelle, and UNIT3D private trackers—with zero ban risk.

### Key Features
- **Transmission JSON-RPC Client (`actor`)**: Automatic `409 Conflict` `X-Transmission-Session-Id` handshake & caching, optional HTTP Basic Auth, and full control over sessions, torrents, trackers, files, and peers.
- **PT Compliance Guard (PT Safe Mode)**: Enabled by default; automatically sends `session-set` on connect to disable `dht-enabled`, `pex-enabled`, and `lpd-enabled`, backed by a live green/amber shield indicator in the sidebar footer.
- **High-Visibility Tracker Errors**: Displays a red inline banner directly inside torrent rows whenever `error != 0` or `errorString` is non-empty, complete with a one-click tracker reannounce button.
- **Drag & Drop `.torrent` + Directory Presets**: Drop `.torrent` files onto the window to inspect parsed bencode metadata (title, size, file count, tracker host, private flag) and choose saved download directory presets.
- **Native Inspector & Menu Bar Monitor**: Right-side inspector (Overview, Trackers with redacted passkey URLs, Files with wanted toggles, Peers) and live `.monospacedDigit()` speeds (`↑ / ↓`) in the macOS menu bar.
- **Multi-Server Profiles**: Switch between `Local Mac` and remote daemons (e.g. `Remote Mac mini` / NAS) with live connection status dots.
- **Built-in Update Checker**: Check for new GitHub Releases directly from `PurePT -> Check for Updates...` or **Settings -> General**.
- **Keyboard Shortcuts**: `⌘O` Add Torrent · `⌘I` Toggle Inspector · `⌘R` Refresh · `Space` Start/Pause · `⌘⌫` Remove.

### Requirements
- macOS 14.0 (Sonoma) or later (Apple Silicon & Universal builds)
- `transmission-daemon` (local or remote)

### Installation

#### Option A: Download Release (DMG / ZIP)
1. Download `PurePT-<version>.dmg` (or `PurePT-<version>-macOS.zip`) and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/meqiangxu/PurePT/releases).
2. Optionally verify the checksum:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. Open the `.dmg` and drag `PurePT.app` into `/Applications`.

#### Option B: Homebrew Cask
```bash
brew install --cask ./Casks/purept.rb
```
(This also installs `transmission-cli`; run `brew services start transmission-cli` if using a local daemon.)

> **Note on unsigned builds:** Releases built without Apple Developer ID signing/notarization may be quarantined by Gatekeeper. Run `xattr -cr /Applications/PurePT.app` before launching if needed.

### Build from Source

#### 1. Start local `transmission-daemon`
```bash
brew install transmission-cli
brew services start transmission-cli
```

#### 2. Lint, Test, and Bundle `PurePT.app`
```bash
# Check Google coding style (add --fix to auto-format)
./Scripts/lint.sh

# Run unit tests
./Scripts/run_tests.sh

# Build release binary and package runnable PurePT.app
./Scripts/bundle_app.sh
open ./PurePT.app
```

### Release & Signing (Maintainers)
Tagged releases (`v*`) automatically run `.github/workflows/release.yml` on `macos-15` to lint, test, bundle, optionally sign/notarize, and publish `.dmg`, `.zip`, and `SHA256SUMS.txt` to GitHub Releases:
```bash
git tag v1.0.0
git push origin v1.0.0
```
To enable Developer ID signing and Apple notarization in CI, configure these repository secrets (when omitted, CI falls back to ad-hoc signing and skips notarization):
- Signing: `DEVELOPER_ID_APPLICATION`, `APPLE_DEVELOPER_ID_CERTIFICATE_BASE64`, `APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`
- Notarization (API Key): `APPLE_NOTARY_KEY_BASE64`, `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID` (or Apple ID equivalents: `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD`)

For local release packaging:
```bash
./Scripts/bundle_app.sh --version 1.0.0 --build 1 --arch universal --output dist/PurePT.app
./Scripts/package_release.sh --app dist/PurePT.app --version 1.0.0 --output-dir dist --notarize
```

---

## 中文说明

### 为什么做 PurePT？
为了避免自研或魔改 BT 内核导致在 PT 站被识别为非白名单客户端甚至封号，**PurePT** 选择作为 `transmission-daemon` 官方 **JSON-RPC API** 的纯原生 macOS SwiftUI 前端：
- **100% 过白名单**：底层完全由 `transmission-daemon` 负责做种与汇报，通用于 NexusPHP、Gazelle、UNIT3D 等各大私有站点。
- **零第三方依赖**：纯 SwiftUI + Observation + Swift Concurrency，体积小巧、原生支持 Dark Mode 与等宽数字排版。

### 核心特性
- **PT Safe Mode（PT 合规保护锁）**：默认开启，连接后自动下发 `session-set` 关闭 `DHT / PEX / LPD`，侧边栏底部实时显示绿色安全盾牌（若检测到异常开启则显示橙色告警并支持一键锁定）。
- **行内 Tracker 错误强提示**：一旦出现 Tracker 报错（如连接数超限、未注册种子等），直接在任务行内弹出高可见度红色横幅，并提供一键重新汇报（Reannounce）。
- **拖拽 `.torrent` 解析 + 目录预设**：把种子拖入窗口即可预览内部文件数量、体积、Tracker 域名及 Private 标记，并快速选择常用下载目录。
- **侧边检查器 & 菜单栏监控**：支持查看 Tracker（自动脱敏隐藏 `passkey`）、文件列表勾选、Peer 详情，以及菜单栏实时上下行速率与一键全部暂停/恢复。
- **应用内更新检查**：支持通过菜单栏 `PurePT -> 检查更新...` 或 **设置 -> 通用** 检查 GitHub Releases 最新版本并查看更新日志。

### 安装使用

#### 方式一：GitHub Releases 下载（DMG / ZIP）
1. 前往 [GitHub Releases](https://github.com/meqiangxu/PurePT/releases) 下载 `PurePT-<version>.dmg`（或 `PurePT-<version>-macOS.zip`）及 `SHA256SUMS.txt`。
2. 可选校验文件完整性：
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. 打开 `.dmg` 并拖入 `/Applications`。

#### 方式二：Homebrew Cask
```bash
brew install --cask ./Casks/purept.rb
```
（该 Cask 会自动安装 `transmission-cli` 依赖；若使用本机守护进程，请执行 `brew services start transmission-cli`。）

> **关于未签名构建：** 若下载的构建未经 Apple Developer ID 签名与公证，首次打开可能触发 Gatekeeper 提示，可执行 `xattr -cr /Applications/PurePT.app` 后启动。

### 从源码构建
1. 安装并启动本地 Transmission 后端（默认监听 `127.0.0.1:9091`）：
   ```bash
   brew install transmission-cli
   brew services start transmission-cli
   ```
2. 代码规范检查、运行测试与打包：
   ```bash
   ./Scripts/lint.sh
   ./Scripts/run_tests.sh
   ./Scripts/bundle_app.sh
   open ./PurePT.app
   ```

### 发布与签名公证（维护者）
推送 `v*` 标签后，`.github/workflows/release.yml` 会在 `macos-15` 上自动完成代码检查、单元测试、签名/公证（若配置 Secrets）并发布 `.dmg`、`.zip` 与 `SHA256SUMS.txt` 至 GitHub Releases：
```bash
git tag v1.0.0
git push origin v1.0.0
```
如需启用 Developer ID 签名与 Apple 公证，请在仓库 Secrets 中配置（未配置时自动降级为 Ad-hoc 签名并跳过公证）：
- 签名：`DEVELOPER_ID_APPLICATION`、`APPLE_DEVELOPER_ID_CERTIFICATE_BASE64`、`APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`
- 公证（API Key）：`APPLE_NOTARY_KEY_BASE64`、`APPLE_NOTARY_KEY_ID`、`APPLE_NOTARY_ISSUER_ID`（或使用 Apple ID：`APPLE_ID`、`APPLE_TEAM_ID`、`APPLE_APP_SPECIFIC_PASSWORD`）

---

## Contributing & Sponsorship
Contributions, issues, and feature requests are welcome!

If you find **PurePT** useful, consider giving it a **Star ⭐** or supporting development via **GitHub Sponsors** / **爱发电 (Afdian)**.

## License
Distributed under the [MIT License](LICENSE).
