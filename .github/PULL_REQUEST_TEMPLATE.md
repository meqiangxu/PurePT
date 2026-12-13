## Summary
<!-- Briefly describe the change and link any related issue (e.g. Closes #12). -->

## Checklist
- [ ] `./Scripts/lint.sh` passes (Google Swift & Shell style, ≤ 100-col limit)
- [ ] `./Scripts/run_tests.sh` passes
- [ ] `./Scripts/bundle_app.sh` builds `PurePT.app` cleanly
- [ ] `./Extensions/Browser/scripts/test_extension.sh` passes (if modifying `Extensions/Browser/`)
- [ ] PT Safe Mode (`dht-enabled`, `pex-enabled`, `lpd-enabled` = `false`), `purept://` URL scheme validation, and `SensitiveTextRedactor` invariants remain intact
