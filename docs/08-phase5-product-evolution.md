# Phase 5 产品与工程深潜演进报告（v1.3.0 — 跨设备配置迁移、每目录独立视图记忆、剪贴板贴纸槽与系统生态联动版）

> **角色视角**：Folder Slice（文件夹夹）产品负责人 & 原生架构演进主理  
> **当前版本基线**：`v1.3.0`（Build `1300`，最低系统 `macOS 14.0+`，Swift 6 `SWIFT_STRICT_CONCURRENCY = complete`）  
> **关联文档**：[返回总览 (README)](../README.md) ｜ [产品与 UX 规划](./01-product-and-ux.md) ｜ [开发路线图与里程碑](./04-roadmap-and-milestones.md) ｜ [Phase 4 演进记录](./07-phase4-product-evolution.md)

---

## 1. 产品演进背景：`v1.2.0` 之后的 4 个进阶场景与工程收口项

在 `Phase 4`（`v1.2.0`）解决自定义快捷键、`Hold-to-Peek`、零摩擦目录拖入挂载、文件剪贴板与跨源「最近修改」聚合后，产品围绕**多设备重度用户迁移、跨类型目录差异化浏览、高频截图/文本临时中转及系统级自动化联动**完成 `Phase 5`（`v1.3.0`，Build `1300`）闭环，并同步收口了主线程大文件拖拽 I/O 剥离、正式 macOS 应用图标（`AppIcon.icns`）与 GitHub Actions 自动化双轨 CI：

| 演进编号 | 核心痛点与真实用户场景 | `Phase 5` (`v1.3.0`) 产品与工程解法 |
| :---: | :--- | :--- |
| **`F-28`** | **多台 Mac（如工作室台式机 + 随身 MacBook）换机或同步工作台配置困难，直接拷贝 `config.v1.json` 含设备绑定的二进制 `bookmarkData` 且暴露本机用户名路径**：<br>重度用户配置好十几个分组图标、停靠槽位、快捷键与 `Bundle ID` 自动切组规则后，换机不得不从零重配。 | **跨设备脱敏工作台方案导入/导出（`SanitizedWorkspaceProfile`）**：导出 JSON 自动 100% 剥离二进制 `bookmarkData` 并将用户主目录路径脱敏为 `~/...` 可移植提示；支持「合并追加（自动防 UUID 冲突重映射）」与「覆盖替换」两种导入模式，本机同名目录自动无感重绑安全书签，缺失目录标记为一键重定位状态。 |
| **`F-29`** | **同一分组下不同目录需要截然不同的浏览视图与排序（如「截图」需大图网格 + 按修改时间倒序，而「代码文档」需紧凑列表 + 按名称正序）**：<br>此前切换排序或列表/网格视图会改写全局状态，来回切目录胶囊时被迫反复手动调整排序。 | **按目录独立记忆排序、视图模式与缩略图尺寸（Per-Source View & Sort Memory）**：`FolderSource` 新增向后兼容的可选覆写字段；用户在具体目录调整视图/缩略图/排序时自动按目录独立记忆并跨重启与配置方案迁移保留，目录胶囊与排序菜单提供自定义标识及一键恢复默认入口。 |
| **`F-30`** | **`⌘⌃⇧4` 刚截到剪贴板的内存截图、Safari 复制的图片或临时文本片段无法直接拖入目标软件**：<br>用户以前必须打开「预览 -> 新建自剪贴板 -> 存储到桌面 -> 打开 Finder 拖出」，桌面很快堆满一次性截图。 | **剪贴板临时贴纸槽（Clipboard Scratchpad）与智能 `⌘V` 离线落盘**：智能分层识别剪贴板负载（严格优先识别本地文件 URL，杜绝将 Finder 复制文件附带的图标位图误判为截图）；支持在面板直接按 `⌘V` 或点击工具栏贴纸槽按钮将内存截图/图片 100% 离线落盘为 `.png` / `.webp`（RFC 9649 VP8L）/ `.jpg`，或将剪贴板文本落盘为 `.md` / `.txt` 并自动选中供即刻拖出。 |
| **`F-31`** | **在 Finder / Safari / 预览中选中文件或使用 Raycast / Apple Shortcuts 时缺少直达「文件夹夹」的系统级入口**：<br>用户希望在 Finder 右键「服务」直接把文件钉入当前置顶栏，或用快捷键脚本直接唤醒特定分组。 | **macOS 原生系统「服务 (`NSServices`)」与 `folderslice://` 自动化 URL Scheme**：内置「固定到文件夹夹置顶栏」「挂载目录到文件夹夹」「保存到文件夹夹贴纸槽」三项系统服务，以及支持冷启动排队的 `folderslice://` 协议路由（`toggle`/`show`/`hide`/`recents`/`group`/`pin`/`bind-folder`/`scratchpad`）。 |
| **工程收口** | 1. `DragDropCoordinator.commitDrop` 与 `moveToTrash` 大文件复制/移动仍在 `@MainActor` 执行；<br>2. `AppIcon.appiconset` 缺少正式 macOS 应用图标资源；<br>3. 仓库缺少 `.github/workflows` 自动化 CI 门禁。 | 1. `commitDrop` 与 `moveToTrash` 全量迁出 `@MainActor` 至后台 `Task.detached` 独立 `FileManager` 执行并支持 `Task.checkCancellation()`；<br>2. 交付符合 Apple HIG 规范的 10 尺寸 macOS 连续超椭圆应用图标（编译生成 `AppIcon.icns` 并纳入发布审计脚本）；<br>3. 建立 `.github/workflows/ci.yml`（`macos-15` 双轨 Swift 6 严格并发测试 + Release DMG & Gatekeeper 审计）。 |

---

## 2. `Phase 5`（`v1.3.0`，Build `1300`）交付明细

### 2.1 `F-28`：跨设备脱敏工作台配置方案导入/导出（`StorageSettingsKit` / `AppCore`）
- **零隐私泄露脱敏导出（`SanitizedWorkspaceProfile`）**：
  - 导出时彻底剔除设备绑定的 `BookmarkRecord.bookmarkData` 二进制令牌；
  - `WorkspaceProfilePortablePath.abbreviateHomePath` 将当前用户主目录前缀安全转换为 `~` 或 `~/...`（严格校验路径分隔符边界，杜绝 `/Users/alice` 误匹配 `/Users/alice2`），外置卷路径（如 `/Volumes/SSD/...`）原样保留；
  - 完整保留分组名称、SF Symbol 图标、停靠模式（`edgeDrawer` / `multiSlot` / `freeFloating`）、每目录独立视图与排序覆写、`TriggerConfig` 自定义快捷键与免打扰黑名单、`ConflictResolutionPolicy` 以及 `AppContextRule` 自动切组规则。
- **双模式安全导入与本机目录自动重绑**：
  - **覆盖替换（`.replace`）**：安全释放旧安全作用域与 `FSEvents` 监听，导入并清洗快捷键冲突后应用新工作台拓扑；
  - **合并追加（`.merge`）**：保留现有工作台分组与当前快捷键，自动检测分组 UUID 碰撞并重映射新 UUID（同步更新导入 `AppContextRule.targetGroupID`，杜绝重复 ID 引发 SwiftUI 视图树异常）；
  - **智能目录探测与一键预定位重绑**：目标机器上路径存在且可直接签发 Security-Scoped Bookmark 的普通目录与置顶文件自动完成挂载；不存在或需沙盒 Powerbox 显式授权的路径自动生成待重定位占位卡片，点击「重新定位」时自动将 `NSOpenPanel` 预定位至目标路径或其最近存在父目录并保留自定义显示名；外置卷重新挂载后刷新即可自动愈合绑定。

### 2.2 `F-29`：按目录独立记忆排序、视图模式与缩略图尺寸（`StorageSettingsKit` / `PanelWindowKit` / `AppCore`）
- `FolderSource` 新增可选覆写属性：`preferredViewModeOverride`、`preferredSortFieldOverride`、`preferredSortAscendingOverride`、`preferredThumbnailSizeTierOverride`（旧版 `config.v1.json` 升级解码默认 `nil`，100% 向后兼容）；
- 在常规目录浏览态（非 `Recents` 聚合视图）下调整列表/网格、网格缩略图档位或排序字段/升降序时，自动写入当前 `FolderSource` 并持久化；切换目录胶囊或重启应用时毫秒级还原各目录专属视图与排序；
- 目录胶囊尾部展示自定义视图微标（`slider.horizontal.2.square`），支持在胶囊右键菜单、工具栏排序菜单或偏好设置「已绑定目录」列表中一键重置回全局默认视图。

### 2.3 `F-30`：剪贴板临时贴纸槽（Clipboard Scratchpad）与智能 `⌘V` 落盘（`CreatorToolsKit` / `DragDropKit` / `PanelWindowKit` / `AppCore`）
- **防误判分层剪贴板探测（`DragDropCoordinator.inspectClipboard`）**：
  - 严格按 `本地实体文件 URL (.copiedFiles)` -> `纯内存位图 (.inMemoryImage)` -> `非空纯文本 (.inMemoryText)` -> `空 (.empty)` 顺序判定，避免 macOS Finder `⌘C` 复制普通文件时附带的图标预览 TIFF 被误判为截图；
  - 仅通过 `ImageIO` `CGImageSourceCopyPropertiesAtIndex` 读取图像头部宽高（零主线程全像素解码），面板工具栏新增零轮询按需即时探测的 `ClipboardScratchpadMenuButton`。
- **100% 离线异步编码与零覆盖原子落盘**：
  - 文件导航态按下 `⌘V` 时：若剪贴板为实体文件则执行常规文件粘贴；若为内存截图/图片则自动按用户首选贴纸格式（默认无损 `.png`，可选 RFC 9649 `VP8L` `.webp` 或白底合成 `.jpg`）调用 `CreatorToolsExecutor` 在后台 `autoreleasepool` 中烘焙正向旋转并经 `.part` 临时文件无冲突落盘，完成后自动刷新并选中新文件供即刻拖出；
  - 支持将剪贴板纯文本一键落盘为 `.md`（Markdown 笔记）或 `.txt` 文件；当剪贴板同时包含预览位图与伴随纯文本（如从 Numbers / Excel / Keynote / Safari 复制图文或单元格）时，贴纸槽菜单同时展示图片与文本落盘选项。

### 2.4 `F-31`：macOS 系统「服务 (`NSServices`)」与 `folderslice://` URL Scheme（`StorageSettingsKit` / `AppCore` / `Info.plist`）
- **Finder / Safari / Preview 系统服务直达（`FolderSliceSystemServiceProvider`）**：
  - `固定到文件夹夹置顶栏 (Pin to Folder Slice)`：将 Finder 选中的任意文件/目录/封装包直接固定至当前激活分组置顶栏；
  - `挂载目录到文件夹夹 (Add Folder to Folder Slice)`：将 Finder 选中的文件夹直接绑定为当前分组目录来源；
  - `保存到文件夹夹贴纸槽 (Save to Folder Slice Scratchpad)`：将选中的图片或文本直接落盘至当前浏览目录（在 `@objc` 服务边界同步提取剪贴板负载快照并内置冷启动 `bootstrap()` 前排队保护，绝不污染或覆盖既有工作台配置）。
- **`folderslice://` 本地自动化协议（支持 Raycast / Alfred / Apple Shortcuts / CLI）**：
  - 支持 `folderslice://toggle`、`folderslice://show`、`folderslice://hide`、`folderslice://recents`、`folderslice://scratchpad`、`folderslice://group?name=...`、`folderslice://group?index=1..N`、`folderslice://pin?path=...`、`folderslice://bind-folder?path=...`；
  - 内置冷启动 URL 队列缓冲（等待 `AppCoordinator.bootstrap()` 完成后自动回放）与相对路径穿越拦截（拒绝 `../../` 等非绝对/非 `~/` 路径）。

### 2.5 工程健壮性、正式应用图标与 GitHub Actions CI
- **脱离 `@MainActor` 的异步文件拖入/废纸篓 I/O**：`DragDropCoordinator.commitDrop` 与 `moveToTrash` 迁移至 `Task.detached(priority: .userInitiated)` + 线程局部 `FileManager()` 执行，逐项响应 `Task.checkCancellation()`，彻底消除大体积素材跨目录拷贝阻塞主线程动画的风险；
- **正式 macOS 应用图标（`AppIcon.appiconset` / `AppIcon.icns`）**：由矢量脚本 `scripts/generate-app-icon.swift` 生成全套 10 张标准 Retina 尺寸（`16x16@1x` ~ `512x512@2x` `1024×1024`），并由 `scripts/verify-release-gatekeeper.sh` 强制校验编译产物 `Contents/Resources/AppIcon.icns`；
- **自动化双轨 CI（`.github/workflows/ci.yml`）**：每次 Push / PR 自动在 `macos-15` 环境运行 Direct 轨道与 `MAS_SANDBOX` 轨道全量 Swift 6 严格并发单元测试，并执行 Release DMG 打包与 Gatekeeper / Hardened Runtime / Entitlements / AppIcon / 多语言资源审计。
