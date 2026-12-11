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
- **Keyboard Shortcuts**: `⌘O` Add Torrent · `⌘I` Toggle Inspector · `⌘R` Refresh · `Space` Start/Pause · `⌘⌫` Remove.

### Requirements
- macOS 14.0 (Sonoma) or later (Apple Silicon native)
- `transmission-daemon` (local or remote)

### Quick Start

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

> **Note on unsigned downloads:** If you distribute or download a zip build without Apple Developer notarization, macOS Gatekeeper may quarantine it. Run `xattr -cr PurePT.app` before launching.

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

### 快速上手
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

---

## Contributing & Sponsorship
Contributions, issues, and feature requests are welcome!

If you find **PurePT** useful, consider giving it a **Star ⭐** or supporting development via **GitHub Sponsors** / **爱发电 (Afdian)**.

## License
Distributed under the [MIT License](LICENSE).
