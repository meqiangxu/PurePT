# PurePT Engineering Guidelines

- **Coding Style:** Strictly follow Google Swift Style Guide (2-space indent,
  ≤ 100-column lines, no force unwraps or leading underscores) and Google Shell
  Style Guide (`readonly`, `local`, `main "$@"`, `err()` to stderr, `[[ ... ]]`).
- **Required Verification:** Before committing or pushing, run:
  1. `./Scripts/lint.sh` (or `./Scripts/lint.sh --fix`)
  2. `./Scripts/run_tests.sh`
  3. `./Scripts/bundle_app.sh`
- **PT Compliance Invariant:** Preserve **PT Safe Mode** (`dht-enabled: false`,
  `pex-enabled: false`, `lpd-enabled: false`) as enabled-by-default and keep
  passkeys redacted in tracker URLs (`passkey=REDACTED`).
- **CI Compatibility:** Keep `.swift-format` restricted to the stable Swift 6.0+
  schema so GitHub Actions `macos-15` (Swift 6.1.x) and newer local Swift 6.4+
  toolchains both parse it cleanly.
