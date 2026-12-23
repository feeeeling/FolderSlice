# 文件夹夹 (Folder Slice) — 系统权限、安全隐私与分发策略

> 本文档定义「文件夹夹（Folder Slice，工程命名空间 `FolderSlice`，Bundle ID `com.folderslice.app`，最低部署目标 `macOS 14.0`）」的分发轨道决策、App Sandbox 权衡、TCC（Transparency, Consent, and Control）权限全景矩阵、权限引导与运行期撤权降级机制、`Info.plist` / `FolderSlice.entitlements` 蓝图，以及本地优先隐私保护架构。
>
> 关联文档：
> - 项目总览与术语索引：[README](../README.md)
> - 产品功能与交互状态机：[01 产品与 UX 规划](./01-product-and-ux.md)
> - 原生技术架构与模块契约：[02 原生技术架构](./02-native-architecture.md)
> - 分阶段路线图与退出标准：[04 开发路线图与里程碑](./04-roadmap-and-milestones.md)
> - Mac 虚拟机权限与发布验证方案：[05 Mac VM 验证方案](./05-mac-vm-verification-plan.md)

---

## 1. 分发策略与沙盒权衡分析（Distribution Strategy & Sandbox Trade-off）

### 1.1 架构决策摘要

「文件夹夹（Folder Slice）」的核心产品价值在于**零切换打断心流的瞬时全局呼出、屏幕边缘热区感知、拖拽文件至边缘唤醒（`DragToEdgeWake`）、以及高频跨目录无摩擦检索与外部应用拖拽投递**。这些能力高度依赖系统级全局事件监听与灵活的本地文件系统访问，与 macOS App Sandbox（Mac App Store 强制要求）存在根本性的机制冲突。

因此，本项目明确确立如下双轨决策：
1. **主推荐发布轨道（Primary Track — v1.0 公开发布 / Direct DMG）**：
   - 采用 **非沙盒（Non-Sandboxed）+ `Developer ID Application` 签名 + `Hardened Runtime` + `Apple Notarization`（公证）+ `Sparkle 2` 自动更新**。
   - **最小权限原则**：即便在非沙盒模式下，依然严格遵循最小权限边界——通过 `NSOpenPanel` 与 Security-Scoped Bookmarks 管理用户显式添加的目录，按需延迟请求 TCC 权限，**不强制要求 Full Disk Access**。
2. **可选次级轨道（Secondary Track — `MAS Lite` 评估分支）**：
   - 明确列为 **`Phase 3` 之后的独立条件评估分支**，绝不作为 v1.0 主线架构约束。若未来评估上架 Mac App Store，必须衍生出功能裁剪后的 `MAS Lite` 分支：启用 `com.apple.security.app-sandbox`，移除基于 `CGEventTap` 的全局边缘悬停、`DragToEdgeWake` 与鼠标中键拦截能力（降级为 Carbon 全局热键 + 菜单栏 + 窗口内热区），并强制所有目录读写均受限于沙盒容器与 `NSOpenPanel` 书签授权范围。

---

### 1.2 Primary Track（Direct Distribution）vs. Secondary Track（Mac App Store / App Sandbox）多维对比

| 评估维度 | 主轨道：Direct Distribution（Non-Sandboxed + Developer ID + Hardened Runtime + Notarization + Sparkle 2） | 次级评估轨道：Mac App Store（App Sandbox / MAS Lite 分支） | 工程影响与决策结论 |
| :--- | :--- | :--- | :--- |
| **全局边缘悬停与轻扫（`CGEventTap` `.listenOnly`）** | 完全支持。在获得 **Input Monitoring** 授权后，`TriggerEngine` 可通过 `CGEvent.tapCreate(..., options: .listenOnly)` 实时观测 `.mouseMoved` 坐标，结合多屏外边缘几何拓扑与 150ms 驻留滞后精准唤出面板。 | **被沙盒阻断 / 极度受限**。App Sandbox 下无法可靠建立系统级全局 `CGEventTap` 监听其它应用之上的任意屏幕坐标鼠标轨迹，且常驻监听所有指针坐标极易触发审核驳回。 | **决定性差异**。失去边缘悬停即失去「文件夹夹」最核心的瞬时手势心智，必须选 Direct Track。 |
| **拖拽文件至屏幕边缘唤醒（`DragToEdgeWake`）** | 完全支持。基于 `.listenOnly` 监听 `.leftMouseDragged` 事件与鼠标拖拽态位置，当用户在 Finder 或桌面拖起文件触碰屏幕边缘热区时立即滑出目标面板。 | **不可用**。沙盒应用无法感知用户正在 Finder 或桌面中执行的全局左键拖拽状态与实时屏幕坐标，导致拖拽唤醒无法触发。 | **决定性差异**。`DragToEdgeWake` 是高频投递核心路径，Direct Track 唯一可实现。 |
| **中键拦截 / 双击修饰键 / Quick Jump 拦截** | 支持。当用户开启进阶拦截触发器时，按需申请 **Accessibility** 并以 `CGEvent.tapCreate(..., options: .defaultTap)` 拦截并吞掉原始按键事件，防止误触宿主应用功能。 | **禁止**。App Sandbox 明确禁止进程申请并使用 Accessibility 全局事件注入/吞并其他前台应用的输入事件（仅特殊辅助工具例外）。 | Direct Track 可按需提供完整效率触发矩阵；MAS Lite 必须裁剪。 |
| **目录访问摩擦与路径覆盖** | **低摩擦 + 最小权限**。首次通过 `NSOpenPanel` 添加目录并持久化 Security-Scoped Bookmark；系统对 `Desktop`/`Documents`/`Downloads`/外置卷仅在首次访问时弹出一次 TCC 提示；支持符号链接解析与多级子目录快速枚举。 | **高摩擦且受边界封锁**。强制要求 `com.apple.security.files.user-selected.read-write`；符号链接若指向授权目录之外会被沙盒拒绝访问；无法在未再次弹窗的情况下处理某些跨卷或关联外部资源路径。 | Direct Track 兼顾低摩擦与清晰权限控制；Sandbox 容易在复杂工作流（软链接素材库、多盘工程包）中失效。 |
| **跨应用拖拽兼容性（`DragDropKit`）** | 完整原生表现。`NSDraggingSource` 调用 `beginDraggingSession` 写入 `public.file-url`（本地文件）或 `NSFilePromiseProvider`（iCloud 占位），所有第三方 App（Finder、Word、Final Cut Pro、Figma、Electron 应用）可直接按标准路径读取。 | 存在额外沙盒扩展开销。拖出文件时依赖系统隐式派发 Sandbox Extension Token；对部分老旧或非标准接收方（如某些命令行包装器或 Electron 旧版本），沙盒路径读写隔离易引发偶发拒绝接收。 | Direct Track 在外部应用拖拽兼容矩阵中表现最稳定。 |
| **更新发布与热修复速度** | **分钟级直达**。集成 `Sparkle 2` 框架（EdDSA 签名校验 + 增量 `bsdiff` 更新包），发现 macOS 新版兼容性问题或拖拽 Bug 后可在数小时内推送修复并支持版本回退。 | **受审核周期约束（1~7 天）**。每次修复均需完整提交 App Review，紧急 Bug 无法即时覆盖全量用户，且不支持版本回滚。 | 效率工具对 macOS 小版本变更（如 Sequoia/Tahoe 窗口行为）敏感，Sparkle 2 显著降低运维风险。 |
| **Apple 审核拒审风险（App Review）** | **无需 App Store 人工功能审查**。仅需通过自动化 **Apple Notarization** 安全扫描（验证 Developer ID 签名、Hardened Runtime、无已知恶意载荷与 SDK 规范）。 | **高拒审风险**。触及 App Store Review Guidelines `2.4.5(i)/(iv)/(v)`（沙盒违规、常驻监听全局输入事件、修改系统/其他应用交互流、过度文件系统访问权限诉求），极易被反复驳回。 | 规避把核心时间消耗在应对审核政策拉锯上，确保按规划节奏交付 v1.0。 |

---

### 1.3 Direct Distribution 工程发布流水线规范

采用 Direct Track 时，`AppCore` 在 `Phase 2` 发布闭环中必须严格满足以下安全分发流水线要求：
1. **代码签名（Code Signing）**：使用组织或个人有效的 `Developer ID Application` 证书进行全包深度签名，开启 `ENABLE_HARDENED_RUNTIME = YES`，确保内嵌的 `Sparkle.framework`（及其 `Autoupdate` / `Downloader` XPC 服务）与主包均使用同一 Team ID 签名并通过 `--options runtime` 与 `--timestamp` 时间戳校验。
2. **公证与装订（Notarization & Stapling）**：通过 `xcrun notarytool submit --wait` 提交 `.dmg` 或 `.zip` 至 Apple 公证服务，公证通过后执行 `xcrun stapler staple` 将票据装订至 `.app` 与分发 `.dmg`，保证终端用户在无网络或离线 Mac VM 环境下仍可通过 Gatekeeper（`spctl --assess -vv`）校验。
3. **Sparkle 2 安全更新链**：使用独立保管的 Ed25519 私钥对更新包生成签名（对应 `Info.plist` 中的 `SUPublicEDKey`），客户端仅接受经 EdDSA 签名验证且通过 HTTPS 下载的 `appcast.xml` 与更新归档。

---

## 2. 系统权限（TCC）全景清单与交互策略

所有触发机制、底层原生 API、所需 TCC 权限及降级行为必须**严格对齐统一权限映射契约**，禁止出现“将仅只读监听边缘悬停标记为需要 Accessibility”或“将核心功能绑定至 Full Disk Access”等越权或矛盾设计。

### 2.1 TCC 权限全景映射表

| 触发 / 感知 / 访问能力 | 核心原生 API（模块） | 所需 TCC 权限 | 探针与请求方式 | 授权边界与拒绝后降级行为 |
| :--- | :--- | :--- | :--- | :--- |
| **屏幕边缘悬停 / 轻扫唤醒**（Edge Hover / Flick） | `CGEvent.tapCreate(..., options: .listenOnly)` 监听 `.mouseMoved`（`TriggerEngine`） | **Input Monitoring** | `CGPreflightListenEventAccess()` / `CGRequestListenEventAccess()` | **不依赖 Accessibility**。拒权后自动停用边缘悬停，无感回退至 Carbon 全局快捷键 + 菜单栏。 |
| **拖拽文件至屏幕边缘唤醒**（`DragToEdgeWake`） | `CGEvent.tapCreate(..., options: .listenOnly)` 监听 `.leftMouseDragged`（`TriggerEngine`） | **Input Monitoring** | `CGPreflightListenEventAccess()` / `CGRequestListenEventAccess()` | **不依赖 Accessibility**。拒权后停用拖拽边缘唤醒，提示用户可先按快捷键呼出面板再拖入。 |
| **鼠标中键拦截 / 双击修饰键 / Quick Jump 拦截触发** | `CGEvent.tapCreate(..., options: .defaultTap)` 需修改或吞掉原始按键事件（`TriggerEngine`） | **Accessibility** | `AXIsProcessTrustedWithOptions(...)` | **仅拦截吞并事件才需此权限**。拒权后关闭拦截器，降级为仅支持常规快捷键呼出 Quick Jump。 |
| **全局组合快捷键（如 `⌥Space`）** | Carbon `RegisterEventHotKey`（`TriggerEngine`） | **零 TCC 权限** | 无需探测，直接向系统注册热键 | **始终可用**。作为全场景、零权限依赖的核心保底呼出入口。 |
| **前景应用感知自动切换分组** | `NSWorkspace.shared.frontmostApplication` + `didActivateApplicationNotification`（`AppCore`） | **零 TCC 权限** | 直接读取 `localizedName` 与 `bundleIdentifier` | **始终可用**。 |
| **菜单栏常驻入口** | `NSStatusBar` / `NSStatusItem`（`AppCore`） | **零 TCC 权限** | 直接初始化状态栏项 | **始终可用**。 |
| **用户目录访问与监视**（含桌面/文稿/下载/外置卷） | `NSOpenPanel` + Security-Scoped Bookmarks + `FSEvents`（`SystemPermissionsKit` / `FileIndexEngine`） | **Files & Folders**（系统按需自动触发；**不强制 Full Disk Access**） | 用户首次选择或访问受保护位置时由系统弹窗；失效时检测 Bookmark 状态 | 单目录未授权或失效时仅影响该目录源，展示非阻塞“解锁 / 重新定位”引导条，其余目录正常。 |
| **可选：获取当前 Finder 窗口路径 / 联动** | `NSAppleScript` / `ScriptingBridge` / AppleEvents（`AppCore`） | **Automation**（`com.apple.finder`） | Just-in-Time 触发 `AEDeterminePermissionToAutomateTarget` | 核心浏览、预览、搜索与拖拽**零依赖**。拒权后仅停用“一键读取 Finder 当前路径”快捷按钮。 |

---

### 2.2 各类权限边界与工程策略详述

#### 2.2.1 Input Monitoring（输入监听）：`.listenOnly` 只读观测边界
- **技术本质**：`TriggerEngine` 使用 `CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: ..., userInfo: ...)` 建立全局事件观测点。由于 `options` 明确设置为 `.listenOnly`，该 Tap 只能读取事件坐标与按钮状态，无法修改或阻断任何事件传递。
- **监控事件掩码严格最小化**：仅订阅 `CGEventMask(1 << CGEventType.mouseMoved.rawValue) | CGEventMask(1 << CGEventType.leftMouseDown.rawValue) | CGEventMask(1 << CGEventType.leftMouseDragged.rawValue) | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)`。其中 `.leftMouseDown` 用于在拖拽位移发生前建立基线快照（供 `TriggerEngine` 在 `CGEventTap` 回调外异步读取 `NSPasteboard(name: .drag).changeCount`——避免在回调内触发 `pasteboardd` 同步 Mach IPC，从而在不超出 `< 50μs` 回调预算的前提下区分真实文件拖拽与 `macOS 15` Window Tiling 窗口标题栏拖拽），`.leftMouseUp` 用于准确识别拖拽结束并重置状态机；**严禁订阅 `keyDown` / `keyUp` 全局键盘敲击事件**，从代码层面杜绝任何键盘记录嫌疑。
- **权限检测与进程重启特性**：
  - `SystemPermissionsKit` 启动时调用 `CGPreflightListenEventAccess()` 检查状态（零弹窗）。
  - 仅在 Onboarding 或用户手动开启边缘唤醒开关时调用 `CGRequestListenEventAccess()`。
  - **macOS TCC 已知行为适配**：在部分 macOS 版本（含 `macOS 14.0` 与 `macOS 15`）中，用户在系统设置勾选 Input Monitoring 后，当前已运行进程在未重启前 `CGEvent.tapCreate` 仍可能返回 `nil` 或仅在下次进程启动时完整生效。因此，一旦检测到系统切换至已授权但 `CGEvent.tapCreate` 仍失败时，`SystemPermissionsKit` 需在引导条上提示“权限已生效，点击立即重启文件夹夹以启用边缘监听”（由 `AppCore` 执行温和的自我拉起重启，同时通过 `StorageSettingsKit` 保持状态连续）。
- **系统超时禁用自动恢复**：当主线程或监听 RunLoop 短暂卡顿导致系统向 Tap 回调派发 `kCGEventTapDisabledByTimeout` 时，回调应立即调用 `CGEvent.tapEnable(tap: machPort, enable: true)` 自动重连，并记录脱敏警告日志；仅当收到 `kCGEventTapDisabledByUserInput` 且 `CGPreflightListenEventAccess() == false` 时，才判定为系统/用户撤权。

#### 2.2.2 Accessibility（辅助功能）：`.defaultTap` 拦截吞并的严格边界
- **与 Input Monitoring 的明确划分**：
  - **只需要观察鼠标位置**（Edge Hover、`DragToEdgeWake`）$\rightarrow$ **仅需 Input Monitoring**，绝不申请 Accessibility。
  - **需要拦截并吞掉原始事件**（鼠标中键点击触发 Quick Jump 时阻止中键在浏览器打开新标签页/在编辑器粘贴、或双击 `Command`/`Option` 快捷键拦截）$\rightarrow$ **必须使用 `options: .defaultTap` 并依赖 Accessibility 权限**。
- **延迟按需申请（Lazy Request）**：v1.0 首次安装默认**不**申请 Accessibility。只有当用户在设置中主动开启“鼠标中键呼出 Quick Jump”或“双击修饰键触发”开关时，`SystemPermissionsKit` 才执行：
  1. 先以 `kAXTrustedCheckOptionPrompt: false` 调用 `AXIsProcessTrustedWithOptions` 静默探针；
  2. 若返回 `false`，先弹出应用内透明说明卡片解释“为何需要辅助功能以拦截中键/修饰键”，用户点击确认后再以 `true` 或 Deep Link 引导至系统设置。

#### 2.2.3 零 TCC 权限基础能力（Zero-TCC Baseline）
以下三项核心能力无需任何用户弹窗或隐私开关授权，在安装后第一秒即完全可用：
1. **Carbon 全局快捷键（`RegisterEventHotKey`）**：不依赖 Input Monitoring 也不依赖 Accessibility，在全局任意全屏或普通应用前台下均可稳定触发面板（默认 `⌥Space` 或用户自定义组合键）。
2. **前景应用上下文感知（`NSWorkspace.shared.frontmostApplication`）**：通过 `NSWorkspace.shared.notificationCenter` 监听 `didActivateApplicationNotification`，直接读取活跃应用的 `bundleIdentifier`（如 `com.apple.FinalCut`、`com.apple.dt.Xcode`），驱动自动切换文件夹分组标签。
3. **菜单栏常驻与悬浮窗展示（`NSStatusBar` + `.nonactivatingPanel`）**：纯 AppKit 窗口与菜单栏能力无任何 TCC 门槛。

#### 2.2.4 Files & Folders 与 Security-Scoped Bookmarks（最小权限文件系统策略）
尽管 Direct Track 未开启 App Sandbox，本架构仍强制采用**显式书签授权 + 最小权限范围**策略：
- **目录导入与书签持久化**：
  - 所有文件夹分组来源均需用户通过 `NSOpenPanel`（或主动拖入主面板分组栏）明确指定。
  - `SystemPermissionsKit` 为每个导入根目录创建带 `.withSecurityScope` 选项的 `BookmarkRecord`（使用 `url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)`），经 `StorageSettingsKit` 持久化至 `config.v1.json`。
  - 访问与枚举期间配对调用 `startAccessingSecurityScopedResource()` 与 `stopAccessingSecurityScopedResource()`，确保统一抽象契约在未来若评估 `MAS Lite` 分支时可平滑复用。
- **macOS Files & Folders TCC 弹窗触发时机**：
  - 在非沙盒模式下，当应用首次通过 `FileManager` 或 `FSEvents` 实际读取用户主目录下的受保护标准路径（`~/Desktop`、`~/Documents`、`~/Downloads`）或外置存储卷（`/Volumes/...`）、网络挂载卷时，macOS 会自动弹出系统级 TCC 授权框（展示 `Info.plist` 中对应的 `*UsageDescription` 说明文案）。
  - 工程实践上，应在用户通过 `NSOpenPanel` 选定上述目录并确认添加的**紧接动作**中立即发起首次轻量探测，确保系统弹窗与用户的“添加目录”操作在因果时间上紧密关联，避免后续后台异步刷新时突兀弹窗。
- **Bookmark 失效（Staleness）检测与自愈流程**：
  1. **启动/挂载恢复探针**：`SystemPermissionsKit` 解析 `BookmarkRecord` 时检查返回的 `isStale` 布尔值。
  2. **自动静默刷新**：若 `isStale == true` 但底层文件系统仍可通过 macOS 文件节点 ID（File ID / Inode）成功追踪到重命名或同卷移动后的新路径，则自动重新生成 `bookmarkData` 并通知 `StorageSettingsKit` 原子更新，用户无感知。
  3. **不可达态优雅挂起**：若目录位于尚未挂载的外置磁盘/NAS 卷，标记目录源状态为 `.volumeOffline`，订阅 `NSWorkspace.didMountNotification`，待磁盘插回后自动无感恢复索引与 `FSEvents` 监听。
  4. **永久丢失修复**：若目录已被彻底删除或无法解析（`NSFileNoSuchFileError`），标记为 `.missing` 并在对应分组视图顶部展示“原文件夹路径已失效：[重新定位文件夹] / [移除此来源]”，**保留用户的分组结构与关联 `PinnedItem` 元信息**，避免误清配置。
- **严格“不强制 Full Disk Access（完全磁盘访问权限）”原则**：
  - 常规桌面、文稿、下载、开发工作区、外置素材盘均无需 Full Disk Access。
  - **禁止**在 Onboarding 向导或正常使用流中弹窗索要 Full Disk Access。仅在高级设置或“诊断帮助”文档页中，针对少数希望直接浏览 `~/.Trash` 或受保护系统容器目录的高级用户提供可选指引说明。

#### 2.2.5 Automation（AppleEvents）：Just-in-Time 可选增强
- **严格隔离定位**：核心功能（目录导入、文件索引、悬停/`Space` 预览、搜索置顶、跨应用拖拽出/入）**100% 零依赖** Automation 权限。
- **按需触发点**：仅当用户主动点击可选快捷动作（如“一键导入当前 Finder 活跃窗口所在目录”或“同步跳转到当前 Finder 路径”）时，才调用 Finder AppleEvents，触发系统展示 `NSAppleEventsUsageDescription`。
- **降级处理**：若用户拒绝，按钮内联提示“未授予 Finder 自动化权限，可改用文件夹选择器手动添加”，不影响任何其他功能。

---

## 3. 权限按需引导与运行期撤权降级（Onboarding & Graceful Degradation）

### 3.1 首次启动 Onboarding 分步引导流程

初次冷启动时，`AppCore` 与 `SystemPermissionsKit` 联合呈现轻量级向导窗口（不驻留阻塞，允许随时“稍后配置并立即开始使用”）：

1. **Step 1：零权限即时入口确认（Zero-Permission Ready）**
   - 自动展示菜单栏图标位置指示，并激活默认 Carbon 全局快捷键（默认 `⌥Space`，支持一键重设或冲突检测）。
   - 向用户传递清晰预期：“即使不开启任何系统隐私权限，您现在即可通过快捷键与菜单栏完整使用文件夹夹。”
2. **Step 2：核心手势推荐权限 — Input Monitoring（按需分步引导）**
   - 清晰说明权限用途（“用于检测屏幕边缘悬停与拖拽文件至边缘自动唤醒面板；文件夹夹仅监听指针坐标，绝不记录键盘按键内容”）以及可随时撤销的降级保障。
   - 操作按钮：**「开启边缘悬停唤醒」** $\rightarrow$ 调用 `CGRequestListenEventAccess()`；若系统已记录过拒绝历史导致弹窗不再出现，则直接通过 Deep Link 打开系统设置对应面板并高亮定位指引图。
   - 旁路按钮：**「暂不开启，仅用快捷键」** $\rightarrow$ 直接跳过，状态机静默进入快捷键保底模式。
3. **Step 3：首个工作目录挂载（触发 Files & Folders）**
   - 提供快捷建议卡片（如 `下载`、`桌面`、`文稿` 或「选择自定义文件夹」），点击后拉起原生 `NSOpenPanel`（`canChooseDirectories = true`, `allowsMultipleSelection = true`），顺畅完成首个 Security-Scoped Bookmark 创建及系统目录确认。
4. **Step 4：进阶权限按需延迟（Lazy / Just-in-Time，不在 Onboarding 强制展示）**
   - **Accessibility**（鼠标中键/双击修饰键 Quick Jump）与 **Automation**（读取 Finder 活跃窗口）**不在首启向导中强行索取**，避免权限疲劳；仅在用户主动切换对应功能开关或触发快捷动作时当场引导。

---

### 3.2 系统设置隐私面板 Deep Link 清单与版本兼容

`SystemPermissionsKit` 统一封装 `openSystemPrivacyPane(_ pane: PrivacyPane)` 方法，使用 `NSWorkspace.shared.open(_:)` 精准跳转至 macOS 系统设置（System Settings）对应子面板：

| 目标隐私面板 | Deep Link URI | 适用权限与触发场景 |
| :--- | :--- | :--- |
| **Input Monitoring（输入监听）** | `x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent` | 边缘悬停 / `DragToEdgeWake` 授权引导与撤权修复 |
| **Accessibility（辅助功能）** | `x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility` | 鼠标中键拦截 / 双击修饰键 Quick Jump 授权引导与撤权修复 |
| **Files and Folders（文件和文件夹）** | `x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders` | 桌面/文稿/下载/外置卷被拒后重新勾选授权 |
| **Automation（自动化）** | `x-apple.systempreferences:com.apple.preference.security?Privacy_Automation` | Finder 活跃窗口路径读取被拒后修复 |
| **Full Disk Access（可选高级指引）** | `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles` | 仅限高级设置/诊断指引页面中的可选跳转，不用于常规提示 |

> **系统版本兼容回退**：在 `macOS 14.0` 至 `macOS 15` / `macOS 26` 上，若特定子查询字符串因系统设置重排偶发返回 `false`，`SystemPermissionsKit` 自动回退打开基础隐私页 `x-apple.systempreferences:com.apple.preference.security?Privacy` 并附带路径文字说明（“系统设置 → 隐私与安全性 → 对应权限项”）。

---

### 3.3 运行期权限监听与无感/无崩溃优雅降级机制

用户在应用运行期间随时可能前往“系统设置”关闭某项权限，或通过 `tccutil reset` 重置授权。`SystemPermissionsKit` 必须确保：**零崩溃、零主线程卡死、零无限弹窗骚扰（No Nagging）**。

#### 3.3.1 权限状态探测策略（低功耗零负担）
1. **事件驱动即时复检**：
   - 当面板被呼出（`PanelWillShow`）、主设置窗体变为活跃（`NSApplication.didBecomeActiveNotification`）或收到 `CGEventTap` 回调传回 `kCGEventTapDisabledByUserInput` 时，立即执行一次 `CGPreflightListenEventAccess()` 与 `AXIsProcessTrusted()` 轻探针。
2. **有界低频观察轮询（Bounded Polling）**：
   - **仅当用户刚点击了“前往系统设置授权”且正在等待授权生效的窗口期**（最长持续 120 秒或直至用户切回应用并完成授权），以每 `1.5s` 频率轻量化探测一次状态；一旦权限就绪或超出观察窗口，立即停止定时器，**平时稳态运行轮询计数为 0**，严格满足常驻空闲 CPU `< 0.5%` 预算。

#### 3.3.2 撤权降级矩阵与 UI 修复引导条

```text
[Normal: InputMonitoring=Granted]
   │
   ├──(用户撤权 / Tap创建失败)──> 销毁无效 CFMachPort & RunLoopSource
   │                              关闭 Edge Hover 与 DragToEdgeWake
   │                              自动切换至 [Degraded: HotkeyOnly]
   │                              (Carbon ⌥Space + NSStatusItem 保持 100% 可用)
   │                              面板顶部展示可折叠 Banner: "边缘唤醒权限已停用 · [去修复] [忽略]"
   │
   └──(用户重新授权并切回)──────> 重建 .listenOnly CGEventTap
                                  (若系统限制需重启生效 -> 提示"一键重启以恢复边缘触发")
                                  自动收起 Banner，恢复 [Normal]
```

具体 UI 与交互降级约定如下：
- **非阻塞可折叠修复 Banner**：当检测到用户已开启“边缘悬停/拖拽唤醒”但权限缺失时，在悬浮面板顶部显示单行紧凑警告条（高度不超过 32pt）：左侧简要说明缺失能力（例如“边缘悬停暂不可用，当前可使用 `⌥Space` 呼出”），右侧提供「修复权限」与「忽略本次 / 不再提示」关闭按钮。点击忽略后持久化记录 `dismissedWarningVersion`，不再反复打扰用户。
- **独立降级互不牵连**：
  - 撤销 **Input Monitoring** $\rightarrow$ 仅关闭 Edge Hover 与 `DragToEdgeWake`，Carbon 热键、菜单栏、已挂载文件浏览、Preview、DragDrop 均完全正常。
  - 撤销 **Accessibility** $\rightarrow$ 仅停用 `.defaultTap` 中键/修饰键拦截，自动回退为标准快捷键呼出 Quick Jump；Edge Hover（依赖 Input Monitoring）不受影响。
  - 撤销 **Files & Folders**（如拒绝访问 `~/Downloads`） $\rightarrow$ 仅将 `Downloads` 分组来源置为 `.permissionDenied` 并显示内联“恢复访问授权”按钮（跳转 `Privacy_FilesAndFolders`），同面板内的 `Desktop` 或自定义工作区目录正常索引与预览。

---

## 4. `Info.plist` 与 `.entitlements` 配置蓝图

> 注：本节提供符合 Xcode Build Settings（`MACOSX_DEPLOYMENT_TARGET = 14.0`、`ENABLE_HARDENED_RUNTIME = YES`）的标准配置模板，供 `Phase 0` 与 `Phase 2` 工程初始化直接采用。

### 4.1 Direct Distribution 主轨道 `Info.plist` 完整蓝图

以下 XML 片段包含后台菜单栏宿主属性（`LSUIElement`）、最低系统版本（`14.0`）、全部受保护目录与 Automation 用途说明文案，以及完整的 `Sparkle 2` 自动更新键值：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- 应用基础标识 -->
    <key>CFBundleIdentifier</key>
    <string>com.folderslice.app</string>
    <key>CFBundleName</key>
    <string>FolderSlice</string>
    <key>CFBundleDisplayName</key>
    <string>文件夹夹</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>100</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>

    <!-- 最低部署目标：锁定 macOS 14.0 (Sonoma) -->
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>

    <!-- LSUIElement 常驻菜单栏应用：不显示 Dock 图标与默认顶部菜单栏，避免抢占前台焦点 -->
    <key>LSUIElement</key>
    <true/>

    <!-- TCC 目录访问用途描述 (Files & Folders) -->
    <key>NSDesktopFolderUsageDescription</key>
    <string>文件夹夹需要读取您添加的“桌面”目录内容，用于在悬浮面板中展示缩略图、执行本地搜索及支持拖拽文件。</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>文件夹夹需要读取您添加的“文稿”目录内容，用于在悬浮面板中展示文件列表、快速预览及支持拖拽操作。</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>文件夹夹需要读取您添加的“下载”目录内容，方便您随时从屏幕边缘快速调取和整理近期下载的文件。</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>文件夹夹需要访问您添加的外置存储卷，以便在面板中浏览与拖拽外置磁盘中的项目文件。</string>
    <key>NSNetworkVolumesUsageDescription</key>
    <string>文件夹夹需要访问您主动添加的网络共享目录，用于在悬浮面板中索引与预览相关文件。</string>

    <!-- 可选自动化用途描述 (Automation / AppleEvents — 仅用于可选 Finder 活跃路径同步) -->
    <key>NSAppleEventsUsageDescription</key>
    <string>仅当您主动使用“读取当前 Finder 窗口路径”快捷功能时，文件夹夹才会请求与 Finder 通信。</string>

    <!-- Sparkle 2 自动更新配置 (Direct Distribution) -->
    <key>SUFeedURL</key>
    <string>https://updates.folderslice.app/appcast.xml</string>
    <key>SUPublicEDKey</key>
    <string>REPLACE_WITH_SPARKLE_ED25519_PUBLIC_KEY_BASE64</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUScheduledCheckInterval</key>
    <integer>86400</integer>
    <key>SUAllowsAutomaticUpdates</key>
    <true/>
</dict>
</plist>
```

> **关于 `NSInputMonitoringUsageDescription` / `NSAccessibilityUsageDescription` 的说明**：macOS 原生 TCC 对 **Input Monitoring** 与 **Accessibility** 由系统统一生成标准英文/中文隐私弹窗，并不通过 `Info.plist` 字符串键读取自定义弹窗描述（不同于 Files & Folders 或 AppleEvents），因此应用必须在 Onboarding 与内联引导卡片中主动向用户清晰阐述用途，并在构建前验证上述 `Info.plist` 键值无冗余拼写错误。

---

### 4.2 Direct Distribution 主轨道 `FolderSlice.entitlements` 蓝图

在 Hardened Runtime（`ENABLE_HARDENED_RUNTIME = YES`）下，主轨道遵循**最小 Entitlements 集原则**——**显式不开启 App Sandbox**，同时**严禁开启**破坏代码完整性的高危宽松授权：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- 显式说明：Direct Distribution 主轨道不启用 com.apple.security.app-sandbox -->

    <!-- 仅当保留“读取当前 Finder 窗口路径”可选 AppleEvents 联动时声明此项；
         Hardened Runtime 下向第三方/系统 App 发送 AppleEvents 必须具备该 Entitlement + NSAppleEventsUsageDescription。
         若某构建裁剪了 Finder 联动功能，可连同此项一并移除，使 entitlements 为纯空字典 <dict/>。 -->
    <key>com.apple.security.automation.apple-events</key>
    <true/>
</dict>
</plist>
```

#### 明确禁止的高危 / 冗余 Entitlements 核查表

| 禁止项 Entitlement Key | 禁止原因与安全风险 | 本项目处理方式 |
| :--- | :--- | :--- |
| `com.apple.security.app-sandbox` | 启用后将阻断全局 `CGEventTap` 边缘悬停、`DragToEdgeWake` 与中键拦截。 | **Direct Track 禁用**（仅在 `Phase 3` 后 `MAS Lite` 条件分支中启用）。 |
| `com.apple.security.cs.disable-library-validation` | 允许加载任意未受信任 Team ID 的动态库，带来 DLL 劫持风险并影响公证审核信任度。 | **严格禁止**。所有内嵌框架（含 `Sparkle 2`）均使用同一 Team ID 签名，完整启用 Library Validation。 |
| `com.apple.security.cs.allow-unsigned-executable-memory` | 放开内存页同时可写可执行权限，扩大内存漏洞攻击面。 | **严格禁止**。纯原生 Swift 6 / AppKit 代码无需动态生成机器码。 |
| `com.apple.security.cs.allow-jit` / `allow-dyld-environment-variables` | 允许 JIT 内存映射或环境变量注入动态库，违背最小攻击面原则。 | **严格禁止**。 |

---

### 4.3 次级评估分支对比：`MAS Lite`（Phase 3 后条件性评估）Entitlements 差异

若团队在 `Phase 3` 之后决定启动 Mac App Store（`MAS Lite`）评估分支，必须切换为独立的 Target `.entitlements` 与 `Info.plist`（移除 `SUFeedURL` / `SUPublicEDKey` / `SUEnableAutomaticChecks` 等 Sparkle 键），其权限对比如下：

| 配置项 / 能力 | Direct Track（v1.0 主线） | MAS Lite 分支（Phase 3 后评估） |
| :--- | :--- | :--- |
| `com.apple.security.app-sandbox` | 无（Non-Sandboxed） | `<true/>`（强制沙盒） |
| `com.apple.security.files.user-selected.read-write` | 不需要（由非沙盒最小书签+系统TCC管控） | `<true/>`（仅可读写用户经 `NSOpenPanel` 选中的目录） |
| `com.apple.security.files.bookmarks.app-scope` | 不需要（系统级 Security-Scoped Bookmark 直接可用） | `<true/>`（持久化跨重启访问选定目录所必需） |
| `com.apple.security.automation.apple-events` | `<true/>`（配合 `NSAppleEventsUsageDescription`） | 通常移除（App Store 审核对向 Finder 发送通用 AppleEvents 审查极严，建议在 MAS 版裁剪） |
| Sparkle 2 自动更新键 | 保留完整 `SU*` 键值 | **全部移除**（MAS 禁止内置自更新框架，更新由 App Store 接管） |
| 边缘悬停 / `DragToEdgeWake` / 中键拦截 | 完整支持 | **全部移除**，仅保留 Carbon 全局快捷键 + 菜单栏 + 面板内拖拽投递 |

---

## 5. 本地优先隐私保护架构（Local-First Privacy Architecture）

「文件夹夹（Folder Slice）」将**“用户本地文件隐私绝对不出本机”**作为不可妥协的工程红线，所有数据处理与日志系统遵循以下架构设计：

### 5.1 100% 本地离线执行边界
- **索引与元信息处理**：`FileIndexEngine` 全部目录枚举、模糊/拼音搜索索引构建、`FSEvents` / `DispatchSource` 增量监听均在客户端本地内存与 `actor` 中完成，不依赖任何云端索引服务。
- **预览与 `CreatorToolsKit` 离线执行**：`PreviewEngine`（基于 `QLThumbnailGenerator`、`QLPreviewView`、PDFKit、AVKit）以及 `Phase 3` 的 `CreatorToolsKit`（`ImageIO` / `CoreImage` 压缩转码、`Vision` 本地文字 OCR、`AVFoundation` 音视频处理）全部在本机 CPU/GPU/ANE 离线执行，严禁调用任何外部云端 OCR 或转码 API。
- **零遥测与零文件元数据上报（Zero Telemetry）**：应用内不集成任何第三方统计/埋点 SDK（如 Firebase、Mixpanel、Sentry 等），不收集、不上传用户目录结构、文件名、扩展名分布、置顶清单、前景应用切换规则或使用频次数据。

### 5.2 本地存储路径、缓存配额与一键清理机制

所有持久化状态与缓存文件严格收拢于苹果标准应用容器外对应目录（由 `StorageSettingsKit` 与 `PreviewEngine` 分别治理）：

| 数据类型 | 磁盘路径 | 负责人模块 | 隐私与清理策略 |
| :--- | :--- | :--- | :--- |
| **业务配置与书签元数据** | `~/Library/Application Support/com.folderslice.app/config.v1.json`（及历史迁移备份 `backups/`） | `StorageSettingsKit` | 仅存储 `FolderGroup`、`BookmarkRecord`、`PinnedItem`、`AppContextRule`、`TriggerConfig` 等轻量结构化配置，**不缓存文件内容正文**；原子写入（`Data.write(options: .atomic)`）防损坏。 |
| **轻量 UI 偏好** | `UserDefaults.standard`（`com.folderslice.app` plist） | `StorageSettingsKit` | 仅存窗口停靠边、主题偏好、视图缩放等非敏感 UI 状态。 |
| **缩略图磁盘缓存** | `~/Library/Caches/com.folderslice.app/thumbnails/` | `PreviewEngine` | 采用哈希命名文件存储解码后缩略图，避免目录树名明文暴露；受磁盘容量上限（如 256MB LRU 自动淘汰）与系统存储空间紧张自动回收机制约束。 |

**数据清理闭环**：
1. **单目录移除级联清理**：当用户在界面移除某个已添加的文件夹来源时，`SystemPermissionsKit` 立即调用 `stopAccessingSecurityScopedResource()` 释放内核访问句柄，`StorageSettingsKit` 从 `config.v1.json` 抹除对应 `BookmarkRecord` 及关联 `PinnedItem`，同时通知 `PreviewEngine` 清理该来源归属的缓存缩略图。
2. **设置页一键清理控制**：设置面板提供显式的**「清空缩略图缓存」**按钮（即时清理 `~/Library/Caches/com.folderslice.app/thumbnails/` 并重置内存 LRU）以及**「重置所有本地配置与历史书签」**按钮（支持选择是否自动清理 `backups/`），确保用户在分享电脑或卸载前可一键清除痕迹。

### 5.3 网络访问最小化原则（Sparkle 2 匿名更新元数据）
- 除用户可随时在设置中关闭的 **Sparkle 2 自动检查更新**（对应 `SUEnableAutomaticChecks`）外，应用主进程**不发起任何出站网络请求**。
- Sparkle 检查更新时仅通过 HTTPS GET 拉取静态 `appcast.xml`，随标准 User-Agent 携带的仅限于**应用版本号（`CFBundleShortVersionString` / `CFBundleVersion`）、macOS 系统版本与 CPU 架构（`arm64` / `x86_64`）**等最小匿名兼容元数据，不携带硬件序列号、MAC 地址、本地路径或任何用户身份标识。

### 5.4 `os.Logger` 日志路径脱敏与可观测性规范
为在排查崩溃或系统权限异常时兼顾可调试性与隐私安全，全工程 9 大模块统一遵守以下 `os.Logger`（Subsystem: `com.folderslice.app`）日志规范：
1. **强制默认私有掩码（`.private`）**：
   - 所有包含文件路径（`URL.path`）、文件名（`lastPathComponent`）、置顶条目标签、Bookmark 解析目标或前景应用窗口上下文的插值参数，必须显式使用 `\(path, privacy: .private)` 或保持 `os.Logger` 字符串插值默认私有级别（在标准运行态下，Unified Logging 输出为 `<private>`，不落盘明文路径）。
2. **公开字段仅允许脱敏哈希与错误码**：
   - 需要跨日志关联同一目录的索引性能或权限失败状态时，仅允许以 `privacy: .public` 输出：**路径的单向截断摘要**（例如 `SHA256(path)` 前 8 位十六进制字符 `dirHash=8f2a19c4`）、**文件扩展名类别**、**`NSError` Domain/Code**、**耗时（ms）**与**条目计数**。
   - **严禁**将未脱敏的用户完整目录路径或文件名写入任何导出的诊断包（Diagnostics Bundle）或崩溃上下文备注中。
