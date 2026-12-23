# Mac VM 自动化与人工验证方案（Mac VM Verification Plan）

为充分利用本地具备 Mac 虚拟机（Mac VM）的测试条件，并确保 **文件夹夹（Folder Slice）** 在零权限洁净环境、运行期撤权、多显示器混合缩放、`macOS 15` 窗口平铺避让及无 Xcode 洁净机器公证安装等关键场景下稳定可靠，本文档制定标准化的 Mac VM 快照管理规范、TCC 重置脚本、分维度测试用例矩阵以及签名公证与 Sparkle 2 发布核验流程。

所有验证范围严格对齐 [产品与 UX 规划](./01-product-and-ux.md)、[macOS 原生技术架构](./02-native-architecture.md)、[系统权限、安全隐私与分发策略](./03-permissions-and-distribution.md) 及 [开发路线图与里程碑](./04-roadmap-and-milestones.md)。

---

## 1. Mac VM 环境架构与 5 大标准化基线快照（Snapshot A ~ E）

### 1.1 虚拟化平台兼容性
本方案适用于主流 macOS 虚拟化工具，团队可根据宿主机（Apple Silicon 优先）选择其一：
* **Apple `Virtualization.framework` / UTM / Tart（推荐自动化 CI 复测）**：支持通过命令行快速克隆干净 macOS 镜像并挂载共享目录。
* **Parallels Desktop / VMware Fusion（推荐交互式多屏与拖拽手势测试）**：对双虚拟显示器、不同 HiDPI 缩放比例、Stage Manager 及外置卷挂载模拟最为直观。

### 1.2 系统版本覆盖矩阵
* **最低基线必测环境**：`macOS 14.0` (Sonoma) —— 全量 P0/P1/P2 用例必测基线。
* **专项兼容环境**：`macOS 15` (Sequoia) —— 重点验证原生窗口平铺（Window Tiling）与边缘热区冲突避让。
* **条件前瞻环境**：`macOS 26` (Tahoe，在本地可用该版本 VM 镜像时执行) —— 重点验证 `@available(macOS 26, *)` 条件材质（Liquid Glass vs `NSVisualEffectView` 回退）与新版 TCC 权限提示交互。

### 1.3 五大标准基线快照定义（Snapshot A ~ E）

| 快照编号 | 快照名称与目标系统 | 预置系统状态与权限配置 | 主要承接测试范围 |
| :--- | :--- | :--- | :--- |
| **`Snapshot A`** | **全新未授权干净状态**<br>（`macOS 14.0` 基线；可复用于 `macOS 15` / `macOS 26` 干净安装复测） | 刚完成 macOS 初始化向导；`com.folderslice.app` 未授予任何 TCC 权限（`Input Monitoring`、`Accessibility`、`Files & Folders`、`Automation` 全空）；预置标准测试目录（Desktop/Documents/Downloads 及含 10,000+ 文件的压测目录）。 | 首次启动 Onboarding 引导、拒权后零崩溃降级、Carbon 快捷键零权限保底、按需 `Files & Folders` 首次弹窗时机。 |
| **`Snapshot B`** | **全部推荐权限已授予状态**<br>（`macOS 14.0` / `macOS 15`） | 已完成 Onboarding，在“系统设置 -> 隐私与安全性”中已授予 `Input Monitoring`、`Accessibility`（含可选）及典型目录 Security-Scoped Bookmarks；安装有 Finder、TextEdit、Pages、Keynote、Word、Final Cut Pro/Figma/Slack/Chrome（或对应可用测试端）。 | 四边悬停唤醒、`DragToEdgeWake`、`Quick Jump` 中键拦截、全格式预览、全第三方应用拖拽兼容矩阵、性能与内存基准采样。 |
| **`Snapshot C`** | **部分拒绝 / 运行期撤销权限状态**<br>（`macOS 14.0`） | 已完成引导但处于部分拒绝状态（例如已授予 `Input Monitoring` + `Files & Folders` 而拒绝 `Accessibility`），或运行中在系统设置撤销 `Input Monitoring` / `Accessibility`；包含至少 1 个已被移动/重命名导致 Bookmark 失效的目录。 | 拒权降级（如 `Accessibility` 缺失下 `Quick Jump` 降级）、运行期撤权实时感知、自动切换降级提示条、Bookmark 失效修复引导、重新授权后恢复（含一键重启生效路径）。 |
| **`Snapshot D`** | **多屏混合 DPI + Stage Manager + 新特性拓扑**<br>（`macOS 14.0` + `macOS 15`；可用时含 `macOS 26`） | 配置 **2 个虚拟显示器**：主屏 `2x` HiDPI（如模拟 MacBook 内置带刘海/菜单栏区域或高分屏），副屏 `1x` 非 Retina 标准缩放（支持左右/上下非对称排列）；启用 **Stage Manager（台前调度）**；在 `macOS 15` 下开启系统 Window Tiling；在 `macOS 26` 可用环境下核查条件视觉材质与 TCC 弹窗。 | 多屏外侧物理边缘过滤、内侧拼接边界零误触、Quartz/AppKit 坐标转换、刘海避让、`macOS 15` 平铺冲突、全屏 Space 与 Spaces 切换、Multi-slot 与 `Pin to Desktop`。 |
| **`Snapshot E`** | **无 Xcode 洁净用户机**<br>（`macOS 14.0` / `macOS 15`） | **未安装 Xcode 与 Command Line Tools**、未配置任何开发证书或本地信任策略的普通标准用户账号环境，网络可访问测试用本地/内网 Sparkle `appcast.xml` 服务。 | Gatekeeper 首次打开校验、公证后 DMG 拖入 `/Applications` 安装体验、Hardened Runtime 无开发依赖运行、Sparkle 2 增量/全量升级与 EdDSA 验签。 |

### 1.4 可重复 TCC 状态重置命令集

在非还原整机快照的快速回归迭代中，可通过以下 `tccutil` 与系统清理命令将 VM 快速恢复至可重复的干净权限起点（假设 Bundle ID 为 `com.folderslice.app`）：

```bash
# 1. 单独重置 Input Monitoring（边缘悬停 / DragToEdgeWake）
tccutil reset ListenEvent com.folderslice.app

# 2. 单独重置 Accessibility（中键 / Quick Jump 拦截）
tccutil reset Accessibility com.folderslice.app

# 3. 重置受保护目录权限（桌面 / 文稿 / 下载 / 可移动卷）
tccutil reset SystemPolicyDesktopFolder com.folderslice.app
tccutil reset SystemPolicyDocumentsFolder com.folderslice.app
tccutil reset SystemPolicyDownloadsFolder com.folderslice.app
tccutil reset SystemPolicyRemovableVolumes com.folderslice.app

# 4. 重置 Automation (AppleEvents)
tccutil reset AppleEvents com.folderslice.app

# 5. 一键重置该应用全部 TCC 授权记录（用于快速模拟 Snapshot A 权限状态）
tccutil reset All com.folderslice.app

# 6. 清理本地配置快照、缩略图缓存与 UserDefaults（彻底重置应用数据）
rm -rf ~/Library/Application\ Support/com.folderslice.app/
rm -rf ~/Library/Caches/com.folderslice.app/
defaults delete com.folderslice.app 2>/dev/null || true
```

---

## 2. 分维度详细测试用例矩阵（Detailed Test Matrices）

### 2.1 权限、安全与生命周期测试矩阵（`TC-PERM-01` ~ `TC-PERM-08`）

| 用例编号 | 前置快照 | 测试步骤 | 预期结果 | 量化通过标准 |
| :--- | :---: | :--- | :--- | :--- |
| **`TC-PERM-01`** | `Snapshot A` | 首次双击启动应用，完整走完 Onboarding 引导并逐项点击跳转到“系统设置”授予 `Input Monitoring`。 | 菜单栏图标出现，Onboarding 分步说明清晰，点击授权准确拉起 `Privacy_ListenEvent` 面板；授权后（按系统进程缓存状态）立即生效或展示一键重启横幅（`立即重启以生效`），重启后可边缘呼出。 | 零崩溃；Deep Link 跳转命中率 100%；在 `macOS 14.0`/`15` 下满足二选一：返回后 `< 2s` 内自动识别生效，或识别 `CGEvent.tapCreate` 进程缓存返回 `nil` 后展示一键重启横幅且点击重启后立即激活。 |
| **`TC-PERM-02`** | `Snapshot A` | 首次引导时拒绝 `Input Monitoring`（及可选 `Accessibility`），随后尝试将鼠标移至屏幕边缘及按下 `⌥Space`。 | 不弹出阻塞报错框；边缘悬停静默禁用；`⌥Space`（Carbon 热键）成功呼出面板，顶部显示可折叠的非阻塞降级提示条。 | 降级状态下热键与菜单栏 100% 可用；绝不连续弹窗骚扰。 |
| **`TC-PERM-03`** | `Snapshot B` | 保持应用运行并呼出过面板，切至“系统设置”手动关闭 `Input Monitoring` 开关，返回桌面再次触碰屏幕边缘及按 `⌥Space`；随后在系统设置重新打开开关。 | 撤权触发 `.tapDisabledByUserInput`（且 `CGPreflightListenEventAccess() == false`）后立即安全销毁并停用边缘监听、切换至降级状态，顶部提示“输入监听权限已撤回”；`⌥Space` 仍可用。 | 撤权后不闪退、不死循环重启用 `CGEventTap`、CPU 无空转飙高（`< 0.5%`）；重新勾选后满足二选一：自动恢复生效，或点击系统缓存提示的一键重启横幅后立即恢复生效。 |
| **`TC-PERM-04`** | `Snapshot C` | 在仅拒绝 `Accessibility`（`Input Monitoring` 保持授权）的环境下，于设置中尝试开启鼠标中键 `Quick Jump` 拦截选项。 | `AXIsProcessTrustedWithOptions` 返回 `false`，阻止启用全局鼠标拦截并提示降级方案（改用常规组合快捷键打开 `Quick Jump`）。 | 不影响边缘悬停（`Input Monitoring`）与普通按键操作；全局鼠标中键原生行为不被吞掉。 |
| **`TC-PERM-05`** | `Snapshot B` | 通过 `NSOpenPanel` 添加 `Desktop`、`Downloads` 及一个虚拟外置磁盘卷，记录分组后完全退出并重启 VM。 | 首次添加时触发系统 `Files & Folders` 确认；VM 重启开机自启（`SMAppService.mainApp`）后所有目录直接可读，无需再次弹窗。 | Security-Scoped Bookmark 重启恢复率 100%；全过程未请求 Full Disk Access。 |
| **`TC-PERM-06`** | `Snapshot C` | 应用未运行时在 Finder 中重命名或移动一个已导入目录，然后启动应用并切换至该分组。 | `BookmarkRecord` 解析识别失效，该分组展示清晰“目录已移动/失效 — 重新定位或移除”修复条，其余分组完全正常。 | 无崩溃或无限 IO 重试；通过修复按钮重新定位后恢复正常索引。 |
| **`TC-PERM-07`** | `Snapshot B` | 触发“获取当前 Finder 选中路径”可选联动动作。 | 仅在此刻按需（Just-in-Time）触发一次 `Automation` (AppleEvents) 授权弹窗；普通浏览/预览/拖拽全流程不触发该弹窗。 | 普通主流程对 `Automation` 权限依赖为 0。 |
| **`TC-PERM-08`** | `Snapshot E` | 在无 Xcode 洁净机挂载已公证 DMG，拖入 `/Applications` 后首次双击运行。 | Gatekeeper 校验通过（仅展示标准的“从互联网下载”一次确认，无“无法验证开发者/已损坏”警告），功能完整可用。 | 无 Developer Tools 依赖报错；冷启动 `< 400ms`。 |

---

### 2.2 触发与多屏窗口行为测试矩阵（`TC-WIN-01` ~ `TC-WIN-11`）

| 用例编号 | 前置快照 | 测试步骤 | 预期结果 | 量化通过标准 |
| :--- | :---: | :--- | :--- | :--- |
| **`TC-WIN-01`** | `Snapshot B` | 开启左/右/上/下四边悬停，设定悬停驻留延迟 `150ms`、自动收起延迟 `autoHideDelayMilliseconds = 350ms`；先以鼠标快速掠过边缘（`< 80ms`）及停留四角 `16pt × 16pt` 盲区，再悬停边缘 `> 150ms` 并移入/移出面板。 | 快速掠过与角落盲区均不误触发；悬停超 `150ms` 平滑滑出；指针移入面板后取消自动隐藏计时器，移出面板超 `350ms` 后自动收起。 | 100 次掠过与盲区测试误触发率 `0%`；悬停命中延迟误差 `±20ms`，自动收起延迟误差 `±30ms`，首帧渲染 `< 50ms`。 |
| **`TC-WIN-02`** | `Snapshot B` | 在 Finder 选中 2 个文件按住左键拖动（`.leftMouseDragged`）并触碰设定屏幕边缘热区，随后移入面板某文件夹松手。 | 触发 `DragToEdgeWake`，面板即时滑出接管，松手后文件按规则投递至目标文件夹。 | 连续 20 次拖拽唤醒成功率 100%；拖拽过程中不丢失选区。 |
| **`TC-WIN-03`** | `Snapshot A` | 零 TCC 权限下按下全局快捷键 `⌥Space`，连续快速按压 10 次开/关。 | 面板稳定切换显隐状态，无卡死或状态错乱。 | 响应延迟 `< 50ms`，状态机无死锁。 |
| **`TC-WIN-04`** | `Snapshot D` | 在 `1x` + `2x` 混合缩放双屏开启“仅外侧物理边缘触发”，在两屏相邻内侧拼接边缘来回移动与悬停 30 次；并将副屏拖拽至主屏上方/左侧测试非对称排列。 | 内侧拼接边界完全屏蔽，绝不误呼出；仅在两块屏幕的最外侧物理边界触发，且面板弹出在当前指针所在屏幕与对应 DPI 下清晰无模糊。 | 内侧边缘误触 `0` 次；Quartz 与 AppKit 坐标换算在左右/上下排布下偏差 `0px`。 |
| **`TC-WIN-05`** | `Snapshot D` | 在带刘海模拟主屏启用顶部边缘热区，将鼠标移至刘海区域与系统菜单栏两侧触发。 | 顶部热区自动避开刘海不可见区与菜单栏安全边界，展开面板不被刘海及菜单栏遮挡。 | 面板顶部与菜单栏/刘海无重叠像素。 |
| **`TC-WIN-06`** | `Snapshot D` (`macOS 15`) | 在 `macOS 15` (Sequoia) 中开启系统原生 Window Tiling，拖动一个 Finder 窗口贴近屏幕左/右边缘触发系统平铺预览，并与文件夹夹边缘触发对比。 | `DragToEdgeWake` / 悬停正确识别应用窗口拖拽 vs 文件拖拽及边缘避让区域，不与 macOS 原生窗口平铺热区产生闪烁抢占。 | 系统平铺与面板边缘触发均可独立正常使用，互不干扰。 |
| **`TC-WIN-07`** | `Snapshot D` (`macOS 26` 可用时) | 在 `macOS 26` (Tahoe) 环境与 `macOS 14.0` 环境分别启动面板，切替 Light/Dark 系统外观。 | `macOS 26` 正确走 `@available(macOS 26, *)` 材质分支且文字对比度清晰；`macOS 14.0`/`15` 稳定回退 `NSVisualEffectView`。 | 两代系统下均无 UI 透明过曝或控件错位。 |
| **`TC-WIN-08`** | `Snapshot B` | 将 Safari 与 Keynote 切至原生全屏模式（Full-Screen Space），随后通过边缘悬停及 `⌥Space` 呼出面板。 | 面板正常叠加显示在全屏应用之上，不强制跳回普通桌面 Space。 | 100% 保留在当前 Full-Screen Space 上方。 |
| **`TC-WIN-09`** | `Snapshot D` | 开启 Stage Manager，并在多个 Spaces 间切换，同时测试系统触发角（Hot Corners）同侧 `16pt × 16pt` 角落盲区避让。 | 面板在跨 Space 切换后仍可正常呼出，不被 Stage Manager 左侧缩略条遮挡或抢焦点；指针停靠系统触发角 `16pt × 16pt` 盲区内时不误拉起面板。 | 切换 Space 后面板状态与位置正确重置/保持；角落盲区冲突率为 `0%`。 |
| **`TC-WIN-10`** | `Snapshot B` | 打开 TextEdit 输入文字并保持光标闪烁：先悬停呼出面板浏览文件、滚动、悬停预览（被动模式）；再点击面板搜索框输入拼音搜索并按 `Esc`（显式键入模式）。 | 被动模式下 TextEdit 菜单栏与光标始终保持激活；点击搜索框后仅面板成为 `Key Window` 接收输入（顶部菜单栏仍归属 TextEdit）；按 `Esc` 后焦点立即回到 TextEdit，直接打字可继续录入。 | 严格符合 Dual Focus Contract；未调用 `NSApp.activate(ignoringOtherApps:)`。 |
| **`TC-WIN-11`** | `Snapshot B` | 切换 `Pin to Desktop` 模式、四边 Multi-slot 停靠，并从 Final Cut Pro 切至 Xcode 验证前景应用自动切组，以及鼠标中键 `Quick Jump`。 | 固定模式常驻桌面不自动隐藏；切至不同前台 App 时在 300ms 内自动切至对应绑定分组；中键弹出 `Quick Jump` 菜单选定分组立即跳转。 | 分组切换准确率 100%；`Quick Jump` 响应无明显掉帧。 |

---

### 2.3 预览格式与大目录性能测试矩阵（`TC-PREV-01` ~ `TC-PREV-13`）

| 用例编号 | 前置快照 | 测试步骤 | 预期结果 | 量化通过标准 |
| :--- | :---: | :--- | :--- | :--- |
| **`TC-PREV-01`** | `Snapshot B` | （**Phase 1 P0**）分别悬停与按 `Space` 预览 PNG、JPG、HEIC、WebP 与动图 GIF。 | 缩略图快速加载；`Space` 独立非激活预览子面板正常显示静态图与 GIF 连续动效。 | 首图显示 `< 100ms`；未触发 `QLPreviewPanel.shared()`。 |
| **`TC-PREV-02`** | `Snapshot B` | （**Phase 1 P0**）预览 MP4/MOV 视频与 MP3/WAV 音频，拖动播放进度条后关闭预览。 | 专用音视频预览视图可直接播放与拖拽进度条，关闭预览子面板后声音立即停止释放解码器。 | 关闭后无后台残留音频；内存回落至正常水平。 |
| **`TC-PREV-03`** | `Snapshot B` | （**Phase 1 P0**）预览包含 30+ 页的 PDF 文档，进行上下翻页与缩放。 | PDF 流畅渲染与翻页，面板主体不丢失前序应用背景态。 | 翻页无白屏卡顿。 |
| **`TC-PREV-04`** | `Snapshot B` | （**Phase 2 P1**）预览含代码块与表格的 `.md` Markdown 文件，以及标准格式 `.srt` 字幕文件。 | Markdown 呈现结构化富文本渲染；`.srt` 呈现带序号与时间轴的可读字幕预览视图。 | 编码识别正确（UTF-8 中文无乱码）。 |
| **`TC-PREV-05`** | `Snapshot B` | （**Phase 1 P0**）选中普通文件夹，分别悬停与按 `Space` 预览内部条目速览（子项数量、总条目预览列表）。 | 普通文件夹展示内部条目速览，不改变目录结构，面板不抢占前台焦点。 | 速览响应 `< 100ms`；未触发 `QLPreviewPanel.shared()`。 |
| **`TC-PREV-06`** | `Snapshot B` | （**Phase 1 P0**）将鼠标快速连续滑过 20 个文件（每个停留 `< 100ms`），再在一个文件停留 `> 250ms` 触发悬停预览，随后按 `Space` 打开大图并按方向键切换。 | 快速划过不闪烁触发预览；250ms 防抖生效后平稳弹出轻量预览；`Space` 预览支持键盘上下左右切换文件。 | 防抖过滤有效，无并发预览重叠窗口。 |
| **`TC-PREV-07`** | `Snapshot B` | （**Phase 2 P1**）对处于 iCloud Drive 未下载状态（Dataless / `.icloud`）的 2GB 视频文件进行缩略图加载与 `Space` 预览。 | 明确显示“iCloud 云端占位（未本地下载）”角标与文件大小提示，**不自动触发静默全量下载**，提供手动触发下载按钮。 | 观察网络流量为 `0`（不触发 2GB 后台偷跑下载）。 |
| **`TC-PREV-08`** | `Snapshot B` | （**Phase 1 P0**）导入包含 10,000+ 文件的目录（含深层子目录或 `node_modules`），记录扫描耗时并在 Grid/List 下快速上下滚动。 | 异步索引完成且首屏可交互；滚动跟手无掉帧；随后切换另一分组测试 `Task.cancel()` 取消机制。 | 扫描与首屏渲染 `< 300ms`；滚动帧率 `>= 55 fps`；连续预览峰值内存 `< 250MB`。 |
| **`TC-PREV-09`** | `Snapshot B` | （**Phase 1 P0**）在目录中同时存在损坏符号链接（Broken Symlink）与 Finder 替身（Alias）时浏览并触发预览。 | 面板正常列出其余有效文件，对损坏链接显示失效图标与提示，不崩溃或抛出未捕获异常。 | 零崩溃；单条损坏项不影响整个目录加载。 |
| **`TC-PREV-10`** | `Snapshot B` | （**Phase 1 P0**）挂载一个虚拟外置卷或 SMB 目录后将其强制弹出/断开网络，观察面板表现。 | `FileIndexEngine` 优雅降级展示“卷已断开/不可用”状态提示，恢复挂载后自动或点击刷新恢复。 | 无主线程 I/O 卡死（Beachball），CPU 保持 `< 1%`。 |
| **`TC-PREV-11`** | `Snapshot B` | （**Phase 2 P1**）悬停与按 `Space` 预览相机 RAW 原始文件（`.dng` / `.cr3` / `.nef`）。 | 独立非激活预览子面板正常解码渲染 RAW 图像并展示 EXIF 拍摄信息。 | 解码不阻塞主线程；峰值内存 `< 250MB`。 |
| **`TC-PREV-12`** | `Snapshot B` | （**Phase 2 P1**）悬停与按 `Space` 预览 `.mid` MIDI 音频文件，测试播放与停止。 | 正常播放或渲染 MIDI 音轨信息；关闭子面板后音频立即终止释放。 | 无残留音频或异常报错。 |
| **`TC-PREV-13`** | `Snapshot B` | （**Phase 2 P1**）选中 `.app` 应用包、`.fcpbundle` 资源库及 `.xcodeproj` 工程包，测试点击展开保护与按 `Space` 预览。 | Package 包识别为整体对象（不误当普通文件夹直接展开破坏包结构），提供受控只读元信息预览卡片（体积/修改时间/内置摘要）。 | Package 包零误展开、零写入风险。 |

---

### 2.4 第三方应用拖拽兼容矩阵（`TC-DRAG-01` ~ `TC-DRAG-10`）

| 用例编号 | 前置快照 | 目标场景 / 应用 | 操作步骤与预期行为 | 通过标准 |
| :--- | :---: | :--- | :--- | :--- |
| **`TC-DRAG-01`** | `Snapshot B` | **Finder（单文件 & 多文件）** | 面板内选中 1 个文件及同时选中 5 个混合格式文件拖出至 Finder 桌面/窗口。 | 5 个文件全部成功复制/移动，文件图标缩略图跟手显示（非 SwiftUI `.onDrag` 失效态）。 |
| **`TC-DRAG-02`** | `Snapshot B` | **Microsoft Word / Apple Pages** | 拖出 `.png` 图片与 `.pdf` 文档直接松手入编辑正文区。 | 文本光标处直接插入图片/文档对象，而非仅插入一段文件路径纯文本。 |
| **`TC-DRAG-03`** | `Snapshot B` | **Apple Keynote** | 拖出多张图片及 `.mp4` 视频至幻灯片画布。 | 幻灯片直接生成媒体图层并可播放。 |
| **`TC-DRAG-04`** | `Snapshot B` | **Final Cut Pro（或视频剪辑软件）** | （Phase 1 P0）拖出 `.mp4` / `.mov` / `.wav` 素材至时间线或媒体池；（Phase 2 P1）拖出 `.fcpbundle` Package 包至 Finder。 | 素材正常导入时间线；Package 包保持完整性不散架。 |
| **`TC-DRAG-05`** | `Snapshot B` | **Figma / Sketch / 设计工具** | 拖出 `.png` / `.svg` / `.jpg` 至画布区域。 | 设计画布直接生成对应矢量/位图图层。 |
| **`TC-DRAG-06`** | `Snapshot B` | **Mail / Slack / Chrome 网页上传框** | 拖出附件至邮件正文、Slack 聊天窗口及 Chrome `<input type="file">` 网页上传热区（如网盘/GitHub issue）。 | 均成功触发附件添加或网页文件上传队列。 |
| **`TC-DRAG-07`** | `Snapshot B` | **外部拖入：同卷移动 vs 跨卷复制** | 从同卷桌面拖入文件 A 至面板目录（不按修饰键 & 按住 `Option`）；从另一虚拟外置卷拖入文件 B（不按修饰键 & 按住 `Command`）。 | 遵循 `URL.volumeIdentifierKey` 判定：同卷默认移动、`Option` 强制复制；跨卷默认复制、`Command` 强制移动；指针角标与系统一致。 |
| **`TC-DRAG-08`** | `Snapshot B` | **Spring-loaded 弹簧加载** | 从外部拖动文件悬停在面板中某文件夹图标上 600ms 不松手。 | 自动展开/进入该子文件夹内部，松手投递至深层目录后可正常回退。 |
| **`TC-DRAG-09`** | `Snapshot B` | **同名冲突安全与废纸篓保护** | 向面板目标目录拖入已存在同名文件的项目，分别测试“保留两者”、“移入废纸篓替换”、“跳过”以及右键删除文件。 | 绝不静默覆盖丢失原数据；选择替换或删除均通过 `FileManager.default.trashItem` 将旧文件移入系统废纸篓，可在废纸篓中找回。 |
| **`TC-DRAG-10`** | `Snapshot B` | **拖拽取消与拒收处理** | 拖出文件悬停在外部应用上按下 `ESC` 键；或将 `.dmg` 文件拖至不支持该格式的纯文本输入框。 | 按 `ESC` 后系统拖拽动画平滑回弹取消，原文件毫发无损；目标拒收时安全结束 Session 无异常报错。 |

---

## 3. 打包、签名、公证与 Sparkle 2 自动更新核验清单

每次生成 `Phase 2` Release Candidate（v1.0 RC）或正式版本 DMG 时，发布工程师必须在构建机及 Mac VM `Snapshot E` 上完整执行以下检查脚本并归档输出日志：

### 3.1 代码签名与 Hardened Runtime 核验

```bash
# 1. 深度严格验证 .app Bundle 签名与所有内嵌框架（含 Sparkle.framework）
codesign --verify --deep --strict --verbose=2 /Applications/FolderSlice.app

# 2. 检查签名证书链与 Hardened Runtime 标志 (flags=0x10000(runtime))
codesign -dvv /Applications/FolderSlice.app

# 3. 检查实际嵌入的 Entitlements（确认无危险宽泛权限如 disable-library-validation）
codesign -d --entitlements - --xml /Applications/FolderSlice.app

# 4. Gatekeeper 静态评估（必须在未信任的洁净环境或公证后执行）
spctl --assess -vv --type execute /Applications/FolderSlice.app
```

**通过标准**：
* `codesign --verify` 返回退出码 `0` 且输出 `valid on disk`、`satisfies its Designated Requirement`。
* `CodeDirectory` 包含 `runtime` 标志。
* `spctl --assess` 输出 `accepted` 且 `source=Notarized Developer ID`。

### 3.2 Apple Notarization（公证与装订）核验

```bash
# 1. 提交 DMG 至 Apple 公证服务（以 Keychain Profile 为例）
xcrun notarytool submit FolderSlice-v1.0.0.dmg \
  --keychain-profile "AC_NOTARY_PROFILE" \
  --wait

# 2. 若需审计公证详细日志
xcrun notarytool log <SUBMISSION_UUID> \
  --keychain-profile "AC_NOTARY_PROFILE"

# 3. 将公证票据装订 (Staple) 至 DMG 与 .app
xcrun stapler staple FolderSlice-v1.0.0.dmg
xcrun stapler validate FolderSlice-v1.0.0.dmg
```

**通过标准**：`notarytool` 状态为 `Accepted`，`stapler validate` 返回 `The validate action worked!`。

### 3.3 Sparkle 2 自动更新链路核验（于 `Snapshot E` 执行）

1. **配置检查**：确认 `Info.plist` 中 `SUFeedURL` 指向 HTTPS 端点、`SUPublicEDKey` 与构建机器签名私钥匹配。
2. **签名校验**：使用 Sparkle 自带工具 `sign_update` 对新版本 DMG 生成 EdDSA 签名并写入 `appcast.xml`。
3. **VM 端到端升级实测**：
   * 在 `Snapshot E` 安装较低版本号构建（如 `v0.9.0`）并打开至少 1 个已授权分组目录（验证配置与 Bookmark 跨版本继承）。
   * 点击菜单栏“检查更新”，验证 Sparkle 2 拉取 `appcast.xml`、展示更新日志、下载更新包、校验证书与 EdDSA 签名、自动重启替换 `/Applications/FolderSlice.app`。
   * 重启后验证：新版本号生效、原 TCC 权限（若使用同 Team ID + 同 Bundle ID + 稳定 Designated Requirement 签名）无需重新弹窗授权、`config.v1.json` 分组与置顶数据完整保留。
