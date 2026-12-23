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

echo "==> [1/5] Deep & strict codesign verification on ${APP_BUNDLE}..."
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

echo "==> [2/5] Auditing Hardened Runtime flag (runtime / 0x10000)..."
SIGN_INFO="$(codesign -dvv "${APP_BUNDLE}" 2>&1)"
echo "${SIGN_INFO}" | grep -E "Identifier=|Format=|CodeDirectory|Signature|Authority|TeamIdentifier" || true
if ! echo "${SIGN_INFO}" | grep -q "runtime"; then
  echo "ERROR: Hardened Runtime flag (runtime) is missing on ${APP_BUNDLE}!" >&2
  exit 1
fi

echo "==> [3/5] Auditing embedded Entitlements against forbidden high-risk keys..."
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

echo "==> [4/5] Auditing Info.plist metadata (LSUIElement, macOS 14.0+, TCC descriptions, Sparkle 2 keys)..."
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

echo "==> [5/5] Gatekeeper, DMG integrity & Notarization assessment..."
if [[ -n "${DMG_PATH}" ]]; then
  if [[ ! -s "${DMG_PATH}" ]]; then
    echo "ERROR: Distributable DMG is missing or empty at ${DMG_PATH}!" >&2
    exit 1
  fi
  hdiutil verify "${DMG_PATH}" >/dev/null
  echo "DMG CRC32 & UDZO image structure verified (${DMG_PATH})."
fi
if [[ "${REQUIRE_NOTARIZED}" == "1" ]]; then
  spctl --assess -vv --type execute "${APP_BUNDLE}"
  xcrun stapler validate "${APP_BUNDLE}"
  if [[ -n "${DMG_PATH}" && -f "${DMG_PATH}" ]]; then
    xcrun stapler validate "${DMG_PATH}"
  fi
else
  if echo "${SIGN_INFO}" | grep -q "Signature=adhoc"; then
    echo "Note: Bundle is ad-hoc signed for local/VM testing (set CODESIGN_IDENTITY='Developer ID Application: ...' and REQUIRE_NOTARIZED=1 for notarized Gatekeeper assessment)."
  else
    spctl --assess -vv --type execute "${APP_BUNDLE}" || true
  fi
fi

echo "All Phase 5 (v${SHORT_VER}) signature, Hardened Runtime, AppIcon, localization & security checks PASSED."
