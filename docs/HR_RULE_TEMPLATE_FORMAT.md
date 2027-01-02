# PurePT H&R Rule Template Format (Schema v1)

PurePT supports importing and exporting local, shareable JSON templates for
per-tracker Hit & Run (H&R) protection rules. Templates are strictly local—PurePT
never fetches remote template feeds or auto-applies updates.

## Example

```json
{
  "schemaVersion": 1,
  "name": "Example PT Ruleset",
  "ruleRevision": 2,
  "provenance": {
    "source": "Site Wiki Guide",
    "notes": "Requires 72 hours or 1.00 ratio for standard releases."
  },
  "lastVerifiedAt": "2026-10-01",
  "entries": [
    {
      "id": "tracker-alpha",
      "label": "Alpha Tracker",
      "hosts": ["tracker.alpha.example", "alt.alpha.example"],
      "rule": {
        "isEnabled": true,
        "minimumSeedHours": 72,
        "targetRatio": 1.0,
        "conditionMode": "either"
      },
      "ruleRevision": 2,
      "provenance": {
        "source": "Alpha Wiki",
        "notes": "OR clearance mode."
      },
      "lastVerifiedAt": "2026-10-01"
    }
  ]
}
```

## Top-Level Fields

| Field | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `schemaVersion` | integer | Yes | Must be `1`. Newer or invalid versions are rejected. |
| `templateID` | string | No | Optional stable identifier. |
| `name` | string | Yes | Non-empty human-readable template title. |
| `ruleRevision` | integer | Yes | Positive integer (`>= 1`) tracking template revisions. |
| `provenance` | object | Yes | Default source attribution (`source`, optional `notes`). |
| `lastVerifiedAt` | string | No | ISO-8601 date (`YYYY-MM-DD`) or timestamp. Omitting marks guidance **Unverified**. |
| `entries` | array | Yes | Non-empty list of rule entries. |

## Entry Fields

| Field | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `id` | string | Yes | Unique entry identifier within the document. |
| `label` | string | No | Optional human-readable label. |
| `hosts` | string[] | Yes | Non-empty list of normalized host-only domains or IP literals. |
| `rule` | object | Yes | Supported H&R constraint rule (see below). |
| `ruleRevision` | integer | No | Overrides document `ruleRevision` (`>= 1`). |
| `provenance` | object | No | Overrides document `provenance`. |
| `lastVerifiedAt` | string | No | Overrides document `lastVerifiedAt`. |

## Rule Object

| Field | Type | Required | Constraints |
| :--- | :--- | :--- | :--- |
| `isEnabled` | boolean | Yes | `false` represents an explicit exemption. |
| `minimumSeedHours` | number or null | Yes | Finite, `> 0`, and `<= 87600` (10 years). |
| `targetRatio` | number or null | Yes | Finite, `> 0`, and `<= 10000`. |
| `conditionMode` | string | Yes | `"either"` (OR) or `"both"` (AND). |

When `isEnabled` is `true`, at least one of `minimumSeedHours` or `targetRatio`
must be set.

## Strict Validation & Privacy Rules

- Unknown fields at any level are rejected so unsupported future requirements
  are never silently ignored or approximated.
- Private fields (`serverID`, `account`, `username`, `password`, `passkey`,
  `apiKey`, `token`, `cookie`, `announceURL`, `privateURL`, `downloadDir`,
  `path`, and variants) are forbidden and rejected.
- Hosts must be host-only domains or IP literals. Full URLs, schemes, ports,
  paths, credentials, and query strings are rejected on import.
- Provenance and label text containing URLs, passkeys, cookies, or local home
  directory paths are rejected on import and redacted on export.
- Guidance older than 180 days is flagged as **Stale**; missing dates are
  flagged as **Unverified**.
