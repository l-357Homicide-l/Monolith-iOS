#!/usr/bin/env bash
set -euo pipefail

# Build Monolith-iOS locally on Apple Silicon macOS using Bazel 9.2.0 + Xcode.
# Usage:
#   ./tools/local_build.sh [--bundle-id xyz.nextalone.nagram|app.swiftgram.ios|ph.telegra.Telegraph] \
#                          [--label stage1-local] [--install] [--no-inject] [--jobs 6]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${REPO_ROOT}/out"
SIDELOAD_DIR="${SCRIPT_DIR}/sideload"
PATCH_SCRIPT="${SCRIPT_DIR}/patch_ipa_sideload.py"
CACHE_DIR="${HOME}/telegram-bazel-cache"

BUNDLE_ID="xyz.nextalone.nagram"
LABEL="stage1-local"
JOBS="6"
RAM_MB="11264"
NO_INJECT=0
DO_INSTALL=0
CONFIG="release_arm64"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --ram-mb) RAM_MB="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --no-inject) NO_INJECT=1; shift ;;
    --install) DO_INSTALL=1; shift ;;
    -h|--help) sed -n '4,7p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

cd "$REPO_ROOT"

# Reuse pre-downloaded tools/bazel inside build-input/ so Make.py does not download it twice.
mkdir -p build-input
BAZEL_VER="$(python3 -c 'import json; print(json.load(open("versions.json"))["bazel"].split(":")[0])')"
APP_VER="$(python3 -c 'import json; print(json.load(open("versions.json"))["app"])')"
BAZEL_BIN="build-input/bazel-${BAZEL_VER}-darwin-arm64"
if [[ -x "tools/bazel" && ! -f "$BAZEL_BIN" ]]; then
  cp -p "tools/bazel" "$BAZEL_BIN"
  chmod +x "$BAZEL_BIN"
fi

# Tune local.bazelrc for Xcode 27.x + Apple Silicon 16 GB RAM.
cat > local.bazelrc <<RC
build --features=no_include_scanning
build --host_features=no_include_scanning
build --copt=-Wno-error
build --cxxopt=-Wno-error
build --objccopt=-Wno-error
build --@build_bazel_rules_swift//swift:copt=-no-warnings-as-errors
build --jobs=${JOBS}
build --curses=no
build --show_progress_rate_limit=30
RC

# Build configuration JSON (keeps team_id matching fake-codesigning profiles for compilation).
python3 - <<PY
import json, os
cfg = json.load(open("build-system/appstore-configuration.json"))
bundle_id = "${BUNDLE_ID}"
cfg["bundle_id"] = bundle_id
if bundle_id == "xyz.nextalone.nagram":
    cfg["appstore_id"] = "6781000861"
    n_id = os.environ.get("NAGRAM_API_ID", "").strip()
    n_hash = os.environ.get("NAGRAM_API_HASH", "").strip()
    if n_id and n_hash:
        cfg["api_id"] = n_id
        cfg["api_hash"] = n_hash
elif bundle_id == "app.swiftgram.ios":
    cfg["appstore_id"] = "6471879502"
    s_id = os.environ.get("SWIFTGRAM_API_ID", "").strip()
    s_hash = os.environ.get("SWIFTGRAM_API_HASH", "").strip()
    if s_id and s_hash:
        cfg["api_id"] = s_id
        cfg["api_hash"] = s_hash
with open("build-input/monolith-configuration.json", "w") as f:
    json.dump(cfg, f, indent=2)
printable = dict(cfg)
printable["api_hash"] = "<MASKED>"
print("[local_build] monolith-configuration.json:")
print(json.dumps(printable, indent=2))
PY

OFFSET="$(tr -d '[:space:]' < build_number_offset)"
BUILD_NUMBER="$((OFFSET + $(date +%j | sed 's/^0*//') ))"

# Prepare fake codesigning copy with future ExpirationDate (2029-12-31) for compilation.
# Use an isolated temporary keychain so the user's real signing keychain stays untouched.
python3 build-system/Make/ImportCertificates.py --path build-system/fake-codesigning/certs
rm -rf build-input/codesigning-monolith
cp -R build-system/fake-codesigning build-input/codesigning-monolith

python3 - <<PY
import datetime, glob, os, plistlib, re, subprocess, tempfile

bundle_id = "${BUNDLE_ID}"
profiles_dir = "build-input/codesigning-monolith/profiles"
keychain = "temp.keychain"

def resolve_cn():
    ids = subprocess.check_output(
        ["security", "find-identity", "-p", "codesigning", keychain]
    ).decode("utf-8", errors="replace")
    m = re.search(r'"([^"]+)"', ids)
    if m:
        return m.group(1)
    raise RuntimeError("Could not resolve fake SelfSigned signing identity in temp.keychain")

def replace_bundle_id(obj):
    if isinstance(obj, str):
        return obj.replace("ph.telegra.Telegraph", bundle_id)
    if isinstance(obj, list):
        return [replace_bundle_id(x) for x in obj]
    if isinstance(obj, dict):
        return {k: replace_bundle_id(v) for k, v in obj.items()}
    return obj

cn = resolve_cn()
print(f"[local_build] Resigning fake profiles with CN={cn} (bundle_id={bundle_id})")
new_expiry = datetime.datetime(2029, 12, 31, 23, 59, 59)
for path in sorted(glob.glob(os.path.join(profiles_dir, "*.mobileprovision"))):
    raw_xml = subprocess.check_output(["security", "cms", "-D", "-i", path])
    pl = plistlib.loads(raw_xml)
    pl["ExpirationDate"] = new_expiry
    pl.pop("DER-Encoded-Profile", None)
    if bundle_id != "ph.telegra.Telegraph":
        pl = replace_bundle_id(pl)
    with tempfile.NamedTemporaryFile("wb", suffix=".plist", delete=False) as tf:
        plistlib.dump(pl, tf, fmt=plistlib.FMT_XML)
        plist_path = tf.name
    try:
        subprocess.check_call(
            ["security", "cms", "-S", "-k", keychain, "-N", cn, "-i", plist_path, "-o", path]
        )
    finally:
        os.unlink(plist_path)
print("[local_build] Fake profiles ready.")
PY

echo "[local_build] Building ${CONFIG} (build ${BUILD_NUMBER}, jobs=${JOBS}, ram=${RAM_MB}MB)..."
mkdir -p "$CACHE_DIR" build/raw_artifacts
python3 -u build-system/Make/Make.py \
  --cacheDir="$CACHE_DIR" \
  --overrideXcodeVersion \
  build \
  --configurationPath="build-input/monolith-configuration.json" \
  --codesigningInformationPath="build-input/codesigning-monolith" \
  --configuration="$CONFIG" \
  --buildNumber="$BUILD_NUMBER" \
  --outputBuildArtifactsPath="build/raw_artifacts"

RAW_IPA=""
if [[ -f "build/raw_artifacts/Telegram.ipa" ]]; then
  RAW_IPA="build/raw_artifacts/Telegram.ipa"
elif [[ -f "bazel-bin/Telegram/Telegram.ipa" ]]; then
  RAW_IPA="bazel-bin/Telegram/Telegram.ipa"
else
  RAW_IPA="$(find bazel-out -name Telegram.ipa -print -quit || true)"
fi
if [[ -z "$RAW_IPA" || ! -f "$RAW_IPA" ]]; then
  echo "ERROR: Built Telegram.ipa not found!" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
PYTHON_BIN="python3"
if ! "$PYTHON_BIN" -c "import lief" >/dev/null 2>&1; then
  VENV_DIR="${OUT_DIR}/.patch-venv"
  if [[ ! -x "${VENV_DIR}/bin/python3" ]]; then
    python3 -m venv "$VENV_DIR"
    "${VENV_DIR}/bin/pip" install --quiet --upgrade pip lief
  fi
  PYTHON_BIN="${VENV_DIR}/bin/python3"
fi

EXTRA_ARGS=()
SUFFIX="_feather"
if [[ "$NO_INJECT" -eq 1 || ! -f "${SIDELOAD_DIR}/zxPluginsInject.dylib" || ! -f "${SIDELOAD_DIR}/sideloadFixerLol.dylib" ]]; then
  EXTRA_ARGS=(--no-inject)
  SUFFIX="_unsigned"
fi

OUT_IPA="${OUT_DIR}/Monolith_${APP_VER}_${LABEL}_b${BUILD_NUMBER}${SUFFIX}.ipa"
"$PYTHON_BIN" "$PATCH_SCRIPT" \
  --input "$RAW_IPA" \
  --output "$OUT_IPA" \
  --sideload-dir "$SIDELOAD_DIR" \
  ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}

echo "[local_build] Output IPA: $OUT_IPA"

if [[ "$DO_INSTALL" -eq 1 ]]; then
  "${SCRIPT_DIR}/sign_and_install.sh" "$OUT_IPA"
fi
