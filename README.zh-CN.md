<div align="center">

<img src="Assets/AppIcon.png" alt="PurePT App Icon" width="120" />

# PurePT

**专为 Private Tracker（PT）打造的纯原生 macOS Transmission & qBittorrent 多后端客户端。**

100% 过站白名单 · 默认开启 PT 安全锁 · 多服务器 Fleet 总览 · `⌘K` 跨服快速切换

[![Release](https://img.shields.io/github/v/release/meqiangxu/PurePT?include_prereleases&label=Release&color=0A84FF&style=flat)](https://github.com/meqiangxu/PurePT/releases)
[![macOS](https://img.shields.io/badge/macOS-14.0%2B-1D1D1F?logo=apple&logoColor=white&style=flat)](#安装使用)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-F05138?logo=swift&logoColor=white&style=flat)](#开发者指南)
[![CI](https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml/badge.svg)](https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-34C759?style=flat)](LICENSE)
[![Sponsor](https://img.shields.io/badge/Sponsor-GitHub%20Sponsors-EA4AAA?logo=githubsponsors&logoColor=white&style=flat)](https://github.com/sponsors/meqiangxu)

[English](README.md) · **简体中文** &nbsp;|&nbsp; [安装使用](#安装使用) · [核心特性](#核心特性) · [连接 qBittorrent](#连接-qbittorrent) · [快捷键](#快捷键) · [更新日志](CHANGELOG.md)

<br />

<img src="Assets/screenshots/purept-main-dark.png" alt="PurePT 主界面深色模式" width="100%" />

<sub><b>主工作区（深色模式）</b> — 信息丰富的种子卡片、行内 Tracker 错误红条与一键 Retry、H&amp;R 保护角标、域名配色 Tracker 标签、实时速率折线图、分块分布图，以及底部 PT Safe 与端口状态栏。</sub>

</div>

<br />

## 为什么选择 PurePT？

NexusPHP、Gazelle、UNIT3D 等私有站点严格执行客户端白名单策略，魔改或未认证内核极易触发封号风险。**PurePT** 基于原生 **SwiftUI + Swift 6** 构建，直接驱动原版 **`transmission-daemon`** 与 **`qBittorrent` / `qbittorrent-nox`**——在不触碰任何 BT 协议实现的前提下，带来极致的 macOS 原生体验。

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🛡️ 100% 过白名单</h3>
      底层做种与汇报完全由原版 <code>transmission-daemon</code> 或 <code>qBittorrent</code> 完成，零魔改内核，零封号风险。
    </td>
    <td width="50%" valign="top">
      <h3>🔒 默认开启 PT 安全锁</h3>
      Fail-Closed 安全保护：连接后自动关闭 <code>DHT</code>、<code>PEX</code>、<code>LPD</code>，全链路脱敏 Passkey 与 <code>SID</code>，并在 H&amp;R 风险操作前强提示。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🛰️ 多服务器 Fleet 与 <code>⌘K</code></h3>
      一屏统筹本机 Mac、远程 NAS、Docker 与 Seedbox 上的 Transmission 及 qBittorrent 实例，支持 Spotlight 风格 <code>⌘K</code> 跨服秒搜。
    </td>
    <td width="50%" valign="top">
      <h3>⚡ 原生 SwiftUI · 120Hz</h3>
      纯 Swift 6 + <code>@Observable</code> + <code>PurePTCore</code> 架构，120Hz 丝滑滚动、浅色/深色即时切换、钥匙串安全存储与 Sparkle 2 自动更新。
    </td>
  </tr>
</table>

<br />

## 安装使用

**系统要求：** macOS 14.0（Sonoma）及以上（Apple Silicon `arm64`），配合本机或远程 **`transmission-daemon`** 和/或 **`qBittorrent` / `qbittorrent-nox`**（需开启 WebUI API v2）。

### Homebrew Cask *（推荐）*

```bash
brew install --cask meqiangxu/tap/purept
```

升级到最新版本：

```bash
brew upgrade --cask purept
```

### 手动下载（DMG / ZIP）

1. 前往 [GitHub Releases](https://github.com/meqiangxu/PurePT/releases) 下载 `PurePT-<version>.dmg`（或 `PurePT-<version>-macOS.zip`）。
2. *（可选）* 使用 `SHA256SUMS.txt` 校验文件完整性：
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   ```
3. 打开 `.dmg` 并将 **PurePT.app** 拖入 `/Applications`。

> [!NOTE]
> **本机守护进程：** Homebrew Cask 会一并安装 `transmission-cli` 以便本机使用；可执行 `brew services start transmission-cli` 或通过 PurePT 首次启动引导一键启动。若仅连接远程 Transmission 或 qBittorrent 服务器，无需启动本机守护进程。

> [!IMPORTANT]
> **首次打开出现「已损坏」或「无法验证开发者」提示（未签名构建）：** 由于项目目前尚未接入付费 Apple Developer ID 签名与公证，macOS 首次启动时会触发 Gatekeeper 拦截。任选以下方式即可正常打开：
>
> - **方式一：终端一键解除隔离 *（推荐，同时解决「已损坏」与「无法验证」提示）*：**
>   ```bash
>   xattr -cr /Applications/PurePT.app
>   ```
>   *（若通过 Homebrew 安装，也可直接跳过隔离标记：`brew install --cask --no-quarantine meqiangxu/tap/purept`。）*
> - **方式二：系统设置放行：** 打开 **系统设置 → 隐私与安全性**，下滑至 **安全性** 区域，找到 PurePT 提示并点击 **仍要打开**。

<br />

## 做种统计与离线历史

<div align="center">
  <img src="Assets/screenshots/purept-analytics-dark.png" alt="PurePT 做种统计仪表盘" width="96%" />
  <br />
  <sub><b>做种统计（<code>⌘⇧S</code>）</b> — 累计与会话总览、分站做种体积与加权分享率、支持离线查看的历史传输趋势（<code>24h</code> / <code>7d</code> / <code>30d</code> / <code>All Time</code>）、配额告警以及自动脱敏的 CSV / JSON 导出。</sub>
</div>

<br />

## 核心特性

### 多后端与多服 Fleet
- **双后端引擎（Transmission + qBittorrent）** — 统一 `TorrentBackend` 架构，原生支持 Transmission JSON-RPC 与 qBittorrent WebUI API v2（独立临时会话 `SID` Cookie 认证、403 自动重登与伪 Tracker 过滤）。
- **Fleet 总览与 `⌘K` 快速切换** — 按服务器按需开启后台 Fleet 监控，一屏汇总各机实时速率、任务状态与磁盘剩余空间，通过 `⌘K` 跨服搜索并直达任意种子。
- **守护进程与网络设置** — 直接管理对等端口、加密策略、分时段限速、队列与带宽上限；所有凭据仅存于 **macOS 钥匙串（Keychain）**。

### PT 合规与防误删护栏
- **PT 安全锁（PT Safe Mode）** — 默认开启且 Fail-Closed，连接后自动下发关闭 `DHT / PEX / LPD`，侧边栏实时展示端口连通性检测与磁盘可用空间预检。
- **H&R 防误删与空间回收器** — 自动追踪做种时长与分享率，支持全局与分站 H&R 规则，在暂停或删除未达标任务前强提醒，并内置 **H&R 安全的做种空间回收器**。
- **行内 Tracker 错误诊断** — 异常任务行内直接弹出高可见度红色横幅，内置常见 **PT Tracker 静态错误字典**给出排查建议，支持一键 **重新汇报（Retry）**。
- **全链路脱敏与硬链接保护** — 统一脱敏界面、日志、通知与导出中的 `passkey` / `authkey` / `token` / `SID`，并提供 **硬链接与辅种删除防误删护栏**。

### 数据分析与高效管理
- **实时速率与离线历史** — 内嵌 60 采样实时吞吐 Sparkline、零抖动菜单栏速率图标、本地持久化传输历史（离线可查）、可选配额/分享率告警，以及防公式注入的 **CSV / JSON 导出**。
- **双视图与深度检查器** — 支持按 Tracker 与标签自动分组、**卡片 / 紧凑表格视图**（`⌘1` / `⌘2`）切换、多选批量操作、树形 **文件列表**、**分块分布图（Piece Map）**、Tracker 健康卡片与实时 **Peer 列表**（`ENC` / `uTP`）。
- **PT 进阶工具** — 支持 **迁移数据目录（Move Data）**、**Tracker 编辑器**、**批量替换 Passkey/域名**、**辅种目录智能匹配（Cross-Seed）** 以及结合远程路径映射的一键 IINA / 默认播放器打开。

### 自动化与生态联动
- **PT RSS 自动订阅** — 订阅链接仅存钥匙串，支持关键词/正则（`include`/`exclude`）与体积上下限过滤、分规则目录/标签/暂停覆写、首次基线记录（不追溯历史条目）及 PT Safe Mode 校验。
- **PT 制种工具（`⌘N`）** — 原生创建 `.torrent`，默认开启 **BEP 27 `private=1`**、流式分块 SHA-1 计算、可选 `source` 标记、过滤隐藏文件与一键即时做种。
- **推送与 Webhook 引擎** — 支持 **Bark**、**Telegram**、**ntfy**、**Pushover**、**Generic Webhook** 5 大渠道及 6 种预设（标准 JSON、企业微信、飞书、钉钉、Discord、Home Assistant），密钥仅存钥匙串且自动脱敏。
- **浏览器伴侣扩展** — 支持 Chrome / Edge / Brave / Arc（MV3）与 Safari 16.4+，支持本地零凭据移交及远程 HTTPS Transmission RPC。详见 [浏览器扩展文档](Extensions/Browser/README.md)。
- **macOS 原生体验** — 支持拖拽 `.torrent` 预选文件、监控目录自动导入、**macOS 快捷指令（Shortcuts / App Intents）**、`purept://` 协议、**限速龟速模式**（`⌘⇧T`）、**EN / ES / 简体中文**三语界面，以及 **Sparkle 2** EdDSA 签名应用内自动更新。

<br />

## 架构概览

```mermaid
flowchart LR
  UI["PurePT.app\nSwiftUI · PurePTCore · Keychain"]
  TR["Transmission JSON-RPC\n/transmission/rpc · 409 Session-ID"]
  QB["qBittorrent WebUI API v2\n/api/v2 · 独立 SID Cookie"]
  Daemon["原版守护进程\n本机 Mac · NAS · Seedbox · Docker"]
  PT["Private Trackers\n关闭 DHT/PEX/LPD · 过白名单"]

  UI <--> TR <--> Daemon
  UI <--> QB <--> Daemon
  Daemon <--> PT
```

<br />

## 连接 qBittorrent

PurePT 原生支持连接桌面版 **qBittorrent** 以及 NAS / Docker / Seedbox 上的无头版 **`qbittorrent-nox`**（WebUI API v2）：

1. **在 qBittorrent 中开启 Web UI** — 打开 **设置 → Web UI**，勾选 **Web 用户界面（远程控制）**，设置登录 **用户名** 与 **密码**，并记下监听端口（默认 `8080`）。
2. **在 PurePT 中添加服务器** — 在首次启动向导选择 **远程服务器**，或打开 **设置（`⌘,`）→ 服务器 → 添加服务器**，将 **引擎** 切换为 **qBittorrent**（自动填充端口 `8080` 与路径 `/api/v2`），填入主机地址与凭据，并按需开启 **后台 Fleet 监控**。若经反向代理挂载在子路径，请填写 `/<前缀>/api/v2`。
3. **自动强制 PT Safe Mode** — 连接后，PurePT 会通过 `/api/v2/app/setPreferences` 自动关闭 `dht`、`pex`、`lsd`，并过滤 `[DHT]` / `[PeX]` / `[LSD]` 伪 Tracker。

<details>
<summary><b>后端能力差异说明（Transmission vs. qBittorrent）</b></summary>

- **迁移数据目录（Move Data）：** qBittorrent 始终会同步移动磁盘文件（仅改路径不移动文件为 Transmission 专属）。
- **文件优先级：** qBittorrent 支持 **正常 / 高**（及跳过不下载）；单任务带宽优先级与 `honorsSessionLimits` 为 Transmission 专属。
- **定时限速（Turtle Mode Schedule）：** qBittorrent 使用内置日期预设（每天、工作日、周末或单个星期几）及统一队列开关。

</details>

<br />

## 快捷键

| 快捷键 | 功能 | 快捷键 | 功能 |
| :--- | :--- | :--- | :--- |
| `⌘K` | 快速切换器（跨服搜索） | `⌘F` | 聚焦搜索框 |
| `⌘O` | 添加种子 / 磁力链接 | `⌘1` / `⌘2` | 卡片 / 紧凑表格视图 |
| `⌘N` | 创建种子（PT 制种） | `⌘⇧S` | 做种统计 |
| `⌘I` | 切换检查器 | `⌘⇧T` | 切换龟速限速模式 |
| `Space` / `⌘P` | 开始 / 暂停选中任务 | `⌘⇧L` | 分配标签 |
| `⌘⇧R` | 重新汇报 Tracker | `⌘⇧M` | 迁移数据目录 |
| `⌘⇧V` | 校验本地数据 | `⌘⌫` | 移除选中任务 |
| `⌘R` | 立即刷新 | `⌘,` | 打开设置 |
| `⌘/` | 快捷键速查表 | | |

<br />

## 开发者指南

<details>
<summary><b><code>purept://</code> URL 协议规范</b></summary>

- `purept://open`（或 `purept://`）— 激活主窗口。
- `purept://create`（或 `purept://create-torrent`）— 打开 PT 制种工具（`⌘N`）。
- `purept://add` — 打开添加种子弹窗并预填校验后的查询参数：
  - `url` | `uri` | `magnet`：`magnet:?`、`http://` 或 `https://` 目标（最长 16,384 字符，禁止控制字符）。
  - `dir` | `download-dir` | `downloadDir`：POSIX 绝对路径（禁止 `..` 路径穿越与控制字符）。
  - `labels` | `label`：逗号分隔或重复传入的标签。
  - `paused`：`1`/`true`/`yes` 或 `0`/`false`/`no`。

</details>

<details>
<summary><b>从源码构建</b></summary>

```bash
# 1. 安装并启动本机 transmission-daemon（若仅连远程服务器可跳过）
brew install transmission-cli
brew services start transmission-cli

# 2. 代码规范检查、测试与打包
./Scripts/lint.sh          # Google Swift Style 检查（加 --fix 自动格式化）
./Scripts/run_tests.sh     # 运行单元测试
./Scripts/bundle_app.sh    # 编译 Release 版本并打包 PurePT.app
open ./PurePT.app
```

</details>

<details>
<summary><b>发布与签名流水线（维护者）</b></summary>

推送 `v*` 标签将自动触发 `.github/workflows/release.yml`（`macos-15`），完成检查、测试、打包、可选签名公证，并发布 `.dmg`、`.zip`、`purept-companion-chrome-mv3.zip` 与 `SHA256SUMS.txt` 至 GitHub Releases：

```bash
git tag v2.0.0
git push origin v2.0.0
```

可选仓库 Secrets（未配置时自动平滑降级为 ad-hoc 签名 / GitHub Releases 更新提示）：
- **签名：** `DEVELOPER_ID_APPLICATION`、`APPLE_DEVELOPER_ID_CERTIFICATE_BASE64`、`APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`
- **公证：** `APPLE_NOTARY_KEY_BASE64`、`APPLE_NOTARY_KEY_ID`、`APPLE_NOTARY_ISSUER_ID` *（或 `APPLE_ID`、`APPLE_TEAM_ID`、`APPLE_APP_SPECIFIC_PASSWORD`）*
- **Sparkle 2 自动更新：** `SPARKLE_EDDSA_PRIVATE_KEY`（及可选 `SPARKLE_EDDSA_PUBLIC_KEY`）
- **Homebrew Tap 同步：** `HOMEBREW_TAP_TOKEN`（`meqiangxu/homebrew-tap` 细粒度 PAT）

本机 Apple Silicon（`arm64`）打包发布：
```bash
./Scripts/bundle_app.sh --version 2.0.0 --build 1 --arch arm64 --output dist/PurePT.app
./Scripts/package_release.sh --app dist/PurePT.app --version 2.0.0 --output-dir dist --notarize
```

手动同步 Homebrew Tap：
```bash
HOMEBREW_TAP_TOKEN=<pat> ./Scripts/sync_homebrew_tap.sh --version 2.0.0 --checksums dist/SHA256SUMS.txt
```

</details>

---

<div align="center">

欢迎提交 Issue、PR 与功能建议！  
如果 **PurePT** 对你的 PT 做种体验有所帮助，欢迎点一颗 **Star ⭐** 或通过 **[GitHub Sponsors](https://github.com/sponsors/meqiangxu)** 支持开发。

基于 [MIT License](LICENSE) 开源。

</div>
