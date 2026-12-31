#!/usr/bin/env bash
set -euo pipefail

# Sign a patched Monolith IPA using the local keychain + provisioning profile
# stored OUTSIDE the repository (~/Developer/monolith-signing/) and optionally
# install it directly onto a connected iPhone via xcrun devicectl.
#
# Usage:
#   ./tools/sign_and_install.sh <path-to.ipa> [--no-install] [--device <udid-or-name>]

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to.ipa> [--no-install] [--device <udid-or-name>]" >&2
  exit 1
fi

INPUT_IPA="$1"
shift

DO_INSTALL=1
DEVICE_ID=""
SIGN_DIR="${MONOLITH_SIGN_DIR:-${HOME}/Developer/monolith-signing}"
KC="${SIGN_DIR}/monolith.keychain-db"
KC_PASS_FILE="${SIGN_DIR}/.kc_pass"
PROV="${SIGN_DIR}/cert.mobileprovision"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-install) DO_INSTALL=0; shift ;;
    --device) DEVICE_ID="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[[ -f "$INPUT_IPA" ]] || { echo "ERROR: IPA not found: $INPUT_IPA" >&2; exit 1; }
[[ -f "$KC" ]] || { echo "ERROR: Keychain not found: $KC" >&2; exit 1; }
[[ -f "$PROV" ]] || { echo "ERROR: Provisioning profile not found: $PROV" >&2; exit 1; }

if [[ -f "$KC_PASS_FILE" ]]; then
  security unlock-keychain -p "$(cat "$KC_PASS_FILE")" "$KC"
fi

IDENTITY="$(security find-identity -v -p codesigning "$KC" | awk -F'"' '/"/{print $2; exit}')"
if [[ -z "$IDENTITY" ]]; then
  echo "ERROR: No valid codesigning identity found in $KC" >&2
  exit 1
fi
echo "[sign] Identity: $IDENTITY"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/monolith_sign.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

unzip -q "$INPUT_IPA" -d "$WORK_DIR"
APP_DIR="$(find "$WORK_DIR/Payload" -maxdepth 1 -name '*.app' -print -quit)"
[[ -d "$APP_DIR" ]] || { echo "ERROR: .app bundle not found in IPA" >&2; exit 1; }

python3 - "$PROV" "$WORK_DIR" <<'PY'
import plistlib, subprocess, sys, os

prov_path, work_dir = sys.argv[1], sys.argv[2]
raw = subprocess.check_output(["security", "cms", "-D", "-i", prov_path])
pl = plistlib.loads(raw)
ent = pl["Entitlements"]

# Build entitlements plist strictly permitted by the provisioning profile.
app_ent = {
    "application-identifier": ent["application-identifier"],
    "com.apple.developer.team-identifier": ent["com.apple.developer.team-identifier"],
    "get-task-allow": bool(ent.get("get-task-allow", False)),
}
for k in (
    "aps-environment",
    "com.apple.security.application-groups",
    "keychain-access-groups",
    "com.apple.developer.siri",
    "com.apple.developer.applesignin",
    "com.apple.developer.usernotifications.communication",
    "com.apple.developer.usernotifications.time-sensitive",
    "com.apple.developer.associated-domains",
):
    if k in ent:
        app_ent[k] = ent[k]

ext_ent = {
    "application-identifier": ent["application-identifier"],
    "com.apple.developer.team-identifier": ent["com.apple.developer.team-identifier"],
    "get-task-allow": bool(ent.get("get-task-allow", False)),
}
for k in (
    "com.apple.security.application-groups",
    "keychain-access-groups",
    "com.apple.developer.siri",
):
    if k in ent:
        ext_ent[k] = ent[k]

with open(os.path.join(work_dir, "app.entitlements"), "wb") as f:
    plistlib.dump(app_ent, f)
with open(os.path.join(work_dir, "ext.entitlements"), "wb") as f:
    plistlib.dump(ext_ent, f)

print(f"[sign] App ID: {ent['application-identifier']} | aps-environment={ent.get('aps-environment')} | groups={len(ent.get('com.apple.security.application-groups', []))}")
PY

# Embed provisioning profile in main app and each extension bundle.
cp -p "$PROV" "$APP_DIR/embedded.mobileprovision"

# Sign dylibs and frameworks inside-out.
LIEF_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/out/.patch-venv/bin/python3"
if [[ -d "$APP_DIR/Frameworks" ]]; then
  find "$APP_DIR/Frameworks" -maxdepth 2 \( -name '*.dylib' -o -name '*.framework' \) -print0 | \
    while IFS= read -r -d '' ITEM; do
      if ! codesign --force --sign "$IDENTITY" --keychain "$KC" --timestamp=none "$ITEM" 2>/dev/null; then
        if [[ "$ITEM" == *.dylib && -x "$LIEF_PY" ]]; then
          echo "[sign] Stripping malformed signature via lief on $(basename "$ITEM")..."
          "$LIEF_PY" -c "import sys, os, lief; p=sys.argv[1]; f=lief.MachO.parse(p); [b.remove_signature() for b in f]; f.write(p+'.tmp'); os.chmod(p+'.tmp', 0o755); os.replace(p+'.tmp', p)" "$ITEM"
        fi
        codesign --force --sign "$IDENTITY" --keychain "$KC" --timestamp=none "$ITEM"
      fi
    done
fi

# Sign extensions inside-out.
if [[ -d "$APP_DIR/PlugIns" ]]; then
  for APPEX in "$APP_DIR/PlugIns"/*.appex; do
    [[ -d "$APPEX" ]] || continue
    cp -p "$PROV" "$APPEX/embedded.mobileprovision"
    codesign --force --sign "$IDENTITY" --keychain "$KC" --timestamp=none \
      --entitlements "$WORK_DIR/ext.entitlements" "$APPEX"
  done
fi

# Sign main app bundle.
codesign --force --sign "$IDENTITY" --keychain "$KC" --timestamp=none \
  --entitlements "$WORK_DIR/app.entitlements" "$APP_DIR"

echo "[sign] Verifying signature..."
codesign --verify --deep --strict "$APP_DIR"
echo "[sign] Signature verified OK: $(basename "$APP_DIR")"

if [[ "$DO_INSTALL" -eq 1 ]]; then
  if [[ -z "$DEVICE_ID" ]]; then
    DEVICE_ID="$(python3 - <<'PY'
import json, os, subprocess, tempfile
fd, path = tempfile.mkstemp(suffix=".json")
os.close(fd)
try:
    subprocess.run(["xcrun", "devicectl", "list", "devices", "--json-output", path],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    data = json.load(open(path))
    for dev in data.get("result", {}).get("devices", []):
        cp = dev.get("connectionProperties", {})
        if cp.get("tunnelState") == "connected" or cp.get("pairingState") == "paired":
            print(dev.get("hardwareProperties", {}).get("udid") or dev.get("identifier", ""))
            break
finally:
    if os.path.exists(path):
        os.unlink(path)
PY
)"
  fi
  if [[ -z "$DEVICE_ID" ]]; then
    echo "ERROR: No connected iPhone found via xcrun devicectl list devices" >&2
    exit 1
  fi
  echo "[sign] Installing $(basename "$APP_DIR") onto device $DEVICE_ID ..."
  xcrun devicectl device install app --device "$DEVICE_ID" "$APP_DIR"
  echo "[sign] Installed successfully!"
fi
