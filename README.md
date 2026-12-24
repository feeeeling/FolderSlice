<div align="center">
  <img src="./assets/app-icon.png" width="116" height="116" alt="边匣 Folder Slice App Icon" />

  <h1>边匣 · Folder Slice</h1>

  <p>
    <strong>一触即出的 macOS 原生边缘文件匣</strong><br />
    <sub>不切访达、不抢前台焦点，在屏幕边缘随手预览、检索与双向投递文件。</sub>
  </p>

  <p>
    <a href="https://github.com/feeeeling/FolderSlice/releases/latest"><img src="https://img.shields.io/github/v/release/feeeeling/FolderSlice?style=flat-square&logo=apple&logoColor=white&label=Release&color=007AFF" alt="Latest Release" /></a>
    <a href="https://github.com/feeeeling/FolderSlice/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/feeeeling/FolderSlice/ci.yml?branch=main&style=flat-square&logo=githubactions&logoColor=white&label=macOS%20CI" alt="CI Status" /></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple&logoColor=white" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Swift_6-AppKit_%26_SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6 Native" />
    <img src="https://img.shields.io/badge/Privacy-100%25_Offline-10B981?style=flat-square" alt="100% Offline" />
  </p>

  <p>
    <strong>简体中文</strong> &nbsp;·&nbsp;
    <a href="./README_EN.md">English</a> &nbsp;·&nbsp;
    <a href="#-安装">安装</a> &nbsp;·&nbsp;
    <a href="#-核心体验">核心体验</a> &nbsp;·&nbsp;
    <a href="#-进阶手册">快捷键与自动化</a>
  </p>
</div>

<br />

<p align="center">
  <img src="./assets/folder-slice-demo.gif" width="100%" alt="边匣 (Folder Slice) 真实 macOS 桌面演示" />
  <br />
  <sub>▲ 留意顶部菜单栏与幻灯片光标：从右缘滑出面板、拼音搜索、空格预览到拖入素材，<b>Keynote 全程未丢失前台焦点</b>。</sub>
</p>

---

## 📦 安装

### 通过 Homebrew 安装（推荐）

一行命令完成安装（后续可直接通过 `brew upgrade --cask folder-slice` 更新）：

```bash
brew install --cask feeeeling/tap/folder-slice
```

### 手动下载 DMG

前往 **[GitHub Releases](https://github.com/feeeeling/FolderSlice/releases/latest)** 下载最新的 `FolderSlice-v*.dmg`，挂载后将 `FolderSlice.app` 拖入 `/Applications` 即可启动（默认快捷键 `⌥Space`）。

---

## ✨ 核心体验

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="./assets/bento-1-edge-wake.png" width="100%" alt="边缘一触即出与零焦点抢占" />
      <br />
      <h4>⚡️ 边缘一触即出 · 零焦点抢占</h4>
      <p><sub>鼠标轻触屏幕外缘、拖着文件碰触边缘，或按住自定义热键（<code>Hold-to-Peek</code> 按住窥视、松手即收）瞬间滑出。基于 AppKit <code>.nonactivatingPanel</code> 双焦点契约，不打断当前应用的输入光标与顶部菜单栏，并可根据前台软件 <code>Bundle ID</code> 自动切换对应素材分组。</sub></p>
    </td>
    <td width="50%" valign="top">
      <img src="./assets/bento-2-preview.png" width="100%" alt="空格瞬时预览与中文拼音秒搜" />
      <br />
      <h4>🔍 空格瞬时预览 · 拼音与七色标签秒搜</h4>
      <p><sub>支持中文全拼/首字母即时检索、跨目录「最近修改（Recents）」一键聚合、Finder 七色标签双向打标（<code>⌃1</code>~<code>⌃7</code>）与每目录独立视图/排序记忆。按下 <code>Space</code> 呼出独立非激活预览窗，原生支持高清大图、音视频进度控制、PDF、Markdown、代码、<code>.srt</code> 字幕与 <code>.fcpbundle</code> 包检视。</sub></p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="./assets/bento-3-scratchpad.png" width="100%" alt="剪贴板贴纸槽与原生多选双向拖拽" />
      <br />
      <h4>📋 剪贴板贴纸槽 · 原生多选双向拖拽</h4>
      <p><sub><code>⌘⌃⇧4</code> 刚截到内存的截图或复制的文字无需先存桌面——在面板直接按 <code>⌘V</code> 即可离线落盘为 <code>.webp</code> / <code>.png</code> / <code>.md</code> 并立刻拖走。基于 <code>NSDraggingSource</code> 原生多选堆叠拖出，配合 <code>600ms</code> 弹簧加载自动展开深层子目录与防覆盖冲突保护。</sub></p>
    </td>
    <td width="50%" valign="top">
      <img src="./assets/bento-4-creator.png" width="100%" alt="100% 本地离线创作者工具与自动化" />
      <br />
      <h4>🪄 100% 本地创作者套件 · 系统生态直达</h4>
      <p><sub>右键一键执行批量 WebP / HEIC 压缩与 GPS/EXIF 隐私剥离、Apple Vision 中英混合离线 OCR 提取文字、AVFoundation 提取音频 / 转 GIF / 视频压缩。原生接入 macOS 右键「服务（Services）」与 <code>folderslice://</code> URL Scheme，无缝联动 Raycast、Alfred 与快捷指令。</sub></p>
    </td>
  </tr>
</table>

---

## 🧭 原生工艺指标

拒绝跨平台 Web 容器冗余，以纯正 **Swift 6 + AppKit + SwiftUI** 严守常驻工具的克制与速度：

| 常驻空闲内存 | 热唤醒首帧响应 | 10,000+ 文件冷扫描 | 隐私与云端依赖 |
| :---: | :---: | :---: | :---: |
| **`< 45 MB`** | **`< 50 ms`** | **`< 300 ms`** | **`0 网络上传 · 0 遥测`** |

---

## 📖 进阶手册

<details>
<summary><b>⌨️ 常用快捷键速查</b>（点击展开）</summary>
<br />

| 快捷键 | 功能说明 |
| :--- | :--- |
| `⌥Space` | 呼出 / 收起主悬浮面板（支持在偏好设置中自由录制改键及切换 `Hold-to-Peek` 模式） |
| `⌃⌥Space` | 呼出 `Quick Jump` 径向分组切换菜单 |
| `Space` | 快速预览当前选中文件 / 关闭预览（拖拽悬停在文件夹上按 `Space` 可立即展开子目录） |
| `⌘F` | 聚焦面板内搜索框（支持文件名、中文全拼与拼音首字母） |
| `⌘A` / `⌘D` | 全选当前列表 / 在后台异步创建选中项副本 |
| `⌘C` / `⌘V` / `⌥⌘V` | 复制文件（可直接粘贴至微信/Slack/Keynote）/ 粘贴文件或保存剪贴板贴纸 / 移动归档到当前目录 |
| `⌃1` ~ `⌃7` / `⌃0` | 为单选或多选文件批量设置 / 清除 Finder 颜色标签 |
| `⌘,` | 打开偏好设置 |

</details>

<details>
<summary><b>⚡️ 自动化协议 (<code>folderslice://</code>) 与 macOS 系统服务</b>（点击展开）</summary>
<br />

在访达（Finder）、Safari 或预览中选中内容后，可通过系统右键菜单 **「服务」** 直接调用：**固定到边匣置顶栏**、**挂载目录到边匣**、**保存到边匣贴纸槽**。

同时支持通过终端、Raycast、Alfred 或 Apple 快捷指令驱动工作台：

```bash
open "folderslice://toggle"                            # 切换悬浮面板显隐
open "folderslice://recents"                           # 打开跨目录「最近修改」聚合视图
open "folderslice://group?name=设计素材"                # 按名称或序号 (?index=1) 切换分组
open "folderslice://pin?path=~/Downloads/spec.pdf"     # 将文件固定到当前分组置顶栏
open "folderslice://bind-folder?path=~/Desktop/Assets" # 将目录挂载到当前分组
open "folderslice://scratchpad"                        # 将剪贴板截图/文本直接落盘至贴纸槽
```

</details>

<details>
<summary><b>🔒 最小权限边界与本地隐私说明</b>（点击展开）</summary>
<br />

即使不授予任何可选系统权限，边匣依然可以通过全局快捷键与菜单栏完整使用核心浏览、预览与拖拽功能：

- **全局热键 & 菜单栏**：**零权限**，安装即用。
- **文件和文件夹**：仅在你主动添加目录时通过 `NSOpenPanel` 与 `Security-Scoped Bookmarks` 按需授权，**绝不要求完全磁盘访问权限（Full Disk Access）**。
- **输入监控（可选）**：仅以只读模式（`.listenOnly`）观测鼠标移至屏幕边缘与外部文件触边拖拽，**绝不订阅键盘敲击事件**。
- **辅助功能（可选）**：仅在你主动开启「鼠标中键拦截呼出 Quick Jump」时按需请求。
- **跨设备配置迁移**：导出工作台方案时自动剥离设备绑定的二进制书签并脱敏为 `~/...` 路径，换机一键恢复分组拓扑与自动切组规则。

</details>

<details>
<summary><b>🛠️ 从源码构建与工程结构</b>（点击展开）</summary>
<br />

环境要求：**macOS 14.0+**、**Xcode 16.0+**（Swift 6 工具链）。

```bash
git clone https://github.com/feeeeling/FolderSlice.git
cd FolderSlice

# 运行 Swift 6 严格并发单元测试
(cd Packages/FolderSliceCore && swift test -Xswiftc -strict-concurrency=complete)

# 打包 Release 应用与 DMG 安装镜像（输出至 dist/）
./scripts/build-release-dmg.sh Release
```

核心模块划分（`Packages/FolderSliceCore`）：
`AppCore`（宿主协调与偏好设置） · `TriggerEngine`（边缘/拖拽唤醒与多屏拓扑） · `PanelWindowKit`（双焦点非激活 `NSPanel` 与视图） · `FileIndexEngine`（内核快路径索引与拼音检索） · `PreviewEngine`（缩略图缓存与多格式独立预览） · `DragDropKit`（原生拖拽会话、剪贴板与冲突保护） · `CreatorToolsKit`（离线 WebP/OCR/音视频套件） · `SystemPermissionsKit` · `StorageSettingsKit`。

</details>

---

<div align="center">
  <sub>如果 <b>边匣 · Folder Slice</b> 让你的 Mac 日常工作流更顺手，欢迎点亮右上角 ⭐️ <b>Star</b> 支持项目持续演进，或通过 <a href="https://github.com/feeeeling/FolderSlice/issues">Issues</a> 分享你的想法。</sub>
</div>
