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
  `promote_existing_rc: true` without re-uploading, only when a verified upload
  and acceptance record exists on `origin/main` at
  `iOS/release-records/<rc_tag>.json`. Promotion fails closed when no record
  exists or when any field mismatches.

## RC Upload & Acceptance Records

Before promoting an RC tag (e.g., `ios-v1.0.0-rc.1`) to a stable release
(`ios-v1.0.0`) with `promote_existing_rc: true`, record the completed upload
and acceptance on `main` at `iOS/release-records/<rc_tag>.json`:

```json
{
  "schema_version": 1,
  "rc_tag": "ios-v1.0.0-rc.1",
  "marketing_version": "1.0.0",
  "build_number": 42,
  "commit_sha": "0123456789abcdef0123456789abcdef01234567",
  "upload": {
    "status": "succeeded",
    "uploaded_at": "2026-12-31T08:00:00Z",
    "workflow_run_id": "123456789"
  },
  "acceptance": {
    "status": "accepted",
    "accepted_at": "2026-12-31T09:00:00Z",
    "accepted_by": "maintainer"
  }
}
```

`.github/workflows/release-ios.yml` reads this record strictly from
`refs/remotes/origin/main` via `Scripts/verify_ios_rc_record.sh` so the RC tag
commit stays unchanged and cannot self-certify. No record exists until signed
TestFlight uploads are unblocked by Apple Developer Program enrollment (#50).

Verify a record locally with:

```bash
./Scripts/verify_ios_rc_record.sh \
  --rc-tag ios-v1.0.0-rc.1 \
  --target-tag ios-v1.0.0 \
  --commit 0123456789abcdef0123456789abcdef01234567 \
  --build-number 42 \
  --record path/to/ios-v1.0.0-rc.1.json
```

## Release Toolchain

App Store Connect uploads require Xcode 26+ and the iOS 26 SDK, but the
`macos-15` runner image still defaults to Xcode 16.4.
`.github/workflows/release-ios.yml` therefore pins Xcode 26.3 with a job-level
`DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer`, and its
`Verify pinned Xcode and iPhoneOS SDK` step fails the run before signing secrets
are read if the runner reports a different Xcode or an iPhoneOS SDK older than
26. Dry runs use the same pinned toolchain for the unsigned device build, so a
passing dry run also validates the release compiler. The Simulator CI in
`.github/workflows/ci-ios.yml` keeps the runner default and is unaffected.

When the runner image changes, update `DEVELOPER_DIR`,
`PUREPT_IOS_RELEASE_XCODE_VERSION`, and the matching assertion in
`Scripts/test_packaging.sh` together.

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

Use the [1.0.0 listing, tester instructions and review draft](iOS-1.0.0.md)
for the first release. The app and extension use `com.purept.ios` and
`com.purept.ios.share`. Both profiles need the same App Group
(`group.com.purept.shared`) and Keychain group suffix (`com.purept.shared`).

Configure these Actions secrets in the repository settings. Keep the values
out of release records, workflow inputs and issues.

| Material | Secret names |
| --- | --- |
| Distribution certificate (.p12) and password | `APPLE_IOS_DISTRIBUTION_CERTIFICATE_BASE64`, `APPLE_IOS_DISTRIBUTION_CERTIFICATE_PASSWORD` |
| App and extension profiles | `APPLE_IOS_PROVISIONING_PROFILE_BASE64`, `APPLE_IOS_SHARE_EXT_PROVISIONING_PROFILE_BASE64` |
| App Store Connect API | `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_API_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY_BASE64` |

1. Run a rehearsal on the intended commit. This consumes a workflow run
   number but creates no tag, upload or release.

   ```bash
   gh workflow run release-ios.yml --ref main \
     -f tag=ios-v1.0.0-rc.1 -f dry_run=true -f publish_release=false
   ```

2. After approval to upload, push only the RC tag on the verified commit.
   Tag pushes trigger real uploads. Check the workflow run number exceeds
   previous uploads and verify the processed build in TestFlight.
3. After acceptance, merge the record described above into `main`. Once
   the store page is live, dispatch the workflow **on the RC tag** with
   `tag=ios-v1.0.0`, `rc_tag=ios-v1.0.0-rc.1`, the accepted
   `rc_build_number`, `promote_existing_rc=true`, `publish_release=true`,
   `dry_run=false` and the real `app_store_url`. Let the workflow create the
   stable tag. Pushing it manually triggers another upload without a store URL.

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
