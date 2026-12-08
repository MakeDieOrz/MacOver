#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"

DERIVED_DATA="${REPO_ROOT}/.build/fast-check/dd-playtools"
DERIVED_DATA_EXPLICIT=0
CHECK_FORMAT=0
CLEAN_CACHE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --derived-data)
      DERIVED_DATA="${2:?--derived-data requires a path}"
      DERIVED_DATA_EXPLICIT=1
      shift 2
      ;;
    --check-format)
      CHECK_FORMAT=1
      shift
      ;;
    --clean)
      CLEAN_CACHE=1
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--derived-data <path>] [--check-format] [--clean]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "${CLEAN_CACHE}" -eq 1 ]]; then
  rm -rf "${DERIVED_DATA}"
fi
mkdir -p "${DERIVED_DATA}"

LOG_FILE="$(mktemp "${TMPDIR:-/tmp}/playtools-analyze-log.XXXXXX")"
cleanup() {
  rm -f "${LOG_FILE}"
}
trap cleanup EXIT
: "${DERIVED_DATA_EXPLICIT}"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

if [[ "${CHECK_FORMAT}" -eq 1 ]]; then
  echo "==> Validating .clang-format configuration..."
  xcrun clang-format --style="file:${REPO_ROOT}/.clang-format" --dump-config >/dev/null
  echo "==> Checking clang-format compliance on curated C/ObjC sources..."
  CURATED_FORMAT_FILES=(
    "${REPO_ROOT}/PlayTools/PlayTools/PTCallerAddressMath.h"
    "${REPO_ROOT}/PlayTools/PlayTools/PTCallerAddressMath.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTRegistration.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTRegistration.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTInterposeRegistry.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTInterposeRegistry.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTDebugTrace.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTDebugTrace.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTCodeSignParser.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTCodeSignParser.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTArm64StubMath.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTArm64StubMath.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTDetectionRules.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTDetectionRules.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTMetalLibRewriter.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTMetalLibRewriter.c"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTTelemetryShm.h"
    "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTTelemetryShm.c"
    "${REPO_ROOT}/Packages/PlayCoverModules/Sources/CPlayCoverNetRules/include/PTNetRuleCore.h"
    "${REPO_ROOT}/Packages/PlayCoverModules/Sources/CPlayCoverNetRules/PTNetRuleCore.c"
    "${REPO_ROOT}/PlayTools/PlayTools/PlayLoader.h"
    "${REPO_ROOT}/PlayTools/PlayTools/PlayLoader.m"
    "${REPO_ROOT}/PlayTools/CoverUseBridge/CoverUseBridge.h"
    "${REPO_ROOT}/PlayTools/CoverUseBridge/CoverUseBridge.m"
  )
  CLANG_FORMAT_BIN="$(xcrun --find clang-format)"
  "${CLANG_FORMAT_BIN}" --style="file:${REPO_ROOT}/.clang-format" --dry-run --Werror "${CURATED_FORMAT_FILES[@]}"
  CLANG_TIDY_BIN="$(command -v clang-tidy || true)"
  if [[ -z "${CLANG_TIDY_BIN}" && -x "/opt/homebrew/opt/llvm/bin/clang-tidy" ]]; then
    CLANG_TIDY_BIN="/opt/homebrew/opt/llvm/bin/clang-tidy"
  fi
  if [[ -n "${CLANG_TIDY_BIN}" ]]; then
    echo "==> Validating .clang-tidy configuration..."
    "${CLANG_TIDY_BIN}" --config-file="${REPO_ROOT}/.clang-tidy" --dump-config >/dev/null
  else
    echo "==> Note: clang-tidy not installed locally; skipping .clang-tidy dump-config check."
  fi
fi

SHARED_CAS_PATH="${COMPILATION_CACHE_CAS_PATH:-$HOME/.cache/macover-xcode-cas}"
SHARED_CAS_LIMIT="${MACOVER_XCODE_CAS_LIMIT:-4G}"
SHARED_MODULE_CACHE="${MACOVER_XCODE_MODULE_CACHE:-$HOME/Library/Developer/Xcode/DerivedData/ModuleCache.noindex}"
SHARED_SDK_STAT_CACHE_DIR="${MACOVER_XCODE_SDK_STAT_CACHE_DIR:-$HOME/Library/Developer/Xcode/DerivedData}"
mkdir -p "${SHARED_CAS_PATH}" "${SHARED_MODULE_CACHE}" "${SHARED_SDK_STAT_CACHE_DIR}"

ANALYZE_CACHE_ARGS=(
  "COMPILATION_CACHE_CAS_PATH=${SHARED_CAS_PATH}"
  "COMPILATION_CACHE_LIMIT_SIZE=${SHARED_CAS_LIMIT}"
  "MODULE_CACHE_DIR=${SHARED_MODULE_CACHE}"
  "SDK_STAT_CACHE_DIR=${SHARED_SDK_STAT_CACHE_DIR}"
)

echo "==> Running Clang Static Analyzer on PlayTools (Mac Catalyst arm64)..."
xcodebuild \
  -project "${REPO_ROOT}/PlayTools/PlayTools.xcodeproj" \
  -scheme PlayTools \
  -configuration Debug \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath "${DERIVED_DATA}" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES \
  COMPILER_INDEX_STORE_ENABLE=NO \
  CLANG_ENABLE_COMPILE_CACHE=NO \
  CLANG_ANALYZER_OUTPUT=text \
  CLANG_ANALYZER_LOCALIZABILITY_NONLOCALIZED=NO \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  ${ANALYZE_CACHE_ARGS[@]+"${ANALYZE_CACHE_ARGS[@]}"} \
  analyze 2>&1 | tee "${LOG_FILE}"

echo "==> Checking analyzer diagnostics for PlayTools sources..."
python3 - "${REPO_ROOT}" "${LOG_FILE}" <<'PY'
import re
import sys
from pathlib import Path

raw_root = str(Path(sys.argv[1]))
repo_root = str(Path(sys.argv[1]).resolve())
log_path = Path(sys.argv[2]).resolve()
target_prefixes = tuple(dict.fromkeys([f"{repo_root}/PlayTools/", f"{raw_root}/PlayTools/"]))

findings = []
for raw_line in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
    stripped = raw_line.strip()
    if ": warning:" in stripped and any(prefix in stripped for prefix in target_prefixes):
        # Exclude standard compiler flags like [-Wundeclared-selector]; retain static analyzer checker tags [checker.name].
        if "[-W" not in stripped and re.search(r"\[[A-Za-z0-9_.]+]$", stripped):
            findings.append(stripped)

print(f"Clang Static Analyzer findings count: {len(findings)}")
for item in findings:
    cleaned = item.replace(repo_root + "/", "").replace(raw_root + "/", "")
    print("  " + cleaned)

if findings:
    sys.exit(1)
PY
