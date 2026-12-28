# `Monolith-iOS` Architecture

## 1. Design Goals

`Monolith-iOS` is built directly from `Telegram 13.5.1` Swift sources (based on `NextAlone/Nagram-iOS`, with no closed-source runtime patch libraries, ads, or third-party analytics) on GitHub Actions `xcode-27` (Apple Silicon).

Compiling from source eliminates fragile Objective-C runtime hooks, Swift ivar-layout mismatches, and opaque startup failures — all changes are verified by the Swift compiler and Bazel.

---

## 2. Repository Layout

```text
Monolith-iOS/
├── .github/workflows/
│   └── monolith-build.yml      # Builds clean release_arm64 unsigned IPA + Bazel cache + audit
├── Monolith/                   # Native Swift modules (following Nagram/ convention)
│   ├── Assets/
│   │   └── MonolithIcon1024.png
│   ├── Telemetry/              # Stage 1: App + NSE logger, crash catcher, optional LAN bridge
│   ├── Offline/                # Stage 2: offline mode + native ChatList header button
│   ├── PushControl/            # Stage 2: per-account push mute in registerDevice
│   ├── Privacy/                # Stage 2: anti-spoiler, auto-mute new chats
│   ├── Purge/                  # Stage 3: selective/global own-message purge
│   └── Sessions/               # Stage 3: TData / Telethon / Pyrogram / JSON import/export
├── Nagram/                     # Upstream Nagram-iOS modules
├── Telegram/                   # Telegram core (Monolith changes marked // MARK: MONOLITH)
├── tools/
│   ├── sideload/               # Local-only, gitignored dylibs (injected locally via ci_build.ps1)
│   ├── patch_ipa_sideload.py   # Audits IPA, strips _CodeSignature, optional local LC_LOAD_DYLIB inject
│   ├── ci_build.ps1            # PowerShell helper to trigger/watch/download & locally patch IPAs
│   └── debug_bridge.py         # Optional RFC 1918 LAN log receiver (<LAN_HOST>:8765)
├── AGENTS.md
├── HANDOFF.md
├── CHANGELOG.md
└── docs/
    └── MONOLITH_ARCHITECTURE.md
```

---

## 3. APNs Push & Sideload Flow

1. **Public CI produces a clean unsigned IPA:**
   - Default `bundle_id = ph.telegra.Telegraph` (`api_id = 8`). Optional workflow inputs allow `app.swiftgram.ios` or `xyz.nextalone.nagram` (CI resigns a mutable copy of fake `.mobileprovision` files with `ExpirationDate = 2029-12-31T23:59:59Z` and the chosen `bundle_id`).
   - All 6 app extensions (`BroadcastUpload`, `Intents`, `NotificationContent`, `NotificationService`, `Share`, `Widget`) are always built.
   - CI runs `tools/patch_ipa_sideload.py --no-inject` to audit metadata/extensions and strip `_CodeSignature`, uploading `Monolith_<ver>_<label>_b<build>_unsigned.ipa`.
2. **Optional local Feather patching:**
   - `tools/ci_build.ps1 -RunId <id> -Download` downloads the unsigned IPA and, when local gitignored `tools/sideload/{zxPluginsInject,sideloadFixerLol}.dylib` are present, runs `tools/patch_ipa_sideload.py` locally to inject them into the main binary and all 6 `.appex` bundles (preserving `App Group` access across Team ID re-signing).
3. **Signing rules in Feather:**
   - Keep the exact `Bundle ID` the IPA was built with;
   - Use a certificate/profile with `aps-environment = production`;
   - Keep all `PlugIns` and `App Groups`.

---

## 4. Roadmap

### Stage 0 — Clean Base & Push Check *(current)*
- Build clean `Nagram-iOS 13.5.1` on `xcode-27` and populate `~/telegram-bazel-cache`.
- Locally patch (if needed), sign in Feather, and verify cold launch + background APNs pushes.

### Stage 1 — Built-in Telemetry (`Monolith/Telemetry`)
- Native ring-buffer logger and crash handler shared between the main app and `NotificationServiceExtensionv1` via App Group storage.
- Structured tags: `[BOOT]`, `[PUSH]`, `[MT-RPC]`, `[UI]`, `[OFFLINE]`, `[ERROR]`.
- Optional local RFC 1918 push to `tools/debug_bridge.py` (`<LAN_HOST>:8765`, disabled by default).
- In-app log viewer and toggle under Monolith settings.

### Stage 2 — Native Privacy Features
- **Per-account push mute:** intercept `account.registerDevice` inside `TelegramCore` where `account.id` / `peerId` are exact.
- **Offline mode + native `ChatList` header button:** native bar button (no floating overlays), independent read/typing controls, and `account.updateStatus(offline: true)`.
- **Anti-spoiler:** native reveal for media and text spoilers.
- **Auto-mute new chats/groups/channels:** react to peer joins/opens directly via `AccountContext`.

### Stage 3 — Tools & Branding
- **Own-message purge:** global/per-chat deletion with peer-type and media filters.
- **Session import/export:** `TData`, Telethon `.session`, Pyrogram `.session`, and `.json` via native `AccountManager`.
- **Monolith branding:** app name, `MonolithIcon1024.png` asset catalog, unified `Settings → Monolith` screen.
