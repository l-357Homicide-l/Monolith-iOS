# HANDOFF — `Monolith-iOS` Current State

> Concise snapshot for resuming work cleanly in a new session.

## 1. Current State (2026-12-31 22:08)

- **Repository:** `https://github.com/l-357Homicide-l/Monolith-iOS` (**Public**, `main`, local synced to `9cada7df5` + local Stage 1 compile fix in `MonolithTelemetry.swift`).
- **Upstream:** `https://github.com/NextAlone/Nagram-iOS.git` (`Telegram 13.5.1`, Xcode `27.2`, Bazel `9.2.0`).
- **Active Stage:** **Stage 1 — Installed on iPhone 16 (`xyz.nextalone.nagram`, `b4096`), ready for on-device APNs + Telemetry test.**
- **Local Build Verified:** `release_arm64` (`xyz.nextalone.nagram`, `b4096`, `Xcode 27.3`, `6,833` actions, `0 MB` swap, `AUDIT PASS`, `Embedded profiles: 0`, 6 `.appex`, `out/Monolith_13.5.1_stage1-local_b4096_feather.ipa`).
- **Real Bug Caught & Fixed:** `MonolithTelemetry.swift:357` had `data.range(of:range:)` instead of `data.range(of:in:)`; `tools/debug_bridge.py` `POST /log` now accepts `text/plain` from `MonolithTelemetry` in addition to JSON.
- **On-Device Stage 1 Result (`xyz.nextalone.nagram`, `apiId=8`, `b4096`):**
  - Launch crash after login fixed (`com.apple.developer.siri` added to `tools/sign_and_install.sh`).
  - `monolith_live.log` confirmed: `appGroupOk=true` (`Documents/AppGroup`), `provAps=production`, `didRegister` returned 32-byte APNs token (`661b647b...` -> `400 TOKEN_WAS_INVALIDATED`, then `38f4cbcb...` -> `registerDevice OK` for `type=1` and `type=9`).
  - **Root blocker for APNs:** `notification-logs/` was never created (NSE never woke up). User confirmed only old `Monolith` (`app.swiftgram.ios`, build `374`) receives notifications. Local build used default `apiId=8` (`ph.telegra.Telegraph`) because `NAGRAM_API_ID`/`SWIFTGRAM_API_ID` are only in GitHub Actions Secrets.
- **Next Action:** Push Stage 1 fixes (`MonolithTelemetry.swift` compile fix + `config.json` persistence, `RegisterNotificationToken.swift` warning fix, `debug_bridge.py`, macOS scripts) and rebuild with **`app.swiftgram.ios` + `SWIFTGRAM_API_ID`/`SWIFTGRAM_API_HASH`** (via GitHub Actions Secrets or local `~/Developer/monolith-signing/api.env`), then test APNs on iPhone 16.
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
