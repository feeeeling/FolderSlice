#!/usr/bin/env zsh
set -euo pipefail

# Phase 5 (v1.3.0) Direct Distribution 发布打包、深度签名、DMG 制作、Apple Notarization 与 Appcast 生成流水线
# 支持两种模式：
#   1. 正式公证发布（启用 Hardened Runtime + Team ID Library Validation + Timestamp）：
#      CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_KEYCHAIN_PROFILE="AC_NOTARY_PROFILE" SPARKLE_PUBLIC_ED_KEY="..." ./scripts/build-release-dmg.sh
#   2. 本地 / CI / 开源 Ad-hoc 构建（无开发者证书时使用一致 Ad-hoc 签名；不开启 CS_RUNTIME，避免无 Team ID 下 dyld Library Validation 拒绝加载 @rpath/Sparkle.framework）：
#      ./scripts/build-release-dmg.sh

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
DERIVED_DIR="${ROOT_DIR}/.build/xcode-release"
CONFIG="${1:-Release}"

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
NOTARY_KEYCHAIN_PROFILE="${NOTARY_KEYCHAIN_PROFILE:-}"
SPARKLE_FEED_URL="${SPARKLE_FEED_URL:-https://updates.folderslice.app/appcast.xml}"
SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-REPLACE_WITH_SPARKLE_ED25519_PUBLIC_KEY_BASE64}"
SKIP_UNIT_TESTS="${SKIP_UNIT_TESTS:-0}"
INCLUDE_VM_ARCHIVE="${INCLUDE_VM_ARCHIVE:-0}"

if [[ "${CODESIGN_IDENTITY}" != "-" ]]; then
  HARDENED_RUNTIME_SETTING="YES"
  SIGN_RUNTIME_FLAGS=(--options runtime --timestamp)
  SIGN_MODE_DESC="Developer ID + Hardened Runtime"
else
  HARDENED_RUNTIME_SETTING="NO"
  SIGN_RUNTIME_FLAGS=()
  SIGN_MODE_DESC="Ad-hoc (no Team ID; CS_RUNTIME omitted for dyld @rpath framework compatibility)"
fi

if [[ "${SKIP_UNIT_TESTS}" != "1" ]]; then
  echo "==> [1/6] Running FolderSliceCore Swift 6 strict-concurrency unit tests..."
  (cd "${ROOT_DIR}/Packages/FolderSliceCore" && swift test -Xswiftc -strict-concurrency=complete)
fi

echo "==> [2/6] Building FolderSlice.app (${CONFIG}, macOS 14.0+, Swift 6 strict concurrency)..."
xcodebuild \
  -project "${ROOT_DIR}/FolderSlice.xcodeproj" \
  -scheme FolderSlice \
  -configuration "${CONFIG}" \
  -derivedDataPath "${DERIVED_DIR}" \
  FOLDER_SLICE_CODESIGN_IDENTITY="${CODESIGN_IDENTITY}" \
  FOLDER_SLICE_ENABLE_HARDENED_RUNTIME="${HARDENED_RUNTIME_SETTING}" \
  FOLDER_SLICE_SU_FEED_URL="${SPARKLE_FEED_URL}" \
  FOLDER_SLICE_SU_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY}" \
  build

BUILT_APP="${DERIVED_DIR}/Build/Products/${CONFIG}/FolderSlice.app"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${BUILT_APP}/Contents/Info.plist")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "${BUILT_APP}/Contents/Info.plist")"

mkdir -p "${DIST_DIR}"
STAGE_APP="${DIST_DIR}/FolderSlice.app"
DMG_PATH="${DIST_DIR}/FolderSlice-v${VERSION}.dmg"
VM_ZIP_PATH="${DIST_DIR}/FolderSlice-Phase5-VM.zip"

rm -rf "${STAGE_APP}" "${DIST_DIR}"/FolderSlice-v*.dmg(N) "${DIST_DIR}"/FolderSlice-Phase*-VM.zip(N)
ditto "${BUILT_APP}" "${STAGE_APP}"

echo "==> [3/6] Inside-out code signing (${SIGN_MODE_DESC}, identity: ${CODESIGN_IDENTITY})..."
SPARKLE_FW="${STAGE_APP}/Contents/Frameworks/Sparkle.framework"
if [[ -d "${SPARKLE_FW}" ]]; then
  # 按苹果公证规范由内向外逐层签名 Sparkle 2 XPC Services、Autoupdate、Updater.app 与主框架
  for xpc in "${SPARKLE_FW}/Versions/B/XPCServices/"*.xpc(N); do
    codesign --force "${SIGN_RUNTIME_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${xpc}"
  done
  if [[ -f "${SPARKLE_FW}/Versions/B/Autoupdate" ]]; then
    codesign --force "${SIGN_RUNTIME_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${SPARKLE_FW}/Versions/B/Autoupdate"
  fi
  if [[ -d "${SPARKLE_FW}/Versions/B/Updater.app" ]]; then
    codesign --force "${SIGN_RUNTIME_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${SPARKLE_FW}/Versions/B/Updater.app"
  fi
  codesign --force "${SIGN_RUNTIME_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${SPARKLE_FW}"
fi

codesign --force "${SIGN_RUNTIME_FLAGS[@]}" \
  --entitlements "${ROOT_DIR}/FolderSlice/FolderSlice.entitlements" \
  --sign "${CODESIGN_IDENTITY}" \
  "${STAGE_APP}"

echo "==> [4/6] Notarizing & stapling app bundle (if credentials supplied) before packaging DMG & VM ZIP..."
DMG_STAGING="$(mktemp -d "${TMPDIR:-/tmp}/folderslice-dmg.XXXXXX")"
trap 'rm -rf "${DMG_STAGING}"' EXIT

if [[ -n "${NOTARY_KEYCHAIN_PROFILE}" && "${CODESIGN_IDENTITY}" != "-" ]]; then
  APP_NOTARY_ZIP="${DMG_STAGING}/FolderSlice-notary-upload.zip"
  ditto -c -k --sequesterRsrc --keepParent "${STAGE_APP}" "${APP_NOTARY_ZIP}"
  echo "    Submitting ${STAGE_APP} to Apple Notarization & stapling ticket onto .app..."
  xcrun notarytool submit "${APP_NOTARY_ZIP}" \
    --keychain-profile "${NOTARY_KEYCHAIN_PROFILE}" \
    --wait
  rm -f "${APP_NOTARY_ZIP}"
  xcrun stapler staple "${STAGE_APP}"
fi

echo "==> [5/6] Creating distributable DMG (${DMG_PATH}) from signed/stapled .app..."
DMG_CONTENT_DIR="${DMG_STAGING}/dmg-root"
mkdir -p "${DMG_CONTENT_DIR}"
ditto "${STAGE_APP}" "${DMG_CONTENT_DIR}/FolderSlice.app"
ln -s /Applications "${DMG_CONTENT_DIR}/Applications"

if [[ -s "${STAGE_APP}/Contents/Resources/AppIcon.icns" ]]; then
  cp "${STAGE_APP}/Contents/Resources/AppIcon.icns" "${DMG_CONTENT_DIR}/.VolumeIcon.icns"
  if xcrun -f SetFile >/dev/null 2>&1; then
    xcrun SetFile -c icnC "${DMG_CONTENT_DIR}/.VolumeIcon.icns" || true
    xcrun SetFile -a C "${DMG_CONTENT_DIR}" || true
  fi
fi

# Retry up to 3 times to guard against transient mds/Spotlight 'Resource busy' on macos-15 CI runners
DMG_CREATE_OK=0
for attempt in 1 2 3; do
  if hdiutil create \
    -volname "Folder Slice v${VERSION}" \
    -srcfolder "${DMG_CONTENT_DIR}" \
    -ov \
    -format UDZO \
    "${DMG_PATH}" >/dev/null; then
    DMG_CREATE_OK=1
    break
  fi
  echo "    Warning: hdiutil create attempt ${attempt} failed (transient volume busy), retrying in 2s..." >&2
  rm -f "${DMG_PATH}"
  sleep 2
done
if [[ "${DMG_CREATE_OK}" != "1" ]]; then
  echo "ERROR: Failed to create DMG at ${DMG_PATH} after 3 attempts." >&2
  exit 1
fi

if [[ "${CODESIGN_IDENTITY}" != "-" ]]; then
  codesign --force --timestamp --sign "${CODESIGN_IDENTITY}" "${DMG_PATH}"
fi

if [[ "${INCLUDE_VM_ARCHIVE}" == "1" ]]; then
  ditto -c -k --sequesterRsrc --keepParent "${STAGE_APP}" "${VM_ZIP_PATH}"
fi

if [[ -n "${NOTARY_KEYCHAIN_PROFILE}" && "${CODESIGN_IDENTITY}" != "-" ]]; then
  echo "    Submitting ${DMG_PATH} to Apple Notarization & stapling ticket onto DMG..."
  xcrun notarytool submit "${DMG_PATH}" \
    --keychain-profile "${NOTARY_KEYCHAIN_PROFILE}" \
    --wait
  xcrun stapler staple "${DMG_PATH}"
else
  echo "    Note: Skipped live Apple Notarization (set CODESIGN_IDENTITY and NOTARY_KEYCHAIN_PROFILE to notarize & staple)."
fi

DMG_BYTES="$(stat -f%z "${DMG_PATH}")"
PUB_DATE="$(LC_ALL=C date -u +"%a, %d %b %Y %H:%M:%S +0000")"
ED_SIG="${SPARKLE_DMG_ED_SIGNATURE:-}"

if [[ -z "${ED_SIG}" ]]; then
  SIGN_UPDATE_BIN="${DERIVED_DIR}/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
  if [[ -x "${SIGN_UPDATE_BIN}" && -n "${SPARKLE_ED_KEY_FILE:-}" && -f "${SPARKLE_ED_KEY_FILE}" ]]; then
    ED_SIG="$("${SIGN_UPDATE_BIN}" --ed-key-file "${SPARKLE_ED_KEY_FILE}" -p "${DMG_PATH}")"
  elif [[ -x "${SIGN_UPDATE_BIN}" && "${SPARKLE_USE_KEYCHAIN_ED_KEY:-0}" == "1" ]]; then
    ED_SIG="$("${SIGN_UPDATE_BIN}" -p "${DMG_PATH}")"
  else
    ED_SIG="REPLACE_WITH_SIGN_UPDATE_EDDSA_SIGNATURE"
  fi
fi

if [[ -n "${SPARKLE_RELEASE_DOWNLOAD_URL:-}" ]]; then
  ENCLOSURE_URL="${SPARKLE_RELEASE_DOWNLOAD_URL}"
elif [[ "${SPARKLE_FEED_URL}" == "https://updates.folderslice.app/appcast.xml" ]]; then
  ENCLOSURE_URL="https://updates.folderslice.app/releases/FolderSlice-v${VERSION}.dmg"
else
  FEED_BASE_DIR="${SPARKLE_FEED_URL%/*}"
  ENCLOSURE_URL="${FEED_BASE_DIR}/FolderSlice-v${VERSION}.dmg"
fi

cat > "${DIST_DIR}/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Folder Slice (边匣) Changelog</title>
    <link>${SPARKLE_FEED_URL}</link>
    <description>Most recent updates to Folder Slice.</description>
    <language>zh-cn</language>
    <item>
      <title>Folder Slice ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD_NUM}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure
        url="${ENCLOSURE_URL}"
        sparkle:edSignature="${ED_SIG}"
        length="${DMG_BYTES}"
        type="application/octet-stream"
      />
    </item>
  </channel>
</rss>
EOF

echo "==> [6/6] Running Gatekeeper, Hardened Runtime & Entitlements audit..."
REQUIRE_NOTARIZED_FLAG=0
if [[ -n "${NOTARY_KEYCHAIN_PROFILE}" && "${CODESIGN_IDENTITY}" != "-" ]]; then
  REQUIRE_NOTARIZED_FLAG=1
fi
REQUIRE_NOTARIZED="${REQUIRE_NOTARIZED_FLAG}" "${ROOT_DIR}/scripts/verify-release-gatekeeper.sh" "${STAGE_APP}" "${DMG_PATH}"

echo ""
echo "Phase 5 Release (v${VERSION}, Build ${BUILD_NUM}) artifacts ready:"
echo "  App Bundle : ${STAGE_APP}"
echo "  Direct DMG : ${DMG_PATH}"
if [[ "${INCLUDE_VM_ARCHIVE}" == "1" ]]; then
  echo "  VM Archive : ${VM_ZIP_PATH}"
fi
echo "  Appcast    : ${DIST_DIR}/appcast.xml"
