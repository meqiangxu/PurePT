# PurePT for iOS & iPadOS Release Guide

This document defines the independent release policy, dry-run procedure,
recovery steps, and TestFlight / App Store review checklist for **PurePT for
iOS and iPadOS**.

## Platform Release Policy

Keep one repository and `main` branch. Each platform releases independently
from the commit pinned by its tag, including that commit's `PurePTCore`.

| Platform | Tag examples | Workflow | Changelog | GitHub Latest |
| --- | --- | --- | --- | --- |
| macOS | `v2.4.0` | `.github/workflows/release.yml` on `v*` | `CHANGELOG.md` | Stable macOS only |
| iOS / iPadOS | `ios-v1.0.0`, `ios-v1.0.0-beta.1`, `ios-v1.0.0-rc.1` | `.github/workflows/release-ios.yml` on `ios-v*` | `CHANGELOG-iOS.md` | **Never** (`--latest=false`) |

- Reserve `/releases/latest` and `/releases/latest/download/appcast.xml` for
  macOS. Both `UpdateChecker` and Sparkle depend on them.
- iOS must **never** update the macOS appcast, Homebrew Cask, or tap.
- Marketing version is always numeric (`1.0.0`). Build number increments
  monotonically for each upload.
- An accepted RC can be promoted unchanged from the same commit and build using
  `promote_existing_rc: true` without re-uploading.

## Dry-Run Verification

Run the tag validator locally against representative tags:

```bash
./Scripts/validate_ios_release_tag.sh --tag ios-v1.0.0
./Scripts/validate_ios_release_tag.sh --tag ios-v1.0.0-beta.1
./Scripts/validate_ios_release_tag.sh --tag ios-v1.0.0-rc.1
# Expect non-zero exit:
./Scripts/validate_ios_release_tag.sh --tag v1.0.0
./Scripts/validate_ios_release_tag.sh --tag ios-v1.0
```

You can also trigger `.github/workflows/release-ios.yml` via `workflow_dispatch`
with `dry_run: true` to confirm metadata resolution and unsigned device
compilation without uploading or creating a GitHub Release.

## Recovery: If GitHub Latest Changes Unexpectedly

If an iOS release is ever accidentally marked as `Latest`:

1. Identify the latest stable macOS tag (e.g., `v2.4.0`).
2. Re-mark the macOS release as `Latest`:
   ```bash
   gh release edit v2.4.0 --latest=true
   ```
3. Verify the iOS release is not `Latest` and that the macOS Sparkle feed is
   reachable:
   ```bash
   gh release view --json tagName,isLatest
   curl -fsSI https://github.com/meqiangxu/PurePT/releases/latest/download/appcast.xml
   ```

## TestFlight & App Store Review Checklist

- [ ] Configure repository secrets for Apple Distribution certificate,
      provisioning profiles (app + Share Extension), and App Store Connect API
      key.
- [ ] Distribute via TestFlight and collect feedback on Free workflow, sharing,
      and multi-server management.
- [ ] Prepare an accessible review environment with legal Linux/BSD ISO
      fixtures, accurate screenshots, and remote-only review notes.
- [ ] Verify Pro purchase and restore in Sandbox, confirm offer end date and
      pricing, and submit app and Pro product for review.
- [ ] Publish the stable **PurePT for iOS v1.0.0** GitHub Release with
      `--latest=false` and the App Store link once approved and available.
