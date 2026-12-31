#!/usr/bin/env bash
set -euo pipefail

# macOS/Linux helper for Monolith-iOS GitHub Actions builds (mirrors tools/ci_build.ps1).
# Usage:
#   ./tools/ci_build.sh [--bundle-id xyz.nextalone.nagram|app.swiftgram.ios|ph.telegra.Telegraph] \
#                       [--label stage1] [--run-id <id>] [--watch] [--download] [--no-inject]

REPO="l-357Homicide-l/Monolith-iOS"
WORKFLOW="monolith-build.yml"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${REPO_ROOT}/out"
SIDELOAD_DIR="${SCRIPT_DIR}/sideload"
PATCH_SCRIPT="${SCRIPT_DIR}/patch_ipa_sideload.py"

BUNDLE_ID="xyz.nextalone.nagram"
LABEL="stage1"
RUN_ID=""
NO_INJECT=0
WATCH=0
DOWNLOAD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle-id)
      BUNDLE_ID="$2"
      shift 2
      ;;
    --label)
      LABEL="$2"
      shift 2
      ;;
    --run-id)
      RUN_ID="$2"
      shift 2
      ;;
    --no-inject)
      NO_INJECT=1
      shift
      ;;
    --watch)
      WATCH=1
      shift
      ;;
    --download)
      DOWNLOAD=1
      shift
      ;;
    -h|--help)
      sed -n '4,8p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

case "$BUNDLE_ID" in
  xyz.nextalone.nagram|app.swiftgram.ios|ph.telegra.Telegraph) ;;
  *)
    echo "ERROR: Unsupported bundle_id: $BUNDLE_ID" >&2
    exit 1
    ;;
esac

if ! command -v gh >/dev/null 2>&1; then
  echo "ERROR: GitHub CLI ('gh') is not installed. Install with: brew install gh && gh auth login" >&2
  exit 1
fi

if [[ -z "$RUN_ID" ]]; then
  echo "[ci_build] Triggering $WORKFLOW on $REPO (bundle_id=$BUNDLE_ID, label=$LABEL)..."
  gh workflow run "$WORKFLOW" -R "$REPO" \
    -f "bundle_id=$BUNDLE_ID" \
    -f "release_label=$LABEL"
  sleep 5
  RUN_ID="$(gh run list -R "$REPO" --workflow "$WORKFLOW" --limit 1 --json databaseId --jq '.[0].databaseId')"
  if [[ -z "$RUN_ID" ]]; then
    echo "[ci_build] Could not resolve run ID yet. Check: gh run list -R $REPO" >&2
    exit 1
  fi
fi

echo "[ci_build] Run ID: $RUN_ID"
echo "[ci_build] URL   : https://github.com/$REPO/actions/runs/$RUN_ID"

if [[ "$WATCH" -eq 1 || "$DOWNLOAD" -eq 1 ]]; then
  STATUS="$(gh run view "$RUN_ID" -R "$REPO" --json status --jq '.status')"
  if [[ "$STATUS" != "completed" ]]; then
    gh run watch "$RUN_ID" -R "$REPO" --exit-status
  fi
fi

if [[ "$DOWNLOAD" -eq 1 ]]; then
  DL_DIR="${OUT_DIR}/run_${RUN_ID}"
  mkdir -p "$DL_DIR"
  echo "[ci_build] Downloading artifacts to $DL_DIR ..."
  gh run download "$RUN_ID" -R "$REPO" --dir "$DL_DIR"

  PYTHON_BIN="python3"
  if ! "$PYTHON_BIN" -c "import lief" >/dev/null 2>&1; then
    VENV_DIR="${OUT_DIR}/.patch-venv"
    if [[ ! -x "${VENV_DIR}/bin/python3" ]]; then
      echo "[ci_build] Creating patch venv with lief at $VENV_DIR ..."
      python3 -m venv "$VENV_DIR"
      "${VENV_DIR}/bin/pip" install --quiet --upgrade pip lief
    fi
    PYTHON_BIN="${VENV_DIR}/bin/python3"
  fi

  HAS_ZX=0
  HAS_SF=0
  [[ -f "${SIDELOAD_DIR}/zxPluginsInject.dylib" ]] && HAS_ZX=1
  [[ -f "${SIDELOAD_DIR}/sideloadFixerLol.dylib" ]] && HAS_SF=1

  shopt -s nullglob
  UNSIGNED_IPAS=("${DL_DIR}"/*/*_unsigned.ipa "${DL_DIR}"/*_unsigned.ipa)
  if [[ ${#UNSIGNED_IPAS[@]} -eq 0 ]]; then
    UNSIGNED_IPAS=("${DL_DIR}"/*/*.ipa "${DL_DIR}"/*.ipa)
  fi

  if [[ "$NO_INJECT" -eq 0 && "$HAS_ZX" -eq 1 && "$HAS_SF" -eq 1 && ${#UNSIGNED_IPAS[@]} -gt 0 ]]; then
    for IPA in "${UNSIGNED_IPAS[@]}"; do
      BASE_NAME="$(basename "$IPA" .ipa)"
      BASE_NAME="${BASE_NAME%_unsigned}"
      OUT_IPA="${OUT_DIR}/${BASE_NAME}_feather.ipa"
      echo "[ci_build] Locally patching $(basename "$IPA") -> $(basename "$OUT_IPA") ..."
      "$PYTHON_BIN" "$PATCH_SCRIPT" \
        --input "$IPA" \
        --output "$OUT_IPA" \
        --sideload-dir "$SIDELOAD_DIR"
    done
  elif [[ "$NO_INJECT" -eq 0 && ( "$HAS_ZX" -eq 0 || "$HAS_SF" -eq 0 ) ]]; then
    echo "[ci_build] Local sideload dylibs not found in $SIDELOAD_DIR; leaving unsigned IPA as-is."
  fi

  echo "[ci_build] Artifacts in $OUT_DIR:"
  find "$OUT_DIR" -maxdepth 3 -name "*.ipa" -exec ls -lh {} +
fi
