#!/usr/bin/env zsh
set -euo pipefail

# Syncs the latest version & DMG SHA256 into feeeeling/homebrew-tap
VERSION="${1:?Usage: $0 <version, e.g. 1.3.0> <path-to-dmg>}"
DMG_PATH="${2:?Usage: $0 <version, e.g. 1.3.0> <path-to-dmg>}"
TAP_REPO="${HOMEBREW_TAP_REPO:-feeeeling/homebrew-tap}"

SHA256="$(shasum -a 256 "${DMG_PATH}" | awk '{print $1}')"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

gh repo clone "${TAP_REPO}" "${WORK_DIR}/tap" -- --depth 1
cat > "${WORK_DIR}/tap/Casks/folder-slice.rb" <<EOF
# frozen_string_literal: true

cask "folder-slice" do
  version "${VERSION}"
  sha256 "${SHA256}"

  url "https://github.com/feeeeling/FolderSlice/releases/download/v#{version}/FolderSlice-v#{version}.dmg"
  name "Folder Slice"
  name "边匣"
  desc "Native screen-edge floating folder workspace, QuickLook preview, and drag hub"
  homepage "https://github.com/feeeeling/FolderSlice"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: ">= :sonoma"

  app "FolderSlice.app"

  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/FolderSlice.app"]
  end

  zap trash: [
    "~/Library/Application Support/com.folderslice.app",
    "~/Library/Caches/com.folderslice.app",
    "~/Library/Preferences/com.folderslice.app.plist",
  ]
end
EOF

(
  cd "${WORK_DIR}/tap"
  git add Casks/folder-slice.rb
  if ! git diff --cached --quiet; then
    git commit -m "cask: bump folder-slice to ${VERSION}"
    git push origin main
    echo "Updated ${TAP_REPO} to v${VERSION} (sha256: ${SHA256})"
  else
    echo "${TAP_REPO} is already up to date at v${VERSION}"
  fi
)
