# Monolith-iOS — Project Rules & Architecture Notes

Open-source **source-build** Telegram client based on `NextAlone/Nagram-iOS` (`Telegram 13.5.1`, Bazel 9.2 + Xcode 27.2).

---

## 1. Architecture Principles

1. Put custom code in native **Swift** modules inside **`Monolith/`** (following the `Nagram/` / `Swiftgram/` convention).
2. Mark any minimal edits inside upstream files (`Telegram/`, `submodules/`, `Nagram/`) with **`// MARK: MONOLITH`** so rebases/merges from `upstream` (`NextAlone/Nagram-iOS`) stay clean.
3. No blind ObjC runtime hooks, no `objc_getIvar` guessing, and no closed-source runtime patch dylibs. All changes are type-checked by Swift and Bazel.
4. No telemetry or outbound calls to external third-party servers. Logs, history, preferences, and sessions remain local on-device (the optional `tools/debug_bridge.py` helper is strictly RFC 1918 LAN).

---

## 2. APNs Push & Sideloading Invariants

1. **Never disable extensions (`PlugIns/*.appex`)** — do not pass `--disableExtensions` to Bazel/Make. Every built IPA must include all 6 `.appex` bundles, including `NotificationServiceExtensionv1.appex` and `NotificationContentExtension.appex`.
2. **When signing with Feather (or another sideload signer):**
   - **Keep the exact `Bundle ID`** the IPA was built with (default: `ph.telegra.Telegraph`; optional choices: `app.swiftgram.ios`, `xyz.nextalone.nagram`);
   - Sign with a certificate/profile containing **`aps-environment = production`**;
   - Do not strip `PlugIns` or `App Groups`.
3. **Split CI / local patching:** Public GitHub Actions builds and audits a clean **unsigned IPA** (`--no-inject`). Local sideload dylibs (`tools/sideload/zxPluginsInject.dylib`, `tools/sideload/sideloadFixerLol.dylib`) are gitignored and injected locally on demand by `tools/patch_ipa_sideload.py` (invoked automatically by `tools/ci_build.ps1 -Download`).

---

## 3. Build Environment & CI

- **CI:** GitHub Actions `.github/workflows/monolith-build.yml` (`xcode-27` Apple Silicon, split `actions/cache/restore@v4` + `actions/cache/save@v4` for `~/telegram-bazel-cache`).
- **Local helper (Windows PowerShell):** `.\tools\ci_build.ps1 [-BundleId xyz.nextalone.nagram] [-Label stage1] [-RunId <id>] [-Watch] [-Download] [-NoInject]`.
- **Local helper (macOS/Linux bash):** `./tools/ci_build.sh [--bundle-id xyz.nextalone.nagram] [--label stage1] [--run-id <id>] [--watch] [--download] [--no-inject]`.
- **Remotes:** `origin` → `l-357Homicide-l/Monolith-iOS` (public), `upstream` → `NextAlone/Nagram-iOS`.

---

## 4. Documentation Rules (zero-drift)

After every code, script, workflow, or config change:
1. Append an entry with the current local timestamp, changed files, and verification results to [CHANGELOG.md](CHANGELOG.md).
2. Keep [HANDOFF.md](HANDOFF.md) current (active stage, verified facts, next steps).
3. Update [docs/MONOLITH_ARCHITECTURE.md](docs/MONOLITH_ARCHITECTURE.md) whenever architecture or roadmap stages change.
