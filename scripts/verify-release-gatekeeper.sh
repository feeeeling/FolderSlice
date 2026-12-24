#!/usr/bin/env zsh
set -euo pipefail

# Phase 5 (v1.3.0) 代码签名、Hardened Runtime、最小 Entitlements、AppIcon、多语言资源与公证核验脚本
# 严格对齐 docs/03-permissions-and-distribution.md §4 与 docs/05-mac-vm-verification-plan.md §3

APP_BUNDLE="${1:-dist/FolderSlice.app}"
DMG_PATH="${2:-}"
REQUIRE_NOTARIZED="${REQUIRE_NOTARIZED:-0}"

if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "ERROR: App bundle not found at ${APP_BUNDLE}" >&2
  exit 1
fi

has_hardened_runtime_flag() {
  local sign_output="$1"
  echo "${sign_output}" | grep -Eq '^CodeDirectory .*flags=0x[0-9a-fA-F]+\(([^)]*,)?runtime(,[^)]*)?\)'
}

is_adhoc_signature() {
  local sign_output="$1"
  echo "${sign_output}" | grep -Eq '^Signature=adhoc$'
}

extract_team_id() {
  local sign_output="$1"
  echo "${sign_output}" | awk -F= '/^TeamIdentifier=/{print $2; exit}'
}

ACTIVE_DMG_MOUNT_DIR=""
cleanup_dmg_mount() {
  if [[ -n "${ACTIVE_DMG_MOUNT_DIR}" ]]; then
    if [[ -d "${ACTIVE_DMG_MOUNT_DIR}" ]]; then
      hdiutil detach "${ACTIVE_DMG_MOUNT_DIR}" -quiet 2>/dev/null || hdiutil detach "${ACTIVE_DMG_MOUNT_DIR}" -force -quiet 2>/dev/null || true
      rmdir "${ACTIVE_DMG_MOUNT_DIR}" 2>/dev/null || true
    fi
    ACTIVE_DMG_MOUNT_DIR=""
  fi
}
trap cleanup_dmg_mount EXIT INT TERM

echo "==> [1/6] Deep & strict codesign verification on ${APP_BUNDLE}..."
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

echo "==> [2/6] Auditing Signature Mode, Hardened Runtime & Library Validation compatibility..."
SIGN_INFO="$(codesign -dvv "${APP_BUNDLE}" 2>&1)"
echo "${SIGN_INFO}" | grep -E "^(Identifier=|Format=|CodeDirectory|Signature|Authority|TeamIdentifier)" || true

SPARKLE_COMPONENTS=()
if [[ -d "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework" ]]; then
  for xpc in "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/"*.xpc(N); do
    SPARKLE_COMPONENTS+=("${xpc}")
  done
  if [[ -f "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" ]]; then
    SPARKLE_COMPONENTS+=("${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate")
  fi
  if [[ -d "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" ]]; then
    SPARKLE_COMPONENTS+=("${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app")
  fi
  SPARKLE_COMPONENTS+=("${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework")
fi

if is_adhoc_signature "${SIGN_INFO}"; then
  if [[ "${REQUIRE_NOTARIZED}" == "1" ]]; then
    echo "ERROR: REQUIRE_NOTARIZED=1 requires a valid Developer ID certificate, but ${APP_BUNDLE} is ad-hoc signed!" >&2
    exit 1
  fi
  if [[ "${#SPARKLE_COMPONENTS[@]}" -gt 0 ]] && has_hardened_runtime_flag "${SIGN_INFO}"; then
    echo "ERROR: ${APP_BUNDLE} combines Signature=adhoc (no TeamIdentifier) with Hardened Runtime (CS_RUNTIME)!" >&2
    echo "       macOS dyld/AMFI Library Validation will abort at launch when mapping @rpath/Sparkle.framework." >&2
    exit 1
  fi
  for comp in "${SPARKLE_COMPONENTS[@]}"; do
    COMP_SIGN_INFO="$(codesign -dvv "${comp}" 2>&1)"
    if ! is_adhoc_signature "${COMP_SIGN_INFO}"; then
      echo "ERROR: Signature mode mismatch: ${APP_BUNDLE} is ad-hoc signed, but embedded component ${comp} is not ad-hoc signed!" >&2
      exit 1
    fi
    if has_hardened_runtime_flag "${COMP_SIGN_INFO}"; then
      echo "ERROR: Embedded component ${comp} combines Signature=adhoc with Hardened Runtime (CS_RUNTIME)!" >&2
      exit 1
    fi
  done
  echo "Ad-hoc signature mode verified across app and ${#SPARKLE_COMPONENTS[@]} embedded Sparkle component(s) (CS_RUNTIME omitted for Team-ID-less dyld compatibility)."
else
  if ! has_hardened_runtime_flag "${SIGN_INFO}"; then
    echo "ERROR: Hardened Runtime flag (runtime) is missing on certificate-signed ${APP_BUNDLE}!" >&2
    exit 1
  fi
  APP_TEAM_ID="$(extract_team_id "${SIGN_INFO}")"
  if [[ -z "${APP_TEAM_ID}" || "${APP_TEAM_ID}" == "not set" ]]; then
    echo "ERROR: Certificate-signed ${APP_BUNDLE} has no valid TeamIdentifier!" >&2
    exit 1
  fi
  for comp in "${SPARKLE_COMPONENTS[@]}"; do
    COMP_SIGN_INFO="$(codesign -dvv "${comp}" 2>&1)"
    COMP_TEAM_ID="$(extract_team_id "${COMP_SIGN_INFO}")"
    if ! has_hardened_runtime_flag "${COMP_SIGN_INFO}"; then
      echo "ERROR: Hardened Runtime flag (runtime) is missing on embedded component ${comp}!" >&2
      exit 1
    fi
    if [[ "${APP_TEAM_ID}" != "${COMP_TEAM_ID}" ]]; then
      echo "ERROR: TeamIdentifier mismatch between app (${APP_TEAM_ID}) and embedded component ${comp} (${COMP_TEAM_ID})!" >&2
      exit 1
    fi
  done
  echo "Developer ID Hardened Runtime & matching TeamIdentifier (${APP_TEAM_ID}) verified across app and ${#SPARKLE_COMPONENTS[@]} embedded Sparkle component(s)."
fi

echo "==> [3/6] Auditing embedded Entitlements against forbidden high-risk keys..."
ENTITLEMENTS_XML="$(codesign -d --entitlements - --xml "${APP_BUNDLE}" 2>/dev/null || true)"
FORBIDDEN_KEYS=(
  "com.apple.security.app-sandbox"
  "com.apple.security.cs.disable-library-validation"
  "com.apple.security.cs.allow-unsigned-executable-memory"
  "com.apple.security.cs.allow-jit"
  "com.apple.security.cs.allow-dyld-environment-variables"
)
for key in "${FORBIDDEN_KEYS[@]}"; do
  if echo "${ENTITLEMENTS_XML}" | grep -q "${key}"; then
    echo "ERROR: Forbidden entitlement detected in ${APP_BUNDLE}: ${key}" >&2
    exit 1
  fi
done
echo "Entitlements audit passed (zero forbidden keys)."

echo "==> [4/6] Auditing Info.plist metadata (LSUIElement, macOS 14.0+, TCC descriptions, Sparkle 2 keys)..."
INFO_PLIST="${APP_BUNDLE}/Contents/Info.plist"
REQUIRED_PLIST_KEYS=(
  "LSUIElement"
  "LSMinimumSystemVersion"
  "NSDesktopFolderUsageDescription"
  "NSDocumentsFolderUsageDescription"
  "NSDownloadsFolderUsageDescription"
  "NSRemovableVolumesUsageDescription"
  "NSNetworkVolumesUsageDescription"
  "NSAppleEventsUsageDescription"
  "SUFeedURL"
  "SUPublicEDKey"
  "SUEnableAutomaticChecks"
  "CFBundleIconName"
  "CFBundleURLTypes"
  "NSServices"
)
for pkey in "${REQUIRED_PLIST_KEYS[@]}"; do
  if ! /usr/libexec/PlistBuddy -c "Print :${pkey}" "${INFO_PLIST}" >/dev/null 2>&1; then
    echo "ERROR: Missing required Info.plist key: ${pkey}" >&2
    exit 1
  fi
done

MIN_OS="$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "${INFO_PLIST}")"
SHORT_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INFO_PLIST}")"
BUILD_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "${INFO_PLIST}")"
echo "Info.plist verified: version=${SHORT_VER} (${BUILD_VER}), LSMinimumSystemVersion=${MIN_OS}"

RESOURCES_DIR="${APP_BUNDLE}/Contents/Resources"
if [[ -s "${RESOURCES_DIR}/AppIcon.icns" ]]; then
  ICON_BYTES="$(stat -f%z "${RESOURCES_DIR}/AppIcon.icns")"
  echo "AppIcon verified (${RESOURCES_DIR}/AppIcon.icns, ${ICON_BYTES} bytes)."
else
  echo "ERROR: Compiled macOS application icon (${RESOURCES_DIR}/AppIcon.icns) is missing or empty!" >&2
  exit 1
fi

if { [[ -f "${RESOURCES_DIR}/Localizable.loctable" ]] || [[ -f "${RESOURCES_DIR}/zh-Hans.lproj/Localizable.strings" && -f "${RESOURCES_DIR}/en.lproj/Localizable.strings" ]]; } \
   && { [[ -f "${RESOURCES_DIR}/InfoPlist.loctable" ]] || [[ -f "${RESOURCES_DIR}/zh-Hans.lproj/InfoPlist.strings" && -f "${RESOURCES_DIR}/en.lproj/InfoPlist.strings" ]]; } \
   && { [[ -f "${RESOURCES_DIR}/ServicesMenu.loctable" ]] || [[ -f "${RESOURCES_DIR}/zh-Hans.lproj/ServicesMenu.strings" && -f "${RESOURCES_DIR}/en.lproj/ServicesMenu.strings" ]]; }; then
  echo "Localization resources verified (Localizable, InfoPlist & ServicesMenu String Catalogs compiled for zh-Hans & en)."
else
  echo "ERROR: Compiled localization resources (Localizable / InfoPlist / ServicesMenu for zh-Hans & en) missing in ${RESOURCES_DIR}!" >&2
  exit 1
fi

if [[ -d "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework" ]]; then
  echo "Embedded Sparkle.framework verified:"
  codesign --verify --deep --strict "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework"
fi

echo "==> [5/6] Live dyld/AMFI process launch & @rpath/Sparkle.framework linkage smoke test..."
APP_BIN="${APP_BUNDLE}/Contents/MacOS/FolderSlice"
if [[ ! -x "${APP_BIN}" ]]; then
  echo "ERROR: Main executable missing or not executable at ${APP_BIN}!" >&2
  exit 1
fi
LAUNCH_OUTPUT="$("${APP_BIN}" --verify-launch 2>&1)" || {
  echo "ERROR: Live dyld process launch failed for ${APP_BIN}!" >&2
  echo "${LAUNCH_OUTPUT}" >&2
  exit 1
}
echo "${LAUNCH_OUTPUT}"
if ! echo "${LAUNCH_OUTPUT}" | grep -q "FOLDER_SLICE_LAUNCH_OK" || ! echo "${LAUNCH_OUTPUT}" | grep -q "sparkle=true"; then
  echo "ERROR: Unexpected launch verification output from ${APP_BIN}: ${LAUNCH_OUTPUT}" >&2
  exit 1
fi

echo "==> [6/6] Gatekeeper, DMG integrity & Notarization assessment..."
if [[ -n "${DMG_PATH}" ]]; then
  if [[ ! -s "${DMG_PATH}" ]]; then
    echo "ERROR: Distributable DMG is missing or empty at ${DMG_PATH}!" >&2
    exit 1
  fi
  hdiutil verify "${DMG_PATH}" >/dev/null
  DMG_MOUNT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/folderslice-verify-mnt.XXXXXX")"
  ACTIVE_DMG_MOUNT_DIR="${DMG_MOUNT_DIR}"
  if hdiutil attach "${DMG_PATH}" -mountpoint "${DMG_MOUNT_DIR}" -nobrowse -readonly -quiet; then
    DMG_LAUNCH_OUT=""
    DMG_LAUNCH_RC=0
    DMG_LAUNCH_OUT="$("${DMG_MOUNT_DIR}/FolderSlice.app/Contents/MacOS/FolderSlice" --verify-launch 2>&1)" || DMG_LAUNCH_RC=$?
    cleanup_dmg_mount
    if [[ "${DMG_LAUNCH_RC}" -ne 0 ]] || ! echo "${DMG_LAUNCH_OUT}" | grep -q "FOLDER_SLICE_LAUNCH_OK" || ! echo "${DMG_LAUNCH_OUT}" | grep -q "sparkle=true"; then
      echo "ERROR: Packaged FolderSlice.app inside ${DMG_PATH} failed live dyld launch verification (rc=${DMG_LAUNCH_RC}):" >&2
      echo "${DMG_LAUNCH_OUT}" >&2
      exit 1
    fi
    echo "DMG CRC32, UDZO structure & mounted FolderSlice.app live dyld launch verified (${DMG_PATH})."
  else
    ACTIVE_DMG_MOUNT_DIR=""
    rmdir "${DMG_MOUNT_DIR}" 2>/dev/null || true
    echo "ERROR: Failed to mount ${DMG_PATH} for packaged binary verification!" >&2
    exit 1
  fi
fi
if [[ "${REQUIRE_NOTARIZED}" == "1" ]]; then
  spctl --assess -vv --type execute "${APP_BUNDLE}"
  xcrun stapler validate "${APP_BUNDLE}"
  if [[ -n "${DMG_PATH}" && -f "${DMG_PATH}" ]]; then
    xcrun stapler validate "${DMG_PATH}"
  fi
else
  if is_adhoc_signature "${SIGN_INFO}"; then
    echo "Note: Bundle is ad-hoc signed for local/VM/open-source distribution (set CODESIGN_IDENTITY='Developer ID Application: ...' and REQUIRE_NOTARIZED=1 for notarized Gatekeeper assessment)."
  else
    spctl --assess -vv --type execute "${APP_BUNDLE}" || true
  fi
fi

echo "All Phase 5 (v${SHORT_VER}) signature, dyld launch, AppIcon, localization & security checks PASSED."
