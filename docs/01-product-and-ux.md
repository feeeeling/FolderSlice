# 产品与用户体验规划（Product & UX Specification）— 文件夹夹 (Folder Slice)

> **文档归属**：Milestone 1（R1 产品与功能规划）  
> **适用基线**：最低部署目标 `macOS 14.0` (Sonoma)，条件适配 `macOS 15` (Sequoia) 与 `macOS 26` (Tahoe)  
> **技术栈基线**：纯原生 `Swift` 6 + `SwiftUI` + `AppKit` 混合架构（主分发轨道：Direct Distribution / Developer ID + Notarization）  
> **关联文档**：[返回总览 (README)](../README.md) ｜ [原生技术架构设计](./02-native-architecture.md) ｜ [系统权限、隐私与分发策略](./03-permissions-and-distribution.md) ｜ [开发路线图与里程碑](./04-roadmap-and-milestones.md) ｜ [Mac VM 验证与验收计划](./05-mac-vm-verification-plan.md)

---

## 1. 产品定位与竞品差异分析

### 1.1 核心痛点与产品使命

在 macOS 的多窗口创作、开发与办公流中，用户平均每小时需要执行数十次“从某个目录取文件 -> 预览确认 -> 拖入或插入当前工作软件”或“将当前产出/下载文件归档回指定目录”的操作。原生 Finder 虽然功能完备，但在高频跨应用流转中存在三个结构性断点：

1. **心流打断（Context Switching Tax）**：通过 `⌘Tab` 或 Dock 切回 Finder 会抢占当前工作应用的前台激活状态与系统菜单栏，多 Finder 窗口堆叠时极易迷失目标目录。
2. **中转与结构割裂**：系统桌面（Desktop）与下载（Downloads）文件夹很快沦为杂乱堆场；临时中转架工具仅解决“临时抓一把文件”，却无法承载**长期结构化文件夹入口**。
3. **浏览—筛选—投递链路过长**：要在深层项目目录中按颜色标签/拼音快速定位素材、看清 `.srt` 字幕或 `.fcpbundle` 包内容，再精确拖入 Final Cut Pro、Figma、Word 或浏览器上传框，往往需要多步窗口缩放与并排拖拽。

**产品定位**：  
**「文件夹夹」（英文：`Folder Slice`）** 是一款常驻 macOS 菜单栏（`LSUIElement`）的**轻量级非激活态文件空间切面与双向拖拽中枢**。它把用户高频使用的本地文件夹“切片”并悬停在屏幕边缘或快捷键之后：
- **零打断呼出**：鼠标触碰屏幕外侧边缘、拖拽文件触边唤醒（`DragToEdgeWake`）或按下全局热键即可滑出，**默认不抢占前台应用输入焦点与顶部菜单栏**；
- **长期结构化组织**：支持多分组 Tab、前置置顶条目（Pinned Items）与前景应用 `Bundle ID` 自动切换目录上下文；
- **原生级极速预览与双向拖拽**：内建独立非激活 QuickLook 子面板与专用富媒体渲染器，并基于 AppKit 原生拖拽会话实现零丢帧拖出至第三方应用与安全防覆盖拖入归档。

### 1.2 竞品对比与差异化矩阵

| 对比维度 | macOS Finder | Raycast File Search | Yoink / Dropshelf | Dropzone | **文件夹夹 (`Folder Slice`)** |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **核心产品隐喻** | 全功能文件管理器（独立主应用） | 键盘启动器 + 文件搜索列表 | 临时文件暂存架（Shelf） | 快捷动作面板 + 拖拽投递目标 | **常驻非激活目录切片 + 双向拖拽工作台** |
| **长期结构化目录** | 完整目录树，但每次需切窗口或重开 Tab | 偏一次性搜索，缺少常驻目录面板与直观层级浏览 | 仅暂存零散文件指针，无目录浏览与分组 Tab | 偏预设动作格子，不适合浏览多层级动态目录 | **多分组 Tab + 多源目录绑定 + 置顶条 + `FSEvents` 实时刷新** |
| **心流与焦点控制** | 强制激活 Finder，抢占键盘与菜单栏 | 居中弹出输入框，强制抢占键盘焦点 | 非激活态悬浮窗，但无完整键盘/预览联动 | 下拉面板，偏一次性动作触发 | **严格双焦点契约**：被动浏览/拖拽零焦点窃取；仅搜索/重命名进入可控 `KeyFocused` 并无感归还 |
| **呼出方式丰富度** | Dock / `⌘Tab` / 桌面点击 | 快捷键为主 | 拖拽启动或快捷键呼出 | 菜单栏图标或拖拽至顶栏 | **四边外缘悬停/轻扫 + `DragToEdgeWake` + 零权限全局热键 + Quick Jump 径向菜单 + 菜单栏** |
| **快速预览深度** | 完整 `Space` QuickLook（但受限于切出窗口） | 侧栏简易文本/图片元信息预览 | 极简缩略图，无多页/字幕/工程包预览 | 无内置深度预览 | **悬停预览 (250ms) + 独立 `QLPreviewView` 空格面板**（含视频进度、PDF 翻页、Markdown、`.srt`、MIDI、`.fcpbundle` 只读检视） |
| **前景应用上下文感知** | 无 | 有限扩展，文件列表不随前景 App 切目录 | 无 | 无 | **基于 `NSWorkspace` `Bundle ID` 自动切换分组**（如进 FCP 切素材库、进 Xcode 切资源夹） |
| **双向拖拽与安全性** | 原生完整支持，但需先并排窗口 | 仅支持单向拖出或动作打开 | 优秀的中转站，但缺少按卷判定归档与冲突细粒度策略 | 侧重将文件拖入预设网格动作 | **AppKit `beginDraggingSession` 原生拖出 + 拖入智能同卷移动/跨卷复制 + 弹簧加载文件夹 + `trashItem` 安全防覆盖** |
| **多屏与新系统适配** | 系统级原生 | 居中跟随屏幕 | 支持多屏边缘，但无外侧物理边缘过滤精细拓扑 | 依附菜单栏单屏为主 | **多屏外侧物理边缘过滤 + 刘海避让 + `macOS 15` 窗口平铺防冲突 + `macOS 26` 条件材质** |

---

## 2. 目标用户画像与端到端核心工作流

### 2.1 画像一：视频剪辑 / 自媒体创作者（Video Editor & Creator）

- **典型背景**：使用 Final Cut Pro、DaVinci Resolve、Premiere Pro 与剪映专业版，同时管理海量 B-roll 素材、片头模版、转场音效、封面图与 `.srt` 字幕文件。
- **核心痛点**：剪辑时间线全屏或最大化占据主屏，每次找一个音效或对比两段视频素材都得切去 Finder；不小心把 `.fcpbundle` 资源包当成普通文件夹点散或覆盖会导致工程损坏。
- **绑定分组示例**：`剪辑素材库`（音效 / B-roll / LUTs）、`字幕与文案`（`.srt` / 脚本）、`成片交付`（导出区）。
- **端到端工作流**：
  1. **上下文触发**：用户处于 Final Cut Pro 窗口（`Bundle ID`: `com.apple.FinalCut`），`AppCore` 感知前景应用自动将悬浮面板预设分组切换为「剪辑素材库」。
  2. **呼出**：鼠标向主屏最右侧物理外边缘轻扫并驻留 `150ms`（非跨屏接缝处），面板以抽屉形态从右侧无声滑出，Final Cut Pro 保持全激活与时间线播放焦点不被中断。
  3. **检索与预览**：在面板中输入拼音简写 `zh`（“转场”）或按蓝色 Finder 标签过滤，鼠标悬停音效 `whoosh_03.wav` 停留 `250ms` 触发轻量预览自动试听；选中 `.srt` 字幕按 `Space` 呼出独立预览子面板核对时间码与双语文本；查看 `.fcpbundle` 工程包时以原子包卡片展示体积与修改时间，避免误破坏内部结构。
  4. **双向投递**：直接从面板按下拖出 3 段 B-roll 素材（`NSDraggingSource` 写入 `public.file-url`）扔进 Final Cut Pro 事件库/时间线；随后从桌面将刚导出的成片拖向屏幕右缘触发 `DragToEdgeWake` 唤醒面板，悬停「成片交付」目录 `600ms` 弹簧加载进入子文件夹放手归档。

### 2.2 画像二：设计师 / 产品经理（Designer & Product Manager）

- **典型背景**：高频穿梭于 Figma、Sketch、Keynote、Linear、微信与 Slack 之间，处理 UI 切图、设计规范 PDF、竞品截图（PNG/WebP/HEIC/GIF）及 RAW 摄影素材。
- **核心痛点**：产品评审或改稿时频繁从不同目录拿图贴入 Figma 画板或 Keynote 幻灯片，同时需要把同事发来的截图迅速分类，并偶尔对导出大图做快速压缩转 WebP 或识别图中文案。
- **绑定分组示例**：`Design Assets`（品牌规范 / 图标 / 样机）、`Desktop 临时区`、`PRD 与评审`（PDF / Markdown）。
- **端到端工作流**：
  1. **自由悬浮 / 钉驻桌面**：用户在对比 10 张高保真样机图与产品文档时，将面板拖出屏幕边缘切换为**自由悬浮模式**并点击 **Pin to Desktop（固定模式）**，面板稳定停驻在副屏一角不自动收起。
  2. **筛选与快速预览**：点击分组顶部的「置顶区」直接访问本周评审规范 PDF；通过扩展名过滤器筛选 `.webp` / `.gif` / `.heic`，按 `Space` 流畅播放 GIF 动图确认微交互帧率，或查看设计规范 PDF 的第 12 页组件尺寸。
  3. **跨应用拖拽与冲突保护**：多选 5 张切图直接拖入 Figma 画布或 Slack 对话框发送；当从下载目录拖入新版 `icon_export.png` 进项目图库发生重名时，系统弹出非阻塞冲突选择框（提供“保留两者 / 移入废纸篓并替换 / 跳过”），杜绝静默覆盖旧稿。
  4. **本地创作者增强（Phase 3）**：右键选中多张 4K PNG 截图，通过 `CreatorToolsKit` 离线批量转换为 85% 质量的 WebP；对无法复制文字的竞品弹窗截图一键执行本地 OCR 提取文案并拷贝到剪贴板。

### 2.3 画像三：软件工程师（Software Engineer）

- **典型背景**：长期在 Xcode、VS Code / Cursor、iTerm2 / Ghostty 与浏览器文档间切换，处理项目文档、本地配置样例、测试夹具（Fixtures）、构建产物 `.app`/`.xcodeproj` 与大体积仓库目录。
- **核心痛点**：键盘流开发时不想频繁伸手去摸鼠标或陷入图形化 Finder；工作目录往往包含数万文件的 `node_modules` 或 `.git`，普通文件工具扫描即卡死；即使拒绝了输入监听权限，仍需可靠工作。
- **绑定分组示例**：`项目文档与规范`、`测试夹具 (Fixtures)`、`Builds & Releases`（构建产物）。
- **端到端工作流**：
  1. **零权限保底呼出**：在受控环境或开启严格隐私偏好时（甚至未授予 Input Monitoring），用户按下全局组合热键 `⌥Space`（Carbon `RegisterEventHotKey` 驱动），面板毫秒级弹出。
  2. **显式键盘导航与搜索**：点击或直接触发搜索快捷键进入 `KeyFocused` 模式，输入 `auth_mock` 实时模糊匹配出深层目录里的测试 JSON；`FileIndexEngine` 依据默认忽略规则自动跳过 `node_modules` 与 `.git` 内部庞大子树，万级目录依然保持流畅滚动。
  3. **预览与路径/构建投递**：按 `Space` 用 Markdown 富文本视图核对 `ARCHITECTURE.md`；对 `FolderSlice.app` 或 `.xcodeproj` 包在只读包检视模式下查看 `Info.plist` 版本号与体积，无需担心误操作损坏签名包；通过右键菜单（或快捷键）一键复制转义后的 POSIX 路径粘贴至终端，或直接拖入测试工具/浏览器上传页面。
  4. **无感归还焦点**：按下 `Esc` 收起面板时，面板立即执行 `makeFirstResponder(nil)`、置 `allowKeyFocus = false` 并调用 `orderOut(nil)`，使 WindowServer 将输入焦点毫发无伤地归还至原本的终端命令行或代码编辑器内。

### 2.4 画像四：高频办公 / 学术研究者（High-Frequency Office & Academic Researcher）

- **典型背景**：使用 Microsoft Word、Pages、Mail、Zotero、Safari/Chrome 与 Obsidian，日常处理大量学术 PDF 文献、实验数据表、Markdown 笔记与外置加密移动硬盘资料。
- **核心痛点**：写论文或汇报时一边看 Mail/浏览器、一边在十几个下载的论文 PDF 里翻找对应图表，插拔外置 SSD 或使用 iCloud Drive 时容易遇到未下载占位文件卡死或误移动源文件的风险。
- **绑定分组示例**：`在读文献 (PDF)`、`论文附件与表格`、`外置盘归档 (Lab SSD)`。
- **端到端工作流**：
  1. **Quick Jump 秒切分组（Phase 2）**：按鼠标中键或将指针划入左下角触发 Quick Jump 快捷分组菜单，快速选定「在读文献 (PDF)」。
  2. **精确检索与多页 PDF 预判**：按“修改时间：7 天内” + 红色 Finder 标签筛选出精读文献，按 `Space` 在 `PDFKit` 预览视图中直接翻阅并核对公式与图表，确认无误后再拖入 Mail 附件栏或 Word 文档。
  3. **智能卷判断与 iCloud 安全提示**：将主屏桌面刚导出的实验报告拖入面板中挂载于「外置盘归档」的目录时，系统通过 `URL.volumeIdentifierKey` 自动识别为**跨卷操作**，默认执行**复制（Copy）**并显示绿色 `+` 徽标（避免意外把本机文件剪切走）；若目录中存在尚未下载的 `.icloud` 云端占位文件，UI 显示清晰云朵状态徽标，悬停不自动触发静默全量拉取，仅在用户显式点击预览下载或拖出时才由 `NSFilePromiseProvider` 按需协调下载。

---

## 3. 完整功能需求拆解与 UX 规范

### 3.1 全局功能-优先级-阶段-模块对齐总表

本表严格对齐全局规格契约，定义 `Phase 0` 至 `Phase 3` 的全部功能切片、优先级（P0/P1/P2）及主责模块（9 大标准模块：`AppCore`、`TriggerEngine`、`PanelWindowKit`、`FileIndexEngine`、`PreviewEngine`、`DragDropKit`、`SystemPermissionsKit`、`StorageSettingsKit`、`CreatorToolsKit`）：

| 编号 | 功能切片 | 优先级 | 所属阶段 | 主责模块 | 核心 UX 与交付要点 |
| :--- | :--- | :---: | :---: | :--- | :--- |
| F-01 | `LSUIElement` 宿主、单实例守护、Xcode/SPM 骨架 | P0 | `Phase 0` | `AppCore` | 无 Dock 图标菜单栏常驻，重复启动自动拉起已有实例面板 |
| F-02 | `.nonactivatingPanel` 双焦点与 Space/全屏原型 | P0 | `Phase 0` | `PanelWindowKit` | 被动零焦点窃取，显式键入受控 `makeKey()` 与 `allowKeyFocus = false` + `orderOut`/`orderFrontRegardless` 归还焦点 |
| F-03 | `CGEventTap`（含 `DragToEdgeWake`）与 Carbon 热键原型 | P0 | `Phase 0` | `TriggerEngine` | 验证 `.mouseMoved`、`.leftMouseDragged` 与 `RegisterEventHotKey` |
| F-04 | TCC 探针、Security-Scoped Bookmark 与 Mac VM 基线 | P0 | `Phase 0` | `SystemPermissionsKit` | 权限探针精确对齐 `3.2` 节映射表，建立干净 VM 回归基线 |
| F-05 | 边缘悬停/轻扫 + `DragToEdgeWake` + 全局快捷键呼出 | P0 | `Phase 1` | `TriggerEngine` | 150ms 驻留防误触、350ms 离开收起、拖拽触边即时滑出 |
| F-06 | 悬浮面板（滑出/自由悬浮、Grid/List 视图、Light/Dark 材质） | P0 | `Phase 1` | `PanelWindowKit` | 原生毛玻璃材质自适应，可调缩略图大小与字体密度 |
| F-07 | 目录导入、分组 Tab、置顶（Pinned Items）与原子 JSON 持久化 | P0 | `Phase 1` | `StorageSettingsKit` | `config.v1.json` 原子写入 + 备份，`UserDefaults` 存 UI 偏好 |
| F-08 | 异步索引、模糊/拼音搜索、基础排序、`FSEvents`/`DispatchSource` 刷新 | P0 | `Phase 1` | `FileIndexEngine` | 防抖增量更新、忽略清单过滤、万级目录毫秒级响应 |
| F-09 | 悬停与 `Space` 预览（图片/GIF、PDF、音视频、文件夹，基于 `QLPreviewView`） | P0 | `Phase 1` | `PreviewEngine` | 禁用 `QLPreviewPanel.shared()`，使用独立非激活子面板 |
| F-10 | AppKit `beginDraggingSession` 拖出第三方应用 & 拖入（含冲突保护） | P0 | `Phase 1` | `DragDropKit` | 禁用 `.onDrag`；`URL.volumeIdentifierKey` 判同/跨卷，禁静默覆盖 |
| F-11 | 轻量右键（Finder 显示/复制路径/重命名/新建文件夹/`trashItem` 删除） | P0 | `Phase 1` | `AppCore` / `DragDropKit` | 统一调用 `FileManager.default.trashItem`，内联重命名切 `KeyFocused` |
| F-12 | 首次 TCC 引导、撤权降级与开机自启（`SMAppService.mainApp`） | P0 | `Phase 1` | `SystemPermissionsKit` / `AppCore` | 分步说明用途 + Deep Link 跳转；拒权/撤权零崩溃退守快捷键 |
| F-13 | 多屏外侧物理边缘过滤、混合 DPI/刘海避让、`macOS 15` 平铺防冲突 | P0 | `Phase 2` | `TriggerEngine` | 自动识别外侧边界，跳过刘海死区与系统触发角/平铺热区 |
| F-14 | Developer ID 签名、Hardened Runtime、Apple Notarization 与 Sparkle 2 更新 | P0 | `Phase 2` | `AppCore` | 独立 DMG 发布标准流水线与增量静默/提醒更新 |
| F-15 | 四边 Multi-slot 停靠与 Pin to Desktop 常驻固定模式 | P1 | `Phase 2` | `PanelWindowKit` | 支持四边多槽位挂载与图钉常驻桌面层/浮层 |
| F-16 | 前景应用感知（`Bundle ID`）自动切换分组 | P1 | `Phase 2` | `AppCore` | 监听 `frontmostApplication` 自动切组，支持手动锁组覆盖 |
| F-17 | 鼠标中键 / 角落 Quick Jump 径向或快捷分组菜单 | P1 | `Phase 2` | `TriggerEngine` / `PanelWindowKit` | 径向/扇形或紧凑面板瞬切分组，支持数字键秒选 |
| F-18 | 高级筛选（类型、时间、Finder 颜色标签、扩展名） | P1 | `Phase 2` | `FileIndexEngine` | 多条件组合筛选芯片栏，一键清除条件 |
| F-19 | 扩展快速预览（Markdown、`.srt`、MIDI、RAW、`.fcpbundle`/`.app` 包） | P1 | `Phase 2` | `PreviewEngine` | 专用视图路由器呈现结构化时间轴/富文本/包体元信息 |
| F-20 | 悬停弹簧加载文件夹（Spring-loaded）与 iCloud 占位提示 / Promise 拖拽 | P1 | `Phase 2` | `DragDropKit` / `FileIndexEngine` | 拖住悬停 600ms 进子目录；`.icloud` 占位显示云徽标与按需下载 |
| F-21 | 本地图片压缩/格式转换、本地 OCR、音视频快捷处理 | P2 | `Phase 3` | `CreatorToolsKit` | 100% 离线执行（`ImageIO`/`Vision`/`AVFoundation`） |
| F-22 | VoiceOver 无障碍完善、多语言本地化与性能深度调优 | P1 | `Phase 3` | `PanelWindowKit` / `AppCore` | 完整 Accessibility 标签/键盘可达性与内存峰值收敛 |
| F-23 | Mac App Store (MAS Lite) 沙盒受限分支评估 | P2 | `Phase 3` | `SystemPermissionsKit` | 评估裁剪全局鼠标钩子并全量依赖书签授权的可行性与产品取舍 |

---

### 3.2 呼出与触发系统（`TriggerEngine` / `AppCore`）

#### 触发能力—原生 API—TCC 权限对齐契约

| 触发/感知能力 | 核心原生 API | 所需 TCC 权限 | 拒权后降级行为 |
| :--- | :--- | :--- | :--- |
| 屏幕边缘悬停唤醒（Edge Hover） | `CGEvent.tapCreate(..., options: .listenOnly)` 监听 `.mouseMoved` | **Input Monitoring**（`CGPreflightListenEventAccess`） | 自动停用边缘悬停，回退至全局快捷键 + 菜单栏 |
| 拖拽文件至屏幕边缘唤醒（`DragToEdgeWake`） | `CGEvent.tapCreate(..., options: .listenOnly)` 监听 `.leftMouseDragged` | **Input Monitoring**（`CGPreflightListenEventAccess`） | 同上，顶部提示可通过快捷键呼出后拖入 |
| 全局组合快捷键（如 `⌥Space`） | Carbon `RegisterEventHotKey` | **零 TCC 权限** | 始终可用（作为核心无权限保底入口） |
| 鼠标中键拦截 / 双击修饰键 / Quick Jump 拦截触发 | `CGEvent.tapCreate(..., options: .defaultTap)`（需拦截吞掉原始按键事件） | **Accessibility**（`AXIsProcessTrustedWithOptions`） | 降级为仅允许常规快捷键打开 Quick Jump |
| 前景应用感知自动切换分组 | `NSWorkspace.shared.frontmostApplication` + `didActivateApplicationNotification` | **零 TCC 权限** | 始终可用 |
| 菜单栏常驻入口 | `NSStatusBar` / `NSStatusItem` | **零 TCC 权限** | 始终可用 |
| 用户目录访问（含桌面/文稿/下载/外置卷） | `NSOpenPanel` + Security-Scoped Bookmarks | **Files & Folders**（按需首次提示，**不强制 Full Disk Access**） | 失效或未授权目录显示解锁修复引导条 |

#### 详细交互规范

1. **屏幕边缘/角落悬停与轻扫（Edge Hover / Flick — P0, `Phase 1`）**
   - **热区几何配置**：支持用户为各分组或主面板绑定左、右、上、下四条边缘，可调节热区触发长度区间（例如高度占比 20%–80%，避开四角 `16pt × 16pt` 盲区以免与 macOS 系统触发角冲突）与触发厚度（默认 `3px`）。
   - **防误触驻留阈值（Dwell & Hysteresis）**：指针进入热区后启动 `150ms`（可调范围 `50ms–500ms`）倒计时；若在倒计时结束前指针滑离边缘（常见于快速滑向滚动条或跨屏移动），立即取消呼出。另可选启用“轻扫加速”（指针高速撞击外边缘且方向垂直于边缘时将阈值缩短至 `60ms`）。
   - **离开自动收起（Auto-Dismiss）**：面板展开后，若指针离开面板区域且当前未处于 `KeyFocused` 或 `Pinned` 状态，启动 `350ms`（可调）收起延迟；若延迟期间指针重新进入面板或预览子窗体，立即中止收起定时器。
   - **多显示器外侧物理边缘过滤（P0, `Phase 2`）**：开启“仅外侧物理边缘触发”（默认开启）后，`TriggerEngine` 计算所有在线 `NSScreen` 的全局拼接拓扑，自动屏蔽屏幕之间的公共相邻接缝，仅允许无邻接显示器的最外侧边界响应边缘悬停。
   - **全屏与游戏免打扰（P0, `Phase 1` / `Phase 2`）**：
     - 全屏兼容策略支持两档切换：“全屏时允许呼出（默认用于剪辑/设计全屏工作）”与“全屏应用自动抑制（避免看电影/玩游戏误触）”。
     - 提供“免打扰应用黑名单”（如 Steam 游戏、全屏播放器、远程桌面客户端）及“临时暂停边缘触发（1 小时 / 直到明天）”快捷开关。

2. **拖拽文件至屏幕边缘唤醒（`DragToEdgeWake` — P0, `Phase 1`）**
   - **机制与体验**：当用户已在 Finder、桌面或浏览器等外部应用中按下左键拖动文件（`.leftMouseDragged` 事件持续产生）并移动到设定屏幕边缘热区时，由于处于明确拖拽意图中，驻留阈值缩短至 `100ms`，悬浮面板立即从边缘滑出并高亮当前激活分组的可接收区域。
   - **落点承接**：用户无需松开鼠标即可直接将文件拖入面板根目录或悬停于具体文件夹卡片上完成归档；若用户最终改变主意把文件拖离面板，面板在 `350ms` 后自动收起且不改动任何文件。
   - **权限要求**：仅需 `.listenOnly` 事件监听（**Input Monitoring**），不拦截系统拖拽流。

3. **全局快捷键与双击修饰键（P0, `Phase 1`；双击修饰键 P1, `Phase 2`）**
   - **组合键（默认 `⌥Space`）**：采用 Carbon `RegisterEventHotKey` 注册，**零 TCC 权限要求**，在任何状态下保证 100% 可用；支持“按下切换显隐（Toggle）”或“按住呼出、松开即收（Hold-to-Peek）”两种习惯模式。
   - **双击修饰键（可选）**：支持如双击 `⌥ (Option)` 或 `⌘ (Command)` 呼出，在设置页中若启用需要吞掉原始事件的拦截组合或中键配合时，显式提示需开启 **Accessibility** 权限；若仅做只读修饰键标志位检测则标记降级边界。

4. **Quick Jump 径向/快捷分组菜单（P1, `Phase 2`）**
   - **触发**：支持鼠标中键单击（需 `.defaultTap` 拦截以防浏览器/编辑器误触发中键粘贴或开标签，对应 **Accessibility** 权限；未授权时自动降级为快捷键呼出）或屏幕指定热角呼出。
   - **交互**：在光标当前位置为中心弹出直径约 `220pt` 的紧凑径向扇区菜单（最多 8 个核心分组，超过则提供中心切换页或紧凑列表），鼠标朝对应扇区划出即直接在该位置/对应边缘打开目标分组；亦可直接按数字键 `1–9` 瞬切。

5. **菜单栏常驻图标（`LSUIElement` — P0, `Phase 1`）**
   - **形态**：系统右上角菜单栏矢量图标（`NSStatusItem`），无 Dock 图标，无常驻主应用窗口。
   - **交互**：左键点击切换最近使用面板的显示/隐藏；右键弹出快捷菜单（快速切换分组、当前权限状态指示灯、暂停边缘唤醒、开启置顶、偏好设置 `⌘,`、检查更新、退出 `⌘Q`）。

---

### 3.3 悬浮面板与多模式交互（`PanelWindowKit` / `AppCore`）

#### 双焦点契约（Dual Focus Contract）

为彻底消除“弹个面板把编辑器/设计软件光标搞丢”的通病，面板在交互层严格区分两种焦点状态：

1. **被动模式（Passive Mode — 默认呼出态）**
   - 面板窗体为 `NSPanel`，配置 `.nonactivatingPanel` 与 `becomesKeyOnlyIfNeeded = true`，**严禁**调用 `NSApp.activate(ignoringOtherApps:)`。
   - 用户通过边缘悬停、`DragToEdgeWake` 呼出面板，以及在面板内上下滚动、悬停预览、鼠标点击文件夹进入、按下左键开始拖拽文件至外部应用时，**面板全程保持非 Key Window**。原本处于前台的 Word、Xcode、Final Cut Pro 的窗口标题栏高亮、文本输入光标闪烁与顶部系统菜单栏归属**完全保持不变**。
2. **显式键入模式（Explicit Keyboard Mode — `KeyFocused`）**
   - 仅当用户主动执行以下明确键盘意图之一时开启 `allowKeyFocus = true` 并调用 `panel.makeKey()`：
     - 点击面板顶部搜索框或内联编辑区（由 `SlicePanel.sendEvent(_:)` 在 `.leftMouseDown` 阶段对交互式 `TextField` 区域执行命中测试，在 `super.sendEvent(event)` 前先行切换 `allowKeyFocus = true` 并 `makeKey()`，避免因 `canBecomeKey == false` 导致首击无效）；或通过全局快捷键呼出后直接键入字符 / 按 `⌘F` / `/`；
     - 在右键菜单点击或按快捷键 `Return` 触发文件内联重命名；
     - 使用键盘方向键 `↑`/`↓`/`←`/`→` 移动选中条目或按 `Space` 控制独立预览窗体。
   - **关键约束**：即使在 `panel.makeKey()` 期间，依然**不激活 `NSApp` 的前台菜单栏**（系统顶部菜单仍属于原工作应用）。
   - **安全归还焦点（AppKit 真实退出路径）**：不直接调用框架回调 `panel.resignKey()`。当用户按 `Esc` 退出搜索或完成重命名并保持面板可见（`KeyFocused -> VisibleFloating`）时，先调用 `makeFirstResponder(nil)` 提交/结束编辑、置 `allowKeyFocus = false`，并在同一零动画事务帧（Zero-Animation `CATransaction`）内执行 `orderOut(nil)` + `orderFrontRegardless()`，促使 WindowServer 立即将键盘焦点归还至原前台应用；当用户直接收起面板（`KeyFocused -> Hidden`）时，执行 `makeFirstResponder(nil)`、`allowKeyFocus = false` 与 `orderOut(nil)`。

#### 多布局与停靠模式

| 模式名称 | 优先级 / 阶段 | 交互与视觉形态 | 典型使用场景 |
| :--- | :---: | :--- | :--- |
| **边缘滑出抽屉（Edge Slide-Out）** | P0 / `Phase 1` | 紧贴左/右/上/下屏幕边缘滑出（默认宽度 `360pt` 可拖拽调整 `280–640pt`），外侧带 `12pt–16pt` 系统连续圆角与 `NSVisualEffectView` 毛玻璃材质。 | 随叫随走、不占工作区面积的高频取用。 |
| **自由悬浮窗（Free Floating）** | P0 / `Phase 1` | 拖拽面板顶部空白抓手区将其拉离屏幕边缘，化为带标准阴影与位置记忆的自由浮窗，保留自动收起或手动关闭开关。 | 拖到第二块屏幕或画布旁就近取用。 |
| **四边 Multi-slot 停靠（Multi-Slot）** | P1 / `Phase 2` | 允许同时绑定多个独立分组面板停靠在不同边缘或同一边缘的不同纵向槽位（如左侧挂「参考图」、右侧挂「导出归档」），未展开时显示 `6pt` 半透明微弱指示条（Handle）。 | 多任务并行创作或需要固定划分“输入区 / 输出区”。 |
| **置顶桌面固定（Pin to Desktop）** | P1 / `Phase 2` | 点击面板右上角图钉按钮，锁定展开状态并屏蔽离开自动收起逻辑；提供选项切换“悬浮于常规窗口之上（Floating）”或“贴合桌面层（Desktop-Attached，不遮挡工作软件）”。 | 长时间对照参考素材、或当成持久化桌面分区看板。 |

#### 分组标签页与前景应用上下文切换

- **分组标签栏（Folder Group Tabs）**：
  - 每个分组可包含 **1 个或多个关联目录**（支持平铺聚合视图或分段折叠列表）以及独立的**置顶条目列表（Pinned Items）**。
  - 支持在分组内进入深层子目录（顶部显示可点击面包屑 `项目根目录 > Assets > Icons` 与返回快捷键 `⌘[` / `⌫`）。
  - 支持拖放文件直接到非当前激活的分组 Tab 上悬停 `400ms` 自动切入该分组完成投递。
- **前景应用感知自动切换（P1, `Phase 2`）**：
  - `AppCore` 订阅 `NSWorkspace.didActivateApplicationNotification`（**零 TCC 权限**），读取 `frontmostApplication?.bundleIdentifier`。
  - 用户可在设置中建立“应用 -> 分组”规则（例如 `com.apple.FinalCut` -> 「剪辑素材」，`com.figma.Desktop` -> 「UI 切图」，`com.microsoft.Word` -> 「论文附件」）。
  - **防打扰锁死（Manual Override）**：若用户在面板中手动点击切换了其他分组，面板在本轮展示或可配置的“手动锁定时间窗口”内不因后台通知跳回，避免“刚点开下载夹切一下微信，面板又跳走”的挫败感。

#### 外观与视图调节

- **主题与材质**：默认跟随系统 Light / Dark Mode 切换；在 `macOS 14.0` 与 `macOS 15` 使用 `NSVisualEffectView`（`.sidebar` / `.hudWindow` 材质），在 `macOS 26` 通过 `@available(macOS 26, *)` 条件适配系统新一代透明视觉材质并保留平滑回退。
- **双视图模式**：
  - **网格视图（Grid）**：适合图片、视频、PDF 封面与图标直觉辨识，支持缩略图尺寸三档/滑块调节（`48pt` 紧凑 / `72pt` 标准 / `112pt` 大图预览）。
  - **列表视图（List）**：适合文件名较长、代码文件、文档与需对比修改时间/体积/Finder 颜色标签的精确管理，支持字体大小调节（紧凑 / 标准 / 宽松）。

---

### 3.4 快速预览系统（`PreviewEngine`）

#### 预览宿主契约（严禁使用 `QLPreviewPanel.shared()`）

由于 `QLPreviewPanel.shared()` 在 `LSUIElement` + `.nonactivatingPanel` 组合下高度依赖应用级 Responder Chain，极易造成强行激活应用菜单栏或面板关不掉的焦点错乱，本产品严格采用以下架构契约：
- **独立非激活预览子面板**：由 `PreviewPanelController` 托管独立的 `.nonactivatingPanel` 子窗体，跟随主悬浮面板贴靠于其外侧（左停靠时子面板在右侧弹出，右停靠时在左侧弹出；自动避让屏幕边界）。
- **双路径路由渲染**：
  1. 通用常见文档/图像格式直接嵌入 AppKit `QLPreviewView`（`QuickLookUI`）；
  2. 需要精细交互与结构化展示的格式（视频进度条、音频试听、PDF 翻页、Markdown 渲染、`.srt` 时间轴、`.fcpbundle`/`.app` 包体摘要）由专用 `AVKit` / `PDFKit` / `SwiftUI` 视图渲染。

#### 双触发模式体验

- **悬停预览（Hover Preview）**：指针在任意文件/文件夹条目上静止 `250ms`（可自定义 `150ms–600ms` 或一键关闭）自动弹出紧凑型浮窗预览（默认 `320×280pt`）；指针移动至下一条目时防抖无缝刷新内容，移出列表区域立即关闭。
- **空格键预览（Spacebar Preview）**：选中条目后按 `Space`（或点击右键/卡片上的预览角标）弹出较大可交互预览子窗体（默认 `560×480pt` 可调整尺寸）；支持键盘 `↑`/`↓`（List）或四向方向键（Grid）直接切换上一个/下一个文件，再按 `Space` 或 `Esc` 关闭。

#### 完整格式支持矩阵

| 格式类别 | 具体支持格式 | 阶段归属 | 渲染引擎 / 路由 | 核心交互与展示内容 | 边界与性能限制 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **静态图片与动图** | `PNG`, `JPG/JPEG`, `HEIC`, `WebP`, `GIF` | P0 (`Phase 1`) | `CGImageSource` / `ImageIO` + `QLPreviewView` | 高清缩放、GIF 自动连续帧播放、像素宽高、色彩空间（Display P3/sRGB）、文件体积 | 超大图（>40MP）自动降采样到屏幕 2x 尺寸渲染防内存飙升 |
| **相机 RAW** | `DNG`, `CR3`, `NEF`, `ARW`, `RAF` | P1 (`Phase 2`) | `ImageIO` 内嵌缩略图优先 + `CoreImage` / `QLPreviewView` | 优先瞬时读取内嵌预览图，异步补全全画幅细节，显示光圈/快门/ISO/焦段 EXIF | 解码超过 100MB 原始文件时显示轻量加载环并支持中断 |
| **视频** | `MP4`, `MOV`, `M4V`（H.264/HEVC/ProRes） | P0 (`Phase 1`) | `AVKit` (`AVPlayerView`) | 悬停静音自动预览前段或首帧；空格预览带完整时间轴进度条（Scrubber）、播放/暂停、音量、分辨率与帧率标签 | 不支持的旧编码容器（如部分 `.mkv`/`.avi`）降级显示媒体元信息与 QuickLook 占位提示 |
| **音频** | `MP3`, `WAV`, `AAC/M4A`, `FLAC`, `AIFF` | P0 (`Phase 1`) | `AVFoundation` + SwiftUI 波形/进度条 | 悬停可选自动轻声试听或点击播放；空格视图展示采样率、比特率、时长与可拖动播放进度条 | 支持一键静音开关，面板关闭时自动停止播放释放音频会话 |
| **MIDI** | `.mid`, `.midi` | P1 (`Phase 2`) | `AVAudioUnitSampler` / CoreMIDI 解析器 + SwiftUI | 解析并展示 BPM 速度、音轨数量、时长、拍号，支持基础内置音源预览播放 | 无自定义 SF2 音色库时回退系统默认 DLS 合成器音源 |
| **PDF 文档** | `.pdf` | P0 (`Phase 1`) | `PDFKit` (`PDFView`) | 多页垂直/单页平滑翻阅、缩放、页码指示器（如 `3 / 42`）、文字可选中复制（需 `KeyFocused`） | 超大扫描版 PDF 分页懒加载，限制单次页缓存数 |
| **Markdown** | `.md`, `.markdown` | P1 (`Phase 2`) | SwiftUI 原生 Markdown 解析器 | 标题层级、列表、行内代码与语法块高亮、表格与引用块富文本渲染 | 超过 2MB 超大文本自动截断首屏前 50KB 并提示“打开完整文件” |
| **字幕文件** | `.srt`, `.vtt` | P1 (`Phase 2`) | 专用 SwiftUI 结构化解析视图 | 解析为时间轴卡片列表（序号、起止时间码 `00:01:12,400 --> 00:01:15,100`、多行双语字幕正文、台词搜词高亮） | 编码非 UTF-8（如 GB18030）时自动探测并安全转码显示 |
| **普通文件夹** | 任意本地目录 | P0 (`Phase 1`) | `FileIndexEngine` 浅层枚举 + SwiftUI | 展示内部前 20 条子项目图标与名称、总项目数、最近修改时间、一键“在面板中进入此文件夹”按钮 | 浅层只读预览，不递归扫描整个子目录树以防 10k+ 目录卡顿 |
| **macOS Bundle 包** | `.fcpbundle`, `.app`, `.xcodeproj`, `.xcworkspace`, `.playground` | P1 (`Phase 2`) | 包元信息读取器 + 受控只读列表 | **默认作为单一原子包展示**（防止用户误删/拖散包内资源）；展示包类型徽章、Bundle ID/版本号、总大小；提供显式“只读检视包内部内容”切换开关 | 包内浏览模式下禁用移动/重命名/删除包内文件操作，确保工程或应用完整性 |

---

### 3.5 搜索、筛选、排序与置顶（`FileIndexEngine` / `StorageSettingsKit`）

1. **实时搜索（P0, `Phase 1`）**
   - **匹配算法**：融合全拼（`zhuan chang` -> `转场素材.mov`）、首字母简拼（`zc` -> `转场素材.mov`）、连续子串与连续跳字模糊匹配（`fcpbg` -> `FCPX_Background_01.mov`），按匹配度与置顶权重实时排序。
   - **搜索作用域切换**：支持快速切换“仅当前文件夹（默认）”与“当前分组全部已绑定目录”（方便跨多目录聚合查找）。
   - **拼音索引轻量化**：索引在后台 `FileIndexEngine` actor 内增量生成并驻留内存，仅当目录内发生 `FSEvents` 变更时局部重算。

2. **高级筛选条件（P1, `Phase 2`）**
   - *注：`Phase 1`（P0）核心闭环包含上述实时搜索、排序与置顶条目；下列多维筛选芯片均归属于 **`Phase 2`（P1，对应 `F-18`）**：*
   - **文件类型过滤芯片（Phase 2）**：全部 / 图片 / 视频 / 音频 / 文档 / 文件夹 / 包与压缩归档。
   - **修改时间过滤（Phase 2）**：今天 / 过去 7 天 / 过去 30 天 / 本年。
   - **Finder 颜色标签（Phase 2）**：直接读取文件扩展属性（`URLResourceKey.tagNamesKey`），与 Finder 同步展示 7 种标准色标圆点（红/橙/黄/绿/蓝/紫/灰），支持点击色点单选或多选叠加过滤。
   - **扩展名动态胶囊（Phase 2）**：根据当前目录实际文件后缀动态提取高频扩展名（如 `.png` `.srt` `.mov` `.pdf`）供一键过滤。

3. **排序规则（P0, `Phase 1`）**
   - 支持按**名称**（使用 `localizedStandardCompare` 自然数字排序，确保 `shot_2.mov` 排在 `shot_10.mov` 之前）、**修改时间**、**创建时间**、**文件大小**、**文件类型**升/降序排列。
   - 提供独立开关：**“文件夹与 Bundle 包始终置顶于文件之前”**（默认开启）。

4. **分组内置顶条目（Pinned Items — P0, `Phase 1`）**
   - 每个分组顶部预留独立的**置顶条（Pinned Strip）**，用户可通过右键菜单或拖拽任意核心文件/常用子文件夹至置顶区将其固定。
   - 置顶项不受常规排序和滚动位置影响，随时点击或直接从中拖出；数据通过 `PinnedItem` 模型持久化至 `~/Library/Application Support/com.folderslice.app/config.v1.json`。
   - 若被置顶的原始文件在外部被移动或删除，置顶条目显示虚线幽灵图标与“原文件已移动/缺失”角标，提供一键“重新定位”或“移除置顶”。

---

### 3.6 拖拽联动、双向文件操作与轻量右键（`DragDropKit` / `AppCore`）

#### 拖出至第三方应用（Outbound Drag — P0, `Phase 1`）

- **原生实现契约**：完全由 AppKit `NSView` 实现 `NSDraggingSource`，调用 `beginDraggingSession(with:event:source:)`；**严禁使用 SwiftUI `.onDrag`（`NSItemProvider`）**，防止在拖入 Finder、Word、Electron（Figma/Slack）或浏览器时丢失多文件 `NSURL` 列表或被识别为纯文本。
- **Pasteboard UTI 策略**：
  - 本地已完整存在的文件/文件夹/Bundle 包：**优先写入标准 `public.file-url`（`NSURL`）**，同时支持多选条目生成多个 `NSDraggingItem` 带层级叠放缩略图反馈。
  - 仅针对未下载的 iCloud 占位文件或 Phase 3 离线转换/导出流，使用 `NSFilePromiseProvider` 按需异步落地至目标应用提供的临时接收路径。
- **跨应用交互预期**：
  - **Microsoft Word / Pages / Keynote**：拖入图片、音频或视频直接内嵌至文档或幻灯片画布。
  - **Final Cut Pro / Premiere Pro / DaVinci Resolve**：拖入视频/音频/图片直接导入媒体池或插入时间线轨。
  - **Figma / Sketch**：拖入 SVG/PNG/WebP/JPG 直接生成图层或画板元素。
  - **Mail / Slack / 微信 / Chrome 上传框**：自动识别为附件或文件上传荷载。
  - **Terminal / iTerm2**：写入已转义的文件路径文本（目标终端自身会读取 `public.file-url` 并转为转义路径）。

#### 外部文件拖入归档（Inbound Drop — P0, `Phase 1`；Spring-loaded P1, `Phase 2`）

- **拖入目标**：用户可从 Finder、桌面或其他应用拖出文件，配合 `DragToEdgeWake` 唤醒面板，直接投入：
  1. 当前打开目录的空白区域；
  2. 列表/网格中指定的某个文件夹卡片（卡片边缘高亮蓝色边框）；
  3. 顶部非当前选中的分组 Tab（悬停 `400ms` 自动切组）。
- **悬停弹簧加载文件夹（Spring-loaded Folders — P1, `Phase 2`）**：拖住文件悬停在面板内某个子文件夹上停留 `600ms`（或按一次 `Space` 立即加速），面板自动滑入该子文件夹内部并显示返回路径，支持连续深层投递；若取消拖放，面板可选择回退至原起始目录。
- **同卷移动 vs 跨卷复制判定与修饰键**：
  - 落盘前通过比较源 URL 与目标目录 URL 的 `URL.volumeIdentifierKey`：
    - **同一 APFS/HFS+ 卷**：默认执行**移动（Move）**，光标不加 `+` 号。
    - **跨物理卷 / 外置盘 / 网络卷**：默认执行**复制（Copy）**，光标显示系统标准绿色 `+` 徽标。
  - **修饰键强制覆盖**：按住 `Option (⌥)` 强制复制；按住 `Command (⌘)` 强制移动（仅在有权限移除源文件时生效）。
- **同名冲突安全策略（严禁静默覆盖）**：
  - 当目标目录已存在同名文件或文件夹时，绝不直接覆写抹除原有内容。依据用户设置（默认“每次询问”）执行：
    1. **保留两者**：自动生成增量命名（如 `report 2.pdf`）；
    2. **移入废纸篓并替换**：先调用 `FileManager.default.trashItem(at:resultingItemURL:)` 将旧目标安全放入系统废纸篓，再移入/写入新文件（确保旧版本可从废纸篓找回）；
    3. **跳过**：保留目标原有文件，取消该条目的放入；
    4. **每次询问**：弹出轻量非模态冲突提示卡片，支持勾选“应用到本次批量剩余项目”。

#### 轻量右键菜单（P0, `Phase 1`）

右键点击任意条目弹出原生 `NSMenu`（不强迫切换整个应用前台）：
- **快速预览**：等同于按 `Space` 打开独立预览子窗体
- **在 Finder 中显示**：调用 `NSWorkspace.shared.activateFileViewerSelecting([url])` 定位并高亮原文件
- **置顶 / 取消置顶**：加入或移出当前分组置顶区
- **复制路径**：展开子菜单或快捷选项（复制 POSIX 路径 / 复制转义命令行路径 / 复制文件名）
- **重命名**：触发条目文本内联编辑，面板切入 `KeyFocused` 状态；回车保存后自动归还焦点
- **新建文件夹**：在当前目录创建新文件夹并直接进入内联命名状态
- **移到废纸篓**：统一调用 `FileManager.default.trashItem(at:resultingItemURL:)`，严禁直接永久 unlink；底部轻提示支持联动确认

---

### 3.7 Phase 3 本地创作者工具（P2, `Phase 3` — `CreatorToolsKit`）

作为 Post-MVP 的效率闭环扩展，所有处理严格遵守**100% 本地离线运算**，零云端上传：
1. **批量图片压缩与格式转换**（`ImageIO` / `CoreImage`）：右键选中单张或多张图片，选择预设（如“WebP 80% 质量”、“压缩至长边 1920px”、“去除 EXIF 隐私元数据”、“HEIC 转 JPG 兼容导出”），直接在原目录旁生成转换产物或直接生成可拖出 Promise 流。
2. **本地图片文字 OCR**（`Vision` `VNRecognizeTextRequest`）：选中截图或扫描件图片，一键识别中英日韩文字并自动写入剪贴板，或在预览浮窗内直接框选复制识别文本。
3. **音视频快捷处理与元数据提取**（`AVFoundation`）：提供“提取纯音频（`.m4a`）”、“视频转轻量 GIF 动图（用于文档/IM 贴图）”、“一键压缩 H.264/HEVC 分享版”及详尽编解码器/声道/码率卡片复制。

---

## 4. 核心交互状态机

### 4.1 触发与面板生命周期状态机（Trigger & Panel Lifecycle）

该状态机覆盖从隐藏、边缘悬停/拖拽唤醒、被动悬浮、显式键入焦点切换、桌面固定到滞后自动收起的完整生命周期，确保双焦点契约（Dual Focus Contract）与防误触机制严格闭环：

```mermaid
stateDiagram-v2
    [*] --> Hidden
    Hidden --> HoverArming: 指针进入边缘热区 (Edge Hover)
    Hidden --> DragToEdgeArming: 外部拖拽触碰边缘 (.leftMouseDragged)
    Hidden --> VisibleFloating: 全局热键 / 菜单栏点击 / Quick Jump 选定

    HoverArming --> Hidden: 指针 <150ms 提前离开热区
    HoverArming --> VisibleFloating: 驻留 >=150ms (滑出面板, PassiveMode)

    DragToEdgeArming --> Hidden: 拖拽移出热区且 <100ms
    DragToEdgeArming --> VisibleFloating: 驻留 >=100ms (滑出接应面板, PassiveMode)

    VisibleFloating --> KeyFocused: 点击 TextField(sendEvent 置 allowKeyFocus) / 按 / 或 ⌘F / 内联重命名 (panel.makeKey)
    VisibleFloating --> Pinned: 点击图钉按钮 (Pin to Desktop)
    VisibleFloating --> AutoDismissing: 指针离开面板区域 (且非拖拽中)
    VisibleFloating --> Hidden: 全局热键切换 / Esc / 点击菜单栏收起

    KeyFocused --> VisibleFloating: 按 Esc 退出搜索 / 完成重命名 (makeFirstResponder(nil) + allowKeyFocus=false + orderOut/orderFrontRegardless)
    KeyFocused --> Hidden: 收起面板 (makeFirstResponder(nil) + allowKeyFocus=false + orderOut(nil))

    Pinned --> VisibleFloating: 取消图钉固定
    Pinned --> Hidden: 显式点击关闭或全局热键强制隐藏

    AutoDismissing --> VisibleFloating: 350ms 内指针重新进入面板或预览子窗体
    AutoDismissing --> Hidden: 350ms 超时未返回 (自动滑出隐藏)
```

**关键状态转换不变式**：
- `VisibleFloating` 下面板为 `.nonactivatingPanel` 非 Key Window（`allowKeyFocus == false`），**绝不抢占**前台应用的文字光标与菜单栏；仅当 `SlicePanel.sendEvent(_:)` 在 `.leftMouseDown` 命中搜索/重命名输入区或触发键盘命令时才置 `allowKeyFocus = true` 并 `makeKey()`。
- 从 `AutoDismissing` 返回 `VisibleFloating` 必须在主线程立即 `cancel()` 延迟收起定时器；当独立预览子面板（`PreviewPanelController`）处于鼠标悬停或展开状态时，指针在主面板与预览子面板之间移动**不得触发** `AutoDismissing`。
- `KeyFocused` 无论经由何种路径退出（`Esc`、切回被动、收起面板），严禁直接调用 `panel.resignKey()`，必须通过 `makeFirstResponder(nil)`、`allowKeyFocus = false` 配合零动画 `orderOut(nil)` + `orderFrontRegardless()`（保持显示）或 `orderOut(nil)`（隐藏）强制 WindowServer 归还焦点。

---

### 4.2 拖拽生命周期状态机（Drag & Drop Lifecycle）

该状态机描述从面板内部 `NSDraggingSource` 发起拖出，以及从外部拖入面板内部（含弹簧加载、跨卷判定、同名冲突与 `ESC` 取消）的完整流程：

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> DragInitiated: 面板内鼠标拖出 (beginDraggingSession, public.file-url)
    Idle --> InboundHovering: 外部文件拖拽进入面板 (NSDraggingDestination)

    DragInitiated --> ExternalAppHover: 指针拖出面板进入第三方 App (Word/FCP/Figma/Finder)
    DragInitiated --> DragCancelled: 用户按 ESC / 拖回原位松手 / 目标拒收

    ExternalAppHover --> DropCommitted: 目标 App 接收文件 (若为 .icloud 触发 NSFilePromiseProvider 解析)
    ExternalAppHover --> DragCancelled: 目标 App 拒绝类型或按 ESC 取消

    InboundHovering --> InternalFolderSpringLoad: 悬停面板内子文件夹卡片 >=600ms (或按 Space)
    InternalFolderSpringLoad --> InboundHovering: 自动进入子目录并保持拖拽会话
    InboundHovering --> DragCancelled: 拖拽移出面板或按 ESC 取消
    InboundHovering --> VolumeAndConflictCheck: 鼠标松手投递 (Drop)

    VolumeAndConflictCheck --> ConflictResolutionPrompt: 目标存在同名文件 (非静默覆盖)
    VolumeAndConflictCheck --> DropCommitted: 无同名冲突 (依据 URL.volumeIdentifierKey 执行移动或复制)

    ConflictResolutionPrompt --> DropCommitted: 用户选择 保留两者 / trashItem 替换 / 跳过
    ConflictResolutionPrompt --> DragCancelled: 用户点击取消全部

    DropCommitted --> Idle: 触发 FSEvents 增量刷新视图
    DragCancelled --> Idle: 还原视觉高亮与动画回弹
```

**关键状态转换不变式**：
- 任何情况下按 `ESC` 终止拖拽均进入 `DragCancelled`，不修改源与目标文件系统。
- 涉及文件替换时，必须先将目标旧文件通过 `FileManager.default.trashItem(at:resultingItemURL:)` 移入废纸篓后再完成新文件写入，保证零误删。

---

### 4.3 权限缺失与恢复状态机（Permission Missing & Recovery）

该状态机确保应用在权限被拒、首次引导或运行期间被用户在系统设置中撤销 TCC 权限时，始终优雅降级而永不崩溃或弹窗骚扰：

```mermaid
stateDiagram-v2
    [*] --> ProbingTCC: 启动或从后台唤醒时执行探针检查
    ProbingTCC --> AllGranted: InputMonitoring + Accessibility(如启用) + 目录书签全部有效

    ProbingTCC --> DegradedHotkeyOnly: InputMonitoring 被拒/撤权 (CGPreflightListenEventAccess == false)
    ProbingTCC --> QuickJumpDegraded: Accessibility 被拒/撤权 (AXIsProcessTrustedWithOptions == false)
    ProbingTCC --> BookmarkBroken: Security-Scoped Bookmark 失效或目录被外移

    DegradedHotkeyOnly --> OnboardingOrRepairPrompt: 用户首次引导或点击面板顶部非阻塞修复条
    QuickJumpDegraded --> OnboardingOrRepairPrompt: 用户尝试中键 Quick Jump 时提示一键授权
    BookmarkBroken --> RelocateViaOpenPanel: 显示缺失目录恢复卡片并呼出 NSOpenPanel

    OnboardingOrRepairPrompt --> ProbingTCC: 跳转系统设置后在引导/修复向导内受控有界轮询(<=120s)或返回应用触发检测
    RelocateViaOpenPanel --> AllGranted: 用户重新授权并重建原子 JSON 书签记录

    AllGranted --> ProbingTCC: 事件驱动检测撤权 (tapDisabledByUserInput / didBecomeActive / 面板唤醒 / 目录访问失败)
    DegradedHotkeyOnly --> DegradedHotkeyOnly: Carbon RegisterEventHotKey + 菜单栏持续 100% 可用
```

**状态机约束**：运行期 `AllGranted` 状态下**严禁使用后台常驻定时轮询**探测 TCC 权限；仅依靠 `CGEventTap` 的 `.tapDisabledByUserInput` 回调、`NSApplication.didBecomeActiveNotification`、面板唤醒边界检查与目录读取错误事件触发 `ProbingTCC`；仅在用户处于 `OnboardingOrRepairPrompt` 引导向导等待授权限时启用不超过 `120s` 的有界轮询（超时或关闭向导即停）。

---

## 5. 边界场景与异常矩阵（Edge-Case Matrix）

以下 13 类真实生产边界场景已纳入核心交互与验收约束，每项均明确定义检测机制与产品预期行为：

| 编号 | 边界场景类别 | 触发/检测方式 | 预期行为与 UX 处理规范 | 所属主责模块 |
| :---: | :--- | :--- | :--- | :--- |
| E-01 | **多显示器混合 DPI 与非对称排列** | `NSScreen.screens` 枚举各屏 `frame`、`visibleFrame` 与 `backingScaleFactor`（如内建屏 2x + 外接 1080p 1x、上下错位） | 坐标在 Quartz 全局坐标系（左上原点）与 AppKit 坐标系（左下原点）之间按屏精确转换；悬浮面板跨屏弹出时强制约束在对应屏幕 `visibleFrame` 内，不因缩放差异产生错位裁切或模糊图标。 | `TriggerEngine` / `PanelWindowKit` |
| E-02 | **多屏内侧接缝误触、主屏切换与热插拔** | 计算相邻显示器公共重叠区间；监听 `NSApplication.didChangeScreenParametersNotification` | 跨屏移动光标经过公共内侧接缝时屏蔽边缘唤醒，仅外侧物理边缘响应；热插拔外接显示器时若面板所在屏消失，自动迁移并停靠至主屏对应边缘；重新计算外侧边缘拓扑。 | `TriggerEngine` / `PanelWindowKit` |
| E-03 | **MacBook 刘海（Notch）与顶部菜单栏避让** | 读取 `NSScreen.safeAreaInsets.top` 与 `auxiliaryTopLeftArea` / `auxiliaryTopRightArea` | 当用户选择**上边缘（Top Edge）**触发时，自动剔除屏幕顶部中央刘海死区与左右菜单栏图标高频点击区间，或将上边缘呼出位置严格限制在菜单栏下方 `visibleFrame.maxY`；提示用户上边缘触发避让菜单栏下拉冲突。 | `TriggerEngine` / `PanelWindowKit` |
| E-04 | **原生全屏应用与游戏模式（Full-Screen & Game Mode）** | 检测前台窗体 `frame == screen.frame` / 全屏 Space 状态及用户免打扰名单 | 面板配置 `NSWindow.CollectionBehavior` 含 `.fullScreenAuxiliary` 与 `.canJoinAllSpaces`，允许在 Final Cut Pro 等全屏创作软件上方作为非激活浮层弹出；若命中使用者设定的“全屏/游戏免打扰名单”，则自动抑制边缘悬停与快捷键以外的触边唤醒。 | `PanelWindowKit` / `TriggerEngine` |
| E-05 | **Stage Manager、Spaces 切换与系统触发角冲突** | 检查系统 `com.apple.dock` 触发角配置建议；监听 `NSWorkspace.activeSpaceDidChangeNotification` | 边缘热区默认向内缩进，四角保留 `16pt × 16pt` 盲区，避免触发 macOS 原生“快速备忘录/调度中心/锁屏”触发角；Stage Manager 启用时面板不归入台前侧边栏缩略图堆，始终按独立工具浮层渲染；切换 Space 时平滑跟随当前活跃桌面。 | `TriggerEngine` / `PanelWindowKit` |
| E-06 | **`macOS 15` (Sequoia) 边缘窗口平铺冲突** | `#available(macOS 15, *)` 判断系统版本与鼠标拖拽特征 | `macOS 15` 允许拖住普通应用窗口贴近屏幕左/右/上边缘触发平铺预览。`DragToEdgeWake` **仅在外部拖拽荷载包含文件 URL（非拖窗口标题栏）或热区驻留区分时唤醒**；若识别到用户正在拖动普通应用窗口标题栏（可结合热区边缘滞后与拖拽类型过滤），坚决不弹出悬浮面板抢占平铺提示。 | `TriggerEngine` / `DragDropKit` |
| E-07 | **TCC 权限被拒或运行期被用户撤权** | 事件驱动检查（`didBecomeActive` / 面板唤醒探针、`CGPreflightListenEventAccess`、`AXIsProcessTrustedWithOptions`、`CGEventTap` 的 `.tapDisabledByTimeout` / `.tapDisabledByUserInput` 回调） | 绝不崩溃或死循环弹系统框，且运行期不使用常驻定时轮询。若因 `.tapDisabledByUserInput` 且 `CGPreflightListenEventAccess() == false` 检测到撤权，立即销毁事件挂钩并降级至 Carbon 快捷键 + 菜单栏模式（不强行重开），面板顶部显示可折叠黄色提示条提供 Deep Link 跳转“系统设置”；若仅因 `.tapDisabledByTimeout` 临时禁用，自动 `CGEvent.tapEnable` 恢复并限流记录日志。 | `SystemPermissionsKit` / `TriggerEngine` |
| E-08 | **超大目录（10,000+ 文件 / `node_modules`）** | 异步目录流式枚举 + 计数阈值 & 排除规则匹配 | `FileIndexEngine` 默认内置排除重型依赖目录（`node_modules`、`.git/objects`、`DerivedData`、`.build` 等，可配置），对显式打开的万级目录采用分批异步投递与虚拟化列表渲染，缩略图严格按可见视口按需向 `QLThumbnailGenerator` 请求并设 LRU 上限，保证首屏渲染 `< 300ms` 且滚动满帧。 | `FileIndexEngine` / `PreviewEngine` |
| E-09 | **iCloud Drive 未下载占位文件（`.icloud` / Dataless）** | 检查 `URLResourceKey.ubiquitousItemDownloadingStatusKey` 与 `.icloud` 后缀模式 | 列表中显示云朵下载状态角标，**鼠标悬停或目录扫描绝不触发隐式自动下载**（防止动辄拉取数 GB 视频耗尽流量与磁盘）；仅当用户显式按下 `Space` 预览（提示“正在从 iCloud 下载”）或拖出文件时，通过 `NSFilePromiseProvider` / `FileManager.startDownloadingUbiquitousItem` 协调按需下载并显示进度条。 | `FileIndexEngine` / `PreviewEngine` / `DragDropKit` |
| E-10 | **外置硬盘拔出 / SMB 网络卷断开或高延迟** | 监听 `NSWorkspace.didUnmountNotification` 及 I/O 超时控制（如异步 `stat`/枚举设超时保护） | 外置盘安全推出或异常拔出时，面板中对应分组立即切换为“卷已离线（等待重新挂载）”优雅占位态（保留置顶与配置数据不丢失），同时主动释放占用的目录句柄防止系统报错“磁盘无法推出”；SMB 高延迟网络卷自动关闭实时深层预加载缩略图与高频监视，改为显式按需刷新。 | `FileIndexEngine` / `StorageSettingsKit` |
| E-11 | **符号链接（Symlink）、替身（Finder Alias）与损坏链接** | 读取 `URLResourceKey.isSymbolicLinkKey`、`isAliasFileKey` 与 `resolvingSymlinksInPath` / Bookmark 解析 | 有效 Symlink 与 Finder Alias 在图标左下角显示系统标准小箭头徽标，支持预览其指向目标的摘要或进入指向目录；遇到循环软链限制最大解析深度防死循环；若指向目标已删除（Broken Link），显示断链警示图标并在右键提供“定位原文件 / 移到废纸篓”。 | `FileIndexEngine` / `PreviewEngine` |
| E-12 | **拖拽取消（`ESC`）与目标应用拒收文件类型** | `NSDraggingSession` 代理回调 `draggingSession(_:endedAt:operation:)` 检查 `NSDragOperation` | 拖拽中按 `ESC` 或拖回面板原位松手时，立即触发系统取消动画回到原卡片，不发生文件移动或删除；若目标第三方应用（如纯文本编辑框、不支持某种视频格式的编辑器）返回 `NSDragOperation.none`，面板下方给予轻量浮层提示“目标应用不支持接收所选文件类型”，文件保持原地不动。 | `DragDropKit` |
| E-13 | **`macOS 26` (Tahoe) 材质适配与单实例启动冲突** | `#available(macOS 26, *)` 条件编译分支；启动时检查 `NSRunningApplication.runningApplications(withBundleIdentifier:)` | 在 `macOS 26` 启用适配系统新一代窗口材质与更新后的 TCC 提示交互，在 `macOS 14.0` / `macOS 15` 平滑回退至 `NSVisualEffectView`；若用户在已有实例运行时从“应用程序”或 Spotlight 再次双击启动 `Folder Slice`，新进程发送唤醒通知激活既有实例面板后立即优雅退出，防止双 `CGEventTap` 与双图标冲突。 | `AppCore` / `PanelWindowKit` |
