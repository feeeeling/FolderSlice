# 边匣 (Folder Slice)

<p align="center">
  <img src="./assets/folder-slice-demo.gif" width="100%" alt="边匣 (Folder Slice) — macOS 原生边缘悬浮文件工作台演示" />
</p>

<p align="center">
  <a href="https://github.com/feeeeling/FolderSlice/releases/latest"><strong>⬇ 下载最新安装包 (Latest Release DMG)</strong></a>
  &nbsp;·&nbsp;
  <span>macOS 14.0+</span>
  &nbsp;·&nbsp;
  <span>Swift 6 · SwiftUI & AppKit 原生</span>
</p>

**边匣（Folder Slice）** 是一款专为 macOS 设计的原生边缘悬浮文件快速访问与双向拖拽工作台。通过屏幕边缘悬停、拖拽文件至边缘自动滑出、全局快捷键与非激活态悬浮面板，让你在任何应用全屏或前台工作时无需频繁切换到访达（Finder），即可随手调取常用目录、快速预览多种格式文件并直接拖拽投递到目标应用。

---

## 核心特性

- **多种瞬时呼出方式**
  - **屏幕边缘唤醒**：鼠标移至设定的屏幕边缘或将外部文件拖拽至边缘时，悬浮面板即刻滑出承接操作。
  - **灵活全局快捷键**：支持自定义主面板与分组跳转热键，提供「按下切换显隐」「按住预览、松开即收（Hold-to-Peek）」与「长按智能混合」三种呼出模式。
  - **边缘停靠条与径向菜单**：支持屏幕四边轻量停靠槽位（Multi-slot）与 `Quick Jump` 分组快捷菜单。
- **零打断的非激活悬浮体验**
  - 常驻菜单栏运行，不在 Dock 占用图标，浏览、预览与拖拽全程不抢占当前前台应用的窗口焦点、输入光标与顶部菜单栏。
  - 支持将面板钉在桌面常驻（Pin to Desktop），自动识别多显示器物理外侧边缘、全屏应用免打扰以及自定义应用黑名单。
- **场景分组与高效检索**
  - 按工作流创建多目录分组（支持自定义图标与排序），可根据当前前台应用自动切换关联分组。
  - 内置常用文件**置顶栏**、跨目录**最近修改（Recents）**聚合视图、文件名与中文拼音/首字母即时搜索、多维条件筛选，并按每个目录独立记忆列表/网格视图与排序偏好。
- **原生快速预览与完整文件操作**
  - 悬停或按 `Space` 即可预览图片、音视频、PDF、Office 文档、Markdown、代码文本（自动识别 UTF-8 / GB18030 等编码）、字幕（`.srt` / `.vtt`）、MIDI、Camera RAW 及 `.app` / `.fcpbundle` 等封装包结构。
  - 支持跨应用双向拖拽、悬停自动展开子目录（弹簧加载）、原生文件剪贴板（`⌘C` / `⌘V` / `⌥⌘V` / `⌘D`）、Finder 七色标签读写（完整保留自定义标签）与「打开方式」菜单。
- **剪贴板贴纸槽与本地离线工具**
  - **贴纸槽（Scratchpad）**：按 `⌘V` 或通过工具栏即可将内存截图、网页复制的图片或文本直接保存为当前目录下的 `.png` / `.webp` / `.jpg` / `.md` / `.txt` 文件。
  - **100% 本地创作者工具**：内置离线批量图片压缩与格式转换（WebP / HEIC / JPEG / PNG / EXIF 清理）、中英混合离线 OCR 文字识别，以及音视频提取音频、转 GIF 与轻量压缩。
- **系统生态联动与跨设备迁移**
  - 集成 macOS 系统右键「服务（Services）」与 `folderslice://` 自动化协议，方便配合访达、Raycast、Alfred 或快捷指令（Shortcuts）使用。
  - 支持导出与导入脱敏 JSON 工作台配置方案，换机时可一键恢复分组结构与个性化偏好；支持中英双语免重启切换与 VoiceOver 无障碍访问。

---

## 安装与快速上手

### 下载安装

1. 前往 [GitHub Releases](https://github.com/feeeeling/FolderSlice/releases/latest) 下载最新的 `FolderSlice-v*.dmg`。
2. 打开磁盘映像，将 `FolderSlice.app` 拖入 `Applications`（应用程序）文件夹并启动。
3. 启动后点击顶部菜单栏中的 **边匣** 图标，或按下默认快捷键 `⌥Space` 即可打开工作台并添加常用文件夹（支持直接从访达拖入目录挂载）。

### 常用快捷键

| 快捷键 | 功能说明 |
| :--- | :--- |
| `⌥Space` | 呼出 / 收起主悬浮面板（可在偏好设置中自定义） |
| `⌃⌥Space` | 呼出分组快捷切换菜单（Quick Jump） |
| `Space` | 快速预览当前选中文件 / 关闭预览 |
| `⌘F` | 聚焦面板内搜索框（支持中文拼音及首字母匹配） |
| `⌘A` | 全选当前列表文件 |
| `⌘C` / `⌘V` / `⌥⌘V` | 复制选中文件 / 粘贴文件或保存剪贴板贴纸 / 移动文件到当前目录 |
| `⌘D` | 在当前目录创建选中文件的副本 |
| `⌃1` ~ `⌃7` / `⌃0` | 为选中文件设置或清除 Finder 颜色标签 |
| `⌘,` | 打开偏好设置 |

---

## 系统权限与隐私说明

边匣遵循**最小权限与完全本地离线**原则，即使不授予任何可选隐私权限，依然可以通过全局快捷键与菜单栏正常使用核心功能：

| 权限项 | 是否必需 | 用途与未授权表现 |
| :--- | :--- | :--- |
| **全局快捷键 & 菜单栏** | 无需权限 | 安装即用，作为随时可用的零权限基础入口 |
| **文件和文件夹** | 按需触发 | 仅在你主动选择添加桌面、文稿、下载或外置磁盘目录时按需授权，**不要求完全磁盘访问权限（Full Disk Access）** |
| **输入监控（Input Monitoring）** | 可选 | 仅用于检测鼠标移动或拖拽文件至屏幕边缘以自动唤醒面板（绝不记录键盘按键内容）；未开启时自动回退至快捷键与边缘停靠条 |
| **辅助功能（Accessibility）** | 可选 | 仅在使用鼠标中键等事件拦截式触发时按需开启 |

**隐私保障**：所有目录索引、缩略图缓存、OCR 识别与音视频/图片转换均 100% 在本机离线执行，无账号系统、无云端上传、无用户行为遥测。应用配置保存在 `~/Library/Application Support/com.folderslice.app/`，缩略图缓存位于 `~/Library/Caches/com.folderslice.app/`。

---

## 自动化与系统服务

### macOS 系统服务（Services）

在访达（Finder）、Safari 或预览等应用中选中内容后，可通过右键菜单「服务」直接调用：
- **固定到边匣置顶栏**
- **挂载目录到边匣**
- **保存到边匣贴纸槽**

### URL Scheme (`folderslice://`)

支持在终端 `open`、Raycast、Alfred 或 Apple 快捷指令中通过 URL 驱动工作台：

```bash
# 切换 / 显示 / 隐藏悬浮面板
open "folderslice://toggle"
open "folderslice://show"
open "folderslice://hide"

# 打开当前分组的「最近修改」聚合视图
open "folderslice://recents"

# 按分组名称或序号（从 1 开始）切换分组
open "folderslice://group?name=设计素材"
open "folderslice://group?index=1"

# 将指定路径固定到当前分组置顶栏，或绑定为分组目录
open "folderslice://pin?path=~/Downloads/spec.pdf"
open "folderslice://bind-folder?path=~/Desktop/ProjectAssets"

# 将当前系统剪贴板中的图片或文本直接落盘到贴纸槽
open "folderslice://scratchpad"
```

---

## 从源码构建

### 环境要求

- **操作系统**：macOS 14.0 (Sonoma) 及以上
- **开发工具**：Xcode 16.0 及以上（Swift 6 工具链）

### 构建与测试

```bash
# 1. 克隆仓库
git clone https://github.com/feeeeling/FolderSlice.git
cd FolderSlice

# 2. 运行核心包单元测试
cd Packages/FolderSliceCore
swift test -Xswiftc -strict-concurrency=complete
cd ../..

# 3. 使用 Xcode 打开工程进行本地运行与调试
open FolderSlice.xcodeproj

# 4. 命令行打包 Release 应用与 DMG 安装镜像（输出至 dist/ 目录）
./scripts/build-release-dmg.sh Release
```

### 工程目录概览

```text
.
├── FolderSlice.xcodeproj          # macOS 主应用 Xcode 工程
├── FolderSlice/                   # 应用入口、Info.plist、权限配置、多语言目录与图标资源
├── Packages/FolderSliceCore/      # 核心功能 Swift Package
│   ├── Sources/
│   │   ├── AppCore                # 菜单栏常驻宿主、应用协调器、偏好设置、系统服务与自动更新桥接
│   │   ├── TriggerEngine          # 屏幕边缘悬停、拖拽唤醒、多屏拓扑识别与全局热键引擎
│   │   ├── PanelWindowKit         # 非激活悬浮面板 (NSPanel)、双焦点控制、停靠条与界面视图
│   │   ├── FileIndexEngine        # 异步目录索引、文件系统实时监听、拼音检索与多维筛选
│   │   ├── PreviewEngine          # 缩略图缓存管线与多格式独立快速预览子面板
│   │   ├── DragDropKit            # 原生双向拖拽会话、弹簧加载目录、文件剪贴板与冲突处理
│   │   ├── SystemPermissionsKit   # 系统权限状态探测与 Security-Scoped Bookmarks 目录授权管理
│   │   ├── StorageSettingsKit     # 本地配置持久化、工作台方案导入/导出、URL 路由与双语本地化
│   │   └── CreatorToolsKit        # 本地离线图片批量转换、Vision OCR 与音视频处理工具
│   └── Tests/                     # 各模块对应的单元测试套件
└── scripts/                       # Release DMG 打包、图标生成与签名校验脚本
```

---

## 反馈与贡献

欢迎通过 [GitHub Issues](https://github.com/feeeeling/FolderSlice/issues) 提交问题反馈或功能建议，也欢迎提交 Pull Request 参与改进。
