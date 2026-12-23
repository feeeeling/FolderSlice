# Mac App Store（`MAS Lite`）沙盒受限分支架构评估与裁剪决策报告（`Phase 3 F-23`）

本文档为 **文件夹夹（Folder Slice）** `Phase 3` 交付物 `F-23` 的正式架构评估报告与立项决策闭环，严格对齐 [产品与 UX 规划](./01-product-and-ux.md)、[macOS 原生技术架构](./02-native-architecture.md)、[系统权限、安全隐私与分发策略](./03-permissions-and-distribution.md) 及 [开发路线图与里程碑](./04-roadmap-and-milestones.md) §3.4。

---

## 1. 执行摘要与正式立项决策（Executive Decision）

| 评估维度 | 最终锁定决策 |
| :--- | :--- |
| **立项结论** | **维持 Direct DMG 独立分发为唯一旗舰主发行版（`Folder Slice v1.1+`）；暂不单独上架阉割版 `MAS Lite`，但全工程固化 `#if MAS_SANDBOX` 条件编译边界保持随时可零重构衍生** |
| **核心依据** | 1. **核心差异化体验冲突**：Apple `App Sandbox` 明确阻断无窗口全局 `CGEvent.tapCreate(..., options: .listenOnly)` 与 `.defaultTap`，导致「屏幕边缘悬停唤醒」与「外部拖拽文件触边唤醒（`DragToEdgeWake`）」两大核心肌肉记忆在 MAS 版中必须物理裁剪；若直接上架易引发冲着“屏幕边缘抽屉”而来的用户误购与低分差评。<br>2. **架构边界已 100% 兼容验证**：通过 `SystemPermissionsKit.MASLiteSandboxEvaluator`、`TriggerEngine`、`PanelWindowKit`、`AppCore` 与 `AppUpdateController` 中的 `#if MAS_SANDBOX` 条件编译宏，以及 `FolderSlice/FolderSlice-MASLite.entitlements` + `FolderSlice/Info-MASLite.plist` 双模板，工程已实现零重构双轨编译与全量单元测试双轨通过（`swift test -Xswiftc -DMAS_SANDBOX -Xswiftc -strict-concurrency=complete`）。<br>3. **后续触发条件**：当未来海外企业采购（MDM 仅允许 Mac App Store 渠道安装）需求达到阈值时，可直接启用 `MAS_SANDBOX` Target 并以明确的 **`Folder Slice Lite (Hotkey & Dock Strip Edition)`** 差异化命名独立上架。 |

---

## 2. `#if MAS_SANDBOX` 全模块条件编译与能力裁剪矩阵

以下 11 项能力矩阵由 `SystemPermissionsKit.MASLiteSandboxEvaluator.capabilityComparisonMatrix()` 在代码层同步建模并纳入自动化单元测试核验：

| 序号 | 能力项 | Direct DMG 主轨道（非沙盒 + 公证 + Sparkle 2） | `MAS Lite` 沙盒受限分支（`-DMAS_SANDBOX`） | 关联模块与条件编译宏 | Apple 审核条款 / 系统机制依据 |
| :---: | :--- | :--- | :--- | :--- | :--- |
| 1 | **全局屏幕边缘悬停 / 轻扫唤醒** | **完整支持**（`CGEvent.tapCreate` `.listenOnly`，仅需 Input Monitoring） | **裁剪禁用**（编译期剥离 C 回调与 `tapCreate`） | `TriggerEngine` / `SystemPermissionsKit`<br>`#if !MAS_SANDBOX` | App Sandbox 禁止全局事件监听；Guideline `2.4.5(iii)` |
| 2 | **外部拖拽文件触边唤醒（`DragToEdgeWake`）** | **完整支持**（`.leftMouseDragged` + 异步 `NSPasteboard(.drag)` 核验） | **降级替代**（仅支持拖至已显示的 `6pt` `Multi-slot` 自有边缘指示条窗口唤醒，或先按 `⌥Space` 呼出面板再拖入） | `TriggerEngine` / `PanelWindowKit`<br>`#if !MAS_SANDBOX` | 自有 `NSPanel` 窗口内的 `NSDraggingDestination` 合法可用 |
| 3 | **全局鼠标中键拦截呼出 `Quick Jump`** | **按需支持**（开启后申请 Accessibility `.defaultTap` 吞并中键） | **裁剪禁用**（自动固定为 `⌃⌥Space` Carbon 快捷键呼出 `Quick Jump`） | `TriggerEngine`<br>`#if !MAS_SANDBOX` | Guideline `2.4.5(v)` 严禁沙盒应用滥用辅助功能拦截其他应用事件 |
| 4 | **零权限全局组合快捷键（`⌥Space` / `⌃⌥Space`）** | **完整支持** | **完整保留**（作为 `MAS Lite` 首要瞬时呼出入口） | `TriggerEngine`（`CarbonHotKeyRegistrar`） | Carbon `RegisterEventHotKey` 在 App Sandbox 下完全合法 |
| 5 | **菜单栏常驻入口与 `6pt` `Multi-slot` 边缘槽位** | **完整支持** | **完整保留**（自有 `NSPanel` 内的 `NSTrackingArea` 在沙盒下不受限，可替代部分边缘悬停心流） | `AppCore` / `PanelWindowKit` | 标准 AppKit `NSStatusItem` & `NSPanel` 公共 API |
| 6 | **`.nonactivatingPanel` 双焦点契约与全屏覆盖** | **完整支持** | **完整保留** | `PanelWindowKit`（`SlicePanel`） | 公共 `NSPanel` 样式掩码，零私有 API |
| 7 | **用户目录授权与持久化书签** | **完整支持**（`NSOpenPanel` + Security-Scoped Bookmarks） | **强制沙盒级书签**（100% 依赖用户经 `NSOpenPanel` 显式选定目录 + `bookmarks.app-scope` 配对 `start/stopAccessing`） | `SystemPermissionsKit` / `FileIndexEngine` | `com.apple.security.files.user-selected.read-write` + `bookmarks.app-scope` |
| 8 | **跨应用原生拖出（`beginDraggingSession`）与拖入** | **完整支持**（同卷移动 / 跨卷复制） | **受控保留**（已授权目录内完整支持；若源文件位于未授权外部父目录则自动回退复制语义） | `DragDropKit` | Powerbox 拖拽粘贴板临时授权机制 |
| 9 | **读取当前 Finder 活跃路径（AppleEvents）** | **按需支持**（延迟触发 `NSAppleEventsUsageDescription`） | **裁剪禁用**（移除 `automation.apple-events` 权限与探针） | `SystemPermissionsKit`<br>`#if !MAS_SANDBOX` | Guideline `2.4.5(iv)` 对通用 Finder 脚本临时例外审查极严 |
| 10 | **自动更新体系** | **完整支持**（内置 `Sparkle 2` + Ed25519 验签） | **裁剪移除**（不链接 `Sparkle.framework`，移除全部 `SU*` 键值，由 App Store 托管更新） | `FolderSlice`（`AppUpdateController`）<br>`#if canImport(Sparkle) && !MAS_SANDBOX` | Guideline `2.5.2` 严禁内置自更新代码或框架 |
| 11 | **本地创作者工具集（图片/WebP/OCR/音视频）** | **完整支持**（100% 离线） | **完整保留**（所有转换产物均落盘于用户已授权的目标书签目录内） | `CreatorToolsKit` | 纯系统内置 `ImageIO` / `Vision` / `AVFoundation` 离线框架 |

---

## 3. Entitlements 与 `Info.plist` 双轨配置对比

工程仓库同时维护主线签名权限/配置 `FolderSlice/FolderSlice.entitlements` + `FolderSlice/Info.plist` 与沙盒评估模板 `FolderSlice/FolderSlice-MASLite.entitlements` + `FolderSlice/Info-MASLite.plist`，并由 `SystemPermissionsKitTests` 自动执行合规断言审计：

| 配置文件 / 键名 | Direct DMG 主轨道（`FolderSlice.entitlements` / `Info.plist`） | `MAS Lite` 评估分支（`FolderSlice-MASLite.entitlements` / `Info-MASLite.plist`） |
| :--- | :--- | :--- |
| `com.apple.security.app-sandbox` | **禁止出现**（非沙盒） | `<true/>`（**必需**） |
| `com.apple.security.files.user-selected.read-write` | 不需要 | `<true/>`（**必需**，配合 `NSOpenPanel`） |
| `com.apple.security.files.bookmarks.app-scope` | 不需要 | `<true/>`（**必需**，跨重启恢复目录访问） |
| `com.apple.security.network.client` | 无（仅 Sparkle 更新时按需访问 HTTPS Appcast） | **不声明**（100% 零网络权限纯离线应用，提升 MAS 隐私标签纯净度） |
| `com.apple.security.automation.apple-events` | `<true/>` | **移除** |
| `com.apple.security.cs.disable-library-validation` | **严格禁止** | **严格禁止** |
| `Info.plist`: `SUFeedURL` / `SUPublicEDKey` / `SUEnableAutomaticChecks` | **保留** | **全部移除** |
| `Info.plist`: `NSAppleEventsUsageDescription` | **保留** | **移除** |

---

## 4. 本地编译与自动化审计验证命令

研发与发布工程师可随时执行以下命令验证 `MAS_SANDBOX` 条件分支的 Swift 6 严格并发编译兼容性与 Plist 审计测试：

```bash
# 1. 验证 Direct 主轨道与 MAS_SANDBOX 受限分支均在 Swift 6 严格并发下 52/52 全量单元测试通过
cd Packages/FolderSliceCore
swift test -Xswiftc -strict-concurrency=complete
swift test -Xswiftc -DMAS_SANDBOX -Xswiftc -strict-concurrency=complete

# 2. 使用 FolderSlice-MASLite.entitlements 与 Info-MASLite.plist 验证 Xcode MAS_SANDBOX Release 构建
xcodebuild -project FolderSlice.xcodeproj -scheme FolderSlice -configuration Release \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS="MAS_SANDBOX" \
  CODE_SIGN_ENTITLEMENTS="FolderSlice/FolderSlice-MASLite.entitlements" \
  INFOPLIST_FILE="FolderSlice/Info-MASLite.plist" build
```
