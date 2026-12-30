# PurePT Connection List Format (`schemaVersion: 1`)

A **connection list** is a neutral, secret-free local JSON document that lets you
bring existing Transmission and qBittorrent server connections into PurePT
without importing torrents or copying credentials.

> **Boundary note:** This format carries connection metadata only. Full PurePT
> settings backup and restore is handled separately by encrypted Settings
> backups (`#348`). Adding a second profile for a daemon never migrates that
> daemon's torrents or data.

## Schema Structure

Top-level JSON object (maximum file size: **2 MiB**):

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `schemaVersion` | Integer | Yes | Must be `1` (strict integer, not boolean or string). |
| `connections` | Array | Yes | Array of connection record objects. |

Unknown or forbidden top-level fields are rejected.

### Connection Record Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `engine` | String | Yes | `"transmission"` or `"qbittorrent"` (case-insensitive). |
| `name` | String | Yes | Display name shown in PurePT (1–120 characters, no control characters). |
| `endpoint` | String | Yes | Explicit `http://` or `https://` URL including optional port and any nested reverse-proxy path. |
| `downloadDirPresets` | Array of Strings | No | Optional absolute directory paths (no control characters, URLs, or `..` traversal segments). |

### Accepted Endpoint Examples

- Transmission over HTTPS reverse proxy:
  `https://nas.example.com/apps/transmission/rpc`
- Transmission with nested proxy prefix:
  `https://nas.example.com:8443/services/media/tr/transmission/rpc`
- qBittorrent with nested proxy prefix (API suffix `/api/v2` appended when omitted):
  `https://seedbox.example.com/proxy/qbit`
  and `https://seedbox.example.com/proxy/qbit/api/v2/`
- IPv6 literal (compressed, expanded, uppercase, or link-local with zone ID):
  `http://[2001:db8::10]:9091/transmission/rpc`
  `http://[fe80::1%en0]:9091/transmission/rpc`

### Rejected Content

For safety and privacy, the offline validator rejects:

- Embedded URL credentials (`https://user:pass@host/...`)
- URL fragments (`#...`), whitespace, or control characters
- Sensitive query parameters (e.g. `?passkey=...`, `?sid=...`, `?token=...`)
- Passkey-like segments inside proxy paths
- Credential, cookie, session, token, header, or task/torrent fields (for
  example `password`, `username`, `cookie`, `cookies`, `sid`, `session`,
  `csrf`, `apiKey`, `authorization`, `torrents`, `tasks`)
- Unsupported engines or unknown fields

All validation errors are reported per field with redacted messages.

## Synthetic Example

```json
{
  "schemaVersion": 1,
  "connections": [
    {
      "engine": "transmission",
      "name": "Home NAS (HTTPS Proxy)",
      "endpoint": "https://nas.example.com/apps/transmission/rpc",
      "downloadDirPresets": [
        "/volume1/Media/Movies",
        "/volume1/Media/TV"
      ]
    },
    {
      "engine": "qbittorrent",
      "name": "VPN Seedbox (IPv6)",
      "endpoint": "http://[2001:db8::10]:8080/proxy/qbit/api/v2",
      "downloadDirPresets": [
        "/srv/downloads/complete"
      ]
    }
  ]
}
```

## Import Safety Guarantees

- **Offline preview:** PurePT never connects to any server while parsing,
  normalizing, or classifying entries.
- **No name-based matching:** Two servers sharing a display name on different
  origins are always classified as **New**.
- **Explicit alias choice:** Entries matching an existing host or origin can be
  skipped, added as an independent profile, or explicitly attached as an
  unapproved alternative endpoint alias (without forwarding credentials across
  origins).
- **Keychain-only credentials:** Usernames and passwords are collected inside
  PurePT and stored in Keychain only when confirmed. Cancelling credential entry
  skips that row cleanly.
- **No silent side effects:** Saving keeps the active server selection,
  background fleet monitoring, and automation unchanged. No torrents are added,
  stopped, removed, relocated, or rechecked.
- **Separate read-only check:** After saving, you may trigger a separate
  read-only connection test per saved server to confirm reachability, daemon
  version, PT Safe Mode status, and existing torrent count.
