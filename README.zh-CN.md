<div align="center">

<img src="Assets/AppIcon.png" alt="PurePT" width="112" />

<h1>PurePT</h1>

<p>
  <strong>专为 Private Tracker（PT）打造的原生 macOS Transmission &amp; qBittorrent 多后端客户端。</strong><br />
  <sub>100% 过站白名单 · 默认开启 PT 安全锁 · 多服务器 Fleet 总览 · <kbd>⌘</kbd> <kbd>K</kbd> 跨服快速切换</sub>
</p>

<p>
  <a href="https://github.com/meqiangxu/PurePT/releases"><img src="https://img.shields.io/github/v/release/meqiangxu/PurePT?include_prereleases&label=Release&style=flat&labelColor=18181B&color=10B981" alt="Release" /></a>
  <a href="#安装使用"><img src="https://img.shields.io/badge/macOS-14.0%2B-27272A?style=flat&labelColor=18181B&logo=apple&logoColor=white" alt="macOS 14.0+" /></a>
  <a href="#开发者指南"><img src="https://img.shields.io/badge/Swift-6.0%2B-27272A?style=flat&labelColor=18181B&logo=swift&logoColor=F05138" alt="Swift 6.0+" /></a>
  <a href="https://github.com/meqiangxu/PurePT/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/meqiangxu/PurePT/ci.yml?label=CI&style=flat&labelColor=18181B&color=10B981" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-27272A?style=flat&labelColor=18181B" alt="MIT License" /></a>
  <a href="https://github.com/sponsors/meqiangxu"><img src="https://img.shields.io/badge/Sponsor-GitHub-DB2777?style=flat&labelColor=18181B&logo=githubsponsors&logoColor=white" alt="Sponsor" /></a>
  <a href="https://chromewebstore.google.com/detail/implfiiaeamihllldkipcnbindfglmdf"><img src="https://img.shields.io/badge/Chrome%20Web%20Store-Companion-27272A?style=flat&labelColor=18181B&logo=googlechrome&logoColor=white" alt="Chrome Web Store" /></a>
  <a href="https://www.raycast.com/qiangxu2/purept"><img src="https://img.shields.io/badge/Raycast%20Store-PurePT-27272A?style=flat&labelColor=18181B&logo=raycast&logoColor=FF6363" alt="Raycast Store" /></a>
  <a href="https://www.tensorblock.co/mcp/servers/github-meqiangxu-purept-994e03d8"><img src="https://mcp-index.tensorblock.co/v1/servers/github-meqiangxu-purept-994e03d8/badge.svg" alt="Indexed on TensorBlock MCP Index" /></a>
</p>

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong>
  &nbsp;&nbsp;│&nbsp;&nbsp;
  <a href="#安装使用">安装使用</a> · <a href="#核心特性">核心特性</a> · <a href="#连接-qbittorrent">qBittorrent</a> · <a href="#快捷键">快捷键</a> · <a href="CHANGELOG.md">更新日志</a>
</p>

<br />

<img src="Assets/readme/showcase-demo.gif" alt="PurePT 核心流程演示" width="100%" />

<sub><b>核心流程演示</b> — 实时速率折线图、一键重试 Tracker 报错、<kbd>⌘</kbd> <kbd>K</kbd> 跨 Transmission / qBittorrent 秒搜切换、紧凑表格视图（<kbd>⌘</kbd> <kbd>2</kbd>）与多服务器 Fleet 总览。</sub>

</div>

<br />

## 为什么选择 PurePT

NexusPHP、Gazelle、UNIT3D 等私有站点严格执行客户端白名单策略。**PurePT** 不魔改任何 BT 内核，而是基于原生 **SwiftUI + Swift 6** 直接驱动原版 **`transmission-daemon`** 与 **`qBittorrent` / `qbittorrent-nox`**——在保持 100% 合规的同时，带来流畅优雅的 macOS 原生体验。

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>100% 过白名单</strong><br />
      <sub>做种与汇报完全由原版 <code>transmission-daemon</code> 或 <code>qBittorrent</code> 完成，零魔改内核，零封号风险。</sub>
    </td>
    <td width="50%" valign="top">
      <strong>默认开启 PT 安全锁</strong><br />
      <sub>Fail-Closed 安全保护：连接即关 <code>DHT</code>、<code>PEX</code>、<code>LPD</code>，全链路脱敏 Passkey 与 <code>SID</code>，操作前自动拦截 H&amp;R 风险。</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>多服务器 Fleet 与 <kbd>⌘</kbd> <kbd>K</kbd></strong><br />
      <sub>一屏统筹本机 Mac、远程 NAS、Docker 与 Seedbox 上的 Transmission 及 qBittorrent，支持跨服秒搜、带安全校验的跨服批量操作，以及 LAN / VPN / 远程地址自动切换。</sub>
    </td>
    <td width="50%" valign="top">
      <strong>原生 SwiftUI · 120Hz</strong><br />
      <sub>纯 Swift 6 + <code>@Observable</code> + <code>PurePTCore</code> 架构，120Hz 丝滑滚动、深浅色切换、钥匙串加密与 Sparkle 2 自动更新。</sub>
    </td>
  </tr>
</table>

<br />

## 安装使用

系统要求：**macOS 14.0（Sonoma）及以上**（Apple Silicon `arm64`），配合本机或远程 **`transmission-daemon`** 和/或 **`qBittorrent` / `qbittorrent-nox`**（WebUI API v2）。

### Homebrew Cask *（推荐）*

```bash
brew install --cask meqiangxu/tap/purept
```

后续升级执行 `brew upgrade --cask purept`。

### 手动下载

前往 **[GitHub Releases](https://github.com/meqiangxu/PurePT/releases)** 下载 `PurePT-<version>.dmg`（或 `.zip`），可选执行 `shasum -a 256 -c SHA256SUMS.txt --ignore-missing` 校验完整性，然后将 **PurePT.app** 拖入 `/Applications`。

> [!NOTE]
> **已签名并通过 Apple 公证（`v2.5.0+`）：** 官方 GitHub Releases 与 Homebrew Cask 构建已接入 **Developer ID 签名与 Apple 公证**（无需再执行 `xattr -cr`），并支持 **Sparkle 2 EdDSA 签名自动更新**。从早期 ad-hoc 版本升级的用户可保留全部设置与钥匙串条目（详见[开发者指南](#开发者指南)中的「首次升级至 Developer ID 签名版本」说明）。

> [!NOTE]
> Homebrew Cask 会自动安装 `transmission-cli` 以便本机使用（`brew services start transmission-cli` 或通过首次启动向导一键启动）。若仅连接远程 Transmission 或 qBittorrent 服务器，无需启动本机守护进程。

<br />

## 做种统计与离线历史

<div align="center">

<img src="Assets/readme/showcase-analytics.png" alt="PurePT 做种统计仪表盘" width="100%" />

</div>

<table>
  <tr>
    <td width="33.3%" align="center" valign="top">
      <strong>离线传输历史</strong><br />
      <sub>按服务器本地持久化 72h 逐时 + 365d 逐日数据，支持 <code>24h</code> / <code>7d</code> / <code>30d</code> / <code>All Time</code>。</sub>
    </td>
    <td width="33.3%" align="center" valign="top">
      <strong>分站做种透视</strong><br />
      <sub>做种体积、累计与会话净上传、加权分享率，支持一键跳回主窗口按站点筛选。</sub>
    </td>
    <td width="33.3%" align="center" valign="top">
      <strong>配额告警与导出</strong><br />
      <sub>可选配额与分享率告警，支持自动脱敏且防公式注入的 <code>CSV</code> / <code>JSON</code> 导出。</sub>
    </td>
  </tr>
</table>

<br />

## 核心特性

<table>
  <tr>
    <td width="50%" valign="top">
      <h4>多后端与多服 Fleet</h4>
      <ul>
        <li><b>Transmission &amp; qBittorrent</b> — 原生支持 JSON-RPC 与 WebUI API v2（独立 <code>SID</code> Cookie 认证、403 自动重登与伪 Tracker 过滤）。</li>
        <li><b>Fleet 总览与 <kbd>⌘</kbd> <kbd>K</kbd></b> — 按需开启多服后台监控，支持 Spotlight 风格跨服搜索与直达。</li>
        <li><b>跨服批量操作与操作历史</b> — 先预览再对多台服务器批量执行，每个任务都会重新校验 PT 安全模式与 H&amp;R；结果不确定的操作会在重试前先与服务器核对。</li>
        <li><b>多服导入与地址切换</b> — 一次导入同时审查并发往多台指定服务器；同一服务器可在 LAN、VPN 与远程地址间自动重连；支持从不含密码的<a href="docs/CONNECTION_LIST_FORMAT.md">连接列表</a>导入现有服务器。</li>
        <li><b>守护进程与网络配置</b> — 直接调整端口、加密、定时限速与队列上限；所有凭据仅存于 <b>macOS 钥匙串</b>。</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h4>PT 合规与防误删护栏</h4>
      <ul>
        <li><b>PT 安全锁（Fail-Closed）</b> — 连接自动关闭 <code>DHT / PEX / LPD</code>，实时监测端口连通性与磁盘可用空间。</li>
        <li><b>H&amp;R 护栏与空间回收器</b> — 全局及分站 H&amp;R 规则、暂停/删除前风险拦截，以及 <b>H&amp;R 安全的做种空间回收器</b>。</li>
        <li><b>Tracker 错误诊断字典</b> — 行内红色横幅展示原因与排查建议，一键 <b>重新汇报（Retry）</b>。</li>
        <li><b>全链路脱敏与硬链接保护</b> — 自动脱敏 <code>passkey</code> / <code>token</code> / <code>SID</code>，防止误删硬链接与辅种文件。</li>
      </ul>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h4>高效工作区与进阶工具</h4>
      <ul>
        <li><b>双视图与深度检查器</b> — <b>卡片 / 紧凑表格</b>（<kbd>⌘</kbd> <kbd>1</kbd> / <kbd>⌘</kbd> <kbd>2</kbd>）、按站点/标签分组、树形文件列表、分块图与实时 Peer（<code>ENC</code> / <code>uTP</code>）。</li>
        <li><b>Tracker 与辅种工具</b> — 迁移数据目录、Tracker 编辑器、<b>批量替换 Passkey/域名</b> 及辅种目录智能匹配。</li>
        <li><b>实时监控与播放</b> — 60 采样吞吐折线图、零抖动菜单栏速率图标，以及结合远程路径映射的一键 IINA 播放。</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h4>自动化与生态联动</h4>
      <ul>
        <li><b>PT RSS 自动订阅</b> — 订阅链接仅存钥匙串，支持关键词/正则 + 体积规则、首次基线记录与 PT Safe Mode 校验。</li>
        <li><b>PT 制种工具（<kbd>⌘</kbd> <kbd>N</kbd>）</b> — 原生创建 <code>.torrent</code>，默认开启 BEP 27 <code>private=1</code>、流式 SHA-1 与一键即时做种。</li>
        <li><b>推送与 Webhook</b> — Bark、Telegram、ntfy、Pushover 与通用 Webhook（企业微信、飞书、钉钉、Discord、Home Assistant），载荷全脱敏。</li>
        <li><b>浏览器扩展与原生生态</b> — <a href="https://chromewebstore.google.com/detail/implfiiaeamihllldkipcnbindfglmdf">Chrome 应用商店</a> / Edge / Arc 与 Safari <a href="Extensions/Browser/README.md">伴侣扩展</a>、监控目录、快捷指令、<code>purept://</code> 协议、中/英/西三语与 Sparkle 2 更新。</li>
        <li><b>MCP 服务、CLI、Raycast 与 WidgetKit</b> — 本地 stdio <code>purept-mcp</code>（Claude Desktop、Cursor、Codex）、可脚本化 <code>purept</code> CLI、5 命令 <a href="https://www.raycast.com/qiangxu2/purept">Raycast 商店</a>（<a href="Extensions/Raycast/README.md">文档</a>），以及内置 <a href="Extensions/Widget/README.md">macOS WidgetKit</a> 桌面小组件。详见<a href="#开发者指南">开发者指南</a>。</li>
      </ul>
    </td>
  </tr>
</table>

<br />

## 架构概览

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/readme/architecture-zh-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="Assets/readme/architecture-zh-light.svg" />
    <img alt="PurePT 多后端架构" src="Assets/readme/architecture-zh-dark.svg" width="100%" />
  </picture>
</div>

<br />

## 连接 qBittorrent

PurePT 原生支持连接桌面版 **qBittorrent** 以及 NAS / Docker / Seedbox 上的无头版 **`qbittorrent-nox`**（WebUI API v2）：

1. **开启 Web UI** — 打开 qBittorrent **设置 → Web UI**，勾选 **Web 用户界面（远程控制）**，设置 **用户名** 与 **密码**，记下监听端口（默认 `8080`）。
2. **在 PurePT 中添加服务器** — 在首次启动向导选择 **远程服务器**，或进入 **设置（<kbd>⌘</kbd> <kbd>,</kbd>）→ 服务器 → 添加服务器**，将 **引擎** 切换为 **qBittorrent**（自动填充端口 `8080` 与 `/api/v2`），填入主机与凭据，按需开启 **后台 Fleet 监控**。反向代理子路径请填写 `/<前缀>/api/v2`。
3. **自动强制 PT Safe Mode** — 连接后自动通过 `/api/v2/app/setPreferences` 关闭 `dht`、`pex`、`lsd`，并过滤 `[DHT]` / `[PeX]` / `[LSD]` 伪 Tracker。

<details>
<summary><b>Transmission 与 qBittorrent 能力差异对比</b></summary>
<br />

| 能力项 | Transmission | qBittorrent |
| :--- | :--- | :--- |
| **迁移数据目录（Move Data）** | 支持移动文件或仅更新路径 | 始终同步移动磁盘文件 |
| **文件优先级** | 低 / 正常 / 高 + 跳过 | 正常 / 高 + 跳过 |
| **单任务带宽优先级 / 覆盖全局限速** | 支持 | 仅 Transmission |
| **定时限速（Turtle Mode Schedule）** | 自定义星期组合 | 内置预设（每天、工作日、周末或单日） |

</details>

<br />

## 快捷键

| 快捷键 | 功能 | 快捷键 | 功能 |
| :--- | :--- | :--- | :--- |
| <kbd>⌘</kbd> <kbd>K</kbd> | 快速切换器（跨服搜索） | <kbd>⌘</kbd> <kbd>F</kbd> | 聚焦搜索框 |
| <kbd>⌘</kbd> <kbd>O</kbd> | 添加种子 / 磁力链接 | <kbd>⌘</kbd> <kbd>1</kbd> / <kbd>2</kbd> | 卡片 / 紧凑表格视图 |
| <kbd>⌘</kbd> <kbd>N</kbd> | 创建种子（PT 制种） | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>S</kbd> | 做种统计 |
| <kbd>⌘</kbd> <kbd>I</kbd> | 切换检查器 | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>T</kbd> | 切换龟速限速模式 |
| <kbd>Space</kbd> / <kbd>⌘</kbd> <kbd>P</kbd> | 开始 / 暂停选中任务 | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>L</kbd> | 分配标签 |
| <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>R</kbd> | 重新汇报 Tracker | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>M</kbd> | 迁移数据目录 |
| <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>V</kbd> | 校验本地数据 | <kbd>⌘</kbd> <kbd>⌫</kbd> | 移除选中任务 |
| <kbd>⌘</kbd> <kbd>R</kbd> | 立即刷新 | <kbd>⌘</kbd> <kbd>,</kbd> | 打开设置 |
| <kbd>⌘</kbd> <kbd>/</kbd> | 快捷键速查表 | | |

<sub><i>以上为常用快捷键 — 在 PurePT 中按 <kbd>⌘</kbd> <kbd>/</kbd> 查看完整速查表（含 <kbd>⌘</kbd> <kbd>A</kbd>、<kbd>↩</kbd>、<kbd>Esc</kbd> 与 <kbd>↑</kbd>/<kbd>↓</kbd>/<kbd>⇧↑</kbd>/<kbd>⇧↓</kbd> 选择导航）。</i></sub>

<br />

## 开发者指南

<details>
<summary><b>macOS 快捷指令与 App Intents</b></summary>
<br />

PurePT 为 **快捷指令（Shortcuts）** 与 **Siri** 提供 6 个无头 App Intents（`openAppWhenRun = false`，执行时不会唤起主窗口）：

- **Toggle Turtle Mode（切换龟速模式）** — 切换当前活跃服务器的 Alt-Speed 状态。
- **Set Turtle Mode（设置龟速模式）** — 显式启用、禁用或切换 Alt-Speed。
- **Pause All Torrents（暂停全部任务）** — 暂停活跃任务（默认启用 **跳过受 H&amp;R 保护的任务**）。
- **Resume All Torrents（恢复全部任务）** — 恢复已暂停任务（恢复前校验 PT Safe Mode）。
- **Get Transfer Status（获取传输状态）** — 返回实时上传/下载速率、活跃任务数、龟速模式与 PT Safe Mode 状态。
- **Switch Server Profile（切换服务器配置）** — 切换 PurePT 当前选中的已保存服务器。

</details>

<details>
<summary><b><code>purept://</code> URL 协议规范</b></summary>
<br />

- `purept://open`（或 `purept://`）— 激活主窗口。
- `purept://status` — 激活主窗口并退出 Fleet 总览，显示当前活跃服务器的实时传输状态。
- `purept://errors` — 激活主窗口并筛选出报错的种子。
- `purept://create`（或 `purept://create-torrent`）— 打开 PT 制种工具（<kbd>⌘</kbd> <kbd>N</kbd>）。
- `purept://add` — 打开添加种子弹窗并预填校验后的查询参数：
  - `url` | `uri` | `magnet`：`magnet:?`、`http://` 或 `https://` 目标（最长 16,384 字符，禁止控制字符）。
  - `dir` | `download-dir` | `downloadDir`：POSIX 绝对路径（禁止 `..` 路径穿越与控制字符）。
  - `labels` | `label`：逗号分隔或重复传入的标签。
  - `paused`：`1`/`true`/`yes` 或 `0`/`false`/`no`。

</details>

<details>
<summary><b>从源码构建</b></summary>
<br />

**开发前置条件：**
- 推荐使用 **macOS 14+ 与完整 Xcode（Swift 6+）**（与 `macos-15` CI 环境一致；`bundle_app.sh --require-appintents` 与 Safari Web Extension 转换依赖完整 Xcode）。
- **仅安装 Command Line Tools 的 Mac（Swift 6+）** 也可进行本地开发：当 SwiftPM 出现 `PackageDescription` 清单不匹配或缺少 `Testing` 模块，且 `/Library/Developer/CommandLineTools` 下存在 `Testing.framework`、运行时库目录与 testing 插件时，`./Scripts/run_tests.sh` 会自动回退到直接 `swiftc` 运行器。未安装 Xcode 时运行 `./Scripts/bundle_app.sh` 请省略 `--require-appintents`。
- **可选：** 安装 `transmission-cli`（及 `qBittorrent` / `qbittorrent-nox`）用于真实守护进程集成测试（`--require-integration` / `--require-qbittorrent-integration`）；安装 Node.js / `npm` 用于 `Extensions/Raycast`。

```bash
# 1. 安装并启动本机 transmission-daemon（仅连接远程服务器可跳过）
brew install transmission-cli
brew services start transmission-cli

# 2. 规范检查、测试与打包
./Scripts/lint.sh          # Google Swift Style 检查（加 --fix 自动格式化）
./Scripts/run_tests.sh     # 运行单元测试（已安装守护进程时同时运行集成测试；加 --unit-only 仅跑单测）
./Scripts/bundle_app.sh    # 编译 Release 版本并打包 PurePT.app
open ./PurePT.app
```

</details>

<details>
<summary><b>v2.1 生态：MCP 服务（<code>purept-mcp</code>）、CLI（<code>purept</code>）、WidgetKit 与 Raycast</b></summary>
<br />

`PurePT.app` 在 `Contents/Helpers/` 内置两个基于 `PurePTAutomationService` 的隐私安全自动化工具，统一执行 Passkey / Cookie 脱敏、默认关闭发现协议的 PT 安全模式与 H&amp;R 暂停防护（`bundle_app.sh` 会在 SwiftPM 与直接 `swiftc` 构建中通过 `__TEXT,__info_plist` 写入 `--version`；未经过打包、不含内嵌元数据的独立 `swift build` 二进制回退到 `PurePTBuildInfo.defaultVersion`）：

- **`purept-mcp`（面向 Claude Desktop、Cursor、Codex 的本地 stdio MCP 服务）：**
  位于 `/Applications/PurePT.app/Contents/Helpers/purept-mcp`（Homebrew 亦会软链接至 `/opt/homebrew/bin/purept-mcp`）。提供 7 个隐私安全工具（`purept_list_servers`、`purept_list_torrents`、`purept_diagnose_errors`、`purept_find_reclaimable_seeds`、`purept_reannounce`、`purept_toggle_turtle_mode`、`purept_pause_torrents`）。`purept_list_servers` 不接受参数；其余 6 个工具支持可选 `"server"` 参数（匹配 UUID、不区分大小写的精确名称，或名称/地址的唯一子串；省略时使用当前活跃服务器，无已保存配置时回退至 `Local Mac` `127.0.0.1:9091/transmission/rpc`）。

  - **Claude Desktop**（`~/Library/Application Support/Claude/claude_desktop_config.json`）与 **Cursor**（`~/.cursor/mcp.json` 或项目 `.cursor/mcp.json`）：
    ```json
    {
      "mcpServers": {
        "purept": {
          "command": "/Applications/PurePT.app/Contents/Helpers/purept-mcp"
        }
      }
    }
    ```
  - **Codex**（`~/.codex/config.toml` 或受信任项目的 `.codex/config.toml`）：
    ```toml
    [mcp_servers.purept]
    command = "/Applications/PurePT.app/Contents/Helpers/purept-mcp"
    ```
    或通过 Codex CLI 添加：
    ```bash
    codex mcp add purept -- /Applications/PurePT.app/Contents/Helpers/purept-mcp
    ```
  - **Glama MCP 目录：**
    已收录于 [Glama（`meqiangxu/PurePT`）](https://glama.ai/mcp/servers/meqiangxu/PurePT)，可在线查看服务信息、协议与维护评分。

    [![PurePT MCP server – quality and maintenance score on Glama](https://glama.ai/mcp/servers/meqiangxu/PurePT/badges/score.svg)](https://glama.ai/mcp/servers/meqiangxu/PurePT)

- **`purept` CLI（`/Applications/PurePT.app/Contents/Helpers/purept`，Homebrew 软链接 `/opt/homebrew/bin/purept`）：**
  各子命令及参数如下：
  - `servers [--json]` — 列出已保存服务器（无已保存配置时返回默认 `Local Mac` 条目）。**不接受 `--server` 参数**（传入会以退出码 `2` 报错）。
  - `status [--server <name|id>] [--json]` — 查看实时速率、PT Safe Mode 状态、龟速模式、错误数与 H&amp;R 倒计时。
  - `errors [--server <name|id>] [--json]` — 诊断 Tracker 与本地种子错误（已脱敏）。
  - `turtle [status|on|off|toggle] [--server <name|id>] [--json]` — 查询或切换龟速模式（`enable`/`disable` 等价于 `on`/`off`；省略模式默认 `status`）。
  - `add <file.torrent|magnet:?...> [--server <name|id>] [--dir <path>] [--paused] [--label <tag> | --labels <tags>] [--json]` — 同时支持 `http://` 与 `https://` 种子链接。仅当已启用 PT Safe Mode 且未指定 `--paused` 时，CLI 才会在添加前执行校验。
  - `reannounce [<id>...] [--errors] [--server <name|id>] [--json]` — 必须至少提供一个 `<id>` 或 `--errors`；受单任务冷却限流保护。
  - `version | --version | -v` 与 `help | --help | -h`

  **默认服务器行为：** 省略 `--server` 时作用于 PurePT 当前选中的活跃服务器（无选中项时依次回退至首个已保存配置或 `Local Mac` `127.0.0.1:9091/transmission/rpc`）。`--server` 支持 UUID、不区分大小写的精确名称，或名称/地址的唯一子串（若取值以 `-` 开头请写作 `--server=<value>`）。

  ```bash
  # 列出服务器（注意 `servers` 不接受 --server）
  /Applications/PurePT.app/Contents/Helpers/purept servers --json

  # 查看活跃服务器或指定服务器状态
  /Applications/PurePT.app/Contents/Helpers/purept status
  /Applications/PurePT.app/Contents/Helpers/purept status --server "Seedbox" --json

  # 诊断并重汇报错种子，或切换龟速模式
  /Applications/PurePT.app/Contents/Helpers/purept errors --server "Seedbox"
  /Applications/PurePT.app/Contents/Helpers/purept reannounce --errors --server "Seedbox"
  /Applications/PurePT.app/Contents/Helpers/purept turtle toggle --server "Seedbox"

  # 以暂停状态添加磁力链接并指定目录与标签
  /Applications/PurePT.app/Contents/Helpers/purept add "magnet:?xt=urn:btih:<hash>" \
    --dir "/path/to/downloads" --label "Movies" --paused
  ```

- **macOS 桌面小组件（`PurePTWidget`）：**
  提供小号、中号与大号桌面/通知中心 WidgetKit 小组件（`Contents/PlugIns/PurePTWidgetExtension.appex`），读取 `0o600` 权限脱敏快照（`WidgetSnapshotStore`），展示实时速度、PT 安全状态、龟速模式、异常摘要与 H&amp;R 倒计时。**分发支持说明：** 官方 GitHub Releases 与 Homebrew Cask 签名公证版（`v2.5.0+`）已内置配置 `<TEAM_ID>.group.com.purept.shared` App Group 描述文件（同时覆盖 `com.purept.app` 与 `com.purept.app.widget`）的 `PurePTWidgetExtension.appex`。本地 ad-hoc 或未配置描述文件的构建不包含 `PurePTWidgetExtension.appex`。PurePT 优先使用 macOS 返回的 App Group 容器地址保存本地快照，仅在未返回地址时才使用 Application Support 目录。WidgetKit 权限模板（`Extensions/Widget/PurePT.entitlements`、`Extensions/Widget/PurePTWidget.entitlements`）仅声明 `com.apple.security.application-groups`，**不会**为应用或辅助工具配置共享 Keychain Access Group。详见 [`Extensions/Widget/README.md`](Extensions/Widget/README.md)。
- **Raycast 扩展（`Extensions/Raycast`）：**
  **安装：** [从 Raycast Store 安装 PurePT 扩展](https://raycast.com/qiangxu2/purept)。需安装 PurePT macOS 版，并确保本机可使用其内置 `purept` CLI。

  通过本机 `purept` CLI 与 `purept://` 路由提供 **5 个命令**（**不包含**通用种子搜索功能）：
  - `status`（**PurePT Status**）— 实时速率、PT Safe Mode 状态、错误计数与 H&amp;R 倒计时。
  - `errors`（**PurePT Tracker Errors**）— 脱敏后的 Tracker 与本地种子错误诊断。
  - `toggle-turtle`（**Toggle PurePT Turtle Mode**）— 切换龟速限速，不修改 DHT/PEX/LPD 开关。
  - `reannounce-errors`（**Re-announce Errored Torrents**）— 对报错种子执行带冷却限流的重新汇报。
  - `add-torrent`（**Add Torrent to PurePT**）— 通过 `purept add` 添加 `magnet:?`、`http://`/`https://` 或本地 `.torrent` 文件（`magnet:?`/`http://`/`https://` 亦可直接通过 `purept://add` 打开）。

  可选扩展设置项：`cliPath`（默认查找 `PurePT.app/Contents/Helpers/purept` 或 `PATH`）与 `defaultServer`（服务器名称或 UUID）。本地开发及手动导入步骤见 [`Extensions/Raycast/README.md#development--offline-verification`](Extensions/Raycast/README.md#development--offline-verification)。

**钥匙串访问与无头 MCP 宿主：**
- **默认发布流水线与自定义签名配置的区别：** 无论 `.github/workflows/release.yml` 还是 `Scripts/bundle_app.sh`，当前均**不会**为 `PurePT.app`、`Contents/Helpers/purept` 或 `Contents/Helpers/purept-mcp` 写入 `keychain-access-groups` 权限——即便启用了 Developer ID 签名与 WidgetKit App Group 描述文件也是如此（`bundle_app.sh` 签发辅助工具时不传 `--entitlements`，`Extensions/Widget/*.entitlements` 亦仅声明 `com.apple.security.application-groups`）。`KeychainCredentialStore` **仅**在你于默认发布流程之外自行使用带匹配 `keychain-access-groups`（`<TEAM_ID>.com.purept.shared`）权限的证书/描述文件对主应用与各个辅助工具分别签名时，才会启用 Data Protection Keychain 共享。单独设置 `PUREPT_KEYCHAIN_ACCESS_GROUP` 仅指定查询的组名，**不会**授予权限（缺少权限时会回退至登录钥匙串）。
- **Ad-hoc / 自编译 / Homebrew / 默认发布版本的按二进制 ACL 恢复步骤：** 凭据存储在登录钥匙串中（条目名称为 `PurePT Server RPC Password`，按服务器 UUID 分别存储），macOS 会将 ACL 绑定到各个可执行文件的 CDHash。**授权 `purept` 不会同时授权 `purept-mcp`**，请按实际使用的二进制分别授权：

  请授权实际调用的可执行文件。在终端和钥匙串访问中，都要把下方示例路径替换为实际的 CLI 路径（Raycast 若配置了 `cliPath` 就使用该值）和 MCP 宿主的 `command` 路径。

  1. **授权 `purept`（CLI / Raycast）：** 在交互式 **终端 (Terminal)** 中执行以下命令并在系统弹窗中点击 **始终允许 (Always Allow)**（若存有密码的服务器不是当前活跃服务器，请追加 `--server "<name|id>"`）：
     ```bash
     /Applications/PurePT.app/Contents/Helpers/purept status
     ```
  2. **授权 `purept-mcp`（Claude Desktop / Cursor / Codex）：** 单独在交互式 **终端 (Terminal)** 中执行一次只读 stdio JSON-RPC 调用并点击 **始终允许 (Always Allow)**（若目标服务器不是当前活跃服务器，请在 `"arguments"` 内加上 `"server":"<name|id>"`）：
     ```bash
     printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"purept_list_torrents","arguments":{"limit":1}}}' \
       | /Applications/PurePT.app/Contents/Helpers/purept-mcp
     ```
     *（若无头宿主报 `errSecInteractionNotAllowed (-25308)`，请对报错的那个二进制与对应服务器重复上述步骤。`purept_list_servers` 与无密码的本机守护进程不会读取钥匙串 RPC 密码。）*
  3. **图形界面备选方式：** 打开 **钥匙串访问 (Keychain Access)**，找到 **账户 (Account)** 等于目标服务器 UUID 的 **`PurePT Server RPC Password`** 条目，进入 **访问控制 (Access Control)**，分别添加 `/Applications/PurePT.app/Contents/Helpers/purept` 和/或 `/Applications/PurePT.app/Contents/Helpers/purept-mcp` 并保存。
  4. **升级或重编译后：** 每次升级或重新自编译 ad-hoc 版本（CDHash 会变化）后，需对**每个**用到钥匙串凭据的二进制分别重新授权。

**首次升级至 Developer ID 签名版本（Ad-hoc → 签名版）：**
- **直接升级并保留设置：** 通过 DMG、Homebrew 或 Sparkle 用首个 Developer ID 签名版替换 ad-hoc `PurePT.app` 时，Bundle ID（`com.purept.app`）、`UserDefaults` 域、传输历史与钥匙串服务/账户 UUID 均保持不变，无需迁移归档。
- **不静默覆盖钥匙串、不弹窗死循环：** 若签名身份变化后 macOS 拒绝读取旧的登录钥匙串条目，PurePT 仅暂停受影响的服务器、RSS 订阅或推送通道，并显示 **钥匙串访问恢复** 横幅，提供单次 **重试访问** 与显式 **替换** 操作。健康的服务器、订阅和通道继续正常运行，修改无关元数据不会清空已保存的凭据。
- **可选备份提示：** 导出的配置备份有意不包含钥匙串凭据；如需提前记录，请保存到密码管理器。
- **手动回退：** 如原位升级遇到异常，可从 GitHub Releases 下载已签名的 DMG 覆盖 `/Applications/PurePT.app`，无需关闭 Gatekeeper 或删除 `~/Library/Preferences/com.purept.app.plist`。
- **发布核查清单（维护者）：** 首个 Developer ID 版本发布前，需在隔离账户下实测 ad-hoc → Developer ID 升级（服务器密码、RSS 订阅 URL、推送密钥、`purept` 与 `purept-mcp`），并确认 Sparkle `SUPublicEDKey` 保持不变。

</details>

<details>
<summary><b>发布与签名流水线（维护者）</b></summary>
<br />

推送 `v*` 标签自动触发 `.github/workflows/release.yml`（`macos-15`），完成检查、测试、打包、可选签名公证，并发布 `.dmg`、`.zip`、`purept-companion-chrome-mv3.zip` 与 `SHA256SUMS.txt` 至 GitHub Releases：

```bash
git tag -a v2.6.0 -m "Release v2.6.0"
git push origin v2.6.0
```

可选仓库 Secrets（未配置时自动平滑降级为 ad-hoc 签名 / GitHub Releases 更新提示）：
- **签名：** `DEVELOPER_ID_APPLICATION`、`APPLE_DEVELOPER_ID_CERTIFICATE_BASE64`、`APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`
- **WidgetKit 描述文件（可选，需同时配置签名与 Team ID）：** `APPLE_HOST_PROVISION_PROFILE_BASE64`、`APPLE_WIDGET_PROVISION_PROFILE_BASE64` *（与 Developer ID 签名同时配置时，`release.yml` 会嵌入 `PurePTWidgetExtension.appex` 并强制执行 `--require-widget-extension --require-widget-provisioning`；否则强制执行 `--forbid-widget-extension` 并在 Release 说明中标注未内置小组件）*
- **公证：** `APPLE_NOTARY_KEY_BASE64`、`APPLE_NOTARY_KEY_ID`、`APPLE_NOTARY_ISSUER_ID` *（或 `APPLE_ID`、`APPLE_TEAM_ID`、`APPLE_APP_SPECIFIC_PASSWORD`）*
- **Sparkle 2 自动更新：** `SPARKLE_EDDSA_PRIVATE_KEY`（及可选 `SPARKLE_EDDSA_PUBLIC_KEY`）
- **Homebrew Tap 同步：** `HOMEBREW_TAP_TOKEN`（`meqiangxu/homebrew-tap` 细粒度 PAT）

本机 Apple Silicon（`arm64`）打包与手动同步 Tap：
```bash
./Scripts/bundle_app.sh --version 2.6.0 --build 1 --arch arm64 --output dist/PurePT.app
./Scripts/package_release.sh --app dist/PurePT.app --version 2.6.0 --output-dir dist --notarize
HOMEBREW_TAP_TOKEN=<pat> ./Scripts/sync_homebrew_tap.sh --version 2.6.0 --checksums dist/SHA256SUMS.txt --app dist/PurePT.app
```

</details>

<br />

---

<div align="center">

<img src="Assets/AppIcon.png" alt="PurePT" width="44" />

<h3>支持 PurePT</h3>

<p>
  欢迎提交 Issue、PR 与功能建议。<br />
  如果 <strong>PurePT</strong> 让你的 PT 做种体验更舒心，欢迎点一颗 <strong>Star</strong> 或赞助支持后续开发。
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
  基于 <a href="LICENSE">MIT License</a> 开源 · Copyright © PurePT Contributors
</p>

</div>
