#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=ci/_xcode_env.sh
source "${SCRIPT_DIR}/_xcode_env.sh"

OUT_DIR="${REPO_ROOT}/.build/unit-tests-c"
mkdir -p "${OUT_DIR}"
BIN_PATH="${OUT_DIR}/test_compat104_fixes"
STAMP_PATH="${OUT_DIR}/test_compat104_fixes.sha256"

C_SOURCES=(
  "${REPO_ROOT}/Tests/UnitTests/test_compat104_fixes.c"
  "${REPO_ROOT}/PlayTools/PlayTools/PTCallerAddressMath.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTDebugTrace.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTRegistration.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTInterposeRegistry.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTCodeSignParser.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTArm64StubMath.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTDetectionRules.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTMetalLibRewriter.c"
  "${REPO_ROOT}/PlayTools/PlayTools/Subsystems/PTSyntheticInputShm.c"
  "${REPO_ROOT}/Packages/PlayCoverModules/Sources/CPlayCoverNetRules/PTNetRuleCore.c"
)

INPUT_HASH=$(
  {
    xcrun clang --version
    printf '%s\n' "${C_SOURCES[@]}"
    find "${REPO_ROOT}/PlayTools/PlayTools" "${REPO_ROOT}/Packages/PlayCoverModules/Sources/CPlayCoverNetRules/include" "${REPO_ROOT}/Packages/PlayCoverModules/Sources/CPlayCoverLumineShm/include" \
      -maxdepth 2 -type f -name '*.h' | LC_ALL=C sort | xargs shasum -a 256
    shasum -a 256 "${C_SOURCES[@]}"
  } | shasum -a 256 | awk '{print $1}'
)

if [[ "${FORCE_REBUILD:-0}" != "1" && -x "${BIN_PATH}" && -f "${STAMP_PATH}" ]] && [[ "$(cat "${STAMP_PATH}")" == "${INPUT_HASH}" ]]; then
  echo "==> Reusing cached pure-C unit test binary (${BIN_PATH})..."
else
  echo "==> Compiling pure-C unit tests with ASan + UBSan..."
  xcrun clang \
    -std=gnu23 \
    -Wall -Wextra -Werror \
    -DPT_UNIT_TEST \
    -g -O1 \
    -fsanitize=address,undefined \
    -fno-omit-frame-pointer \
    -I"${REPO_ROOT}/PlayTools/PlayTools" \
    -I"${REPO_ROOT}/PlayTools/PlayTools/Subsystems" \
    -I"${REPO_ROOT}/Packages/PlayCoverModules/Sources/CPlayCoverNetRules/include" \
    -I"${REPO_ROOT}/Packages/PlayCoverModules/Sources/CPlayCoverLumineShm/include" \
    "${C_SOURCES[@]}" \
    -o "${BIN_PATH}"
  printf '%s\n' "${INPUT_HASH}" > "${STAMP_PATH}"
fi

echo "==> Running ${BIN_PATH}..."
ASAN_OPTIONS=detect_leaks=0:halt_on_error=1 \
UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 \
  "${BIN_PATH}"
