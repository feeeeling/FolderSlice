#!/usr/bin/env zsh
set -euo pipefail

BUNDLE_ID="com.folderslice.app"
MODE="${1:-all}"

echo "==> Resetting FolderSlice (${BUNDLE_ID}) state in Mac VM [mode=${MODE}]..."

case "${MODE}" in
  listen)
    tccutil reset ListenEvent "${BUNDLE_ID}" || true
    ;;
  accessibility)
    tccutil reset Accessibility "${BUNDLE_ID}" || true
    ;;
  folders)
    tccutil reset SystemPolicyDesktopFolder "${BUNDLE_ID}" || true
    tccutil reset SystemPolicyDocumentsFolder "${BUNDLE_ID}" || true
    tccutil reset SystemPolicyDownloadsFolder "${BUNDLE_ID}" || true
    tccutil reset SystemPolicyRemovableVolumes "${BUNDLE_ID}" || true
    ;;
  all)
    pkill -x FolderSlice 2>/dev/null || true
    tccutil reset All "${BUNDLE_ID}" || true
    rm -rf "${HOME}/Library/Application Support/${BUNDLE_ID}"
    rm -rf "${HOME}/Library/Caches/${BUNDLE_ID}"
    defaults delete "${BUNDLE_ID}" 2>/dev/null || true
    ;;
  *)
    echo "Usage: $0 [all|listen|accessibility|folders]"
    exit 1
    ;;
esac

echo "==> Done."
