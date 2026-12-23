# 02 — macOS 原生技术架构与工程模块设计

> **关联文档**：[全局导航与索引](../README.md) ｜ [产品与 UX 规划](./01-product-and-ux.md) ｜ [系统权限与分发策略](./03-permissions-and-distribution.md) ｜ [开发路线图与里程碑](./04-roadmap-and-milestones.md) ｜ [Mac VM 验证方案](./05-mac-vm-verification-plan.md)

---

## 1. 技术栈硬性约束声明与跨平台否决论证

### 1.1 主技术栈硬性锁定

「文件夹夹」（`Folder Slice`）是一个高度依赖 macOS 窗口服务器（WindowServer）、低延迟全局事件钩子、文件系统内核事件以及跨应用剪贴板/拖拽协议的常驻型桌面效率工具。本项目技术栈**硬性锁定**为：

- **编程语言**：`Swift 6`（开启 `SWIFT_STRICT_CONCURRENCY = complete` 严格并发检查）
- **UI 与窗口混合架构**：**`AppKit` + `SwiftUI` 原生混合架构**
- **最低部署目标**：**`macOS 14.0` (Sonoma)**，针对 `macOS 15` (Sequoia) 与 `macOS 26` (Tahoe) 通过 `#available` 做条件特性适配与回退保护

### 1.2 跨平台框架与非桌面原生方案的工程否决依据

在桌面效率工具领域，Electron、Tauri、Flutter、React Native (macOS) 及未深度原生化的 Mac Catalyst 均无法在不破坏核心用户体验或资源预算的前提下满足「文件夹夹」的架构契约。下表从 5 个硬性系统维度给出工程级否决对比：

| 评估维度 | Swift 6 + SwiftUI + AppKit（唯一采用） | Electron（否决） | Tauri（否决） | Flutter macOS（否决） | React Native macOS（否决） | Mac Catalyst（否决） |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **无焦点抢占悬浮面板（`.nonactivatingPanel` + `.fullScreenAuxiliary`）** | 原生 `NSPanel` 完整控制 `styleMask`、`collectionBehavior` 与 `becomesKeyOnlyIfNeeded`，可精确实现「被动浏览不激活 `NSApp`，点击搜索仅窗体 `makeKey()`」的双焦点契约 | `BrowserWindow({ focusable: false })` 在全屏 Space 切换、中文输入法（IME）及动态切换可输入态时极易触发 App 激活或丢失前序 App 焦点 | `Wry`/`tao` 对 `.nonactivatingPanel` 与全屏辅助 Space 覆盖支持残缺，仍需重写大量 Objective-C/Swift FFI 壳代码 | 引擎默认假设单主 `NSWindow` 激活模型，不支持非激活悬浮窗体语义与跨 Space 精确级联 | 底层窗口宿主仍为传统 `NSWindow` 模型，缺乏多面板 `.nonactivatingPanel` 焦点隔离支持 | 缺乏原生 `NSPanel`、`.nonactivatingPanel` 与精细 `NSWindow.Level` 公开 API |
| **QuickLook 预览与缩略图管线** | 直接调用 `QLPreviewView`（嵌入独立非激活子面板）与 `QLThumbnailGenerator` 异步解码，原生支持 HEIC/RAW/Pages/PDF/`.fcpbundle` | 无原生 `QLPreviewView` 宿主；只能启动子进程或强行调用 `QLPreviewPanel.shared()` 破坏焦点链 | `WKWebView` 无法直接托管 `NSView` 级 `QLPreviewView`，缩略图需经 IPC Base64/自定义协议序列化，万级文件滚动产生严重传输抖动 | 需自建纹理桥接渲染原生预览视图，视频/PDF/QuickLook 合成在多屏 HiDPI 下开销大 | 需自写大量 Native View Wrapper，视频与文档原生交互断层 | 部分 `QuickLook` 能力受限于 UIKit 生命周期，无法灵活构造独立非激活预览子面板 |
| **双向原生拖拽（`NSDraggingSource` / `NSFilePromiseProvider`）** | 原生 `beginDraggingSession(with:event:source:)` 精确写入 `public.file-url`、合成多选堆叠拖影，并按需挂接 `NSFilePromiseProvider` | HTML5 Drag API / `webContents.startDrag` 在多文件、Package 包、Word/Final Cut Pro 接收兼容性及弹簧加载交互上存在显著限制 | 受限于 `WKWebView` 拖拽拦截与 Rust FFI 边界，无法精细控制多图堆叠与 `NSDraggingSession` 生命周期回调 | 引擎自绘拖放体系与 macOS Pasteboard/UTI 协议隔离，无法直接驱动原生跨 App 文件拖出 | 缺少多选 `NSDraggingItem` 合成与 Promise 延迟实体化原生通道 | `UIDragInteraction` 在 macOS 上无法与第三方传统 AppKit 应用保持一致的 Pasteboard UTI 协商 |
| **常驻内存与启动延迟预算（Idle < 60MB, Wake < 50ms）** | 原生二进制常驻空闲内存 **25~45MB**（严格低于 60MB 上限），热触发到首帧 **< 50ms** | 常驻空载即达 **150~300MB+**（多进程 Chromium + V8），违背菜单栏常驻轻量工具原则 | WebKit 内容进程常驻开销仍约 **70~130MB**，且大量缩略图渲染易引发 WebProcess 内存飙升 | Dart VM + Impeller/Skia 图形上下文常驻占用偏高（通常 80MB+），且视觉材质无法原生融合系统动效 | JS 运行时 + Bridge 序列化开销导致大目录增量更新与快速检索时延抖动 | 启动引入 UIKitMacHelper 适配层，菜单栏常驻体积与包体冗余 |
| **全局事件钩子与多屏坐标转换（`CGEventTap`）** | 直接在 Swift/C 零拷贝通道运行 `CGEvent.tapCreate` 与 Quartz-to-AppKit 几何换算 | 必须引入原生 Node C++ Addon（N-API），增加线程桥接复杂度与崩溃隔离风险 | 必须通过 Rust `core-graphics` crate 重度桥接 AppKit，且需与主线程 RunLoop 同步，多一层抽象漏洞 | 必须通过 Platform Channel 手写全部 Swift 原生触发器，失去跨平台意义 | 必须编写完整 Swift 原生模块，JS 线程无法实时响应高频 `.mouseMoved` 事件 | 仍需回退 AppKit/CoreGraphics 动态加载或受限调用，失去 Catalyst 单一代码库价值 |

**架构结论**：只有 **Swift 6 + SwiftUI + AppKit 混合架构** 能够在满足 `< 60MB` 常驻内存、`< 50ms` 热唤醒延迟的同时，完整掌控 `NSPanel` 双焦点、独立 `QLPreviewView` 子面板、`NSDraggingSource` 原生拖拽和 `CGEventTap` 边缘触发。

---

## 2. SwiftUI 与 AppKit 分工边界与核心宿主契约

### 2.1 分工边界矩阵

在混合架构中，AppKit 承担「系统窗口、焦点、事件、拖放与原生媒体视图宿主」职责，SwiftUI 承担「声明式面板内容、筛选交互、设置界面与自定义预览卡片」职责，二者通过 `NSHostingView` 与单向状态流桥接：

| 层级 | `AppKit` 负责范围 | `SwiftUI` 负责范围 |
| :--- | :--- | :--- |
| **应用宿主与菜单栏** | `NSApplicationDelegate`、`NSRunningApplication` 单实例守护、`NSStatusBar`/`NSStatusItem`、激活策略切换（`.accessory` <-> `.regular`） | 菜单栏弹出轻量状态摘要视图（如需要）、独立设置窗体（`Settings` 场景或托管于 `NSWindow`） |
| **触发与坐标拓扑** | `CGEvent.tapCreate`（`.listenOnly` / `.defaultTap`）、Carbon `RegisterEventHotKey`、`NSEvent` 监听、`NSScreen` 多屏拓扑与刘海避让计算 | 触发延迟滑块、热区可视化配置面板、快捷键录制展示组件 |
| **悬浮面板宿主** | `NSPanel` 子类（`SlicePanel`）双焦点控制器、`NSWindow.Level` / `CollectionBehavior`、四边吸附与动画、全屏/Space 附着、`NSVisualEffectView` 材质底座 | 面板内分组 Tab 栏、搜索/筛选工具条、文件网格（`LazyVGrid`）与列表（`List`）、置顶区域（Pinned Items）、空状态与权限提示条 |
| **快速预览宿主** | `PreviewPanelController` 独立 `.nonactivatingPanel` 子面板、`QLPreviewView` 视图封装、`PDFView` / `AVPlayerView` 封装 | 悬停轻量预览浮层卡片、Markdown 富文本渲染视图、`.srt` 字幕时间轴解析视图、`.fcpbundle`/`.app` 包元信息卡片 |
| **拖拽与剪贴板** | `NSView` 包装器 `DragSourceContainerView`（`NSDraggingSource` `beginDraggingSession`）、`NSDraggingDestination` 接收入口、`NSDraggingItem` 堆叠合成、`NSFilePromiseProvider` | 拖拽悬停高亮态视觉指示器、拖入同名冲突确认弹窗 UI |

### 2.2 macOS 系统版本基线与条件适配（`#available`）

1. **最低基线 `macOS 14.0` (Sonoma)**：
   - 原生支持 `@Observable` 宏（`Observation` 框架），大幅减少 SwiftUI 视图树因局部状态变更导致的整表重绘，直接助力万级目录流畅滚动与 `< 0.5%` 空闲 CPU。
   - 原生支持现代 `SMAppService.mainApp` 开机自启注册，淘汰老旧 `LSSharedFileList` / Helper Bundle 繁琐结构。
   - 提供稳定的 `QLThumbnailGenerator.shared` 异步并发接口及完整的 Swift 6 SDK 并发注解。
2. **`macOS 15` (Sequoia) 条件适配**：
   - Sequoia 引入了系统原生边缘窗口平铺（Window Tiling，拖拽普通 App 窗口至屏幕左右/顶部边缘出现半屏/全屏平铺预览框）。
   - 适配策略：在 `TriggerEngine` 的 `.listenOnly` 事件掩码中纳入 `.mouseMoved | .leftMouseDown | .leftMouseDragged | .leftMouseUp`。在 `.leftMouseDown`（及空闲基线）记录 `NSPasteboard(name: .drag).changeCount` 快照，随后在拖拽触发后将 `NSPasteboard(name: .drag)` 的读取（涉及向 `pasteboardd` 的同步 Mach IPC）派发至 `CGEventTap` 回调之外异步核验 `changeCount` 增量与有效拖拽类型，从而在不阻塞 `< 50μs` 回调预算的前提下精准区分「文件拖拽」与「系统窗口标题栏拖拽」，避免触发系统平铺时误呼出「文件夹夹」面板。
3. **`macOS 26` (Tahoe) 条件适配**：
   - 使用 `@available(macOS 26, *)` 为面板容器与分组 Tab 栏接入新一代系统视觉材质与半透明层次（Liquid Glass 风格），同时更新对应系统隐私提示交互文案与深层跳转；在 macOS 14 / 15 上保留基于 `NSVisualEffectView`（`.hudWindow` / `.sidebar`）与 `.regularMaterial` 的优雅回退实现。

### 2.3 三大核心架构不变式（Core Architectural Invariants）

#### 不变式 A：非激活态面板双焦点契约（Dual Focus Contract）

为确保「文件夹夹」在作为高频跨应用工具呼出时，**绝不打断用户当前在 Word、Xcode、Final Cut Pro 或浏览器中的输入心流与系统顶部菜单栏**，主悬浮面板 `SlicePanel`（继承 `NSPanel`）必须严格遵守双焦点状态契约：

1. **被动悬停 / 拖拽模式（Passive Mode — 默认态）**：
   - `styleMask` 包含 `[.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView]`。
   - `becomesKeyOnlyIfNeeded = true`、`isFloatingPanel = true`、`hidesOnDeactivate = false`。
   - `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]`。
   - **绝对禁令**：面板呼出时严禁调用 `NSApp.activate(ignoringOtherApps: true)`；严禁无条件调用 `makeKeyAndOrderFront(_:)`，必须使用 `orderFrontRegardless()` 配合初始焦点锁 `allowKeyFocus = false`（通过重写 `override var canBecomeKey: Bool { allowKeyFocus }` 强制拦截意外的 Key 抢占）。此时前序应用的 `keyWindow`、文本插入光标、IME 候选框及屏幕顶部菜单栏**100% 保持原状**。
2. **显式键入模式（Explicit Keyboard Mode — 按需激活）**：
   - 仅在以下 3 种显式意图下切换至键入态：用户点击搜索框、触发内联重命名、或通过键盘快捷键显式进入面板键盘导航。
   - **首击穿透与 `sendEvent(_:)` 预钩子**：由于默认状态下 `allowKeyFocus == false` 会导致 `canBecomeKey` 返回 `false`，单纯依赖 SwiftUI `TextField` 点击回调时响应链已过晚，无法在首次点击时立即聚焦底层 `NSTextView` Field Editor。因此 `SlicePanel` 必须重写 `sendEvent(_ event: NSEvent)`：在检测到 `.leftMouseDown` 且命中搜索框或内联重命名交互矩形（Hit-Test Rect）时，**先于 `super.sendEvent(event)`** 置 `allowKeyFocus = true` 并调用 `makeKey()`，再将事件交由 `super.sendEvent(event)` 正常派发。
   - 切换序列：置 `panel.allowKeyFocus = true` -> 调用 `panel.makeKey()`（**注意：仍不调用 `NSApp.activate`，系统菜单栏依然归属原前台应用**）-> 将 `firstResponder` 交予目标输入框或键盘导航代理，从而稳定接收 `TextField` 输入、方向键、`Space` 预览与 `Esc` 键。
   - 安全归还序列：在 AppKit 中 `NSWindow.resignKey()` 仅是系统触发的回调通知（严禁业务代码直接调用，否则 WindowServer 仍将键盘焦点滞留于非激活 `NSPanel`）。因此退出键入态必须采用标准 AppKit 归还序列：
     - **`KeyFocused -> VisibleFloating`**（如按 `Esc` 结束搜索或完成重命名但保持面板可见）：先调用 `panel.makeFirstResponder(nil)` 提交/清理未完成的 IME 组合态，置 `panel.allowKeyFocus = false`，随后在同一零动画事务 `NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0; panel.orderOut(nil); panel.orderFrontRegardless() }` 内先脱序再重新前置，强制 WindowServer 将键盘焦点无闪烁地归还给原前台应用。
     - **`KeyFocused -> Hidden`**（面板收起）：调用 `panel.makeFirstResponder(nil)`、置 `panel.allowKeyFocus = false`，并直接执行 `panel.orderOut(nil)`。
   - **设置窗体例外**：仅当用户从菜单栏或面板打开独立的「偏好设置」窗口时，由 `AppCore` 临时切换 `NSApp.setActivationPolicy(.regular)` 并激活应用；设置窗口关闭后立即还原为 `.accessory`。

#### 不变式 B：QuickLook 宿主契约（QuickLook Hosting Contract）

1. **显式禁用 `QLPreviewPanel.shared()`**：
   - 系统共享预览面板 `QLPreviewPanel.shared()` 强依赖传统激活态 App 的 `NSResponder` 响应链（`acceptsPreviewPanelControl:` / `beginPreviewPanelControl:`）。在 `LSUIElement`（`.accessory`）+ `.nonactivatingPanel` 的双焦点架构下，使用 `QLPreviewPanel.shared()` 会频繁导致 First Responder 链路失效、`Space` 键关闭无响应、甚至意外激活「文件夹夹」进程使原前台应用失去焦点。
2. **独立非激活预览子面板架构**：
   - 由 `PreviewPanelController` 独立持有并管理一个子级 `NSPanel`（`PreviewHostPanel`），同样配置 `.nonactivatingPanel` 与 `becomesKeyOnlyIfNeeded = true`；窗口层级设为 `NSWindow.Level(rawValue: max(mainPanel.level.rawValue + 1, NSWindow.Level.floating.rawValue))`，确保即使主面板处于 `Desktop-Attached`（桌面层）固定模式时，预览子面板仍能正确浮于常规应用窗口之上而不被遮挡。
   - 面板呼出方向由 `PanelWindowKit` 根据当前主面板位置与 `NSScreen.visibleFrame` 自动向屏幕内侧展开（避免遮挡当前选中条目或溢出屏幕边缘）。
   - **视图路由契约**：
     - **通用格式通道**：图片、GIF、Pages/Keynote/Numbers、Office 文档及系统受支持格式统一嵌入 AppKit `QLPreviewView(frame: .zero, style: .normal)`（设置 `autostarts = true`，关闭时显式置 `previewItem = nil` 释放底层渲染进程）。
     - **增强交互格式通道**：视频（`AVKit.AVPlayerView` 提供精准进度条拖拽与倍速/静音）、PDF（`PDFKit.PDFView` 支持连续翻页与文本选择）、Markdown（SwiftUI 富文本结构化渲染）、`.srt` 字幕（时间轴解析列表与关键字高亮）、普通文件夹（内部条目统计与前 N 项速览）、Package 包如 `.fcpbundle` / `.app` / `.xcodeproj`（展示包体积、版本/签名元数据与受控只读内容清单，严禁穿透破坏包结构）。
   - 键盘 `Space` / `Esc` / 上下切换由 `SlicePanel` 或局部 `NSEvent.addLocalMonitorForEvents(matching: .keyDown)` 直接路由至 `PreviewPanelController`，无需改变全局激活状态；**关键守卫**：在局部 `keyDown` 监听器中，触发 `Space` 预览前必须显式校验 `!(panel.firstResponder is NSTextView) && !isInlineRenaming`，保证搜索框输入多词拼音（如 `zhuan chang`）或重命名输入空格时不会被误截获。

#### 不变式 C：拖拽与文件安全契约（Drag & Safety Contract）

1. **严禁使用 SwiftUI `.onDrag`（`NSItemProvider`）进行文件拖出**：
   - SwiftUI 原生 `.onDrag` 底层基于延迟加载的 `NSItemProvider`，存在三大致命缺陷：（1）无法在单次拖拽会话中原生合成多文件堆叠 `NSDraggingItem` 预览；（2）拖拽启动时未同步写入实体 `public.file-url`，导致 Electron/Chromium 应用、Microsoft Word、Figma 及部分音视频 DAW 无法识别拖入对象或直接拒收；（3）难以精细控制 `NSDraggingSource` 的移动/复制掩码（`draggingSession(_:sourceOperationMaskFor:)`）。
2. **强制 AppKit `NSDraggingSource` 会话管线**：
   - 列表与网格单元内部通过 `NSViewRepresentable` 挂载轻量透明或事件穿透型 AppKit `DragSourceContainerView`，检测鼠标左键按住位移超过 `3pt` 阈值后，由 AppKit 直接调用 `beginDraggingSession(with: draggingItems, event: mouseDownEvent, source: self)`。
   - **Pasteboard UTI 写入优先级**：
     1. **第一优先级（本地已存在实体文件/文件夹）**：同步写入标准 `NSURL`（即 `NSPasteboard.PasteboardType.fileURL` / UTI `public.file-url`），并在必要时由 AppKit 自动兼容桥接老旧应用的 `NSFilenamesPboardType`。确保 Finder、Word、Keynote、Final Cut Pro、Mail、Slack、Chrome 等 100% 识别。
     2. **第二优先级（受控延迟实体化场景）**：**仅针对**未下载到本地的 iCloud 占位文件（`.icloud` / `URLUbiquitousItemDownloadingStatus.notDownloaded`）或 Phase 3 导出变换流（如临时压缩/转码后拖出），使用 `NSFilePromiseProvider`（实现 `NSFilePromiseProviderDelegate` 在用户松手落点后异步下载或写出至目标临时目录）。
3. **跨卷判定、同名冲突与删除安全**：
   - **同卷 vs 跨卷判定**：外部文件拖入面板内某文件夹时，通过 `try url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier` 比对源文件与目标文件夹的卷标（`NSCopying & NSSecureCoding`）：
     - 同卷默认执行 **移动（Move）**，跨卷默认执行 **复制（Copy）**。
     - 修饰键覆盖：`Option` 强制复制、`Command` 强制移动，并在 `draggingEntered` / `draggingUpdated` 实时返回对应 `NSDragOperation` 改变系统光标角标。
   - **同名冲突安全**：目标路径已存在同名条目时，**严禁静默覆盖或直接 `unlink`**。必须按用户预设策略执行：
     - `keepBoth`：自动生成不冲突副本名（如 `文件名 (2).扩展名`）；
     - `trashAndReplace`：先调用 `FileManager.default.trashItem` 将旧文件安全移入废纸篓，再移入/写入新文件；
     - `skip`：跳过冲突文件并在状态栏提示；
     - `ask`（默认安全态）：弹出非阻塞内联冲突解决卡片供单次或批量应用。
   - **统一废纸篓删除**：所有右键「删除」操作统一调用 `FileManager.default.trashItem(at: url, resultingItemURL: nil)`，确保用户随时可从系统废纸篓还原误删文件。

---

## 3. 核心能力 -> macOS 原生框架与 API 映射表及坐标/剪贴板细则

### 3.1 核心能力与原生 API 映射总表

| 核心能力域 | 细分子能力 | 核心原生框架与 API 选型 | 所需 TCC 权限与降级契约 |
| :--- | :--- | :--- | :--- |
| **边缘悬停触发** | 屏幕边缘/角落鼠标驻留与轻扫检测 | `CoreGraphics`: `CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: CGEventMask(1 << CGEventType.mouseMoved.rawValue) \| ..., ...)` | **Input Monitoring**（`CGPreflightListenEventAccess`）；拒权后停用并回退至快捷键+菜单栏 |
| **拖拽文件至边缘唤醒** | `DragToEdgeWake`（拖动外部文件碰触屏幕边缘唤醒面板） | `CoreGraphics`: `CGEvent.tapCreate(..., options: .listenOnly, eventsOfInterest: .mouseMoved \| .leftMouseDown \| .leftMouseDragged \| .leftMouseUp)` + 回调外异步核验 `NSPasteboard(name: .drag).changeCount` | **Input Monitoring**（`CGPreflightListenEventAccess`）；拒权后提示使用快捷键呼出后再拖入 |
| **全局快捷键** | 如 `⌥Space` 呼出/隐藏、Quick Jump 快捷键 | `Carbon.HIToolbox`: `RegisterEventHotKey` / `InstallEventHandler` | **零 TCC 权限**；始终作为全功能兜底可用入口 |
| **事件拦截型触发** | 鼠标中键拦截、双击修饰键触发 Quick Jump（需吞掉原始事件） | `CoreGraphics`: `CGEvent.tapCreate(..., options: .defaultTap, ...)` | **Accessibility**（`AXIsProcessTrustedWithOptions`）；拒权后降级为普通快捷键呼出 Quick Jump |
| **多屏拓扑与刘海避让** | 外侧物理边缘过滤、混合 DPI、Notch 安全区、平铺避让 | `AppKit`: `NSScreen.screens`、`frame`、`visibleFrame`、`auxiliaryTopLeftArea`、`auxiliaryTopRightArea`、`backingScaleFactor` | **零 TCC 权限** |
| **非激活态悬浮窗** | 滑出抽屉、自由悬浮、Pin to Desktop、全屏覆盖 | `AppKit`: `NSPanel`（`.nonactivatingPanel`）、`NSVisualEffectView`、`NSWindow.CollectionBehavior`；`macOS 26+` `#available` 材质 | **零 TCC 权限** |
| **前景应用感知切换** | 根据当前前台 App 自动切换文件夹分组 Tab | `AppKit`: `NSWorkspace.shared.frontmostApplication`、`NSWorkspace.didActivateApplicationNotification` | **零 TCC 权限** |
| **菜单栏与开机自启** | 常驻图标与登录时自动启动 | `AppKit`: `NSStatusBar.system.statusItem`；`ServiceManagement`: `SMAppService.mainApp.register()` / `.unregister()` | **零 TCC 权限** |
| **目录索引与文件监听** | 万级文件枚举、增量变更监控与防抖 | `Foundation`: `FileManager.default.enumerator(at:includingPropertiesForKeys:options:)`；`CoreServices`: `FSEventStreamCreate`；`Dispatch`: `DispatchSource.makeFileSystemObjectSource` | **Files & Folders**（由 `NSOpenPanel` + Security-Scoped Bookmarks 按需触发；不强制 Full Disk Access） |
| **缩略图与快速预览** | 图标缩略图、独立非激活子面板、视频/PDF 预览 | `QuickLookThumbnailing`: `QLThumbnailGenerator.shared.generateRepresentations`；`QuickLookUI`: `QLPreviewView`；`AVKit`: `AVPlayerView`；`PDFKit`: `PDFView` | **零 TCC 权限** |
| **原生双向拖拽与安全删除** | 拖出第三方 App、延迟 Promise 导出、跨卷判定、废纸篓 | `AppKit`: `NSDraggingSource`、`NSDraggingDestination`、`NSDraggingItem`、`NSFilePromiseProvider`、`NSPasteboard`；`Foundation`: `URL.volumeIdentifierKey`、`FileManager.default.trashItem` | **零 TCC 权限** |

### 3.2 多显示器 Quartz <-> AppKit 坐标系转换契约

macOS 底层图形与窗口子系统存在两套相反的 Y 轴全局坐标系，是边缘热区判定与悬浮窗定位最容易产生偏移 Bug 的根源：

1. **Quartz 全局显示坐标系（`CGEvent.location`、`CGDisplayBounds`）**：
   - 原点 `(0, 0)` 位于**主显示器（Primary Display）的左上角**；`+X` 向右，`+Y` **向下**。
2. **AppKit 全局屏幕坐标系（`NSScreen.frame`、`NSWindow.frame`、`NSEvent.mouseLocation`）**：
   - 原点 `(0, 0)` 位于**主显示器（`NSScreen.screens.first`，注意不可误用代表当前焦点屏的 `NSScreen.main`）的左下角**；`+X` 向右，`+Y` **向上**。

令主显示器总高度由安全保护获取：
`guard let primaryScreen = NSScreen.screens.first else { return nil }`（或直接回退至 `CGDisplayBounds(CGMainDisplayID()).height`，严禁使用 `NSScreen.screens.first!` 强解包以防合盖或显示唤醒瞬间崩溃），记为 $H_{\text{primary}} = \text{primaryScreen.frame.height}$，则任意全局点与矩形的精确无损换算公式如下：

- **Quartz 点 $(x_q, y_q)$ 转换为 AppKit 点 $(x_a, y_a)$**：
  $$x_a = x_q$$
  $$y_a = H_{\text{primary}} - y_q$$

- **AppKit 点 $(x_a, y_a)$ 转换为 Quartz 点 $(x_q, y_q)$**：
  $$x_q = x_a$$
  $$y_q = H_{\text{primary}} - y_a$$

- **Quartz 矩形 $(x_q, y_q, w, h)$ 转换为 AppKit `NSRect`**：
  $$\text{origin}_x = x_q, \quad \text{origin}_y = H_{\text{primary}} - (y_q + h), \quad \text{size} = (w, h)$$

**顶部边缘闭区间精度陷阱与多屏几何过滤规则**：
- **顶部边缘（$y_q = 0$）闭区间命中判定**：由于 Cocoa/CoreGraphics 的 `NSPointInRect` / `CGRect.contains` 采用半开区间 $[minY, maxY)$，当鼠标紧贴主屏物理顶边（$y_q = 0.0$）时，换算后 $y_a = H_{\text{primary}} = \text{frame.maxY}$，直接调用 `screen.frame.contains(appKitPoint)` 会错误返回 `false`。因此，**所有屏幕归属与边缘热区命中判定必须直接在 Quartz 闭区间边界（含边缘触发带厚度 $\delta$，如 $y_q \in [y_{\min}, y_{\min} + \delta]$）内完成**，仅在最终放置 `NSPanel` 窗口矩形时转换为 AppKit 坐标。
- **外侧物理边缘计算**：在启用「仅外侧边缘触发」时，`TriggerEngine` 对每个 `NSScreen` 的四条边生成候选线段；若某条边与任意其他 `NSScreen` 的对应边在正交轴上的投影存在交集且垂直间距 $\le 2\text{pt}$（共享跨屏接缝），则剔除该重叠子线段，仅保留真正暴露于桌面边界的外侧区间，彻底消除跨屏移动鼠标时的误唤醒。
- **刘海（Notch）与系统热角避让**：当屏幕顶部存在刘海（`screen.auxiliaryTopLeftArea != nil`）时，顶部边缘热区自动排除中间硬件摄像头区域与顶部菜单栏激活带（优先取左右辅助安全区间或偏移安全阈值）；对于四角 `16pt × 16pt`（`cornerBlindZonePt = 16`）默认保留给 macOS 系统触发角（Hot Corners）避让，可通过设置显式覆盖。

### 3.3 Pasteboard UTI 优先级与跨卷/废纸篓伪代码约定

```swift
// DragDropKit 核心剪贴板与落点判定契约伪代码
func preparePasteboardItems(
    for items: [(node: FileNode, cellRect: NSRect, thumbnail: NSImage)]
) -> [NSDraggingItem] {
    items.map { entry in
        let draggingItem: NSDraggingItem
        if entry.node.isLocalMaterialized {
            // 优先级 1：直接将 NSURL 作为 pasteboardWriter 传入，
            // 由 AppKit 自动写入 public.file-url 并桥接传统应用的 NSFilenamesPboardType
            draggingItem = NSDraggingItem(pasteboardWriter: entry.node.url as NSURL)
        } else {
            // 优先级 2：仅对 iCloud 未下载占位文件或 Phase 3 导出流启用 NSFilePromiseProvider
            let provider = SliceFilePromiseProvider(
                fileType: entry.node.contentType.identifier,
                delegate: promiseDelegate,
                sourceNode: entry.node
            )
            draggingItem = NSDraggingItem(pasteboardWriter: provider)
        }
        // 强制绑定拖拽起始边界与预览缩略图（多选时在源视图层合成为堆叠与计数角标图）
        draggingItem.setDraggingFrame(entry.cellRect, contents: entry.thumbnail)
        return draggingItem
    }
}

func resolveDropOperation(
    sourceURLs: [URL],
    destinationFolder: URL,
    modifierFlags: NSEvent.ModifierFlags
) -> NSDragOperation {
    if modifierFlags.contains(.option) { return .copy }
    if modifierFlags.contains(.command) { return .move }
    let destVol = try? destinationFolder.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
    let allSameVolume = sourceURLs.allSatisfy { url in
        let srcVol = try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        return srcVol != nil && destVol != nil && srcVol == destVol
    }
    return allSameVolume ? .move : .copy
}
```

---

## 4. Xcode 工程布局、Build Settings、9 大模块架构与原子 JSON Schema

### 4.1 Xcode Project + 本地 Swift Package 目录结构

工程采用轻量化 `FolderSlice.xcodeproj` 外壳搭配本地 `Packages/FolderSliceCore` Swift Package 的模块化组织方式，所有核心业务逻辑、单元测试与并发边界均收敛于 SPM 中，加速增量编译与无 UI 测试运行：

```text
FolderSlice/
├── FolderSlice.xcodeproj
├── FolderSlice/                          # 主 App Target (极薄启动壳与资源集合)
│   ├── FolderSliceApp.swift              # @main 入口、NSApplicationDelegateAdaptor & AppUpdateController (Sparkle 2)
│   ├── Info.plist                        # LSUIElement=YES, TCC 用途说明, Sparkle 2 配置
│   ├── FolderSlice.entitlements          # Hardened Runtime 最小权限声明
│   ├── Assets.xcassets
│   └── Resources/                        # Localizable.xcstrings 多语言资源
├── FolderSliceUITests/                   # XCUITest 端到端 UI 自动化测试 Target
└── Packages/
    └── FolderSliceCore/
        ├── Package.swift                 # 定义 9 个 Library Targets + 9 个 Test Targets（保持无 Sparkle 外部二进制依赖）
        ├── Sources/
        │   ├── AppCore/
        │   ├── TriggerEngine/
        │   ├── PanelWindowKit/
        │   ├── FileIndexEngine/
        │   ├── PreviewEngine/
        │   ├── DragDropKit/
        │   ├── SystemPermissionsKit/
        │   ├── StorageSettingsKit/
        │   └── CreatorToolsKit/
        └── Tests/
            ├── AppCoreTests/
            ├── TriggerEngineTests/
            ├── PanelWindowKitTests/
            ├── FileIndexEngineTests/
            ├── PreviewEngineTests/
            ├── DragDropKitTests/
            ├── SystemPermissionsKitTests/
            ├── StorageSettingsKitTests/
            └── CreatorToolsKitTests/
```

### 4.2 锁定 Build Settings 与单实例守护

#### 核心 Build Settings 基准

```xcconfig
// Release & Debug 共享锁定构建配置
PRODUCT_BUNDLE_IDENTIFIER = com.folderslice.app
MACOSX_DEPLOYMENT_TARGET = 14.0
SWIFT_VERSION = 6.0
SWIFT_STRICT_CONCURRENCY = complete
ENABLE_HARDENED_RUNTIME = YES
DEAD_CODE_STRIPPING = YES
SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited)
// Release 分发轨道签名配置
CODE_SIGN_STYLE = Manual
CODE_SIGN_IDENTITY = Developer ID Application
OTHER_CODE_SIGN_FLAGS = --timestamp --options=runtime
```

#### 单实例启动守护（Single-Instance Launch Guard）

在 `AppCore` 的 `AppDelegate.applicationWillFinishLaunching(_:)` 最早期执行（早于初始化 `CGEventTap`、`FSEvents` 或加载 `config.v1.json` 写锁）：
1. 查询 `NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier!)`。
2. 过滤掉 `app.processIdentifier == NSRunningApplication.current.processIdentifier`。
3. 若存在存活的已有实例：通过 `DistributedNotificationCenter.default()` 发送带专属签名标识的唤醒指令（`com.folderslice.app.wakeExistingInstance`），提示已有实例弹出面板并闪烁一次状态栏图标，随后当前新进程立即调用 `NSApp.terminate(nil)` 干净退出，杜绝双 `CGEventTap` 冲突与 `config.v1.json` 竞态写坏。

### 4.3 模块依赖有向无环图（Module DAG）

系统严格遵守分层单向依赖，**禁止同层互调或反向依赖**（事件向上通过 `AsyncStream` 或 `@MainActor` 委托由 `AppCore` 统一调度）：
- **共享持久化值类型零环约束**：`StorageSettingsKit` 仅依赖 `Foundation`，并将跨模块共用的纯值枚举/配置结构体（`ScreenEdge`、`PanelDockMode`、`PanelViewMode`、`ConflictResolutionPolicy`、`TriggerConfig` 等）收敛于 `StorageSettingsKit` 中定义，供 `TriggerEngine`、`PanelWindowKit`、`DragDropKit` 与 `AppCore` 单向引用，彻底消除 SPM 循环依赖。
- **Sparkle 2 更新解耦契约**：`AppCore` 定义 `AppUpdateCoordinating` 协议，由链接 `Sparkle 2` SPM 依赖的宿主 `FolderSlice App Target`（`AppUpdateController`）实现并注入 `AppCore`，保持 `FolderSliceCore` 无环且脱离外部更新框架二进制以便快速单元测试。

```mermaid
graph TD
    AppTarget["FolderSlice App Target (含 AppUpdateController)"] --> AppCore
    AppTarget --> Sparkle["Sparkle 2 (SPM)"]

    AppCore --> TriggerEngine
    AppCore --> PanelWindowKit
    AppCore --> FileIndexEngine
    AppCore --> PreviewEngine
    AppCore --> DragDropKit
    AppCore --> SystemPermissionsKit
    AppCore --> StorageSettingsKit
    AppCore --> CreatorToolsKit

    PanelWindowKit --> FileIndexEngine
    PanelWindowKit --> PreviewEngine
    PanelWindowKit --> DragDropKit
    PanelWindowKit --> SystemPermissionsKit
    PanelWindowKit --> StorageSettingsKit

    PreviewEngine --> FileIndexEngine
    PreviewEngine --> StorageSettingsKit

    DragDropKit --> FileIndexEngine
    DragDropKit --> StorageSettingsKit

    TriggerEngine --> SystemPermissionsKit
    TriggerEngine --> StorageSettingsKit

    FileIndexEngine --> SystemPermissionsKit
    FileIndexEngine --> StorageSettingsKit

    CreatorToolsKit --> StorageSettingsKit
```

### 4.4 九大工程模块详细契约（Protocol / DTO / State / Error）

#### 1. `AppCore`
- **职责边界**：托管 `LSUIElement` 生命周期、单实例守护、全模块依赖注入容器、全局协调状态机（`Hidden` / `Visible` / `KeyFocused` / `Pinned`）、`NSWorkspace` 前景应用感知（`Bundle ID` 自动切换分组）、通过 `AppUpdateCoordinating` 桥接宿主注入的 Sparkle 2 更新控制器以及开机自启开关（`SMAppService.mainApp`）。不直接编写低级 `CGEvent` 解析或文件枚举逻辑。
- **核心接口与模型**：
```swift
public enum AppLifecycleState: Sendable, Equatable {
    case launching
    case runningIdle
    case panelVisible(triggerSource: TriggerSource)
    case settingsPresented
    case shuttingDown
}

public enum GroupSwitchReason: Sendable, Equatable {
    case userManualSelect
    case appContextAutoSwitch(bundleID: String)
    case quickJumpSelect
}

public protocol AppUpdateCoordinating: Sendable {
    @MainActor var canCheckForUpdates: Bool { get }
    @MainActor func checkForUpdates()
}

public enum AppCoreError: Error, Sendable {
    case duplicateInstanceTerminated
    case loginItemRegistrationFailed(String)
    case storageBootstrapFailed(StorageError)
}

@MainActor
public protocol AppCoordinating: AnyObject {
    var lifecycleState: AppLifecycleState { get }
    var activeGroupID: UUID? { get }
    func bootstrap() async throws
    func handleTrigger(_ event: TriggerEvent) async
    func switchActiveGroup(to groupID: UUID, reason: GroupSwitchReason) async
    func setLaunchAtLogin(_ enabled: Bool) throws
}
```
- **内部状态**：当前生命周期状态、当前激活分组 ID、活跃前景应用 `BundleID`、各子引擎引用及运行期任务取消句柄。

#### 2. `TriggerEngine`
- **职责边界**：管理 `CGEventTap`（`.listenOnly` 监听 `.mouseMoved | .leftMouseDown | .leftMouseDragged | .leftMouseUp`；`.defaultTap` 仅在启用中键/双击修饰键拦截时启用）、Carbon `RegisterEventHotKey`、边缘滞后状态机（默认 150ms 驻留与 350ms 离开自动收起计时）、`DragToEdgeWake` 触发、多屏外侧物理边缘几何过滤、刘海与 macOS 15 Window Tiling 避让（回调外异步核验 `NSPasteboard(name: .drag).changeCount`）、全屏免打扰规则匹配。不持有任何 UI 窗体引用，共用 `StorageSettingsKit.ScreenEdge` 与 `TriggerConfig`。
- **核心接口与模型**：
```swift
public enum TriggerSource: String, Sendable, Codable {
    case edgeHover
    case edgeFlick
    case dragToEdgeWake
    case globalHotKey
    case quickJumpRadial
    case statusBarClick
}

public struct TriggerEvent: Sendable, Equatable {
    public let source: TriggerSource
    public let edge: ScreenEdge?
    public let screenDisplayID: CGDirectDisplayID
    public let appKitCursorPoint: CGPoint
    public let timestamp: ContinuousClock.Instant
}

public enum TriggerEngineError: Error, Sendable {
    case inputMonitoringDenied
    case accessibilityDenied
    case eventTapCreationFailed
    case hotKeyRegistrationFailed(OSStatus)
}

@MainActor
public protocol TriggerEngineProtocol: AnyObject {
    var events: AsyncStream<TriggerEvent> { get }
    func applyConfig(_ config: TriggerConfig) async
    func startListening() async -> Result<Void, TriggerEngineError>
    func stopListening()
    func updateSuppressionContext(frontmostBundleID: String?, isFullScreenActive: Bool)
}
```
- **内部状态**：`CFMachPort` / `CFRunLoopSource` 句柄、外侧有效边缘缓存表（屏幕参数变更时重算）、驻留定时器、事件 Tap 超时恢复计数器。

#### 3. `PanelWindowKit`
- **职责边界**：托管 `SlicePanel`（`NSPanel` 双焦点控制器）、四边停靠/自由悬浮/Multi-slot 停靠/Pin to Desktop 固定模式（消费 `StorageSettingsKit.PanelDockMode` 与 `PanelViewMode`）、Spaces/全屏行为、`NSVisualEffectView`（及 macOS 26+ 条件材质）容器、`NSHostingView` 桥接与 Quick Jump 径向菜单窗口呈现、主面板视图状态渲染与 `VoiceOver` 无障碍标签组织。
- **核心接口与模型**：
```swift
public enum PanelFocusMode: Sendable, Equatable {
    case passiveNonActivating
    case explicitKeySearch
    case explicitKeyRename(itemID: UUID)
    case explicitKeyNavigation
}

public enum PanelWindowError: Error, Sendable {
    case targetScreenUnavailable
    case invalidWindowGeometry
}

@MainActor
public protocol PanelWindowControlling: AnyObject {
    var isVisible: Bool { get }
    var focusMode: PanelFocusMode { get }
    func showPanel(near event: TriggerEvent, mode: PanelDockMode)
    func hidePanel(animated: Bool)
    func transitionFocus(to mode: PanelFocusMode)
    func togglePinToDesktop()
}
```
- **内部状态**：主 `SlicePanel` 实例、Quick Jump 径向 `NSPanel` 实例、`allowKeyFocus` 状态锁、指针悬停于面板内的追踪区域（`NSTrackingArea`）状态。

#### 4. `FileIndexEngine`
- **职责边界**：以 Swift `actor` 隔离执行异步目录枚举（`FileManager.enumerator`）、文件元信息批预取（大小、修改时间、Finder 颜色标签、UTI、`isPackage`、`ubiquitousItemDownloadingStatus`）、`FSEvents` + `DispatchSource` 混合监听与防抖合并、内存索引与模糊/拼音搜索、高级筛选排序，以及外置卷/SMB 断开容错。
- **核心接口与模型**：
```swift
public struct FileNode: Identifiable, Sendable, Hashable {
    public let id: String               // 规范化路径或 inode+volume 标识
    public let url: URL
    public let name: String
    public let isDirectory: Bool
    public let isPackage: Bool          // .fcpbundle / .app / .xcodeproj 等不可误展开
    public let isSymlinkOrAlias: Bool
    public let isBrokenLink: Bool
    public let isICloudDataless: Bool
    public let contentTypeIdentifier: String
    public let fileSize: Int64
    public let modifiedAt: Date
    public let createdAt: Date
    public let finderTagColors: [Int]
}

public struct FileQueryFilter: Sendable, Equatable {
    public var searchText: String
    public var sortField: SortField
    public var sortAscending: Bool
    public var contentCategories: Set<FileCategory>
    public var finderTagFilter: Int?
    public var showHiddenFiles: Bool
}

public enum FileIndexError: Error, Sendable {
    case directoryUnreachable(URL)
    case volumeDisconnected(String)
    case permissionDenied(URL)
    case cancelledByNewerGeneration
}

public protocol FileIndexing: Sendable {
    var changesStream: AsyncStream<IndexDeltaEvent> { get }
    func loadDirectory(_ rootURL: URL, generation: UInt64) async throws -> [FileNode]
    func query(in rootURL: URL, filter: FileQueryFilter, generation: UInt64) async throws -> [FileNode]
    func startWatching(urls: [URL]) async
    func stopWatching(urls: [URL]) async
}
```
- **内部状态**：内存目录快照字典 `[URL: CachedDirectoryIndex]`、当前活跃 `generationToken`、防抖队列与 `FSEventStreamRef` 映射表。

#### 5. `PreviewEngine`
- **职责边界**：以 Swift `actor` 管理 `QLThumbnailGenerator` 缩略图调度（高优先级可视区队列 + 内存 `NSCache` + 磁盘 LRU `~/Library/Caches/com.folderslice.app/thumbnails/`）、悬停轻量预览状态协调（250ms 防抖），以及托管于 `PreviewPanelController` 的独立非激活子面板（严禁 `QLPreviewPanel.shared()`），按 UTI 路由 `QLPreviewView`、`AVPlayerView`、`PDFView`、Markdown/`.srt`/Package 视图。
- **核心接口与模型**：
```swift
public enum PreviewRendererKind: Sendable, Equatable {
    case quickLookNative
    case videoAudioPlayer
    case pdfDocument
    case markdownRichText
    case srtSubtitleTimeline
    case folderSummary
    case packageBundleInspector
    case iCloudPlaceholderNotice
}

public struct PreviewRequest: Sendable, Equatable {
    public let node: FileNode
    public let triggerMode: PreviewTriggerMode // .hoverDebounced | .spaceBarPinned
    public let anchorRectInScreen: CGRect
    public let generation: UInt64
}

public enum PreviewEngineError: Error, Sendable {
    case thumbnailGenerationFailed(URL)
    case unsupportedOrCorruptFile(URL)
    case iCloudFileNotDownloaded(URL)
}

public protocol PreviewProviding: Sendable {
    func requestThumbnail(for node: FileNode, targetSize: CGSize, scale: CGFloat) async -> CGImage?
    func resolveRendererKind(for node: FileNode) -> PreviewRendererKind
    func evictThumbnailCache(olderThan days: Int?) async
}
```
- **内部状态**：缩略图在途请求去重表（防止同一文件重复触发 `QLThumbnailGenerator`）、内存纹理缓存上限计数器、当前预览子面板状态及活跃解码句柄。

#### 6. `DragDropKit`
- **职责边界**：提供 `DragSourceContainerView`（AppKit `NSDraggingSource` + `beginDraggingSession`）、多选拖拽图像合成、`NSURL`（`public.file-url`）优先写入与按需 `NSFilePromiseProvider`、外部拖入 `NSDraggingDestination` 处理、`URL.volumeIdentifierKey` 同卷移动/跨卷复制判定、悬停弹簧加载文件夹（Spring-loaded，默认 `600ms`）展开计时、同名冲突安全处理（消费 `StorageSettingsKit.ConflictResolutionPolicy`）与 `FileManager.trashItem` 安全删除。
- **核心接口与模型**：
```swift
public enum DropFileAction: String, Sendable, Codable, Equatable {
    case move
    case copy
}

public struct DropOperationPlan: Sendable {
    public let sourceURLs: [URL]
    public let destinationFolder: URL
    public let isCrossVolume: Bool
    public let resolvedAction: DropFileAction
    public let conflictingNames: [String]
}

public enum DragDropError: Error, Sendable {
    case destinationNotWritable(URL)
    case crossVolumeMoveDisallowed
    case trashOperationFailed(URL, String)
    case promiseMaterializationFailed(URL, String)
    case userCancelled
}

@MainActor
public protocol DragDropCoordinating: AnyObject {
    func beginDrag(nodes: [FileNode], from view: NSView, event: NSEvent)
    func evaluateDrop(urls: [URL], into folder: URL, modifiers: NSEvent.ModifierFlags) -> DropOperationPlan
    func commitDrop(plan: DropOperationPlan, policy: ConflictResolutionPolicy) async throws -> [URL]
    func moveToTrash(urls: [URL]) async throws
}
```
- **内部状态**：当前活跃 `NSDraggingSession` 引用、弹簧加载悬停计时器（默认 600ms 展开子目录）、Promise 异步写入追踪表。

#### 7. `SystemPermissionsKit`
- **职责边界**：探测并监听所有 TCC 权限状态（`CGPreflightListenEventAccess`、`AXIsProcessTrustedWithOptions`、Files & Folders 访问可用性、可选 Automation 状态）、创建/解析/自动刷新 Security-Scoped Bookmarks、生成系统设置深层链接（Deep Link），向 `AppCore` 广播运行期撤权事件以触发优雅降级。
- **核心接口与模型**：
```swift
public enum TCCPermissionKind: String, Sendable, CaseIterable {
    case inputMonitoring
    case accessibility
    case automationFinder
}

public enum PermissionAuthorizationStatus: String, Sendable {
    case granted
    case denied
    case notDetermined
    case revokedAtRuntime
}

public enum PermissionError: Error, Sendable {
    case bookmarkCreationFailed(URL)
    case bookmarkResolutionFailed(UUID)
    case bookmarkStaleRequiresRelink(UUID)
    case securityScopeAccessDenied(URL)
}

public protocol SystemPermissionsManaging: Sendable {
    func status(for permission: TCCPermissionKind) async -> PermissionAuthorizationStatus
    func requestPermission(_ permission: TCCPermissionKind) async -> PermissionAuthorizationStatus
    func createBookmark(for url: URL) throws -> Data
    func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool)
    func openSystemSettingsPane(for permission: TCCPermissionKind) async
    var permissionChanges: AsyncStream<(TCCPermissionKind, PermissionAuthorizationStatus)> { get }
}
```
- **内部状态**：周期性轻量探针任务（仅在面板唤醒或应用激活时校验，避免空闲轮询耗电）、活跃的 Security-Scoped 资源计数表（配对 `startAccessingSecurityScopedResource` / `stopAccessingSecurityScopedResource`）。

#### 8. `StorageSettingsKit`
- **职责边界**：**唯一锁定持久化引擎**，负责全部业务配置的**版本化原子 JSON 读写**与轻量 UI 偏好的 `UserDefaults` 管理、目录迁移备份与回滚保护。不存储动态文件列表或搜索倒排索引（该部分驻留 `FileIndexEngine` 内存）。
- **核心接口与模型**：
```swift
public enum StorageError: Error, Sendable {
    case encodingFailed(String)
    case decodingCorrupted(backupRestored: Bool, details: String)
    case unsupportedFutureSchema(found: Int, supported: Int)
    case atomicWriteFailed(String)
}

public protocol StorageManaging: Sendable {
    func loadSnapshot() async throws -> AppStorageSnapshot
    func saveSnapshot(_ snapshot: AppStorageSnapshot) async throws
    func listBackups() async -> [URL]
    func restoreBackup(from url: URL) async throws -> AppStorageSnapshot
    func clearThumbnailDiskCache() async throws
}
```
- **内部状态**：串行文件写入锁（确保原子重命名替换不并发踩踏）、内存最新已提交快照缓存、防抖保存计时器（高频 UI 微调合并后 300ms 原子落盘）。

#### 9. `CreatorToolsKit`（Phase 3 / Post-MVP 可选模块）
- **职责边界**：严格本地离线运行的创作者批处理工具集，包含图片压缩与格式转换（`ImageIO` / `CoreImage`）、本地图像文字 OCR（`Vision` `VNRecognizeTextRequest`）、音视频元数据查看与快捷转码（`AVFoundation` `AVAssetExportSession`）。仅在用户显式点击右键工具菜单或触发导出时按需加载，平时零内存与 CPU 占用。
- **核心接口与模型**：
```swift
public enum CreatorToolTask: Sendable {
    case compressImages(urls: [URL], format: ExportImageFormat, quality: Double)
    case recognizeTextOCR(imageURL: URL, languages: [String])
    case transcodeMedia(url: URL, preset: MediaExportPreset)
}

public struct CreatorToolResult: Sendable {
    public let producedURLs: [URL]
    public let extractedText: String?
    public let durationMilliseconds: Int
}

public enum CreatorToolError: Error, Sendable {
    case unsupportedInputFormat(URL)
    case exportSessionFailed(String)
    case ocrRecognitionEmpty
}

public protocol CreatorToolsExecuting: Sendable {
    func execute(_ task: CreatorToolTask, progress: @Sendable (Double) -> Void) async throws -> CreatorToolResult
}
```
- **内部状态**：活跃批处理 `Task` 队列与可取消导出会话句柄。

---

### 4.5 `StorageSettingsKit` 持久化引擎选型与原子 JSON Schema 规范

#### 持久化技术锁定与淘汰论证
- **锁定方案**：**版本化原子 JSON（`Codable` + `Data.write(options: .atomic)`）+ `UserDefaults`**。
- **淘汰 SwiftData**：在 `macOS 14.0` + `Swift 6` 严格并发模式下，`SwiftData` 的 `ModelContext` 与 `@Model` 宏在跨后台 `actor` 与 `@MainActor` 传递时存在诸多并发检查摩擦，且对于百条以内的分组、书签、置顶与规则数据，引入 CoreData SQLite 栈与轻量迁移上下文属于过度设计。
- **淘汰 SQLite / GRDB**：本应用的核心「海量数据」（万级目录文件节点）天然由文件系统与 `FSEvents` 主导，动态驻留于 `FileIndexEngine` 内存快照中，绝不需要持久化进数据库造成真假源（Source of Truth）分裂；配置数据体积通常小于 `100KB`，原子 JSON 可读性强、天然支持备份回滚且零外部 C 库锁竞争风险。

#### 磁盘路径规范
- **主配置快照**：`~/Library/Application Support/com.folderslice.app/config.v1.json`
- **迁移与防损备份目录**：`~/Library/Application Support/com.folderslice.app/backups/`（命名格式 `config.v{N}.{yyyyMMdd-HHmmss}.bak.json`，保留最近 5 份有效快照）
- **缩略图磁盘缓存目录**：`~/Library/Caches/com.folderslice.app/thumbnails/`（按容量上限与 LRU 策略自动裁剪，支持设置内一键清空）
- **轻量 UI 偏好（`UserDefaults.standard`）**：存储上次选中分组 ID、视图模式（Grid/List）、缩略图尺寸档位、排序字段及 Onboarding 完成标记等高频非关键状态。

#### 锁定 Swift 6 `Sendable` JSON 数据模型（全部定义于 `StorageSettingsKit`，仅依赖 `Foundation`）

```swift
public enum ScreenEdge: String, Codable, Sendable, Hashable, CaseIterable {
    case left, right, top, bottom
}

public enum PanelViewMode: String, Codable, Sendable, Equatable {
    case grid
    case list
}

// 含关联值的枚举禁止声明 RawValue (`: String`)，由 Swift 编译器自动合成 Codable
public enum PanelDockMode: Codable, Sendable, Equatable {
    case edgeDrawer(ScreenEdge)
    case freeFloating
    case multiSlot(ScreenEdge)
    case pinnedToDesktop
}

public enum ConflictResolutionPolicy: String, Codable, Sendable, Equatable {
    case ask
    case keepBoth
    case trashAndReplace
    case skip
}

public struct AppStorageSnapshot: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var updatedAt: Date
    public var groups: [FolderGroup]
    public var appContextRules: [AppContextRule]
    public var triggerConfig: TriggerConfig
    public var conflictPolicy: ConflictResolutionPolicy
}

public struct FolderGroup: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var symbolName: String
    public var sortOrder: Int
    public var sources: [FolderSource]
    public var pinnedItems: [PinnedItem]
    public var preferredViewMode: PanelViewMode
    public var preferredDockMode: PanelDockMode?
}

public struct FolderSource: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var displayName: String
    public var bookmark: BookmarkRecord
    public var isDefaultExpanded: Bool
    public var excludedPatterns: [String]
}

public struct BookmarkRecord: Codable, Sendable, Equatable {
    public let bookmarkID: UUID
    public var bookmarkData: Data
    public var lastKnownPath: String      // 仅用于失效后展示可读提示，实际解析以 bookmarkData 为准
    public var volumeUUID: String?
    public var lastVerifiedAt: Date
    public var isStale: Bool
}

public struct PinnedItem: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var groupID: UUID
    public var bookmark: BookmarkRecord
    public var customLabel: String?
    public var sortOrder: Int
    public var pinnedAt: Date
}

public struct AppContextRule: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var targetBundleID: String
    public var targetAppName: String
    public var targetGroupID: UUID
    public var isEnabled: Bool
    public var priority: Int
}

public struct TriggerConfig: Codable, Sendable, Equatable {
    public var enabledEdges: Set<ScreenEdge>
    public var hoverDwellMilliseconds: Int        // 默认 150ms
    public var autoHideDelayMilliseconds: Int     // 默认 350ms
    public var cornerBlindZonePt: Double          // 默认 16pt (避让系统触发角)
    public var onlyOuterDisplayEdges: Bool        // 多屏外侧物理边缘过滤，默认 true
    public var enableDragToEdgeWake: Bool
    public var hotKeyCode: UInt32?
    public var hotKeyModifiers: UInt32?
    public var enableQuickJumpMiddleClick: Bool
    public var excludedBundleIDs: Set<String>     // 全屏游戏/专注应用免打扰白名单
}
```

#### `schemaVersion` 迁移与回滚机制
1. **读前嗅探**：加载 `config.v1.json` 时先解码轻量头部 `struct SchemaEnvelope: Decodable { let schemaVersion: Int }`。
2. **版本分流**：
   - 若 `schemaVersion == currentSchemaVersion`：直接完整解码。
   - 若 `schemaVersion < currentSchemaVersion`：先将原文件完整拷贝至 `backups/config.v{old}.{timestamp}.pre-migration.json`，随后按 `v1 -> v2 -> ...` 链式执行纯函数迁移器，并通过 `Data.write(to: url, options: .atomic)`（底层依赖 POSIX 临时文件写入 + `rename(2)` 原子替换）落盘。
   - 若 `schemaVersion > currentSchemaVersion`（用户降级回老版本 App）：拒绝覆盖主文件，抛 `unsupportedFutureSchema` 并加载只读安全默认配置，保护用户新版数据不丢失。
3. **损坏自动回滚**：若主文件 JSON 解码失败，自动按时间倒序遍历 `backups/` 中最近一份可完整校验解码的备份，恢复至内存并重写主文件，同时在面板顶部提示「已从自动备份恢复配置」。

---

## 5. Swift 6 并发模型与核心端到端数据流

### 5.1 Swift 6 严格并发隔离策略

1. **`@MainActor` 严格 UI 隔离**：`AppCore` 主协调器、`PanelWindowKit` 所有 `NSPanel`/`NSView` 操作、`DragDropKit` 的 `beginDraggingSession` 与 `NSStatusItem` 更新全部标注 `@MainActor`，编译器静态保证零跨线程 AppKit 访问。
2. **`actor` 后台隔离域**：`FileIndexEngine` 与 `PreviewEngine` 分别作为独立 `actor` 运行，所有递归枚举、拼音索引构建、防抖批处理与图像缩略图管线均在 Swift Concurrency 协作线程池执行，仅将不可变 `Sendable` DTO（如 `[FileNode]`、`CGImage`）通过值语义跨界回传至 `@MainActor`。
3. **任务取消（`Task.cancel()`）与代际令牌（Generation Token）竞态防护**：
   - 用户在面板内快速连续切换分组 Tab 或高速键入拼音搜索词时，极易发生「慢速旧目录 I/O 回调晚于新目录完成，导致界面闪回旧文件」的典型并发竞态。
   - 架构约束：`AppCore` 维护单调递增计数器 `private var activeGeneration: UInt64 = 0`。每次切换目录或查询条件变更时，立即 `currentLoadTask?.cancel()`，递增 `activeGeneration &+= 1`，并将最新 `token` 传入 `FileIndexEngine`。`FileIndexEngine` 在枚举关键循环点检查 `try Task.checkCancellation()`，且回传至 `@MainActor` 后第一行必须断言 `guard token == self.activeGeneration else { return }`，从根源上杜绝陈旧数据污染界面。
4. **C 回调函数指针与 Swift 6 `@Sendable` 安全桥接**：
   - `CGEvent.tapCreate` 与 `FSEventStreamCreate` 的 C 回调要求无捕获纯函数指针（`@convention(c)`），且 `CGEventTapCallBack` 参数中不直接传入 `CFMachPort`。统一通过轻量桥接盒 `final class TapBridgeContext: @unchecked Sendable`（在 Swift 6 `complete` 并发模式下，内部以 `OSAllocatedUnfairLock<CFMachPort?>` 保护 `machPort` 句柄及以 `AsyncStream.Continuation` 转发事件；`CGEvent.tapCreate` 返回后再将端口写入该锁）配合 `Unmanaged.passRetained(context).toOpaque()` 传入 `userInfo`，并在对应 `CFRunLoop` / 串行队列完成源注销同步后，通过 `Unmanaged<TapBridgeContext>.fromOpaque(ptr).release()` 精确成对释放，避免悬垂指针与 ARC 泄漏。

### 5.2 三条核心端到端数据流

#### 数据流 1：边缘触发 / `DragToEdgeWake` -> 面板首帧渲染流（目标 `< 50ms`）

```mermaid
sequenceDiagram
    participant CG as CGEventTap (.listenOnly)
    participant TE as TriggerEngine (@MainActor)
    participant AC as AppCore (@MainActor)
    participant PW as PanelWindowKit (NSPanel)
    participant FI as FileIndexEngine (actor)

    CG->>TE: .mouseMoved / .leftMouseDragged (Quartz Point)
    TE->>TE: Quartz->AppKit 坐标转换 & 外侧边缘/平铺避让检查
    TE->>TE: 驻留计时达 150ms (或拖拽直接触边) -> 生成 TriggerEvent
    TE->>AC: AsyncStream 输出 TriggerEvent
    AC->>FI: 查询当前活跃分组内存缓存 (携带 generationToken)
    FI-->>AC: 命中内存快照 [FileNode] (< 5ms)
    AC->>PW: showPanel(near: event, mode: .edgeDrawer)
    PW->>PW: allowKeyFocus=false; panel.orderFrontRegardless()
    Note over PW: 首帧渲染完成 (< 50ms)，前序 App 保持 Key 焦点
```

#### 数据流 2：`FSEvents` 变更 -> 防抖增量刷新流

1. 外部应用（如终端编译或浏览器下载完成）在已添加的文件夹中写入新文件。
2. 内核 `FSEvents` 线程（串行 `DispatchQueue`）收到 `kFSEventStreamEventFlagItemCreated` / `ItemRenamed` 事件。
3. 桥接器将受影响路径投递至 `actor FileIndexEngine` 的合并缓冲区，启动 `150ms` 防抖窗口（若持续爆发则最长 `400ms` 强制冲刷一次，详见风险 R-03）。
4. 防抖窗口到期后，`FileIndexEngine` 仅针对受变更子目录执行局部增量扫描并更新内存快照，核对 `generationToken` 后通过 `changesStream` 发布 `IndexDeltaEvent`。
5. `AppCore` 在 `@MainActor` 接收增量集合更新 `@Observable` 列表视图；若受变更文件当前正在被 `PreviewEngine` 预览，同步通知 `PreviewEngine` 使旧缩略图/预览失效并触发单节点局部重刷。

#### 数据流 3：跨应用拖拽与 `NSFilePromiseProvider` 解析流

1. 用户在面板选中 3 个文件（其中 2 个本地文件 + 1 个未下载 iCloud 占位文件）按住鼠标拖拽超过 `3pt`。
2. `DragSourceContainerView`（AppKit `NSView`）触发 `beginDraggingSession(with: items, event: event, source: self)`：
   - 2 个本地文件直接绑定 `public.file-url`（`NSURL`）；
   - 1 个未下载占位文件绑定 `SliceFilePromiseProvider`（`NSFilePromiseProvider`）。
3. 用户将鼠标拖入第三方应用（如 Final Cut Pro、Word 或 Chrome），目标应用优先读取本地 `NSURL` 立即识别；若目标应用接收全部 3 项并触发 Promise 落盘，`SliceFilePromiseProviderDelegate` 的 `filePromiseProvider(_:writePromiseTo:completionHandler:)` 在独立操作队列通过 `FileManager.default.startDownloadingUbiquitousItem` 等待实体化完成后安全拷贝至目标临时 URL 并回调 `completionHandler(nil)`。
4. 拖拽结束后 `draggingSession(_:endedAt:operation:)` 触发状态清理；若用户按 `ESC` 取消（`operation == []`），立即中止未完成的 Promise 下载并恢复面板正常交互态。

---

## 6. 可观测性、性能与资源预算

### 6.1 硬性性能与资源指标预算表

| 度量指标 | 硬性目标预算 | 关键工程保障手段 |
| :--- | :---: | :--- |
| **冷启动就绪延迟**（Cold Launch to Menu Bar Ready） | **< 400ms** | 延迟初始化非首屏模块（`PreviewPanelController`、`CreatorToolsKit` 仅首次触发加载）；启动期仅解码轻量 `config.v1.json`，目录枚举完全异步后置 |
| **热唤醒到首帧**（Hot Wake to First Frame） | **< 50ms**（冷目录 **< 120ms**） | `SlicePanel` 与核心 `NSHostingView` 预热复用（隐藏时 `orderOut` 而非销毁重建）；活跃分组文件列表常驻 `FileIndexEngine` 内存缓存 |
| **万级文件扫描与首屏渲染**（10,000 Files） | **< 300ms** | `FileManager.enumerator` 指定 `includingPropertiesForKeys` 批量拉取元数据、开启 `skipsPackageDescendants` 跳过 `.app`/`.fcpbundle` 内部深层遍历；每批次 500 条增量流式回传；SwiftUI `LazyVGrid` 虚拟化与缩略图按可视区按需解码 |
| **常驻空闲内存**（Idle Resident RAM） | **< 60MB** | 无常驻 WebView/JS VM；面板隐藏 30 秒后主动释放重型 `QLPreviewView`/`AVPlayer`/`PDFDocument` 实例，缩略图 `NSCache` 设明确字节上限（默认 24MB） |
| **活跃预览峰值内存**（Active Preview Peak RAM） | **< 250MB** | 大图/RAW 缩略图按显示像素尺寸缩放解码，禁止全分辨率原图驻留内存；视频预览切换条目时立即 `replaceCurrentItem(with: nil)` 释放解码器 |
| **空闲 CPU 占用**（Idle CPU） | **< 0.5%** | 严禁使用定时轮询探测文件或 TCC 权限；事件全部由 `CGEventTap`、`FSEvents`、`NSWorkspace` 通知驱动，无鼠标移动时零唤醒 |

### 6.2 `os.Logger` 可观测性与隐私脱敏规范

全工程统一基于 Apple `os.Logger`（`OSLog`）输出结构化诊断日志，同时通过 `OSSignposter` 对冷启动、热唤醒、`10k` 目录扫描及缩略图解码打点以支持 Xcode Instruments 精准剖析：

- **Subsystem**：统一使用 `com.folderslice.app`
- **Category**：严格对应 9 大模块名称（`AppCore`、`TriggerEngine`、`PanelWindowKit`、`FileIndexEngine`、`PreviewEngine`、`DragDropKit`、`SystemPermissionsKit`、`StorageSettingsKit`、`CreatorToolsKit`）。
- **严格隐私脱敏契约**：
  - **禁止在常规日志中明文记录用户文件路径、文件名、搜索关键字或文件内容**。
  - 所有路径与文件标识在日志参数中默认使用 `privacy: .private`（系统发布态自动显示 `<private>`）或经加盐截断的不可逆哈希指纹 `pathHash`（如 `dir#a3f9c1`），确保任何导出的系统诊断日志或用户反馈日志绝不泄露用户个人隐私数据。
  - 仅在设置中用户显式开启「导出脱敏诊断包」时，通过内存环形缓冲区提取近 5 分钟模块状态转换、耗时指标与错误码，路径仍保持脱敏占位。

---

## 7. 技术风险登记册（Technical Risk Register）

| 风险编号 | 风险描述 | 发生概率 | 影响程度 | 触发条件 | 具体工程缓解方案 |
| :--- | :--- | :---: | :---: | :--- | :--- |
| **R-01** | `CGEventTap` 因回调耗时过长被系统禁用或因用户撤权停止 | 中 | 高（边缘/拖拽唤醒失效） | 系统高负载超时（`.tapDisabledByTimeout`）或用户于系统设置撤销 TCC 权限（`.tapDisabledByUserInput`） | 1. 回调内仅做 O(1) Quartz 闭区间边界比对并立即异步投递（`NSPasteboard(name: .drag)` 读取必须在回调外异步执行），耗时严格 `< 50μs`；<br>2. **仅针对 `.tapDisabledByTimeout`**：通过 `TapBridgeContext` 内 `OSAllocatedUnfairLock` 读取 `machPort` 并调用 `CGEvent.tapEnable(tap: port, enable: true)` 恢复；<br>3. **针对 `.tapDisabledByUserInput`**：严禁盲目重启用（避免死循环对抗系统撤权），立即校验 `CGPreflightListenEventAccess()` / `AXIsProcessTrusted()`，若确认已撤权则彻底销毁 Tap 并通知 `AppCore` 切换至快捷键降级模式（对齐 [系统权限与分发策略](./03-permissions-and-distribution.md)）。 |
| **R-02** | macOS 14/15/26 版本演进导致 `NSPanel` Space 覆盖与窗口平铺行为漂移 | 高 | 中~高 | `macOS 15` Window Tiling 拖拽平铺冲突；`macOS 26` 材质 API 变更或全屏行为调整 | 1. `DragToEdgeWake` 结合拖拽剪贴板变更判定与窗口拖动特征，避让系统原生窗口平铺；<br>2. 使用 `#available(macOS 26, *)` 隔离新系统材质，保留 `NSVisualEffectView` 稳定回退路径；<br>3. 在 Mac VM 多版本快照（详见 [Mac VM 验证方案](./05-mac-vm-verification-plan.md)）进行全量回归。 |
| **R-03** | 大型构建目录（`node_modules` / `.build` / 剪辑渲染缓存）触发 `FSEvents` 风暴 | 高 | 中（CPU 飙升与列表闪烁） | 在面板中打开工程根目录同时运行 `npm install`、`xcodebuild` 或媒体导出 | 1. 为每个 `FSEventStream` 配置 150ms–400ms 自适应防抖合并窗口；<br>2. 默认内置忽略规则跳过 `.git`、`node_modules`、`.build` 等高频构建子目录深度监听（仅监听顶层可见视图关联目录）；<br>3. 处理 `kFSEventStreamEventFlagMustScanSubDirs` 时采用单次受限后台刷新。 |
| **R-04** | 第三方应用（Electron、Microsoft Word、Figma、Chrome）拒绝接收拖出文件 | 高 | 高（核心跨应用投递失败） | 使用 SwiftUI `.onDrag` 或未按对方期望顺序写入 Pasteboard UTI | 1. 严格禁用 `.onDrag`，统一采用 AppKit `beginDraggingSession`；<br>2. 本地实体文件**同步且优先**写入标准 `public.file-url` (`NSURL`)，禁止无故用 Promise 替代本地直传；<br>3. 建立包含 Word / FCP / Figma / Slack / Chrome 的 VM 拖拽兼容性测试矩阵。 |
| **R-05** | macOS Package 包（`.fcpbundle`、`.app`、`.xcodeproj`、`.rtfd`）被误当作普通文件夹展开 | 中 | 高（破坏剪辑库或万级子文件卡死） | 目录枚举器未启用包跳过标志，或用户在面板内双击/弹簧加载误入包内部 | 1. `FileManager.enumerator` 强制传入 `.skipsPackageDescendants`，UI 将 `isPackage == true` 视为原子文件节点；<br>2. 禁用常规弹簧加载展开 Package，仅在「预览」中提供受控只读元数据检视面板。 |
| **R-06** | iCloud Drive 未下载占位文件（Dataless / `.icloud`）触发意外静默下载阻塞 | 中 | 中（占用大量带宽与本地磁盘） | 预览渲染或拖拽初始化阶段盲目打开文件句柄或调用需要完整字节流解码的 API | 1. 枚举期读取 `URLResourceKey.ubiquitousItemDownloadingStatusKey` 标记 `isICloudDataless`；<br>2. 缩略图仅向 `QLThumbnailGenerator` 请求系统缓存态（或低成本图标），悬停/空格预览展示「云端占位状态提示 + 显式点击下载按钮」；<br>3. 拖出时走 `NSFilePromiseProvider`，仅在用户确认落点后按需下载。 |
| **R-07** | Swift 6 严格并发模式下 C 回调指针（`CGEventTap` / `FSEvents`）悬垂或数据竞争 | 中 | 高（随机野指针崩溃） | 在 `stopListening()` 或流注销瞬间，后台 RunLoop 或串行队列仍有最后一条 C 回调正在进入 | 1. **`CGEventTap` 有序销毁**：在其所属 `CFRunLoop` 线程上先执行 `CGEvent.tapEnable(tap: port, enable: false)`、`CFRunLoopRemoveSource(runLoop, source, .commonModes)` 与 `CFMachPortInvalidate(port)`，待该 `CFRunLoop` 当前派发周期结束后再释放 `Unmanaged<TapBridgeContext>`；<br>2. **`FSEvents` 有序销毁**：执行 `FSEventStreamStop`、`FSEventStreamInvalidate`，并在绑定的串行 `DispatchQueue` 上通过 `sync {}` 排空残留事件后调用 `FSEventStreamRelease` 并释放上下文；<br>3. `TapBridgeContext` 以 `OSAllocatedUnfairLock` 保护内部可变句柄且标记 `@unchecked Sendable`。 |
| **R-08** | 外置移动硬盘 / SMB 网络卷热拔出与 Security-Scoped Bookmark 失效 | 中 | 中（目录空白、挂起或权限报错） | 拔出 USB SSD、睡眠唤醒 SMB 断连、或用户在 Finder 重命名/移动已导入文件夹 | 1. 订阅 `NSWorkspace.didUnmountNotification` 立即卸载对应卷监听并展示离线状态芯片；<br>2. SMB/慢速网络目录枚举配置单次超时与取消令牌防主线程阻塞；<br>3. 解析 Bookmark 发现 `isStale == true` 时自动静默刷新并原子写回 `config.v1.json`，若目标已彻底丢失则展示无阻塞「重新定位」修复入口。 |
| **R-09** | 双焦点切换与中文输入法（IME）或全屏独占游戏捕获鼠标焦点竞争 | 中 | 中（候选词框残留或游戏画面切出） | 用户在搜索框拼音拼写未上屏时面板自动隐藏，或全屏游戏时鼠标触边唤醒 | 1. 退出键入态前先调用 `panel.makeFirstResponder(nil)` 提交/清理 `NSTextView` Field Editor 的标记文本状态，置 `allowKeyFocus = false`，并通过 `orderOut(nil)` + `orderFrontRegardless()`（或隐藏直接 `orderOut(nil)`）迫使 WindowServer 归还焦点且防止 IME 候选窗残留；<br>2. 检测全屏独占捕获（`CGDisplayIsCaptured`）或前台 `BundleID` 命中免打扰白名单时，彻底静默抑制所有边缘与快捷键视觉弹出。 |
