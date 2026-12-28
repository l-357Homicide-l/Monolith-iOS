# HANDOFF — `Monolith-iOS` Current State

> Concise snapshot for resuming work cleanly in a new session.

## 1. Current State (2026-12-28 17:16)

- **Repository:** `https://github.com/l-357Homicide-l/Monolith-iOS` (**Public**, `main`).
- **Upstream:** `https://github.com/NextAlone/Nagram-iOS.git` (`Telegram 13.5.1`, Xcode `27.2`, Bazel `9.2.0`).
- **Active Stage:** **Stage 1 — Native `Monolith/Telemetry` + `xyz.nextalone.nagram` push diagnostics build (cached `8.9G` Bazel disk cache).**
- **Stage 0 On-Device Finding (`52259227048`, `ph.telegra.Telegraph`):** launched cleanly with no black screens/crashes and prompted for notification permission, but required removing official Telegram (`ph.telegra.Telegraph` conflict) and received no background APNs pushes. Two causes identified: 7 fake `embedded.mobileprovision` files remained inside the IPA (now stripped by `tools/patch_ipa_sideload.py`) and `ph.telegra.Telegraph` (`api_id=8`) mismatch on sideload signing.
- **Stage 1 Changes:**
  - `tools/patch_ipa_sideload.py` strips all `*.mobileprovision` files and asserts `Embedded profiles: 0`.
  - `Monolith/Telemetry` (`MonolithTelemetry`) logs `[BOOT]` (provisioning/App Group), `[PUSH]` (`didRegister`/`didFailToRegister`/`registerDevice`/`unregisterDevice`), and `[NSE]` (`init`/`didReceive`), with optional RFC 1918 LAN bridge output (disabled by default) configured under `Nagram Settings → Experimental → Monolith Telemetry`.
  - `.github/workflows/monolith-build.yml` defaults to `xyz.nextalone.nagram` (`stage1`), reads optional API credentials from GitHub Actions Secrets (`NAGRAM_API_ID`/`NAGRAM_API_HASH`, `SWIFTGRAM_API_ID`/`SWIFTGRAM_API_HASH`), masks `api_hash` in logs, and enables readable Bazel progress (`--curses=no --show_progress_rate_limit=30`).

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

1. Wait for the cached Stage 1 CI build (`xyz.nextalone.nagram`, `stage1`) on `xcode-27` to complete.
2. Download and locally patch via `.\tools\ci_build.ps1 -RunId <id> -Download`.
3. Sign with Feather (keep `Bundle ID = xyz.nextalone.nagram`, certificate with `aps-environment = production`, keep `PlugIns` and `App Groups`), install alongside official Telegram, enable `Monolith LAN Telemetry` in `Nagram Settings → Experimental`, and check `[BOOT]`, `[PUSH]`, and `[NSE]` logs on `debug_bridge.py`.
4. If `xyz.nextalone.nagram` still does not receive APNs pushes under the Feather certificate, rebuild via `workflow_dispatch` with `bundle_id = app.swiftgram.ios` (`release_label = stage1-sg`).
5. Proceed to **Stage 2** (per-account push mute, offline mode + native ChatList header button, anti-spoiler, auto-mute) and **Stage 3** (message purge, session import/export, native Monolith branding).
