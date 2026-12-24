<div align="center">
  <img src="./assets/app-icon.png" width="116" height="116" alt="Folder Slice App Icon" />

  <h1>Folder Slice · 边匣</h1>

  <p>
    <strong>A Native Screen-Edge File Drawer for macOS</strong><br />
    <sub>Peek, search, QuickLook, and drag files from the edge of your screen — with zero focus theft.</sub>
  </p>

  <p>
    <a href="https://github.com/feeeeling/FolderSlice/releases/latest"><img src="https://img.shields.io/github/v/release/feeeeling/FolderSlice?style=flat-square&logo=apple&logoColor=white&label=Release&color=007AFF" alt="Latest Release" /></a>
    <a href="https://github.com/feeeeling/FolderSlice/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/feeeeling/FolderSlice/ci.yml?branch=main&style=flat-square&logo=githubactions&logoColor=white&label=macOS%20CI" alt="CI Status" /></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple&logoColor=white" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Swift_6-AppKit_%26_SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6 Native" />
    <img src="https://img.shields.io/badge/Privacy-100%25_Offline-10B981?style=flat-square" alt="100% Offline" />
  </p>

  <p>
    <a href="./README.md">简体中文</a> &nbsp;·&nbsp;
    <strong>English</strong> &nbsp;·&nbsp;
    <a href="#-installation">Installation</a> &nbsp;·&nbsp;
    <a href="#-highlights">Highlights</a> &nbsp;·&nbsp;
    <a href="#-power-user-guide">Shortcuts &amp; Automation</a>
  </p>
</div>

<br />

<p align="center">
  <img src="./assets/folder-slice-demo.gif" width="100%" alt="Folder Slice macOS Desktop Recording" />
  <br />
  <sub>▲ Watch the top menu bar and slide text cursor: from edge slide-out to search, Space preview, and drag-and-drop, <b>Keynote never loses foreground focus</b>.</sub>
</p>

---

## 📦 Installation

### Homebrew (Recommended)

```bash
brew install --cask feeeeling/tap/folder-slice
```

### Direct Download

Download the latest `FolderSlice-v*.dmg` from **[GitHub Releases](https://github.com/feeeeling/FolderSlice/releases/latest)**, drag `FolderSlice.app` into `/Applications`, and press `⌥Space` (or hover your screen edge) to begin.

---

## ✨ Highlights

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="./assets/bento-1-edge-wake.png" width="100%" alt="Edge Wake and Zero Focus Steal" />
      <br />
      <h4>⚡️ Instant Edge Wake · Zero Focus Steal</h4>
      <p><sub>Wake the drawer by hovering an outer screen edge, dragging files to the edge (<code>DragToEdgeWake</code>), or holding your custom hotkey (<code>Hold-to-Peek</code>). Powered by AppKit's <code>.nonactivatingPanel</code> Dual Focus Contract, your active editor cursor and menu bar stay untouched — while workspace groups auto-switch by frontmost <code>Bundle ID</code>.</sub></p>
    </td>
    <td width="50%" valign="top">
      <img src="./assets/bento-2-preview.png" width="100%" alt="Space QuickLook Preview and Instant Search" />
      <br />
      <h4>🔍 Non-Activating Space Preview · Instant Filter</h4>
      <p><sub>Sub-millisecond search (including Pinyin &amp; initials), cross-folder <b>Recents</b> aggregation, two-way Finder 7-color tag editing (<code>⌃1</code>–<code>⌃7</code>), and per-folder view/sort memory. Press <code>Space</code> to preview photos, video/audio, PDFs, Markdown, code, <code>.srt</code> subtitles, RAW, and <code>.fcpbundle</code> packages without stealing focus.</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="./assets/bento-3-scratchpad.png" width="100%" alt="Clipboard Scratchpad and Native Multi-File Drag" />
      <br />
      <h4>📋 Clipboard Scratchpad · Native Multi-Drag</h4>
      <p><sub>Turn in-memory screenshots (<code>⌘⌃⇧4</code>) or copied snippets into real files on the fly — press <code>⌘V</code> in the panel to materialize them as <code>.webp</code>, <code>.png</code>, or <code>.md</code> ready to drag out. Built on AppKit <code>NSDraggingSource</code> with <code>600ms</code> spring-loaded folders and safe conflict cards.</sub></p>
    </td>
    <td width="50%" valign="top">
      <img src="./assets/bento-4-creator.png" width="100%" alt="100% Offline Creator Tools and macOS Automation" />
      <br />
      <h4>🪄 100% Offline Creator Suite · Ecosystem Hooks</h4>
      <p><sub>Batch-convert &amp; compress images to WebP/HEIC with EXIF/GPS stripping, extract bilingual text via Apple Vision offline OCR, and transcode media via AVFoundation. Integrates with macOS right-click <b>Services</b> and the <code>folderslice://</code> URL scheme for Raycast, Alfred, and Apple Shortcuts.</sub></p>
    </td>
  </tr>
</table>

---

## 🧭 Native Craftsmanship

Built strictly with **Swift 6 + AppKit + SwiftUI** — no Electron, no WebView bloat:

| Idle Memory | Warm Wake Latency | 10,000-File Cold Scan | Network & Telemetry |
| :---: | :---: | :---: | :---: |
| **`< 45 MB`** | **`< 50 ms`** | **`< 300 ms`** | **`0 Uploads · 0 Telemetry`** |

---

## 📖 Power-User Guide

<details>
<summary><b>⌨️ Keyboard Shortcuts</b></summary>
<br />

| Shortcut | Action |
| :--- | :--- |
| `⌥Space` | Toggle or Hold-to-Peek main drawer (customizable in Preferences) |
| `⌃⌥Space` | Open `Quick Jump` radial group switcher |
| `Space` | QuickLook preview selected item (or instantly spring-load hovered folder during drag) |
| `⌘F` | Focus search bar (filename, fuzzy, & Pinyin match) |
| `⌘A` / `⌘D` | Select all / Duplicate selected items asynchronously |
| `⌘C` / `⌘V` / `⌥⌘V` | Copy files / Paste files or save Clipboard Scratchpad / Move files here |
| `⌃1` – `⌃7` / `⌃0` | Toggle or clear Finder color tags |
| `⌘,` | Open Preferences (instant `简体中文` / `English` switch inside) |

</details>

<details>
<summary><b>⚡️ URL Scheme (<code>folderslice://</code>) &amp; macOS Services</b></summary>
<br />

```bash
open "folderslice://toggle"
open "folderslice://recents"
open "folderslice://group?name=Design"
open "folderslice://pin?path=~/Downloads/spec.pdf"
open "folderslice://bind-folder?path=~/Desktop/Assets"
open "folderslice://scratchpad"
```

</details>

<details>
<summary><b>🛠️ Build from Source</b></summary>
<br />

Requires **macOS 14.0+** and **Xcode 16.0+** (Swift 6 toolchain).

```bash
git clone https://github.com/feeeeling/FolderSlice.git
cd FolderSlice
(cd Packages/FolderSliceCore && swift test -Xswiftc -strict-concurrency=complete)
./scripts/build-release-dmg.sh Release
```

</details>

---

<div align="center">
  <sub>If <b>Folder Slice</b> makes your daily Mac workflow smoother, consider giving it a ⭐️ <b>Star</b> on GitHub!</sub>
</div>
