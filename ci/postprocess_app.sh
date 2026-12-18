#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_SOURCE=""
STAGE_DIR=""
RELEASE_TAG=""
DSYM_DIR=""
DSYM_OUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-source)
      APP_SOURCE="$2"
      shift 2
      ;;
    --stage-dir)
      STAGE_DIR="$2"
      shift 2
      ;;
    --release-tag)
      RELEASE_TAG="$2"
      shift 2
      ;;
    --dsym-dir)
      DSYM_DIR="$2"
      shift 2
      ;;
    --dsym-out)
      DSYM_OUT="$2"
      shift 2
      ;;
    *)
      echo "error: unknown option '$1'" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${APP_SOURCE}" || -z "${STAGE_DIR}" ]]; then
  echo "usage: $0 --app-source <MacOver.app> --stage-dir <dir> [--release-tag <tag>] [--dsym-dir <dir> --dsym-out <zip>]" >&2
  exit 2
fi

APP="${STAGE_DIR}/MacOver.app"
FW="${APP}/Contents/Frameworks"

rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}"
ditto "${APP_SOURCE}" "${APP}"
xattr -cr "${APP}"

PLAYCOVER_BIN="${APP}/Contents/MacOS/MacOver"
PLAYTOOLS_BIN="${FW}/PlayTools.framework/Versions/A/PlayTools"
AKINTERFACE_BIN="${FW}/PlayTools.framework/Versions/A/PlugIns/AKInterface.bundle/Contents/MacOS/AKInterface"
HELPER_BIN="${APP}/Contents/Library/HelperTools/PlayCoverHelper"
HELPER_PLIST="${APP}/Contents/Library/LaunchDaemons/app.makedie.MacOver.Helper.plist"
MCP_CLI_BIN="${APP}/Contents/MacOS/macover-mcp"
CLI_BIN="${APP}/Contents/MacOS/macover-cli"
COVER_BRIDGE_BIN="${APP}/Contents/Resources/BuiltInPlugins/CoverUseBridge/CoverUseBridge.dylib"
COVER_BRIDGE_MANIFEST="${APP}/Contents/Resources/BuiltInPlugins/CoverUseBridge/PluginManifest.json"
AGENT_PLUGIN_JSON="${APP}/Contents/Resources/AgentPlugin/macover-cover-use/plugin.json"
AGENT_MCP_CONFIG="${APP}/Contents/Resources/AgentPlugin/macover-cover-use/mcp_config.json"
BUNDLED_SKILL_MD="${APP}/Contents/Resources/Skills/cover-use/SKILL.md"

test -x "${PLAYCOVER_BIN}"
test -f "${PLAYTOOLS_BIN}"
test -x "${AKINTERFACE_BIN}"
test -x "${HELPER_BIN}"
test -x "${MCP_CLI_BIN}"
test -x "${CLI_BIN}"
test ! "${PLAYCOVER_BIN}" -ef "${CLI_BIN}"
test -f "${COVER_BRIDGE_BIN}"
test -f "${COVER_BRIDGE_MANIFEST}"
test -f "${AGENT_PLUGIN_JSON}"
test -f "${AGENT_MCP_CONFIG}"
test -f "${BUNDLED_SKILL_MD}"
plutil -lint "${HELPER_PLIST}"
python3 -m json.tool "${COVER_BRIDGE_MANIFEST}" >/dev/null
python3 -m json.tool "${AGENT_PLUGIN_JSON}" >/dev/null
python3 -m json.tool "${AGENT_MCP_CONFIG}" >/dev/null
otool -s __TEXT __info_plist "${MCP_CLI_BIN}" | grep -F "Contents of (__TEXT,__info_plist)" >/dev/null
otool -s __TEXT __info_plist "${CLI_BIN}" | grep -F "Contents of (__TEXT,__info_plist)" >/dev/null
xcrun vtool -show-build "${PLAYCOVER_BIN}" | grep -F "minos 26.0" >/dev/null
xcrun vtool -show-build "${MCP_CLI_BIN}" | grep -F "minos 26.0" >/dev/null
xcrun vtool -show-build "${CLI_BIN}" | grep -F "minos 26.0" >/dev/null
xcrun vtool -show-build "${COVER_BRIDGE_BIN}" | grep -F "minos 26.0" >/dev/null
xcrun vtool -show-build "${HELPER_BIN}" | grep -F "minos 26.0" >/dev/null
xcrun vtool -show-build "${PLAYTOOLS_BIN}" | grep -F "minos 26.0" >/dev/null
xcrun vtool -show-build "${AKINTERFACE_BIN}" | grep -F "minos 26.0" >/dev/null

python3 - "${PLAYTOOLS_BIN}" <<'PY'
import re
import subprocess
import sys

out = subprocess.check_output(["otool", "-l", sys.argv[1]], text=True)
match = re.search(
    r"sectname __interpose\s+segname (__DATA(?:_CONST)?)\s+addr\s+0x[0-9a-fA-F]+\s+size\s+(0x[0-9a-fA-F]+)",
    out,
)
if not match:
    sys.exit("Missing __DATA/__DATA_CONST,__interpose section")
segname = match.group(1)
size = int(match.group(2), 16)
if size < 0x1100 or size % 16 != 0:
    sys.exit(f"Unexpected __interpose size: {hex(size)}")
print(f"Verified {segname},__interpose size={hex(size)} ({size // 16} entries)")
PY

if [[ -n "${RELEASE_TAG}" ]]; then
  INFO_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP}/Contents/Info.plist")"
  if [[ "${RELEASE_TAG}" =~ ^v[0-9] ]] && [[ "${INFO_VERSION}" != "${RELEASE_TAG#v}" ]]; then
    echo "error: Info.plist version '${INFO_VERSION}' does not match tag '${RELEASE_TAG}'" >&2
    exit 1
  fi
fi

rm -rf "${FW}/PlayTools.framework/Headers" \
       "${FW}/PlayTools.framework/PrivateHeaders" \
       "${FW}/PlayTools.framework/Modules" \
       "${FW}/PlayTools.framework/Versions/A/Headers" \
       "${FW}/PlayTools.framework/Versions/A/PrivateHeaders" \
       "${FW}/PlayTools.framework/Versions/A/Modules"

strip -x "${PLAYCOVER_BIN}" "${PLAYTOOLS_BIN}" "${AKINTERFACE_BIN}" \
         "${HELPER_BIN}" "${MCP_CLI_BIN}" "${CLI_BIN}" "${COVER_BRIDGE_BIN}"

codesign --force --sign - "${FW}/PlayTools.framework/PlugIns/AKInterface.bundle"
codesign --force --sign - "${FW}/PlayTools.framework"

if [[ -d "${FW}/Sparkle.framework" ]]; then
  if [[ -e "${FW}/Sparkle.framework/Versions/B/Autoupdate" ]]; then
    codesign --force --sign - "${FW}/Sparkle.framework/Versions/B/Autoupdate"
  fi
  if [[ -d "${FW}/Sparkle.framework/Versions/B/Updater.app" ]]; then
    codesign --force --sign - "${FW}/Sparkle.framework/Versions/B/Updater.app"
  fi
  if [[ -d "${FW}/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc" ]]; then
    codesign --force --sign - "${FW}/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc"
  fi
  if [[ -d "${FW}/Sparkle.framework/Versions/B/XPCServices/Installer.xpc" ]]; then
    codesign --force --sign - "${FW}/Sparkle.framework/Versions/B/XPCServices/Installer.xpc"
  fi
  codesign --force --sign - "${FW}/Sparkle.framework"
fi

# Standalone CLI/Helper executables have no ad-hoc dynamic framework dependencies and use hardened runtime.
codesign --force -o runtime --sign - "${HELPER_BIN}"
codesign --force -o runtime --sign - "${MCP_CLI_BIN}"
codesign --force -o runtime --sign - "${CLI_BIN}"
codesign --force --sign - "${COVER_BRIDGE_BIN}"
codesign -dv "${MCP_CLI_BIN}" 2>&1 | grep -F "Identifier=app.makedie.MacOver.MCP" >/dev/null
codesign -dv "${CLI_BIN}" 2>&1 | grep -F "Identifier=app.makedie.MacOver.CLI" >/dev/null

# Keep MacOver.app ad-hoc signed WITHOUT '-o runtime': without a Team ID, hardened runtime
# enables Library Validation, which rejects bundled ad-hoc Sparkle.framework and PlayTools.framework.
codesign --force --sign - --entitlements "${REPO_ROOT}/PlayCover/PlayCoverRelease.entitlements" "${APP}"
codesign --verify --deep --strict --verbose=2 "${APP}"

if [[ -n "${DSYM_DIR}" && -n "${DSYM_OUT}" ]]; then
  DSYM_TMP="${STAGE_DIR}/../dsym-stage"
  rm -rf "${DSYM_TMP}"
  mkdir -p "${DSYM_TMP}" "$(dirname "${DSYM_OUT}")"
  while IFS= read -r -d '' dsym; do
    ditto "${dsym}" "${DSYM_TMP}/$(basename "${dsym}")"
  done < <(find "${DSYM_DIR}" -maxdepth 2 -name '*.dSYM' -print0)
  if [[ -z "$(ls -A "${DSYM_TMP}")" ]]; then
    echo "error: no .dSYM bundles found under '${DSYM_DIR}'" >&2
    exit 1
  fi
  rm -f "${DSYM_OUT}"
  ditto -c -k --norsrc "${DSYM_TMP}" "${DSYM_OUT}"
  rm -rf "${DSYM_TMP}"
fi
