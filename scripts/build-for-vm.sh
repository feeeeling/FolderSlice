#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
DERIVED_DIR="${ROOT_DIR}/.build/xcode-vm"
CONFIG="${1:-Release}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

echo "==> [1/4] Running FolderSliceCore Swift 6 strict-concurrency unit tests..."
(cd "${ROOT_DIR}/Packages/FolderSliceCore" && swift test -Xswiftc -strict-concurrency=complete)

echo "==> [2/4] Building FolderSlice.app (${CONFIG}, macOS 14.0+ Deployment Target)..."
xcodebuild \
  -project "${ROOT_DIR}/FolderSlice.xcodeproj" \
  -scheme FolderSlice \
  -configuration "${CONFIG}" \
  -derivedDataPath "${DERIVED_DIR}" \
  FOLDER_SLICE_CODESIGN_IDENTITY="${CODESIGN_IDENTITY}" \
  build

APP_PATH="${DERIVED_DIR}/Build/Products/${CONFIG}/FolderSlice.app"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${APP_PATH}/Contents/Info.plist")"
mkdir -p "${DIST_DIR}"
STAGE_APP="${DIST_DIR}/FolderSlice.app"
rm -rf "${STAGE_APP}" "${DIST_DIR}"/FolderSlice-Phase*-VM.zip(N)
ditto "${APP_PATH}" "${STAGE_APP}"

echo "==> [3/4] Inside-out Hardened Runtime signing for Sparkle.framework & FolderSlice.app..."
SIGN_TIMESTAMP_FLAGS=()
if [[ "${CODESIGN_IDENTITY}" != "-" ]]; then
  SIGN_TIMESTAMP_FLAGS=(--timestamp)
fi

SPARKLE_FW="${STAGE_APP}/Contents/Frameworks/Sparkle.framework"
if [[ -d "${SPARKLE_FW}" ]]; then
  for xpc in "${SPARKLE_FW}/Versions/B/XPCServices/"*.xpc(N); do
    codesign --force --options runtime "${SIGN_TIMESTAMP_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${xpc}"
  done
  if [[ -f "${SPARKLE_FW}/Versions/B/Autoupdate" ]]; then
    codesign --force --options runtime "${SIGN_TIMESTAMP_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${SPARKLE_FW}/Versions/B/Autoupdate"
  fi
  if [[ -d "${SPARKLE_FW}/Versions/B/Updater.app" ]]; then
    codesign --force --options runtime "${SIGN_TIMESTAMP_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${SPARKLE_FW}/Versions/B/Updater.app"
  fi
  codesign --force --options runtime "${SIGN_TIMESTAMP_FLAGS[@]}" --sign "${CODESIGN_IDENTITY}" "${SPARKLE_FW}"
fi

codesign --force --options runtime "${SIGN_TIMESTAMP_FLAGS[@]}" \
  --entitlements "${ROOT_DIR}/FolderSlice/FolderSlice.entitlements" \
  --sign "${CODESIGN_IDENTITY}" \
  "${STAGE_APP}"

ditto -c -k --sequesterRsrc --keepParent "${STAGE_APP}" "${DIST_DIR}/FolderSlice-Phase5-VM.zip"

echo "==> [4/4] Verifying code signature, Hardened Runtime & minimal Entitlements..."
REQUIRE_NOTARIZED=0 "${ROOT_DIR}/scripts/verify-release-gatekeeper.sh" "${STAGE_APP}"

echo ""
echo "Ready for Mac VM testing (Phase 5 v${VERSION}):"
echo "  App Bundle : ${STAGE_APP}"
echo "  VM Archive : ${DIST_DIR}/FolderSlice-Phase5-VM.zip"
