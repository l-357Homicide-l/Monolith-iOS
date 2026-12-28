# HANDOFF — `Monolith-iOS` Current State

> Concise snapshot for resuming work cleanly in a new session.

## 1. Current State (2026-12-28 14:22)

- **Repository:** `https://github.com/l-357Homicide-l/Monolith-iOS` (**Public**, `main`).
- **Upstream:** `https://github.com/NextAlone/Nagram-iOS.git` (`Telegram 13.5.1`, Xcode `27.2`, Bazel `9.2.0`).
- **Active Stage:** **Stage 0 — IPA built & locally patched; awaiting on-device Feather signing + APNs verification.**
- **Stage 0 Build (`52259227048`, `success` in `2h 30m 31s`):**
  - Bazel disk cache saved (`8.9G`, key `bazel-disk-macOS-ARM64-27B52-d556b2c03d8efc00cf0c5aacf5f5553482bd5d37330d55a28652031092902277-52259227048`).
  - Unsigned artifact: `Monolith_13.5.1_stage0_b3737_unsigned.ipa` (`139,595,808` bytes, SHA-256 `662eec0cd64df909413383671b103362f8dca9bf54135fe9999b719566b5474d`, `CFBundleIdentifier = ph.telegra.Telegraph`, `CFBundleDisplayName = Nagram`, `13.5.1` build `3737`, 6 `.appex`).
  - Locally patched output (gitignored `out/`): `Monolith_13.5.1_stage0_b3737_feather.ipa` (`139,623,915` bytes, SHA-256 `7fce21bdfe418943b76fba8feb4492ff0746cd0ae9380f2129dc4526566d3618`, `AUDIT PASS`, `zipfile -t` OK).

## 2. Configured Tooling

- `.github/workflows/monolith-build.yml`:
  - `runs-on: xcode-27`, Xcode 27.2 / Metal toolchain, `local.bazelrc` compatibility flags.
  - Always resigns a mutable copy of `build-system/fake-codesigning/profiles/*.mobileprovision` with `ExpirationDate = 2029-12-31T23:59:59Z` and optional `bundle_id` override (`ph.telegra.Telegraph`, `app.swiftgram.ios`, `xyz.nextalone.nagram`).
  - Split Bazel disk cache (`actions/cache/restore@v4` before build, `actions/cache/save@v4` with `if: always()` immediately after build, plus `du -sh`).
  - Passes `--outputBuildArtifactsPath="build/raw_artifacts"` to `Make.py`, resolves `RAW_IPA` cleanly (`build/raw_artifacts/Telegram.ipa` → `bazel-bin/Telegram/Telegram.ipa` → `find bazel-out`), audits and strips `_CodeSignature` with `tools/patch_ipa_sideload.py --no-inject`, and uploads `Monolith_<ver>_<label>_b<build>_unsigned.ipa`.
- `tools/patch_ipa_sideload.py`:
  - Verifies bundle metadata and required extensions (`NotificationServiceExtensionv1.appex`, `NotificationContentExtension.appex`), strips `_CodeSignature`, and optionally injects local `tools/sideload/{zxPluginsInject,sideloadFixerLol}.dylib` (smoke-tested locally: `AUDIT PASS`, `zipfile -t` OK).
- `tools/ci_build.ps1`:
  - Triggers/watches CI runs, downloads unsigned artifacts (with optional `-RunId`), and automatically runs local `tools/patch_ipa_sideload.py` if local gitignored `tools/sideload/*.dylib` exist.
- `tools/debug_bridge.py`:
  - Optional local RFC 1918 LAN log receiver for Stage 1+ telemetry.
- `docs/MONOLITH_ARCHITECTURE.md` & `AGENTS.md`:
  - Architecture conventions, APNs/Feather invariants, and Stage 0–3 roadmap.

## 3. Next Steps

1. Sign local `out/Monolith_13.5.1_stage0_b3737_feather.ipa` with Feather (keep `Bundle ID = ph.telegra.Telegraph`, certificate with `aps-environment = production`, do not strip `PlugIns` or `App Groups`), install, and verify:
   - cold launch stability (no black screens),
   - login + background APNs push notifications.
   - *(Fallback if APNs requires another Bundle ID on the signer's certificate: rebuild via `workflow_dispatch` with `bundle_id = app.swiftgram.ios` or `xyz.nextalone.nagram`.)*
2. Add `--curses=no --show_progress_rate_limit=30` to `local.bazelrc` in `.github/workflows/monolith-build.yml` for readable progress logs in subsequent cached builds.
3. Move to **Stage 1 (`Monolith/Telemetry`)** — native App + `NSE` logger, crash handler, and optional RFC 1918 bridge integration.
4. Proceed to **Stage 2** (per-account push mute, offline mode + native ChatList header button, anti-spoiler, auto-mute) and **Stage 3** (message purge, session import/export, native Monolith branding).
