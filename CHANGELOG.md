# CHANGELOG — Monolith-iOS

> Secrets, tokens, local paths, and personal identifiers are omitted.

## 2026-12-28

- **09:10** | **Clean Public Bootstrap (Stage 0)** — initialized public `Monolith-iOS` repository on top of `NextAlone/Nagram-iOS` (`Telegram 13.5.1`, Xcode `27.2`, Bazel `9.2.0`) with a single clean root commit. Removed upstream App Store workflows and added `.github/workflows/monolith-build.yml` (`xcode-27`, automatic fake `.mobileprovision` resigning with `ExpirationDate = 2029-12-31T23:59:59Z`, split Bazel disk cache restore/save, `--outputBuildArtifactsPath`, clean unsigned IPA audit via `--no-inject`), `tools/patch_ipa_sideload.py`, `tools/ci_build.ps1` (supports `-RunId`, `-Download`, and automatic local injection of gitignored `tools/sideload/*.dylib`), `tools/debug_bridge.py`, `Monolith/Assets/MonolithIcon1024.png`, `AGENTS.md`, `HANDOFF.md`, and `docs/MONOLITH_ARCHITECTURE.md`. | Files: `.gitignore`, `.github/workflows/monolith-build.yml`, `tools/patch_ipa_sideload.py`, `tools/ci_build.ps1`, `tools/debug_bridge.py`, `Monolith/Assets/MonolithIcon1024.png`, `AGENTS.md`, `HANDOFF.md`, `CHANGELOG.md`, `docs/MONOLITH_ARCHITECTURE.md` | Checks: sanitization scan clean (0 matches); `tools/sideload/*.dylib` excluded from Git; `yaml.safe_load` and `py_compile` pass.
