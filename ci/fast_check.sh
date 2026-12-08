#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"

MODE="incremental"
BASE_REF=""
RUN_HARNESS="auto"
PLAYTOOLS_FW=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --full)
      MODE="full"
      shift
      ;;
    --base)
      BASE_REF="${2:?--base requires a git ref}"
      shift 2
      ;;
    --skip-harness)
      RUN_HARNESS="never"
      shift
      ;;
    --with-harness)
      RUN_HARNESS="always"
      shift
      ;;
    --playtools-framework)
      PLAYTOOLS_FW="${2:?--playtools-framework requires a path}"
      shift 2
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ci/fast_check.sh [options]

Fast local developer verification with incremental git-diff detection,
shared Xcode 27 CAS compilation caching, SwiftLint caching, and parallel checks.

Options:
  --full                        Run full check suite (SwiftLint, C unit tests, SwiftPM, static analysis, harness)
  --base <git-ref>              Compare changes against <git-ref> (default: dirty tree, else master...HEAD)
  --skip-harness                Skip RuntimeHarness even when PlayTools changed
  --with-harness                Force running RuntimeHarness
  --playtools-framework <path>  Use an already-built PlayTools.framework for RuntimeHarness
  -h, --help                    Show this help message
EOF
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

# Auto-resolve Xcode 27 DEVELOPER_DIR when active xcode-select points to CommandLineTools.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  ACTIVE_DEV="$(xcode-select -p 2>/dev/null || true)"
  if [[ ! -x "${ACTIVE_DEV}/usr/bin/xcodebuild" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

export COMPILATION_CACHE_CAS_PATH="${MACOVER_XCODE_CAS:-$HOME/.cache/macover-xcode-cas}"
export COMPILATION_CACHE_LIMIT_SIZE="${MACOVER_XCODE_CAS_LIMIT:-4G}"
export MACOVER_XCODE_CAS_MAX_MB="${MACOVER_XCODE_CAS_MAX_MB:-4096}"
export MACOVER_XCODE_MODULE_CACHE="${MACOVER_XCODE_MODULE_CACHE:-$HOME/Library/Developer/Xcode/DerivedData/ModuleCache.noindex}"
export MACOVER_XCODE_SDK_STAT_CACHE_DIR="${MACOVER_XCODE_SDK_STAT_CACHE_DIR:-$HOME/Library/Developer/Xcode/DerivedData}"
export MACOVER_HARNESS_CACHE="${MACOVER_HARNESS_CACHE:-$HOME/.cache/macover-harness-build-cache}"
mkdir -p "${COMPILATION_CACHE_CAS_PATH}" "${MACOVER_HARNESS_CACHE}" "${MACOVER_XCODE_MODULE_CACHE}" "${MACOVER_XCODE_SDK_STAT_CACHE_DIR}"

CACHE_ROOT="${REPO_ROOT}/.build/fast-check"
SWIFTLINT_CACHE_ROOT="${CACHE_ROOT}/swiftlint-root"
SWIFTLINT_CACHE_PT="${CACHE_ROOT}/swiftlint-pt"
PT_DD="${CACHE_ROOT}/dd-playtools"
ANALYZE_DD="${PT_DD}"
TESTS_DD="${CACHE_ROOT}/dd-tests"
mkdir -p "${CACHE_ROOT}" "${SWIFTLINT_CACHE_ROOT}" "${SWIFTLINT_CACHE_PT}"

LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macover-fast-check.XXXXXX")"
cleanup() {
  rm -rf "${LOG_DIR}"
}
trap cleanup EXIT

now_ms() {
  python3 -c 'import time; print(int(time.clock_gettime(time.CLOCK_MONOTONIC) * 1000))'
}

fmt_duration() {
  python3 -c "print(f'{($2 - $1) / 1000.0:.2f}s')"
}

detect_changed_files() {
  if [[ -n "${BASE_REF}" ]]; then
    git -C "${REPO_ROOT}" diff --name-only "${BASE_REF}"
    git -C "${REPO_ROOT}" ls-files --others --exclude-standard
    return
  fi

  local dirty
  dirty="$({
    git -C "${REPO_ROOT}" diff --name-only HEAD 2>/dev/null || true
    git -C "${REPO_ROOT}" ls-files --others --exclude-standard 2>/dev/null || true
  } | sort -u)"

  if [[ -n "${dirty}" ]]; then
    printf '%s\n' "${dirty}"
    return
  fi

  if git -C "${REPO_ROOT}" rev-parse --verify master >/dev/null 2>&1; then
    local head_sha master_sha
    head_sha="$(git -C "${REPO_ROOT}" rev-parse HEAD)"
    master_sha="$(git -C "${REPO_ROOT}" rev-parse master)"
    if [[ "${head_sha}" != "${master_sha}" ]]; then
      git -C "${REPO_ROOT}" diff --name-only master...HEAD
      return
    fi
  fi
}

RUN_SWIFTLINT_ROOT=0
RUN_SWIFTLINT_PT=0
RUN_C_TESTS=0
RUN_SPM_TESTS=0
SPM_FILTERS=()
RUN_STATIC_ANALYSIS=0
RUN_FORMAT_ONLY=0
RUN_XCODE_TESTS=0
RUN_HARNESS_FLAG=0
HARNESS_SCENARIOS=""

if [[ "${MODE}" == "full" ]]; then
  RUN_SWIFTLINT_ROOT=1
  RUN_SWIFTLINT_PT=1
  RUN_C_TESTS=1
  RUN_SPM_TESTS=1
  RUN_STATIC_ANALYSIS=1
  RUN_XCODE_TESTS=1
  if [[ "${RUN_HARNESS}" != "never" ]]; then
    RUN_HARNESS_FLAG=1
    HARNESS_SCENARIOS="1-20"
  fi
else
  CHANGED_FILES="$(detect_changed_files || true)"
  if [[ -z "${CHANGED_FILES}" ]]; then
    echo "==> No modified files detected; running baseline fast smoke checks (SwiftLint + C tests + SwiftPM)."
    RUN_SWIFTLINT_ROOT=1
    RUN_SWIFTLINT_PT=1
    RUN_C_TESTS=1
    RUN_SPM_TESTS=1
  else
    echo "==> Changed files detected:"
    printf '    %s\n' ${CHANGED_FILES}

    SCENARIO_SET=""
    add_scenarios() {
      if [[ -z "${SCENARIO_SET}" ]]; then
        SCENARIO_SET="$1"
      else
        SCENARIO_SET="${SCENARIO_SET},$1"
      fi
    }

    while IFS= read -r file; do
      [[ -z "${file}" ]] && continue
      case "${file}" in
        .swiftlint.yml)
          RUN_SWIFTLINT_ROOT=1
          ;;
        PlayTools/.swiftlint.yml)
          RUN_SWIFTLINT_PT=1
          ;;
        PlayTools/*.swift|PlayTools/**/*.swift)
          RUN_SWIFTLINT_PT=1
          ;;
        *.swift)
          RUN_SWIFTLINT_ROOT=1
          ;;
      esac

      case "${file}" in
        Tests/UnitTests/*|ci/run_unit_tests_c.sh|PlayTools/PlayTools/PTCallerAddressMath.*|PlayTools/PlayTools/Subsystems/PTDebugTrace.*|PlayTools/PlayTools/Subsystems/PTRegistration.*|PlayTools/PlayTools/Subsystems/PTInterposeRegistry.*|PlayTools/PlayTools/Subsystems/PTCodeSignParser.*|PlayTools/PlayTools/Subsystems/PTArm64StubMath.*|PlayTools/PlayTools/Subsystems/PTDetectionRules.*|PlayTools/PlayTools/Subsystems/PTMetalLibRewriter.*|PlayTools/PlayTools/Subsystems/PTSyntheticInputShm.*|Packages/PlayCoverModules/Sources/CPlayCoverNetRules/*|Packages/PlayCoverModules/Sources/CPlayCoverLumineShm/*)
          RUN_C_TESTS=1
          ;;
      esac

      case "${file}" in
        PlayTools/*.c|PlayTools/*.h|PlayTools/*.m|PlayTools/**/*.c|PlayTools/**/*.h|PlayTools/**/*.m|Packages/PlayCoverModules/Sources/CPlayCoverNetRules/*|Packages/PlayCoverModules/Sources/CPlayCoverLumineShm/*|.clang-format|ci/run_static_analysis.sh)
          RUN_STATIC_ANALYSIS=1
          RUN_FORMAT_ONLY=1
          ;;
      esac

      case "${file}" in
        Packages/PlayCoverModules/Package.swift|Packages/PlayCoverModules/Sources/PlayCoverCore/*|Packages/PlayCoverModules/Sources/CPlayCoverNetRules/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS=("ALL")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverMachO/*|Packages/PlayCoverModules/Tests/PlayCoverMachOSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverMachOSPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverNetwork/*|Packages/PlayCoverModules/Tests/PlayCoverNetworkSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverNetworkSPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverSandbox/*|Packages/PlayCoverModules/Tests/PlayCoverSandboxSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverSandboxSPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverInstaller/*|Packages/PlayCoverModules/Tests/PlayCoverInstallerSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverInstallerSPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverUI/*|Packages/PlayCoverModules/Tests/PlayCoverUISPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverUISPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverMCP/*|Packages/PlayCoverModules/Sources/macover-mcp/*|Packages/PlayCoverModules/Tests/PlayCoverMCPSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverMCPSPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverTelemetry/*|Packages/PlayCoverModules/Sources/CPlayCoverTelemetryShm/*|Packages/PlayCoverModules/Tests/PlayCoverTelemetrySPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverTelemetrySPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverKeymapping/*|Packages/PlayCoverModules/Tests/PlayCoverCoreSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverCoreSPMTests")
          ;;
        Packages/PlayCoverModules/Sources/MacOverVPhone/*|Packages/PlayCoverModules/Sources/macover/*|Packages/PlayCoverModules/Tests/MacOverVPhoneSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("MacOverVPhoneSPMTests")
          ;;
        Packages/PlayCoverModules/Sources/PlayCoverLumine/*|Packages/PlayCoverModules/Sources/CPlayCoverLumineShm/*|Packages/PlayCoverModules/Tests/PlayCoverLumineSPMTests/*)
          RUN_SPM_TESTS=1
          SPM_FILTERS+=("PlayCoverLumineSPMTests")
          ;;
      esac

      case "${file}" in
        PlayCover/*|PlayCoverTests/*|PlayCoverHelper/*|PlayCoverMCPCLI/*|MacOverCLI/*|PlayCover.xcodeproj/*)
          RUN_XCODE_TESTS=1
          ;;
        Config/*.xcconfig)
          RUN_XCODE_TESTS=1
          RUN_STATIC_ANALYSIS=1
          ;;
      esac

      case "${file}" in
        Tests/RuntimeHarness/*)
          RUN_HARNESS_FLAG=1
          add_scenarios "1-20"
          ;;
        PlayTools/*)
          RUN_HARNESS_FLAG=1
          case "${file}" in
            *PTSafeMode*|*UserPluginLoader*|*PlayLoader*) add_scenarios "1-3" ;;
            *PTDebugTrace*) add_scenarios "4" ;;
            *PlaySettings*|*PlayScreen*|*PTGraphicsVirtualizer*) add_scenarios "5,6,15" ;;
            *PTFSVirtualizer*|*PTFS*) add_scenarios "7,8,10" ;;
            *PTSvcInterceptor*|*PTArm64StubMath*|*PTDyld*) add_scenarios "9,10,12,13" ;;
            *PTNetwork*) add_scenarios "14,15" ;;
            *CoverUseBridge*) add_scenarios "16" ;;
            *PTTelemetryShm*) add_scenarios "17" ;;
            *PTLocationVirtualizer*|*PTVirtualCameraFeed*) add_scenarios "18" ;;
            *PTFrameworkCompat*) add_scenarios "19,20" ;;
            *) add_scenarios "1-20" ;;
          esac
          ;;
      esac
    done <<< "${CHANGED_FILES}"

    if [[ -n "${SCENARIO_SET}" ]]; then
      HARNESS_SCENARIOS="$(python3 -c '
import sys
nums = set()
for part in sys.argv[1].split(","):
    if "-" in part:
        a, b = map(int, part.split("-", 1))
        nums.update(range(a, b + 1))
    elif part:
        nums.add(int(part))
print(",".join(str(n) for n in sorted(nums)))
' "${SCENARIO_SET}")"
    fi
  fi
fi

if [[ "${RUN_HARNESS}" == "never" ]]; then
  RUN_HARNESS_FLAG=0
elif [[ "${RUN_HARNESS}" == "always" ]]; then
  RUN_HARNESS_FLAG=1
  if [[ -z "${HARNESS_SCENARIOS}" ]]; then
    HARNESS_SCENARIOS="1-20"
  fi
fi

echo "==> Mode: ${MODE} | DEVELOPER_DIR=${DEVELOPER_DIR:-$(xcode-select -p)} | CAS=${COMPILATION_CACHE_CAS_PATH} (limit=${COMPILATION_CACHE_LIMIT_SIZE})"

OVERALL_START="$(now_ms)"
JOB_NAMES=()
JOB_PIDS=()
JOB_LOGS=()
JOB_STARTS=()

launch_job() {
  local name="$1"
  shift
  local idx="${#JOB_NAMES[@]}"
  local log_file="${LOG_DIR}/job_${idx}.log"
  JOB_NAMES+=("${name}")
  JOB_LOGS+=("${log_file}")
  JOB_STARTS+=("$(now_ms)")
  (
    "$@"
  ) >"${log_file}" 2>&1 &
  JOB_PIDS+=("$!")
}

run_swiftlint_root() {
  command -v swiftlint >/dev/null 2>&1 || { echo "SwiftLint not installed; skipping."; return 0; }
  local tool_lib="${DEVELOPER_DIR:-$(xcode-select -p)}/Toolchains/XcodeDefault.xctoolchain/usr/lib"
  (cd "${REPO_ROOT}" && DYLD_FRAMEWORK_PATH="${tool_lib}${DYLD_FRAMEWORK_PATH:+:$DYLD_FRAMEWORK_PATH}" \
    swiftlint lint --strict --cache-path "${SWIFTLINT_CACHE_ROOT}")
}

run_swiftlint_pt() {
  command -v swiftlint >/dev/null 2>&1 || { echo "SwiftLint not installed; skipping."; return 0; }
  local tool_lib="${DEVELOPER_DIR:-$(xcode-select -p)}/Toolchains/XcodeDefault.xctoolchain/usr/lib"
  (cd "${REPO_ROOT}/PlayTools" && DYLD_FRAMEWORK_PATH="${tool_lib}${DYLD_FRAMEWORK_PATH:+:$DYLD_FRAMEWORK_PATH}" \
    swiftlint lint --strict --cache-path "${SWIFTLINT_CACHE_PT}")
}

run_spm_tests() {
  local args=(test --package-path "${REPO_ROOT}/Packages/PlayCoverModules")
  local use_all=0
  local uniq_filters=()
  if [[ "${#SPM_FILTERS[@]}" -gt 0 ]]; then
    local f
    for f in "${SPM_FILTERS[@]}"; do
      if [[ "${f}" == "ALL" ]]; then
        use_all=1
        break
      fi
      [[ -n "${f}" ]] && uniq_filters+=("${f}")
    done
  fi
  if [[ "${use_all}" -eq 0 && "${#uniq_filters[@]}" -gt 0 ]]; then
    local joined
    joined="$(printf '%s\n' "${uniq_filters[@]}" | sort -u | paste -sd'|' -)"
    args+=(--filter "${joined}")
  fi
  swift "${args[@]}"
}

run_static_analysis_job() {
  local args=(--derived-data "${ANALYZE_DD}")
  if [[ "${RUN_FORMAT_ONLY}" -eq 1 || "${MODE}" == "full" ]]; then
    args+=(--check-format)
  fi
  SKIP_SWIFTLINT=1 "${REPO_ROOT}/ci/run_static_analysis.sh" "${args[@]}"
}

prepare_cloned_spm_dir() {
  local local_spm="${CACHE_ROOT}/spm-packages"
  if [[ -d "${local_spm}/checkouts" ]]; then
    echo "${local_spm}"
    return 0
  fi
  local spm_dir
  for spm_dir in "${HOME}"/Library/Developer/Xcode/DerivedData/PlayCover-*/SourcePackages; do
    if [[ -d "${spm_dir}/checkouts" ]]; then
      mkdir -p "${local_spm}"
      ditto "${spm_dir}" "${local_spm}"
      echo "${local_spm}"
      return 0
    fi
  done
  echo "${local_spm}"
}

run_xcode_tests_job() {
  local local_spm
  local_spm="$(prepare_cloned_spm_dir)"
  find "${TESTS_DD}/Logs/Test" -maxdepth 1 -name '*.xcresult' -exec rm -rf {} + 2>/dev/null || true
  CI=true xcodebuild \
    -workspace "${REPO_ROOT}/PlayCover.xcworkspace" \
    -scheme PlayCoverTests \
    -configuration Debug \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "${TESTS_DD}" \
    -clonedSourcePackagesDirPath "${local_spm}" \
    COMPILATION_CACHE_CAS_PATH="${COMPILATION_CACHE_CAS_PATH}" \
    COMPILATION_CACHE_ENABLE_CACHING=YES \
    COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES \
    COMPILATION_CACHE_LIMIT_SIZE="${COMPILATION_CACHE_LIMIT_SIZE}" \
    MODULE_CACHE_DIR="${MACOVER_XCODE_MODULE_CACHE}" \
    SDK_STAT_CACHE_DIR="${MACOVER_XCODE_SDK_STAT_CACHE_DIR}" \
    CLANG_ENABLE_PREFIX_MAPPING=YES \
    CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
    SWIFT_ENABLE_PREFIX_MAPPING=YES \
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=NO \
    COMPILER_INDEX_STORE_ENABLE=NO \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    test
}

run_harness_job() {
  local fw_path="${PLAYTOOLS_FW}"
  if [[ -z "${fw_path}" ]]; then
    SKIP_SWIFTLINT=1 xcodebuild \
      -project "${REPO_ROOT}/PlayTools/PlayTools.xcodeproj" \
      -scheme PlayTools \
      -configuration Release \
      -destination 'generic/platform=macOS,variant=Mac Catalyst' \
      -derivedDataPath "${PT_DD}" \
      ARCHS=arm64 \
      ONLY_ACTIVE_ARCH=NO \
      COMPILATION_CACHE_CAS_PATH="${COMPILATION_CACHE_CAS_PATH}" \
      COMPILATION_CACHE_ENABLE_CACHING=YES \
      COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES \
      COMPILATION_CACHE_LIMIT_SIZE="${COMPILATION_CACHE_LIMIT_SIZE}" \
      MODULE_CACHE_DIR="${MACOVER_XCODE_MODULE_CACHE}" \
      SDK_STAT_CACHE_DIR="${MACOVER_XCODE_SDK_STAT_CACHE_DIR}" \
      CLANG_ENABLE_PREFIX_MAPPING=YES \
      CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
      SWIFT_ENABLE_PREFIX_MAPPING=YES \
      SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=NO \
      COMPILER_INDEX_STORE_ENABLE=NO \
      CODE_SIGN_IDENTITY=- \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGNING_ALLOWED=NO \
      build
    fw_path="${PT_DD}/Build/Products/Release-maccatalyst/PlayTools.framework"
  fi
  local bridge_path
  bridge_path="$(dirname "${fw_path}")/CoverUseBridge.dylib"
  local extra_args=(--playtools-framework "${fw_path}" --build-cache-dir "${MACOVER_HARNESS_CACHE}")
  if [[ -f "${bridge_path}" ]]; then
    extra_args+=(--cover-use-bridge "${bridge_path}")
  fi
  if [[ -n "${HARNESS_SCENARIOS}" ]]; then
    extra_args+=(--scenarios "${HARNESS_SCENARIOS}")
  fi
  python3 "${REPO_ROOT}/Tests/RuntimeHarness/run_runtime_harness.py" "${extra_args[@]}"
}

# Launch independent parallel checks
[[ "${RUN_SWIFTLINT_ROOT}" -eq 1 ]] && launch_job "SwiftLint (root)" run_swiftlint_root
[[ "${RUN_SWIFTLINT_PT}" -eq 1 ]] && launch_job "SwiftLint (PlayTools)" run_swiftlint_pt
[[ "${RUN_C_TESTS}" -eq 1 ]] && launch_job "Pure-C Unit Tests" "${REPO_ROOT}/ci/run_unit_tests_c.sh"
[[ "${RUN_SPM_TESTS}" -eq 1 ]] && launch_job "SwiftPM Tests" run_spm_tests
[[ "${RUN_STATIC_ANALYSIS}" -eq 1 ]] && launch_job "Clang Static Analyzer" run_static_analysis_job
[[ "${RUN_XCODE_TESTS}" -eq 1 ]] && launch_job "Xcode PlayCoverTests" run_xcode_tests_job

FAILURES=0
for i in "${!JOB_PIDS[@]}"; do
  pid="${JOB_PIDS[$i]}"
  name="${JOB_NAMES[$i]}"
  log_file="${JOB_LOGS[$i]}"
  start_ms="${JOB_STARTS[$i]}"
  if wait "${pid}"; then
    end_ms="$(now_ms)"
    echo "[PASS] ${name} ($(fmt_duration "${start_ms}" "${end_ms}"))"
  else
    end_ms="$(now_ms)"
    echo "[FAIL] ${name} ($(fmt_duration "${start_ms}" "${end_ms}"))" >&2
    cat "${log_file}" >&2
    FAILURES=$((FAILURES + 1))
  fi
done

if [[ "${FAILURES}" -eq 0 && "${RUN_HARNESS_FLAG}" -eq 1 ]]; then
  h_start="$(now_ms)"
  if run_harness_job; then
    h_end="$(now_ms)"
    echo "[PASS] RuntimeHarness (${HARNESS_SCENARIOS:-1-20}) ($(fmt_duration "${h_start}" "${h_end}"))"
  else
    h_end="$(now_ms)"
    echo "[FAIL] RuntimeHarness (${HARNESS_SCENARIOS:-1-20}) ($(fmt_duration "${h_start}" "${h_end}"))" >&2
    FAILURES=$((FAILURES + 1))
  fi
fi

prune_cas_if_needed() {
  [[ -d "${COMPILATION_CACHE_CAS_PATH}" ]] || return 0
  local max_kb=$(( MACOVER_XCODE_CAS_MAX_MB * 1024 ))
  local cas_kb
  cas_kb="$(du -sk "${COMPILATION_CACHE_CAS_PATH}" 2>/dev/null | awk '{print $1}')"
  [[ -n "${cas_kb}" ]] || return 0
  if (( cas_kb > max_kb )); then
    local dev_dir="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || echo /Applications/Xcode.app/Contents/Developer)}"
    local llvm_cas="${dev_dir}/Toolchains/XcodeDefault.xctoolchain/usr/bin/llvm-cas"
    if [[ -x "${llvm_cas}" && -d "${COMPILATION_CACHE_CAS_PATH}/builtin" ]]; then
      "${llvm_cas}" --cas "${COMPILATION_CACHE_CAS_PATH}/builtin" --prune >/dev/null 2>&1 || true
      cas_kb="$(du -sk "${COMPILATION_CACHE_CAS_PATH}" 2>/dev/null | awk '{print $1}')"
    fi
    if (( cas_kb > max_kb )); then
      echo "==> CAS cache ($(( cas_kb / 1024 )) MB) exceeded ${MACOVER_XCODE_CAS_MAX_MB} MB limit; resetting ${COMPILATION_CACHE_CAS_PATH}..."
      rm -rf "${COMPILATION_CACHE_CAS_PATH}/builtin" "${COMPILATION_CACHE_CAS_PATH}/generic"
    fi
  fi
}

prune_cas_if_needed

OVERALL_END="$(now_ms)"
echo "==> fast_check.sh finished in $(fmt_duration "${OVERALL_START}" "${OVERALL_END}") (failures=${FAILURES})"
exit "${FAILURES}"
