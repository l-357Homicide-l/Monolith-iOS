# HANDOFF — `Monolith-iOS` Current State

> Concise snapshot for resuming work cleanly in a new session.

## 1. Current State (2026-12-28 09:10)

- **Repository:** `https://github.com/l-357Homicide-l/Monolith-iOS` (**Public**, `main`).
- **Upstream:** `https://github.com/NextAlone/Nagram-iOS.git` (`Telegram 13.5.1`, Xcode `27.2`, Bazel `9.2.0`).
- **Active Stage:** **Stage 0 — Clean unsigned IPA build on `xcode-27` + Feather APNs push verification.**
- **Previous private-repo CI finding:** Bazel `release_arm64` already proved it compiles cleanly end-to-end on `xcode-27` (including fake profile resigning with `ExpirationDate = 2029-12-31T23:59:59Z`, `ICUImportCheck`, and `JSCImportCheck`), but the private-repo Actions minutes quota was exhausted. Repository was sanitized (no local paths, no IPs, no device/account IDs, sideload `.dylib`s moved to `.gitignore` + local post-processing) and converted to **Public** for unlimited standard `xcode-27` builds.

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

1. Wait for the clean Stage 0 CI build on `xcode-27` to finish and persist `~/telegram-bazel-cache`.
2. Download and locally patch via `.\tools\ci_build.ps1 -RunId <id> -Download`.
3. Sign with Feather (keep `Bundle ID = ph.telegra.Telegraph`, certificate with `aps-environment = production`, do not strip `PlugIns` or `App Groups`), install, and verify:
   - cold launch stability,
   - login + background APNs push notifications.
   - *(Fallback if APNs requires another Bundle ID on the signer's certificate: rebuild via `workflow_dispatch` with `bundle_id = app.swiftgram.ios` or `xyz.nextalone.nagram`.)*
4. Move to **Stage 1 (`Monolith/Telemetry`)** — native App + `NSE` logger, crash handler, and optional RFC 1918 bridge integration.
5. Proceed to **Stage 2** (per-account push mute, offline mode + native ChatList header button, anti-spoiler, auto-mute) and **Stage 3** (message purge, session import/export, native Monolith branding).
