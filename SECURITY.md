# Security Policy

## Supported Versions

Only the latest minor release series receives security fixes and updates.

| Version | Supported |
| :--- | :--- |
| `2.1.x` | Yes |
| `< 2.1` | No |

## Reporting a Vulnerability

Please report suspected security vulnerabilities privately using **[GitHub Security Advisories](https://github.com/meqiangxu/PurePT/security/advisories/new)** rather than opening a public issue.

Include:
- Affected version and component (`PurePT.app`, `purept` CLI, `purept-mcp`, Browser Companion, Raycast Extension, or WidgetKit).
- Steps to reproduce or a minimal proof of concept.
- Potential impact (e.g., passkey/cookie leakage, PT Safe Mode bypass, or unintended RPC mutation).

> [!CAUTION]
> **Never include real secrets** in public issues, pull requests, or screenshots — redact live tracker passkeys, `SID=` / `QBT_SID_<port>=` cookies, RSS feed URLs, push/webhook tokens, and RPC credentials before sharing logs or diagnostics.

## Security & Privacy Guarantees

PurePT is designed around strict Private Tracker safety and least-privilege principles:

- **PT Safe Mode (Fail-Closed):** Disables `DHT`, `PEX`, and `LPD` on connect and before unpaused adds across Transmission (`dht-enabled`, `pex-enabled`, `lpd-enabled`) and qBittorrent (`dht`, `pex`, `lsd`).
- **Keychain-Only Secret Storage:** Server RPC passwords, RSS feed URLs, and push/webhook tokens live exclusively in macOS Keychain — never in `UserDefaults`, logs, or exported reports.
- **Centralized Redaction:** All user-visible tracker URLs, errors, notifications, diagnostics, App Intents responses, CLI/MCP JSON outputs, and WidgetKit snapshots pass through `SensitiveTextRedactor`.
- **Non-Destructive Automation Scope:** `purept-mcp` intentionally omits torrent deletion, raw session mutations, and credential access, and enforces H&R pause guardrails (`allowExternalPauseOfProtected`) and per-torrent re-announce cooldowns.
- **Least-Privilege Browser Extension:** Requests no broad host permissions at install time; tracker-site interception and duplicate badges are opt-in per origin, and Mode 1 hands off links locally with zero stored credentials.
