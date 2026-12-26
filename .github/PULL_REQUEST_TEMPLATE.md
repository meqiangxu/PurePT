## Summary
<!-- Briefly describe the change and link any related issue (e.g. Closes #12). -->

## Checklist
- [ ] `./Scripts/lint.sh` passes (Google Swift & Shell style, ≤ 100-col Swift / ≤ 80-col Shell)
- [ ] `./Scripts/run_tests.sh` passes (pass `--require-integration --require-qbittorrent-integration` for RPC/daemon changes)
- [ ] `./Scripts/bundle_app.sh` and `./Scripts/smoke_test_app.sh --forbid-widget-extension PurePT.app` pass
- [ ] `./Scripts/test_packaging.sh` and `./Scripts/test_homebrew_tap.sh` pass (if modifying packaging, release, or Cask scripts)
- [ ] `./Extensions/Browser/scripts/test_extension.sh` passes (if modifying `Extensions/Browser/`)
- [ ] `./Extensions/Raycast/scripts/test_raycast_extension.sh --require-typecheck` passes (if modifying `Extensions/Raycast/`)
- [ ] PT Safe Mode (Transmission `dht-enabled`/`pex-enabled`/`lpd-enabled` = `false` and qBittorrent `dht`/`pex`/`lsd` = `false`), `purept://` URL validation, and `SensitiveTextRedactor` invariants remain intact
