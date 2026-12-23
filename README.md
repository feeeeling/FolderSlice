# 文件夹夹（Folder Slice）— macOS 原生边缘悬浮文件工作台

<p align="center">
  <img src="./assets/folder-slice-demo.gif" width="100%" alt="Folder Slice — macOS 原生边缘悬浮文件工作台真实桌面演示" />
</p>

<p align="center">
  <a href="https://github.com/feeeeling/FolderSlice/releases/latest"><strong>⬇ 下载最新安装包 (FolderSlice-v1.1.0.dmg)</strong></a>
  &nbsp;·&nbsp;
  <span>Swift 6 + SwiftUI + AppKit 原生</span>
  &nbsp;·&nbsp;
  <span>macOS 14.0+</span>
</p>

**文件夹夹（Folder Slice）** 是一款专为 macOS 设计的原生高效文件快速访问与双向拖拽工作台。它通过屏幕边缘悬停唤醒、拖拽文件至边缘唤醒（`DragToEdgeWake`）、零权限全局快捷键与非激活态悬浮面板，让创作者、设计师、工程师与高频办公用户在任何应用全屏或前台工作时，无需切换至 Finder 即可瞬间调取常用目录、快速预览多格式文件并直接拖拽投递至目标应用。

> **当前工程进度声明（`Phase 0` ~ `Phase 3` 全路线图完结版 `v1.1.0` 已就绪）**：本仓库已完成全部四阶段开发路线图，在 `Phase 0`（底层架构与权限/双焦点原型）、`Phase 1`（MVP 核心闭环版 `v0.5.0`）及 `Phase 2`（专业体验与多屏/上下文感知版 `v1.0.0 RC`）基础上，全面交付 **`Phase 3` 本地创作者工具与生态扩展版（`v1.1.0`，Build `1100`）**：
> - **多屏拓扑、四边 Multi-slot 停靠、前景应用感知与扩展预览（`Phase 2` `F-13` ~ `F-20`）**：多显示器外侧物理边缘片段过滤、逐屏全屏独立免打扰、刘海屏与 `macOS 15` 窗口平铺避让；四边 `6pt` Multi-slot 停靠条、`Pin to Desktop` 双层级、前景应用 `Bundle ID` 自动切组、`Quick Jump` 径向菜单、多维叠加筛选（含超大目录后台渐进 `xattr` 标签回填）；智能编码文本/结构化 Markdown/`.srt`/`.vtt`/MIDI 试听/Camera RAW/`.fcpbundle` 只读包检视、`600ms` 弹簧加载文件夹、iCloud `NSFilePromiseProvider` 按需拖出，以及 Direct DMG + `Sparkle 2` 自动更新链路。
> - **100% 本地离线创作者工具套件（`Phase 3` `F-21`）**：基于系统原生 `ImageIO` / `CoreImage` / 纯 Swift 6 RFC 9649 `VP8L` 编码器实现全离线批量图片压缩与格式转换（`WebP` / `JPEG` / `HEIC` / `PNG`）、长边 `1920px` 降采样与 EXIF/GPS 隐私元数据剥离（同目录自动生成不覆盖源文件）；基于 `Vision`（`VNRecognizeTextRequest`）实现离线中英混合图片文字 OCR（自动写入系统剪贴板 + 面板内非模态可选中文本卡片 + `Space` 预览顶栏一键提取按钮）；基于 `AVFoundation` 实现离线提取纯音频（`.m4a`）、视频转轻量动图（`.gif`）、`H.264 1080p` / `HEVC 720p` 视频压缩与编解码元数据卡片检视，全异步后台执行并支持随时取消与 `.part.` 临时文件零残留清理。
> - **VoiceOver 无障碍闭环、中英双语即时切换与深度性能调优（`Phase 3` `F-22`）**：补全核心控件 `accessibilityLabel` / `accessibilityHint` 与 AppKit `NSAccessibility` 动作覆写（`accessibilityPerformPress`、`accessibilityPerformShowMenu` 响应 `VO+Shift+M`），新增键盘快捷上下文菜单（`⌃Return` / `⇧F10` / `⌘⇧M`）与分组循环切换（`⌃Tab` / `⌃⇧Tab`），打通 `"快捷键唤醒 -> 搜索过滤 -> Space 预览 -> 右键菜单/创作者工具"` 全键盘与读屏无障碍流程；提供 `Localizable.xcstrings`（`zh-Hans` / `en`）及应用内免重启中英双语实时切换；采用 `CreatorToolsExecutor` 按需懒加载、`SystemFileIconCache` 类型图标缓存、`DispatchSourceMemoryPressure` 系统内存压力自动瘦身与 Mach `task_vm_info.phys_footprint` 实时诊断，严守空闲 `< 60MB` 与热唤醒 `< 50ms` 预算。
> - **Mac App Store（`MAS Lite`）沙盒受限分支评估与条件编译隔离（`Phase 3` `F-23`）**：完成 `#if MAS_SANDBOX` 条件编译隔离（自动剥离 `CGEventTap`、全局修饰键监听、Finder AppleEvents、`Sparkle 2` 及沙盒不适用的 Input Monitoring / Accessibility 引导 UI，保留零 TCC 热键、菜单栏、`6pt` Multi-slot 窗口边缘唤醒、双焦点悬浮面板、App-Scoped Bookmarks 与全套离线创作者工具）、`FolderSlice-MASLite.entitlements` + `Info-MASLite.plist` 沙盒模板、`MASLiteSandboxEvaluator` 自动化合规审计器及正式评估报告 [06-mas-lite-sandbox-evaluation.md](./docs/06-mas-lite-sandbox-evaluation.md)。
>
> **常用构建与验证命令**：
> - 运行全量 Swift 6 严格并发单元测试（9 大模块 52 项测试）：`cd Packages/FolderSliceCore && swift test -Xswiftc -strict-concurrency=complete`
> - 运行 `MAS_SANDBOX` 沙盒受限分支全量 Swift 6 单元测试：`cd Packages/FolderSliceCore && swift test -Xswiftc -DMAS_SANDBOX -Xswiftc -strict-concurrency=complete`
> - 一键构建 `Phase 3 (v1.1.0)` Direct DMG、VM 测试包、Appcast 与签名/Entitlements/本地化审计：`./scripts/build-release-dmg.sh Release`（产物输出至 `dist/FolderSlice.app`、`dist/FolderSlice-v1.1.0.dmg`、`dist/FolderSlice-Phase3-VM.zip` 与 `dist/appcast.xml`）
> - 一键构建供 Mac 虚拟机实测的应用包：`./scripts/build-for-vm.sh Release`
> - 单独执行代码签名、Hardened Runtime、多语言资源与禁用高危 Entitlements 核验：`./scripts/verify-release-gatekeeper.sh dist/FolderSlice.app dist/FolderSlice-v1.1.0.dmg`
> - Mac 虚拟机内一键重置 TCC 与配置状态：`./scripts/vm-tcc-reset.sh all`

---

## 1. 执行摘要与核心架构决策（Executive Overview）

| 维度 | 最终锁定决策 | 核心依据与说明 |
| :--- | :--- | :--- |
| **产品定位** | 长期结构化文件夹入口 + 瞬时边缘呼出 + 原生快速预览 + 双向拖拽工作台 | 解决跨应用高频调取/投递文件时反复切换 Finder 打断心流的核心痛点，详见 [产品与 UX 规划](./docs/01-product-and-ux.md) |
| **最低系统基线** | **`macOS 14.0` (Sonoma)** | 完整支持 SwiftUI `@Observable`、`SMAppService.mainApp`、`QLThumbnailGenerator` 现代并发 API 与 Swift 6 SDK |
| **高版本条件适配** | **`macOS 15` (Sequoia)** / **`macOS 26` (Tahoe)** (`#available`) | `macOS 15` 适配原生窗口平铺（Window Tiling）边缘热区避让；`macOS 26` 使用 `@available(macOS 26, *)` 适配 Liquid Glass 视觉材质与新版 TCC 提示，保留 `NSVisualEffectView` 回退 |
| **主技术栈（硬约束）** | **Swift 6（`SWIFT_STRICT_CONCURRENCY = complete`）+ SwiftUI + AppKit 混合架构** | 明确否决 Electron、Tauri、Flutter、React Native 及 Mac Catalyst 作为主技术栈；AppKit 掌控 `NSPanel` 双焦点、`CGEventTap`、`NSDraggingSource` 与 `QLPreviewView`，SwiftUI 负责列表/网格/设置与定制预览视图 |
| **主分发轨道（v1.0）** | **Direct DMG 独立分发**：非沙盒 + Developer ID 签名 + Hardened Runtime + Apple Notarization + **Sparkle 2** | 边缘轨迹监听与 `DragToEdgeWake` 依赖 `CGEvent.tapCreate(..., options: .listenOnly)`，且跨目录无摩擦双向拖拽需自由文件访问能力；Mac App Store (`MAS Lite`) 仅作为 `Phase 3` 之后的条件性受限评估分支 |
| **持久化引擎** | **版本化原子 JSON（`Codable` + `Data.write(options: .atomic)`）+ `UserDefaults`** | 唯一锁定 `StorageSettingsKit` 持久化方案（明确不采用 SwiftData / SQLite / GRDB）；业务配置落盘 `~/Library/Application Support/com.folderslice.app/config.v1.json`，缩略图缓存落盘 `~/Library/Caches/com.folderslice.app/thumbnails/` |
| **性能与资源预算** | 冷启动 `< 400ms`；热触发首帧 `< 50ms`（冷目录 `< 120ms`）；10,000 文件扫描与首屏 `< 300ms`；空闲内存 `< 60MB`；预览峰值 `< 250MB`；空闲 CPU `< 0.5%` | 保障作为 `LSUIElement` 常驻工具的瞬时响应与极低驻留开销 |

---

## 2. 按角色划分的文档导航表（Role-Based Document Navigation）

请根据团队职责按以下路径阅读规划文档（所有跨文档引用均为无锚点相对路径，保障结构清晰可追溯）：

| 目标角色 | 必读文档（按推荐顺序） | 核心关注点与使用目的 |
| :--- | :--- | :--- |
| **产品经理 / UX 设计师** | 1. [01-product-and-ux.md](./docs/01-product-and-ux.md)<br>2. [04-roadmap-and-milestones.md](./docs/04-roadmap-and-milestones.md) | 核对目标用户工作流、P0/P1/P2 功能拆解、边缘/拖拽/`Quick Jump` 交互状态机、12+ 类边界场景预期行为及分阶段切片节奏 |
| **技术架构师 / Tech Lead** | 1. [02-native-architecture.md](./docs/02-native-architecture.md)<br>2. [03-permissions-and-distribution.md](./docs/03-permissions-and-distribution.md)<br>3. [04-roadmap-and-milestones.md](./docs/04-roadmap-and-milestones.md)<br>4. [06-mas-lite-sandbox-evaluation.md](./docs/06-mas-lite-sandbox-evaluation.md) | 审查 SwiftUI/AppKit 边界契约、9 大模块 DAG 与 Protocol 接口、Swift 6 并发隔离、原子 JSON Schema、TCC 与分发权衡决策、`MAS Lite` 沙盒受限分支评估结论 |
| **macOS 客户端工程师** | 1. [02-native-architecture.md](./docs/02-native-architecture.md)<br>2. [01-product-and-ux.md](./docs/01-product-and-ux.md)<br>3. [03-permissions-and-distribution.md](./docs/03-permissions-and-distribution.md)<br>4. [04-roadmap-and-milestones.md](./docs/04-roadmap-and-milestones.md) | 依据 `FolderSlice.xcodeproj` + `Packages/FolderSliceCore` 布局初始化工程，严格遵循双焦点契约、`QLPreviewView` 独立子窗体与 `beginDraggingSession` 实现各阶段交付物 |
| **QA / 发布与安全工程师** | 1. [05-mac-vm-verification-plan.md](./docs/05-mac-vm-verification-plan.md)<br>2. [03-permissions-and-distribution.md](./docs/03-permissions-and-distribution.md)<br>3. [04-roadmap-and-milestones.md](./docs/04-roadmap-and-milestones.md)<br>4. [06-mas-lite-sandbox-evaluation.md](./docs/06-mas-lite-sandbox-evaluation.md) | 搭建 Mac VM 5 大基线快照（`Snapshot A`~`E`），执行 `TC-PERM` / `TC-WIN` / `TC-PREV` / `TC-DRAG` 验收矩阵与签名/公证/Sparkle 2/`MAS Lite` 合规核验，把控阶段 Go/No-Go 退出门禁 |

---

## 3. 统一术语、架构不变式与权限契约速查

### 3.1 核心术语表（Unified Glossary）

| 术语 / 标识符 | 定义与工程约束说明 |
| :--- | :--- |
| **`文件夹夹` / `Folder Slice`** | 产品中文名与英文名；工程命名空间前缀为 `FolderSlice`，示例 Bundle ID 占位符为 `com.folderslice.app` |
| **`LSUIElement`** | `Info.plist` 配置项（设为 `YES`），使应用作为菜单栏常驻工具运行，不在 Dock 栏显示图标，仅在打开设置窗体时按需切换激活策略 |
| **`Dual Focus Contract`（双焦点契约）** | 被动悬停/拖拽态下 `SlicePanel`（`NSPanel`）配置 `.nonactivatingPanel`、`becomesKeyOnlyIfNeeded = true` 与初始焦点锁 `allowKeyFocus = false`（`override var canBecomeKey: Bool { allowKeyFocus }`，通过 `orderFrontRegardless()` 呈现，严禁调用 `NSApp.activate(ignoringOtherApps:)`），绝不抢占前序 App 菜单栏与输入光标；点击搜索或内联重命名区时，由 `SlicePanel.sendEvent(_:)` 在 `.leftMouseDown` 命中文本输入区后预置 `allowKeyFocus = true` 并调用 `panel.makeKey()` 接收键盘输入；退出键入态返回被动悬浮时，先执行 `makeFirstResponder(nil)`、置 `allowKeyFocus = false` 并调用 `orderOut(nil)` + `orderFrontRegardless()` 令 WindowServer 立即将键盘焦点归还前序应用（若同步收起面板则直接 `orderOut(nil)`；严禁直接调用 `panel.resignKey()`） |
| **`DragToEdgeWake`** | 用户从外部应用（如 Finder、桌面）按住左键拖拽文件（`.leftMouseDragged`）触碰设定屏幕边缘热区时，由 `TriggerEngine` 自动唤醒滑出面板以承接文件投递 |
| **`Quick Jump`** | 在 `Phase 2` 引入的鼠标中键拦截或指定触发角呼出的径向/快捷分组切换菜单；若未授予 `Accessibility` 权限则降级为常规快捷键呼出 |
| **`Pin to Desktop`** | 面板固定模式（`Phase 2`），允许用户将面板钉在桌面或屏幕角落保持常驻显示，不随鼠标移出自动收起 |
| **`Spring-loaded Folder`（弹簧加载）** | 拖拽文件悬停在面板内某个文件夹上方达到驻留阈值时，自动展开/进入该子目录以便直接投入深层目录（`Phase 2`） |
| **`QLPreviewView` 独立子面板** | `PreviewEngine` 托管的独立 `.nonactivatingPanel` 预览子窗体，用于通用格式预览及 `Space` 键快速查看；**显式禁用 `QLPreviewPanel.shared()`** 以避免 `LSUIElement` 下 First Responder 焦点混乱 |
| **`beginDraggingSession`** | `DragDropKit` 强制采用的 AppKit `NSDraggingSource` 原生拖出接口（写入 `public.file-url`，仅对未本地化 iCloud 占位或导出流使用 `NSFilePromiseProvider`）；**显式禁用 SwiftUI `.onDrag`** |
| **Security-Scoped Bookmarks** | 即使在非沙盒 Direct DMG 主轨道下，仍用于持久化授权用户显式添加的目录，记录 `BookmarkRecord` 并遵循最小权限原则，不强制请求 Full Disk Access |

### 3.2 触发器 -> 原生 API -> TCC 权限映射速查

所有模块与文档必须严格遵守下表（完整权限策略与降级交互见 [系统权限、安全隐私与分发策略](./docs/03-permissions-and-distribution.md)）：

| 触发 / 感知能力 | 核心原生 API | 所需 TCC 权限 | 拒权 / 撤权后降级行为 |
| :--- | :--- | :--- | :--- |
| 屏幕边缘悬停唤醒（Edge Hover） | `CGEvent.tapCreate(..., options: .listenOnly)` 监听 `.mouseMoved` | **Input Monitoring**（`CGPreflightListenEventAccess`） | 自动停用边缘悬停，回退至全局快捷键 + 菜单栏 |
| 拖拽文件至屏幕边缘唤醒（`DragToEdgeWake`） | `CGEvent.tapCreate(..., options: .listenOnly)` 监听 `.leftMouseDragged` | **Input Monitoring**（`CGPreflightListenEventAccess`） | 同上，提示用户可通过快捷键呼出面板后再拖入 |
| 全局组合快捷键（如 `⌥Space`） | Carbon `RegisterEventHotKey` | **零 TCC 权限** | 始终可用（作为核心无权限保底入口） |
| 鼠标中键拦截 / 双击修饰键 / `Quick Jump` 拦截 | `CGEvent.tapCreate(..., options: .defaultTap)`（需拦截吞掉原始事件） | **Accessibility**（`AXIsProcessTrustedWithOptions`） | 降级为仅允许常规快捷键打开 `Quick Jump` |
| 前景应用感知自动切换分组 | `NSWorkspace.shared.frontmostApplication` + `didActivateApplicationNotification` | **零 TCC 权限** | 始终可用 |
| 菜单栏常驻入口 | `NSStatusBar` / `NSStatusItem` | **零 TCC 权限** | 始终可用 |
| 用户目录访问（桌面/文稿/下载/外置卷） | `NSOpenPanel` + Security-Scoped Bookmarks | **Files & Folders**（按需首次提示，**不强制 Full Disk Access**） | 失效或未授权目录在界面展示非阻塞解锁修复引导条 |

---

## 4. 九大工程模块速查表（9-Module Quick Reference）

工程采用 `FolderSlice.xcodeproj`（主 App Target `FolderSlice` + `FolderSliceUITests`）与本地 Swift Package `Packages/FolderSliceCore` 组织以下 9 个无环依赖模块（详细契约与 DAG 见 [macOS 原生技术架构](./docs/02-native-architecture.md)）：

| 序号 | 标准模块名 | 核心职责边界 | 主要涵盖阶段 |
| :---: | :--- | :--- | :---: |
| 1 | **`AppCore`** | `LSUIElement` 菜单栏宿主、设置窗体激活策略切换、单实例守护（`NSRunningApplication`）、依赖注入、主协调状态机、前景应用上下文切换规则引擎；定义 `AppUpdateCoordinating` 协议（由主 App Target `FolderSlice` 中的 `AppUpdateController` 桥接 `Sparkle 2`，保持 `Packages/FolderSliceCore` 无环 DAG） | `Phase 0` ~ `Phase 3` |
| 2 | **`TriggerEngine`** | 屏幕边缘/热区滞后与驻留状态机、`DragToEdgeWake`、多屏外侧物理边缘几何拓扑与 Quartz/AppKit 坐标转换、刘海与 `macOS 15` Window Tiling 避让、`CGEventTap`/Carbon 热键、`Quick Jump` 触发 | `Phase 0` ~ `Phase 2` |
| 3 | **`PanelWindowKit`** | AppKit `NSPanel`（`.nonactivatingPanel` 双焦点控制器）、四边停靠 / 自由悬浮 / Multi-slot / `Pin to Desktop`、Spaces 与全屏附着、`NSHostingView` 桥接、Light/Dark 与 `NSVisualEffectView`/Liquid Glass 材质、VoiceOver 无障碍完善 | `Phase 0` ~ `Phase 3` |
| 4 | **`FileIndexEngine`** | 异步目录枚举与元信息预取、`FSEvents` + `DispatchSource` 防抖监听、内存模糊/拼音搜索、高级筛选与排序、10k+ 大目录并发取消与代际令牌（Generation Token）、iCloud 占位与外置卷容错 | `Phase 1` ~ `Phase 2` |
| 5 | **`PreviewEngine`** | `QLThumbnailGenerator` LRU 缩略图管线、悬停防抖轻量预览协调器、`Space` 独立非激活预览子面板（`QLPreviewView` + Markdown / `.srt` / 音视频 / PDF / `.fcpbundle` 专用宿主，禁用 `QLPreviewPanel.shared()`） | `Phase 1` ~ `Phase 2` |
| 6 | **`DragDropKit`** | AppKit `NSDraggingSource`（`beginDraggingSession`，禁用 `.onDrag`）/ `NSDraggingDestination` 桥接、`public.file-url` 与 `NSFilePromiseProvider`、弹簧加载文件夹、同卷移动/跨卷复制判定、同名冲突策略与 `trashItem` 删除安全 | `Phase 1` ~ `Phase 2` |
| 7 | **`SystemPermissionsKit`** | TCC 权限探针（`CGPreflightListenEventAccess` / `AXIsProcessTrustedWithOptions`）、Security-Scoped Bookmarks 创建/恢复/失效修复、首次引导与运行期撤权降级状态机、MAS Lite 受限分支评估 | `Phase 0` ~ `Phase 3` |
| 8 | **`StorageSettingsKit`** | 版本化原子 JSON（`Codable` + `.atomic`，`config.v1.json` 与 `backups/`）存储全部业务配置与分组/置顶/规则快照，`UserDefaults` 存储轻量 UI 偏好，支持 `schemaVersion` 迁移与回滚 | `Phase 1` |
| 9 | **`CreatorToolsKit`** | 本地离线创作者工具集：批量图片压缩与格式转换（`ImageIO` / `CoreImage`）、本地文字 OCR（`Vision`）、音视频快捷转码与元数据提取（`AVFoundation`） | `Phase 3` |

---

## 5. 四阶段开发路线图总览（4-Phase Roadmap Summary）

详细的功能切片、工程交付物、Go/No-Go 量化退出标准与依赖路径请见 [开发路线图与里程碑](./docs/04-roadmap-and-milestones.md)，对应的 Mac VM 验证体系见 [Mac VM 自动化与人工验证方案](./docs/05-mac-vm-verification-plan.md)。

| 阶段 | 标准阶段名称 | 核心目标与关键产出 | 对应主责模块 |
| :---: | :--- | :--- | :--- |
| **`Phase 0`** | **架构原型与权限验证期（Foundation & Permissions Spike）** | 跑通工程骨架、`.nonactivatingPanel` 双焦点与全屏覆盖、`CGEventTap`（含 `DragToEdgeWake`）与 Carbon 热键、TCC 探针与 Mac VM 基线快照，消除最高技术风险 | `AppCore`、`PanelWindowKit`、`TriggerEngine`、`SystemPermissionsKit` |
| **`Phase 1`** | **MVP 核心闭环版（MVP Core Loop / v0.5 Alpha）** | 完成“边缘/快捷键呼出 -> 悬浮浏览/拼音搜索 -> 悬停/`Space` 预览 -> 双向拖拽与冲突安全保护 -> 原子 JSON 持久化与首次 TCC 引导”完整 P0 闭环 | `TriggerEngine`、`PanelWindowKit`、`StorageSettingsKit`、`FileIndexEngine`、`PreviewEngine`、`DragDropKit`、`AppCore`、`SystemPermissionsKit` |
| **`Phase 2`** | **专业体验与多屏/上下文感知版（Pro Experience & Multi-Display / v1.0 RC）** | 攻克多屏外边缘过滤、刘海与 `macOS 15` Window Tiling 避让、Multi-slot 停靠与 `Pin to Desktop`、前景应用自动切组、`Quick Jump`、高级筛选、Markdown/`.srt`/MIDI/RAW/`.fcpbundle` 扩展预览、弹簧加载与 iCloud Promise，并完成签名公证与 Sparkle 2 发布链路 | `TriggerEngine`、`AppCore`、`PanelWindowKit`、`FileIndexEngine`、`PreviewEngine`、`DragDropKit` |
| **`Phase 3`** | **本地创作者工具与生态扩展版（Creator Tools & Polish / v1.1+）** | 交付全本地图片压缩/OCR/音视频快捷工具（P2）、VoiceOver 无障碍与多语言本地化及性能深调（P1），并完成 `MAS Lite` 沙盒受限分支的可行性与裁剪评估（P2） | `CreatorToolsKit`、`PanelWindowKit`、`AppCore`、`SystemPermissionsKit` |

---

## 6. 立即启动编码前置条件检查表（Ready-to-Code Checklist）

在研发团队运行 `git init` 或创建 `FolderSlice.xcodeproj` 之前，请逐项确认以下前置条件已全部锁定，无需再做架构级补充决策：

- [ ] **产品与 UX 契约锁定**：已审阅 [01-product-and-ux.md](./docs/01-product-and-ux.md) 中的 P0/P1/P2 边界、交互状态机及 12+ 类边界场景预期行为，确认无阻塞性 UX 未决项。
- [ ] **工程骨架与编译基线锁定**：确认按 [02-native-architecture.md](./docs/02-native-architecture.md) 创建 `FolderSlice.xcodeproj`（主 App Target `FolderSlice` + `FolderSliceUITests`）与 `Packages/FolderSliceCore/Package.swift`（9 个 Library Targets + 对应单元测试 Targets），并锁定 `MACOSX_DEPLOYMENT_TARGET = 14.0`、`SWIFT_VERSION = 6.0`、`SWIFT_STRICT_CONCURRENCY = complete`、`ENABLE_HARDENED_RUNTIME = YES`。
- [ ] **架构不变式对齐**：全体工程师明确遵守：
  1. 双焦点契约（禁用 `NSApp.activate(ignoringOtherApps:)`，支持 `SlicePanel.sendEvent(_:)` 文本点击预钩子，退出键入态使用 `allowKeyFocus = false` + `orderOut(nil)`/`orderFrontRegardless()` 而非直接调用 `panel.resignKey()`）；
  2. `PreviewEngine` 使用独立 `.nonactivatingPanel` + `QLPreviewView`（禁用 `QLPreviewPanel.shared()`）；
  3. `DragDropKit` 使用 `NSDraggingSource.beginDraggingSession`（禁用 SwiftUI `.onDrag`）；
  4. `StorageSettingsKit` 仅使用版本化原子 JSON（`config.v1.json`）+ `UserDefaults`（不引入 SwiftData/SQLite/GRDB）。
- [ ] **签名、公证与自动更新凭证就绪**：已具备有效 Apple Developer Program 账号、`Developer ID Application` 证书、App-Specific Password / App Store Connect API Key（用于 `xcrun notarytool`），以及已生成 Sparkle 2 EdDSA 公私钥对并确定 `SUFeedURL` 与 `SUPublicEDKey` 占位配置；确认由 `FolderSlice` 主 App Target 链接 `Sparkle 2` 并通过 `AppUpdateController` 实现 `AppCore.AppUpdateCoordinating` 协议（详见 [03-permissions-and-distribution.md](./docs/03-permissions-and-distribution.md)）。
- [ ] **TCC 文案与 Entitlements 模板就绪**：确认 `Info.plist` 中的 `LSUIElement = YES`、文件夹访问说明及 `NSAppleEventsUsageDescription`（延迟按需触发）与 Hardened Runtime `.entitlements` 最小权限模板已核验无误。
- [ ] **Mac VM 验证环境就绪**：本地 Mac 虚拟机（Apple `Virtualization.framework` / UTM / Parallels / Tart）已按 [05-mac-vm-verification-plan.md](./docs/05-mac-vm-verification-plan.md) 准备就绪，能够拉起 `Snapshot A`~`E`（覆盖 `macOS 14.0`、`macOS 15` 及可用条件下的 `macOS 26`）以承接 `Phase 0` 权限与多屏 Spike 验证。
