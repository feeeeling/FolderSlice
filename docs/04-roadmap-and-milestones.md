# 开发路线图与里程碑（Roadmap & Milestones）

本文档将 **文件夹夹（Folder Slice）** 的产品规划与原生技术架构拆解为可执行的四阶段研发路线图（`Phase 0` ~ `Phase 3`），严格对齐 [产品与 UX 规划](./01-product-and-ux.md)、[macOS 原生技术架构](./02-native-architecture.md)、[系统权限、安全隐私与分发策略](./03-permissions-and-distribution.md) 以及 [Mac VM 自动化与人工验证方案](./05-mac-vm-verification-plan.md)。

---

## 1. 统一功能-优先级-阶段-模块对齐矩阵（Canonical Matrix）

全项目严格执行以下 23 项功能切片归属，任何迭代不得擅自跨阶段漂移或削减核心 P0 不变式：

| 序号 | 功能切片 | 优先级 | 所属阶段 | 主责模块 |
| :---: | :--- | :---: | :---: | :--- |
| 1 | `LSUIElement` 宿主、单实例守护、Xcode/SPM 骨架 | **P0** | `Phase 0` | `AppCore` |
| 2 | `.nonactivatingPanel` 双焦点与 Space/全屏原型 | **P0** | `Phase 0` | `PanelWindowKit` |
| 3 | `CGEventTap`（含 `DragToEdgeWake`）与 Carbon 热键原型 | **P0** | `Phase 0` | `TriggerEngine` |
| 4 | TCC 探针、Security-Scoped Bookmark 与 Mac VM 基线 | **P0** | `Phase 0` | `SystemPermissionsKit` |
| 5 | 边缘悬停/轻扫 + `DragToEdgeWake` + 全局快捷键呼出 | **P0** | `Phase 1` | `TriggerEngine` |
| 6 | 悬浮面板（滑出/自由悬浮、Grid/List 视图、Light/Dark 材质） | **P0** | `Phase 1` | `PanelWindowKit` |
| 7 | 目录导入、分组 Tab、置顶（Pinned Items）与原子 JSON 持久化 | **P0** | `Phase 1` | `StorageSettingsKit` |
| 8 | 异步索引、模糊/拼音搜索、基础排序、`FSEvents`/`DispatchSource` 刷新 | **P0** | `Phase 1` | `FileIndexEngine` |
| 9 | 悬停与 `Space` 预览（图片/GIF、PDF、音视频、文件夹，基于 `QLPreviewView`） | **P0** | `Phase 1` | `PreviewEngine` |
| 10 | AppKit `beginDraggingSession` 拖出第三方应用 & 拖入（含冲突保护） | **P0** | `Phase 1` | `DragDropKit` |
| 11 | 轻量右键（Finder 显示/复制路径/重命名/新建文件夹/`trashItem` 删除） | **P0** | `Phase 1` | `AppCore` / `DragDropKit` |
| 12 | 首次 TCC 引导、撤权降级与开机自启（`SMAppService.mainApp`） | **P0** | `Phase 1` | `SystemPermissionsKit` / `AppCore` |
| 13 | 多屏外侧物理边缘过滤、混合 DPI/刘海避让、`macOS 15` 平铺防冲突 | **P0** | `Phase 2` | `TriggerEngine` |
| 14 | Developer ID 签名、Hardened Runtime、Apple Notarization 与 Sparkle 2 更新 | **P0** | `Phase 2` | `AppCore`（`AppUpdateCoordinating`）/ `FolderSlice` App Target（`AppUpdateController`） |
| 15 | 四边 Multi-slot 停靠与 `Pin to Desktop` 常驻固定模式 | **P1** | `Phase 2` | `PanelWindowKit` |
| 16 | 前景应用感知（`Bundle ID`）自动切换分组 | **P1** | `Phase 2` | `AppCore` |
| 17 | 鼠标中键 / 角落 `Quick Jump` 径向或快捷分组菜单 | **P1** | `Phase 2` | `TriggerEngine` / `PanelWindowKit` |
| 18 | 高级筛选（类型、时间、Finder 颜色标签、扩展名） | **P1** | `Phase 2` | `FileIndexEngine` |
| 19 | 扩展快速预览（Markdown、`.srt`、MIDI、RAW、`.fcpbundle`/`.app` 包） | **P1** | `Phase 2` | `PreviewEngine` |
| 20 | 悬停弹簧加载文件夹（Spring-loaded）与 iCloud 占位提示 / Promise 拖拽 | **P1** | `Phase 2` | `DragDropKit` / `FileIndexEngine` |
| 21 | 本地图片压缩/格式转换、本地 OCR、音视频快捷处理 | **P2** | `Phase 3` | `CreatorToolsKit` |
| 22 | VoiceOver 无障碍完善、多语言本地化与性能深度调优 | **P1** | `Phase 3` | `PanelWindowKit` / `AppCore` |
| 23 | Mac App Store (`MAS Lite`) 沙盒受限分支评估 | **P2** | `Phase 3` | `SystemPermissionsKit` |
| 24 | 自定义全局热键录制、`Hold-to-Peek` / `Smart Hybrid` 模式与免打扰应用黑名单 UI | **P1** | `Phase 4` | `TriggerEngine` / `AppCore` / `StorageSettingsKit` |
| 25 | 零摩擦目录挂载（空面板拖入目录直绑 + 常用目录预设）、置顶栏 Drag-to-Pin、分组图标与排序定制 | **P1** | `Phase 4` | `PanelWindowKit` / `AppCore` |
| 26 | 原生文件剪贴板（`⌘C`/`⌘V`/`⌥⌘V`/`⌘D`/`⌘A`）、Finder 7 色标签读写与「打开方式」生态联动 | **P1** | `Phase 4` | `DragDropKit` / `PanelWindowKit` / `AppCore` |
| 27 | 跨源「最近修改 (Recents)」一键智能聚合视图与底部多选批处理状态栏 | **P1** | `Phase 4` | `FileIndexEngine` / `PanelWindowKit` / `AppCore` |
| 28 | 跨设备脱敏工作台配置方案导入与导出（`SanitizedWorkspaceProfile`） | **P1** | `Phase 5` | `StorageSettingsKit` / `AppCore` |
| 29 | 按目录独立记忆排序、视图模式与缩略图尺寸（Per-Source View & Sort Memory） | **P1** | `Phase 5` | `StorageSettingsKit` / `PanelWindowKit` / `AppCore` |
| 30 | 剪贴板临时贴纸槽（Clipboard Scratchpad 内存截图/图片/文本离线落盘与智能 `⌘V`） | **P1** | `Phase 5` | `CreatorToolsKit` / `DragDropKit` / `PanelWindowKit` / `AppCore` |
| 31 | macOS 系统「服务 (`NSServices`)」与 `folderslice://` 自动化 URL Scheme 生态联动 | **P1** | `Phase 5` | `StorageSettingsKit` / `AppCore` / `FolderSlice` App Target |

---

## 2. 关键路径与模块依赖图（Critical Path & Dependency Graph）

`Phase 0` 的 4 个原型验证任务构成整个项目的核心技术关键路径：**若不先在真实系统与 Mac VM 上验证 `SystemPermissionsKit` 的 TCC 探测/恢复、`TriggerEngine` 的 `CGEventTap` + `DragToEdgeWake` 坐标映射以及 `PanelWindowKit` 的 `.nonactivatingPanel` 双焦点与全屏附着行为，后续 `Phase 1` 所有 UI 与交互闭环都将面临返工风险。**

```mermaid
flowchart TD
    P0_APP["Phase 0: AppCore<br/>Xcode/SPM 骨架 + LSUIElement + 单实例"]
    P0_PERM["Phase 0: SystemPermissionsKit<br/>TCC 探针 + Bookmark + Mac VM 基线"]
    P0_TRIG["Phase 0: TriggerEngine<br/>CGEventTap + DragToEdgeWake + Carbon 热键"]
    P0_WIN["Phase 0: PanelWindowKit<br/>.nonactivatingPanel 双焦点 + 全屏原型"]

    P1_STORE["Phase 1: StorageSettingsKit<br/>config.v1.json 原子持久化 + 分组/置顶"]
    P1_INDEX["Phase 1: FileIndexEngine<br/>异步扫描 + FSEvents + 拼音/模糊搜索"]
    P1_PREV["Phase 1: PreviewEngine<br/>QLThumbnailGenerator + 独立 QLPreviewView 子面板"]
    P1_DRAG["Phase 1: DragDropKit<br/>beginDraggingSession + 双向拖拽冲突保护"]
    P1_LOOP["Phase 1: MVP 核心闭环集成 (v0.5 Alpha)<br/>Onboarding + 降级 + SMAppService + 右键"]

    P2_MULTI["Phase 2: TriggerEngine<br/>多屏外边缘过滤 + 混合DPI/刘海/macOS 15 避让"]
    P2_PRO["Phase 2: Pro 体验套件<br/>Multi-slot / Pin / Bundle ID 切组 / Quick Jump / 高级筛选 / 扩展预览 / Spring-loaded"]
    P2_REL["Phase 2: AppCore & App Target 发布工程 (v1.0 RC)<br/>Developer ID + Hardened Runtime + Notarization + AppUpdateCoordinating/Sparkle 2"]

    P3_TOOLS["Phase 3: CreatorToolsKit (P2)<br/>图片压缩/OCR/音视频快捷处理"]
    P3_POLISH["Phase 3: PanelWindowKit & AppCore (P1)<br/>VoiceOver + 本地化 + 性能深调"]
    P3_MAS["Phase 3: SystemPermissionsKit (P2)<br/>MAS Lite 沙盒分支评估"]

    P0_APP --> P0_PERM
    P0_APP --> P0_TRIG
    P0_APP --> P0_WIN
    P0_PERM --> P0_TRIG
    P0_TRIG --> P1_LOOP
    P0_WIN --> P1_LOOP
    P0_PERM --> P1_LOOP

    P0_APP --> P1_STORE
    P1_STORE --> P1_INDEX
    P1_INDEX --> P1_PREV
    P1_INDEX --> P1_DRAG
    P1_PREV --> P1_LOOP
    P1_DRAG --> P1_LOOP

    P1_LOOP --> P2_MULTI
    P1_LOOP --> P2_PRO
    P2_MULTI --> P2_REL
    P2_PRO --> P2_REL

    P2_REL --> P3_TOOLS
    P2_REL --> P3_POLISH
    P2_REL --> P3_MAS
```

---

## 3. 分阶段研发规划与退出标准（Phase 0 ~ Phase 3）

### 3.1 `Phase 0`：架构原型与权限验证期（Foundation & Permissions Spike）

* **周期建议**：第 1 ~ 2 周（2 周）
* **阶段核心目标**：建立符合 Swift 6 严格并发标准的工程骨架，用最小可运行原型在本地 Mac 与 Mac VM `macOS 14.0` 基线上逐一验证系统底层风险点（双焦点、`CGEventTap` 回调与热区转换、全屏覆盖、TCC 探测与 Bookmark 持久化）。

#### 功能切片、模块映射与工程交付物

| 功能切片 | 优先级 | 主责模块 | 具体工程交付物 |
| :--- | :---: | :--- | :--- |
| `LSUIElement` 宿主、单实例守护、Xcode/SPM 骨架 | **P0** | `AppCore` | 1. `FolderSlice.xcodeproj`（Target：`FolderSlice`、`FolderSliceUITests`）与 `Packages/FolderSliceCore/Package.swift`（9 个 Library Targets + 单元测试 Targets）。<br>2. 锁定 Build Settings：`MACOSX_DEPLOYMENT_TARGET = 14.0`、`SWIFT_VERSION = 6.0`、`SWIFT_STRICT_CONCURRENCY = complete`、`ENABLE_HARDENED_RUNTIME = YES`。<br>3. `NSStatusItem` 菜单栏原型与基于 `NSRunningApplication` 的单实例唤醒/防双开守护。 |
| `.nonactivatingPanel` 双焦点与 Space/全屏原型 | **P0** | `PanelWindowKit` | 1. `FloatingPanelController` / `SlicePanel` 原型：验证 `.nonactivatingPanel` + `becomesKeyOnlyIfNeeded = true` + `allowKeyFocus = false`（`override var canBecomeKey: Bool { allowKeyFocus }`，通过 `orderFrontRegardless()` 呈现），严禁调用 `NSApp.activate(ignoringOtherApps:)`。<br>2. 验证 `SlicePanel.sendEvent(_:)` 对 `.leftMouseDown` 文本输入区的命中预钩子（置 `allowKeyFocus = true` + `panel.makeKey()`），以及按 `Esc` 返回 `VisibleFloating` 时执行 `makeFirstResponder(nil)` -> 置 `allowKeyFocus = false` -> `orderOut(nil)` + `orderFrontRegardless()`（若收起面板则直接 `orderOut(nil)`）归还前序应用键盘焦点的闭环（**严禁直接调用 `panel.resignKey()`**）。<br>3. 验证 `collectionBehavior`（`.canJoinAllSpaces` + `.fullScreenAuxiliary`）在全屏 Keynote/Safari/Finder Space 上正常悬浮。 |
| `CGEventTap`（含 `DragToEdgeWake`）与 Carbon 热键原型 | **P0** | `TriggerEngine` | 1. `CGEvent.tapCreate(..., options: .listenOnly)` 监听 `.mouseMoved` 与 `.leftMouseDragged`，实现 150ms 滞后防误触计时器与 Tap 超时自动重连（`kCGEventTapDisabledByTimeout`）。<br>2. Quartz 左上角坐标系到 AppKit 左下角坐标系转换工具函数及单元测试。<br>3. Carbon `RegisterEventHotKey`（默认 `⌥Space`）零 TCC 热键保底原型。 |
| TCC 探针、Security-Scoped Bookmark 与 Mac VM 基线 | **P0** | `SystemPermissionsKit` | 1. `CGPreflightListenEventAccess()`、`AXIsProcessTrustedWithOptions()` 探针服务与系统设置 Deep Link 跳转。<br>2. `NSOpenPanel` + Security-Scoped Bookmark 创建与跨进程重启恢复验证。<br>3. 建立 Mac VM 5 大快照基础镜像中的 `Snapshot A`、`Snapshot B`、`Snapshot C`（见 [Mac VM 自动化与人工验证方案](./05-mac-vm-verification-plan.md)）。 |

#### 可量化退出标准（Phase 0 Go/No-Go Exit Criteria）
1. **零并发警告编译通过**：`FolderSliceCore` 全部 9 个空/原型 Target 在 `SWIFT_STRICT_CONCURRENCY = complete` 下 0 Error、0 Sendable 警告通过编译，单元测试绿色。
2. **双焦点铁律通过**：在 TextEdit/VS Code/Safari 输入文本时呼出面板，前序 App 顶部菜单栏与光标保持活跃；进入原型搜索框键入后按 `Esc`，前序 App 无需再次点击即可继续打字。
3. **事件监听与热键稳定**：`CGEventTap` 在 `Snapshot B` 连续触发 200 次边缘悬停与 50 次 `DragToEdgeWake` 无系统禁用丢失；在 `Snapshot A`（零 TCC）下 `⌥Space` Carbon 热键 100% 呼出面板且应用不崩溃。
4. **Bookmark 重启存活**：添加桌面与下载目录并重启 App/重启 VM 后，Security-Scoped Bookmark 解析成功率 100%。

#### Phase 0 重点风险
* **`CGEventTap` 回调与 Swift 6 指针桥接**：C 回调函数内不能执行阻塞或非安全 Actor 捕获；需通过 `Unmanaged` 桥接无锁环形投递至主线程/专用隔离域，回调耗时 `< 1ms`。
* **macOS 全屏 Space 窗口层级波动**：部分全屏视频/App 会重置辅助窗口层级，需在 `Phase 0` 锁定准确的 `NSWindow.Level` 与 `collectionBehavior` 组合。

---

### 3.2 `Phase 1`：MVP 核心闭环版（MVP Core Loop / v0.5 Alpha）

* **周期建议**：第 3 ~ 7 周（5 周）
* **阶段核心目标**：打通端到端高频生产闭环——从边缘/拖拽/快捷键唤出面板，到毫秒级目录浏览/搜索、悬停与 `Space` 原生预览，再到无摩擦拖出至第三方应用与安全拖入整理，同时完成首次引导、拒权降级与原子持久化。

#### 功能切片、模块映射与工程交付物

| 功能切片 | 优先级 | 主责模块 | 具体工程交付物 |
| :--- | :---: | :--- | :--- |
| 边缘悬停/轻扫 + `DragToEdgeWake` + 全局快捷键呼出 | **P0** | `TriggerEngine` | 1. 左/右/上/下边缘分段热区配置、150ms（可调）防误触悬停触发、`16pt × 16pt` 角落盲区（Corner Blind Zone）避让，以及离开自动收起延迟 `autoHideDelayMilliseconds = 350ms`（指针移入面板即取消隐藏）。<br>2. `DragToEdgeWake` 与面板边缘承接联动状态机。<br>3. 全屏游戏/自定义白名单自动抑制逻辑。 |
| 悬浮面板（滑出/自由悬浮、Grid/List 视图、Light/Dark 材质） | **P0** | `PanelWindowKit` | 1. 边缘滑出抽屉与自由悬浮窗体模式、`NSHostingView` 桥接 SwiftUI 面板主体。<br>2. Grid / List 双视图切换、字体与缩略图尺寸调节、自适应 Light / Dark 及 `NSVisualEffectView` 材质。 |
| 目录导入、分组 Tab、置顶（Pinned Items）与原子 JSON 持久化 | **P0** | `StorageSettingsKit` | 1. 完整实现 `AppStorageSnapshot`、`FolderGroup`、`FolderSource`、`BookmarkRecord`、`PinnedItem` 等 `Sendable` 模型。<br>2. 原子写入 `~/Library/Application Support/com.folderslice.app/config.v1.json` 及 `backups/` 自动备份与 `schemaVersion` 迁移器；`UserDefaults` 存储窗口尺寸/视图模式等轻量 UI 偏好。 |
| 异步索引、模糊/拼音搜索、基础排序、`FSEvents`/`DispatchSource` 刷新 | **P0** | `FileIndexEngine` | 1. Swift `actor` 异步扫描目录、批量预取 `URLResourceValues`、支持中文拼音/首字母/子串模糊搜索。<br>2. 按名称、修改时间、创建时间、大小、类型排序。<br>3. `FSEvents` + `DispatchSource` 文件变更合并防抖（150ms~300ms）与任务取消/代际令牌（Generation Token）防竞态。 |
| 悬停与 `Space` 预览（图片/GIF、PDF、音视频、文件夹，基于 `QLPreviewView`） | **P0** | `PreviewEngine` | 1. `QLThumbnailGenerator` 缩略图管线与磁盘/内存 LRU 缓存（`~/Library/Caches/com.folderslice.app/thumbnails/`，提供一键清理）。<br>2. 悬停 250ms 防抖轻量预览卡片与 `Space` 键独立 `.nonactivatingPanel` 预览子窗体（`PreviewPanelController` 宿主 `QLPreviewView` + PDFKit / AVKit / 文件夹速览视图，**禁用 `QLPreviewPanel.shared()`**）。 |
| AppKit `beginDraggingSession` 拖出第三方应用 & 拖入（含冲突保护） | **P0** | `DragDropKit` | 1. `NSDraggingSource` 实现 `beginDraggingSession`，写入 `public.file-url` 剪贴板类型支持单选/多选拖出至 Finder/Word/Pages/Keynote/Mail/Slack/Chrome（**禁用 `.onDrag`**）。<br>2. `NSDraggingDestination` 拖入面板目标文件夹：基于 `URL.volumeIdentifierKey` 判定同卷默认移动/跨卷默认复制，`Option`/`Command` 修饰键覆盖，重名冲突四选一策略（保留两者/移入废纸篓替换/跳过/询问，严禁静默覆盖）。 |
| 轻量右键（Finder 显示/复制路径/重命名/新建文件夹/`trashItem` 删除） | **P0** | `AppCore` / `DragDropKit` | 1. 上下文菜单动作集；内联重命名触发 `Dual Focus` 显式键入模式并安全归还焦点。<br>2. 删除操作统一调用 `FileManager.default.trashItem(at:resultingItemURL:)`，保留撤销路径或系统废纸篓恢复能力。 |
| 首次 TCC 引导、撤权降级与开机自启（`SMAppService.mainApp`） | **P0** | `SystemPermissionsKit` / `AppCore` | 1. 分步式 Onboarding 引导页，清晰解释 Input Monitoring 与 Files & Folders 用途，支持跳过。<br>2. 运行期被撤销权限时不弹窗轰炸、不崩溃，自动切换“快捷键 + 菜单栏”模式并显示非阻塞顶部修复横幅。<br>3. 集成 `SMAppService.mainApp` 开机自启开关。 |

#### 可量化退出标准（Phase 1 Go/No-Go Exit Criteria）
1. **性能与资源预算全面达标**：
   * 冷启动至菜单栏就绪 `< 400ms`；
   * 缓存目录热触发至面板首帧渲染 `< 50ms`（冷目录 `< 120ms`）；
   * 10,000+ 文件目录（如大型 `node_modules` 或素材库）异步扫描与首屏列表渲染 `< 300ms`，滚动帧率稳定不卡顿；
   * 后台常驻空闲内存 `< 60MB`，连续快速预览高清图/视频/PDF 峰值内存 `< 250MB`，空闲 CPU `< 0.5%`。
2. **Mac VM 核心用例 100% 通过**：
   * `TC-PERM-01` ~ `TC-PERM-06`（首次引导、拒权降级、运行期撤权恢复、重启 Bookmark 恢复）全部通过；
   * `TC-WIN-01` ~ `TC-WIN-03`、`TC-WIN-08`、`TC-WIN-10`（四边悬停、`DragToEdgeWake`、Carbon 热键、全屏覆盖、Dual Focus 不抢焦点）全部通过；
   * `TC-PREV-01` ~ `TC-PREV-03`、`TC-PREV-05`、`TC-PREV-06`、`TC-PREV-08` ~ `TC-PREV-10`（图片/GIF、音视频、PDF、普通文件夹速览、悬停与 `Space` 预览、10k 大目录 `< 300ms` 扫描与滚动流畅度、损坏链接与外置卷容错）全部通过；
   * `TC-DRAG-01` ~ `TC-DRAG-04`（含音视频素材拖出）、`TC-DRAG-06`、`TC-DRAG-07`、`TC-DRAG-09`、`TC-DRAG-10`（Finder/Word/Pages/Keynote/Mail/Slack/Chrome 拖出、双向拖入同跨卷与冲突保护、`ESC` 取消）全部通过。
3. **数据零损坏**：执行 50 次并发分组增删改查后强制 kill 进程，重启后 `config.v1.json` 可正常加载或自动从 `backups/` 回滚。

#### Phase 1 重点风险
* **第三方应用对拖拽 Pasteboard 的挑剔**：部分 Electron 应用（如 Slack/Figma）或 Office 套件在缺少特定 `NSDraggingItem` 坐标预览图或 `public.file-url` 格式不规范时会拒收拖拽，需在 `Phase 1` 针对目标矩阵实测。
* **大目录 `FSEvents` 风暴**：构建工具输出目录高频写入可能引发频繁重建索引，必须依靠 `FileIndexEngine` 的合并窗口与单目录忽略列表保护 UI 流畅度。

---

### 3.3 `Phase 2`：专业体验与多屏/上下文感知版（Pro Experience & Multi-Display / v1.0 RC）

* **周期建议**：第 8 ~ 11 周（4 周）
* **阶段核心目标**：面向多屏重度用户与音视频/设计/开发专业工作流补齐生产力特性，解决 `macOS 15` Window Tiling 与刘海屏等真实复杂桌面拓扑冲突，并完成符合公开发布标准的代码签名、Hardened Runtime、Apple 公证与 Sparkle 2 自动更新体系。

#### 功能切片、模块映射与工程交付物

| 功能切片 | 优先级 | 主责模块 | 具体工程交付物 |
| :--- | :---: | :--- | :--- |
| 多屏外侧物理边缘过滤、混合 DPI/刘海避让、`macOS 15` 平铺防冲突 | **P0** | `TriggerEngine` | 1. 屏幕连通边拓扑计算：识别相邻显示器拼接内边，支持“仅外侧物理边缘触发”消除跨屏移动误触。<br>2. 混合缩放（`1x` + `2x` HiDPI）、主屏热插拔、MacBook 刘海（`auxiliaryTopLeftArea` / `auxiliaryTopRightArea`）与系统菜单栏安全区避让。<br>3. `macOS 15` Sequoia 原生窗口平铺（Window Tiling）边缘拖放与面板边缘触发防冲突避让。 |
| Developer ID 签名、Hardened Runtime、Apple Notarization 与 Sparkle 2 更新 | **P0** | `AppCore` / `FolderSlice` App Target | 1. Hardened Runtime `.entitlements` 最小权限配置与 `Info.plist` 完备化。<br>2. CI/本地可复现签名打包脚本、DMG 构建与 `xcrun notarytool` 公证装订（Staple）流程。<br>3. `AppCore` 定义 `AppUpdateCoordinating` 协议，由主 App Target `FolderSlice` 链接 `Sparkle 2` SPM 依赖并实现 `AppUpdateController` 桥接（维持 `Packages/FolderSliceCore` 无环 DAG），完成 `SUFeedURL` / `SUPublicEDKey` EdDSA 验签与增量更新链路。 |
| 四边 Multi-slot 停靠与 `Pin to Desktop` 常驻固定模式 | **P1** | `PanelWindowKit` | 1. 屏幕四边多个收起停靠槽位（Multi-slot）管理。<br>2. `Pin to Desktop` 固定态切换：保持面板常驻于桌面角落，免于移出自动收起。 |
| 前景应用感知（`Bundle ID`）自动切换分组 | **P1** | `AppCore` | 1. 基于 `NSWorkspace.didActivateApplicationNotification` 监听前景应用 `Bundle ID`。<br>2. 执行 `AppContextRule` 规则引擎（如切至 Final Cut Pro 自动激活“视频素材”分组），支持手动锁定覆盖与防抖切换。 |
| 鼠标中键 / 角落 `Quick Jump` 径向或快捷分组菜单 | **P1** | `TriggerEngine` / `PanelWindowKit` | 1. 基于 `CGEventTap` `.defaultTap`（需 `Accessibility`）的鼠标中键/双击修饰键拦截与吞吐机制，及基于触发角的呼出。<br>2. 径向/紧凑快捷分组选择器 UI 与未授权 `Accessibility` 时的快捷键降级通路。 |
| 高级筛选（类型、时间、Finder 颜色标签、扩展名） | **P1** | `FileIndexEngine` | 1. 联合过滤管线：文件类型分类、修改时间区间、Finder 颜色标签（`tagNamesKey`）与扩展名过滤，支持与拼音搜索叠加。 |
| 扩展快速预览（Markdown、`.srt`、MIDI、RAW、`.fcpbundle`/`.app` 包） | **P1** | `PreviewEngine` | 1. Markdown 富文本渲染视图、`.srt` 字幕时间轴解析视图、MIDI/RAW 格式支持。<br>2. macOS Package 包（`.fcpbundle` / `.app` / `.xcodeproj`）防误展开保护与受控内部只读元信息预览卡片。 |
| 悬停弹簧加载文件夹（Spring-loaded）与 iCloud 占位提示 / Promise 拖拽 | **P1** | `DragDropKit` / `FileIndexEngine` | 1. 拖拽悬停文件夹达 Spring-loaded 阈值 `600ms` 后自动进入子层级，支持面包屑回退。<br>2. 识别 iCloud Dataless（`.icloud` / `ubiquitousItemDownloadingStatusKey`）文件并展示“未本地下载”视觉角标，预览前不静默拉取大文件，拖拽时使用 `NSFilePromiseProvider` 按需异步提供或提示下载状态。 |

#### 可量化退出标准（Phase 2 Go/No-Go Exit Criteria）
1. **复杂桌面拓扑零误触**：在 Mac VM `Snapshot D`（双虚拟显示器 + `1x`/`2x` 混合缩放 + Stage Manager + `macOS 15` Window Tiling）上，通过 `TC-WIN-04` ~ `TC-WIN-07`、`TC-WIN-09`、`TC-WIN-11` 全量测试，跨屏移动零误触发，刘海与顶部菜单栏不遮挡。
2. **专业格式与兼容矩阵过关**：`TC-PREV-04`、`TC-PREV-07`、`TC-PREV-11` ~ `TC-PREV-13`（Markdown/`.srt`、iCloud 占位、RAW、MIDI、`.fcpbundle`/`.app`/`.xcodeproj` Package 包预览）及 `TC-DRAG-04`（`.fcpbundle` 包拖出部分）、`TC-DRAG-05`、`TC-DRAG-08`（Figma / Spring-loaded `600ms`）全绿通过。
3. **无 Xcode 洁净环境发布验收通过**：在 Mac VM `Snapshot E` 上通过 `codesign --verify --deep --strict`、`spctl --assess -vv`、`xcrun stapler validate` 及 Sparkle 2 从旧版本 DMG 升级至新版本的端到端验证，Gatekeeper 零警告放行。

#### Phase 2 重点风险
* **多屏 Quartz 与 AppKit 坐标系原点不一致**：主屏切换或副屏位于主屏上方/左侧时，负坐标与高度换算极易出错，必须覆盖非对称排列单元测试与 VM 实测。
* **iCloud 占位文件误触发大规模下载**：若缩略图生成或预览直接打开文件描述符，会触发 macOS 自动从云端下载数十 GB 视频素材，必须先检查 `URLResourceKey` 下载状态再决定渲染占位卡片。

---

### 3.4 `Phase 3`：本地创作者工具与生态扩展版（Creator Tools & Polish / v1.1+）

* **周期建议**：第 12 ~ 14 周（3 周）
* **阶段核心目标**：在不破坏 `Phase 1`/`Phase 2` 核心轻量与瞬时响应的前提下，引入 100% 本地离线执行的创作者效率工具，完善无障碍与多语言体验，并输出 Mac App Store 受限版（`MAS Lite`）的正式架构评估决策。

#### 功能切片、模块映射与工程交付物

| 功能切片 | 优先级 | 主责模块 | 具体工程交付物 |
| :--- | :---: | :--- | :--- |
| 本地图片压缩/格式转换、本地 OCR、音视频快捷处理 | **P2** | `CreatorToolsKit` | 1. 基于 `ImageIO` / `CoreImage` 的本地批量图片无损/有损压缩及格式转换（PNG/JPG/HEIC/WebP）。<br>2. 基于 `Vision`（`VNRecognizeTextRequest`）的本地离线图片文字 OCR 识别与一键复制。<br>3. 基于 `AVFoundation` 的音视频快捷提取音频/轻量转码与分辨率元数据查看，大任务全部异步后台化且支持取消。 |
| VoiceOver 无障碍完善、多语言本地化与性能深度调优 | **P1** | `PanelWindowKit` / `AppCore` | 1. 全面板控件补充完整 `accessibilityLabel`、`accessibilityHint` 与键盘焦点循环顺序。<br>2. 建立 String Catalog（`Localizable.xcstrings`）支持简体中文与英文（可扩展日文/繁体中文）。<br>3. 基于 Instruments（Time Profiler / Allocations）复测内存与唤醒延迟。 |
| Mac App Store (`MAS Lite`) 沙盒受限分支评估 | **P2** | `SystemPermissionsKit` | 1. 输出独立评估报告与编译条件宏（`#if MAS_SANDBOX`）差异清单：明确禁用 `CGEventTap` 鼠标拦截、保留 Carbon 热键+菜单栏+窗口内热区、强制全目录使用 `NSOpenPanel` + Security-Scoped Bookmarks 并移除 Sparkle 2。 |

#### 可量化退出标准（Phase 3 Go/No-Go Exit Criteria）
1. **核心预算不回退**：集成 `CreatorToolsKit`（按需懒加载）后，未打开工具操作时应用空闲内存仍 `< 60MB`、热触发延迟仍 `< 50ms`。
2. **全本地离线验证**：断网环境下（Mac VM 关闭虚拟网卡）图片压缩、OCR 与音视频转码 100% 正常工作，无任何外发网络请求。
3. **无障碍与多语言验收**：启用 macOS VoiceOver 可完整完成“快捷键呼出 -> 搜索文件 -> 触发 `Space` 预览 -> 打开右键菜单”流程；中英文切换无截断重叠。
4. **`MAS Lite` 评估决策闭环**：完成条件编译差异核验，明确是否立项上架 Mac App Store 受限版。

#### Phase 3 重点风险
* **重媒体处理拉高常驻内存**：`Vision` OCR 或 `AVFoundation` 导出会话若未及时释放缓冲池，会导致常驻内存突破 60MB；必须将处理管线置于短期作用域 `Task` 中并在完成后显式清理缓存。

---

## 4. 跨阶段版本基线演进策略（`macOS 14.0` / `15` / `26`）

* **全阶段不变最低目标**：`MACOSX_DEPLOYMENT_TARGET = 14.0`（Sonoma），确保上述 `Phase 0` ~ `Phase 3` 所有核心能力可在 macOS 14.0+ 设备原生运行。
* **`macOS 15` (Sequoia) 适配节点**：在 `Phase 2` 重点验证 Window Tiling 边缘拖拽冲突避让，同时在 `Phase 0`/`Phase 1` 即开始在 VM 中追踪其窗口行为。
* **`macOS 26` (Tahoe) 前瞻条件适配**：所有面向 `macOS 26` 的新一代 Liquid Glass 材质或 TCC 交互增强均严格包裹在 `@available(macOS 26, *)` 条件分支内，并在 `macOS 14` / `15` 上稳定回退至 `NSVisualEffectView` 标准材质实现，确保不影响主线交付节奏。
