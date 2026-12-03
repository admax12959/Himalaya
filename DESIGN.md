# Himalaya macOS 设计与交互规范（`DESIGN.md`）

> **权威定位**：本文档为 Himalaya v2 全站 UI/UX、动效物理、交互状态与无障碍行为的**单一真理源（Single Source of Truth）**。所有界面实现、组件底座（`Sources/HimalayaDesign/**`）、壳层（`Sources/HimalayaApp/Shell/**`）与 22 项自动化契约门禁（`DesignSystemContractTests.swift`）及 `--gui-smoke` 运行时几何门禁均以本文档为准。

---

## 1. 设计哲学与不可违反铁律

### 1.1 原生 macOS 克制美学
- **内容优先，零修饰噪音**：主工作区禁止出现解释性副标题段落、冗余二级说明卡片及“套娃式”箱中箱嵌套卡片（Card-in-Card）。
- **机械式信息收敛**：同一实体的状态、端口或操作结果在同一个视口内**只能有一个视觉真理源**，严禁在页头胶囊、卡片角落与底部状态条重复渲染同一状态。
- **零位移优先**：用户点击或悬停任何控件时，触发控件自身的屏幕坐标（`frame.minY` / `frame.minX`）不得因异步状态或反馈插入而发生位移。

### 1.2 显式 UI 状态机取代多 Bool 拼装
- **严禁隐式状态机**：禁止使用两个及以上松散布尔标志（如 `isLoading` + `hasError` + `isReady` + `isPopoverOpen`）拼凑 UI 生命周期与交互状态。
- **单一枚举真理源**：所有交互状态与异步流转必须由强类型 `enum` 状态机驱动（如 `PopoverTriggerState`、`PopoverHoverPhase`、`ProbingRevealPhase`、`ProbeMachineState`、`NetworkDiagnosticsMachine`、`LaunchGateMachine`、`DirectLaunchProcessState`、`LogsClearMachine`、`SidebarMachine`）。
- **DisplayLink 与 `@Observable` 隔离**：
  - `@Observable` ViewModel 仅暴露窄粒度视图投影，禁止在模块根 `View.body` 中直接读取高频变化集合或数组快照构造逻辑。
  - 所有列表项与动态卡片必须维持 `Equatable` / `Sendable`（或显式 `nonisolated init`），`ForEach` 闭包必须标注 `@Sendable`，禁止使用 `Canvas {`、`Group {` 与内联 `Binding(get:set:)`，杜绝 macOS DisplayLink 线程重入 `SIGTRAP`。

### 1.3 最小错误面与渐进披露
- **最小错误面**：不暴露冗余调试开关与中间指标；未就绪或空分支统一通过固定高度槽位或标准化空态承载，禁止通过条件 `EmptyView()` 造成纵向跳变。
- **渐进披露（`FeatureDemoTrigger` / `HimalayaHelpPopoverTrigger`）**：复杂底层机制（`preLaunchGate`、`blockUDP`、`directOriginalLaunch`、`networkDiagnosticsScope` 以及 Usage 统计口径）统一收拢在 `HimalayaHelpPopoverTrigger` / `FeatureDemoTrigger`（`PopoverTriggerState` + `PopoverHoverPhase`）中按需披露，保持主界面信息密度克制。

### 1.4 单行表单铁律（Zero Two-Line Setting Rows）与同卡同构原则
- **配置行（Setting Row）一律 `48pt` 单行**：
  - 左侧为 `13pt Medium` 主标签（`primary`），右侧为对齐卡片内边距的控件，全行只用一条基线、行高锁定 `HimalayaControlHeight.rowMin (48pt)`。
  - **严禁副标题行**：格式提示放入输入框 `placeholder`；实现细节（如 `HTTP_PROXY`、`--proxy-server`、`--proxy-bypass-list`）转入左侧标签的 `.help(...)` tooltip；需要机制讲解时在卡片标题或控件旁按需渐进披露，严禁每行各放一个 `?`。
  - **编译期 API 锁死**：`LabeledRow` 与 `HimalayaToggleRow` 彻底移除 `subtitle` 参数，仅暴露 `helpText: String? = nil`，从编译期杜绝双行配置行回归，并受 `DesignSystemContractTests.verifyZeroTwoLineSettingRows` 自动化门禁守护。
  - **校验错误零位移方案**：字段格式非法时通过 `.himalayaInputChrome(isError: true, isWarning: false)` 将 `1pt` 描边切换为红色（不改线宽、`0.0pt` 位移），错误文案挂输入框 `.help(...)` 与 `.accessibilityValue(...)`；**非法草稿绝不提交到 `ProxyConfig`，保留上一个合法值，也不触发探测**。格式合法但探测发现协议不可达（如 `httpOnlyDetected` 或对应协议不可达）时使用 `.himalayaInputChrome(isError: false, isWarning: true)` 呈现琥珀色 `1pt` 描边。严禁在行内插入错误行或增加底部校验错误汇总区。
- **实体 / 状态行（Entity Row）严格边界与同卡同构**：
  - 固定双行仅允许用于实时数据实体：**Antigravity Hero 门禁状态槽**（文本块垂直居中对齐 `40pt` Hero CTA）与 **Usage 模型数据表行**（第二行仅承载会变的实时数据，禁止静态解释）。
  - **同卡同构**：同一张 `ConcentricCard` 内要么全部是单行配置/键值行（如 ProxyHub 卡 01/02、Antigravity 卡 01 体检清单与卡 02 启动策略、Settings 卡 01/02/03/04），要么全部是双行数据实体行（如 Usage 模型表），**严禁单行与双行同卡混排**。

---

## 2. 信息架构、窗口 Chrome 与统一页壳契约

### 2.1 模块无关两栏壳层（`AppShellView`）
- **职责绝对隔离**：`AppShellView` 与顶部 Chrome 条严禁硬编码任何业务模块名或 ViewModel；全部工作区通过 `WorkspaceModule.swift` 中的 `WorkspaceModuleDescriptor` / `WorkspaceModuleRegistry` 与值类型徽标映射 `[WorkspaceModuleID: StatusDotTone]` 接入。
- **窗口级基础配置（`WindowChromeConfigurator`）**：
  - 启用 `.fullSizeContentView`、`titlebarAppearsTransparent = true`、`titleVisibility = .hidden`、`.toolbarStyle = .unifiedCompact`（挂载空 `NSToolbar` 居中系统红绿灯）。
  - 强制 `window.isMovableByWindowBackground = false`，窗口拖拽仅限 `WindowDragArea` 承载。
  - 最小窗口尺寸锁定 `.frame(minWidth: 640, minHeight: 560)`；根 `HStack(spacing: 0)` 与右舞台必须双层填充不透明 `HimalayaColor.canvas(isDark)`，且通过 `WindowChromeConfigurator.syncAppearance(window:appearance:isDark:)` 同步 `NSWindow.appearance` 与 `NSWindow.backgroundColor`，消除浅深切换与切页底色泄漏。

### 2.2 持久化折叠 Icon Rail 与 `1px` 分割线
- **禁止 `0pt` 隐藏侧边栏**：`SidebarRailView` 在收起态严禁设置 `width: 0`、`.opacity(0)`、`.allowsHitTesting(false)` 或 `.accessibilityHidden(true)`。
- **锁定几何常数（`AppShellMetrics`）**：

| 指标 Token | 数值 | 几何约束与不变式 |
| :--- | :--- | :--- |
| `expandedRailWidth` | `208pt` | 展开态固定宽度 |
| `collapsedRailWidth` | `76pt` | 必须严格 `> 0` 且 `>= trafficLightClearance`（`76pt`） |
| `titlebarHeight` | `40pt` | 顶部红绿灯与拖拽栏高度 |
| `railOuterPadding` | `16pt` | 侧栏左右外边距 |
| `navItemHorizontalPadding` | `12pt` | 导航项内水平边距 |
| `navIconSlotSize` | `20pt` | 导航图标槽位边长 |
| `brandMarkLeadingPadding` | `26pt` | 品牌标左侧起距 |
| `brandMarkSlotSize` | `24pt` | 品牌标槽位边长 |

- **图标水平中心锁定公式**（展开/收起切换误差 `< 0.01pt`）：
  - `collapsedCenter = collapsedRailWidth / 2 == 38.0pt`
  - `navIconCenter = railOuterPadding (16) + navItemHorizontalPadding (12) + navIconSlotSize / 2 (10) == 38.0pt`
  - `brandMarkCenter = brandMarkLeadingPadding (26) + brandMarkSlotSize / 2 (12) == 38.0pt`
- **全高 `1px` 不透明分割线**：`Rectangle().fill(HimalayaColor.shellDivider(isDark)).frame(width: 1)` 贯穿 `y = 0...H`，严禁使用半透明 `borderSubtle` 或在收起态隐藏；`shellDivider` 的 alpha 必须恒为 `1.0`。
- **首帧防崩溃开关与跨页状态保留**：
  - 侧边栏宽度折叠动画仅在首帧布局挂载完成（`onAppear` + `DispatchQueue.main.async`）后激活，避免启动期约束重入死循环。
  - `MainWorkspaceRootView` 保持 `switch moduleID` **单活动树挂载**（严禁 `ZStack` + `.opacity(0)` 保活：会导致双 `NSTableView` 常驻、后台布局重算与 VoiceOver 焦点树污染）；需跨切页保留的滚动锚点、筛选词与折叠态一律上提至对应 `@Observable` ViewModel 或 `WorkspaceNavigationState`。

### 2.3 Titlebar 滚动过渡与底层防闪
- **滚动覆盖遮罩（Scroll-Edge Cover）**：内容区滚动偏移 `scrollOffset <= -20.0pt` 时，顶部 `40pt` `MainStageChromeBar` 以 `HimalayaMotion.fast(reduceMotion:)` 淡入 `.headerView`（`blendingMode = .withinWindow`, `state = .followsWindowActiveState`）材质；底缘：浅色激活态 = `1 / backingScaleFactor` 发丝线 + `2pt` 柔影（`black 4%`）；暗色或 `controlActiveState == .inactive` 时关闭柔影，仅留 `1px` 物理发丝线。
- **底层材质打底**：窗口根容器与右侧主舞台必须始终保持不透明 `canvas(isDark)` 衬底，防止窗口 resize 或切换页签瞬间透出系统底层底色闪烁。

### 2.4 统一页壳 `HimalayaPageScaffold` 与命名槽位
- **Shell 统一拥有页头与版心，禁止各页私造标题**：五个核心模块（`ProxyHubModuleView` / `AntigravityModuleView` / `UsageModuleView` / `LogsModuleView` / `SettingsModuleView`）全部接入 `Sources/HimalayaDesign/Components/HimalayaPageScaffold.swift`（严格单向依赖，不反向导入 `HimalayaApp`），子模块不得在内容区手写大标题 `Text`、私包 `ConcentricCard` 作页头或各自设定不同的外边距。
- **命名槽位定义（严格自左向右顺序）**：
  `[leadingIcon (同源 20pt)] + [title (20pt Semibold)] + [badgeSlot] + Spacer + [statusSlot] + [utilitiesSlot] + [secondarySlot] + [primarySlot]`
  - **Proxy Hub 兼容性红线**：`ProxyHubModuleView` 的页头仅渲染 `[leadingIcon + title]`，**严禁**在 `ProxyHubModuleView.swift` 中出现 `StatusPill(` 或 `HimalayaSegmentedControl(`（保持 Plan A 纯净页头契约）。
  - **Antigravity 窄窗预留行**：`AntigravityModuleView` 启用 `reserveStackedActionRow: true`，在窄窗 `.stacked` 断点下预留恒定高度操作槽，防止页头 `statusSlot` Activity Pill 出现/消失造成主内容区纵向跳动。
- **禁用 `ViewThatFits`**：全站 `Sources/HimalayaDesign/**` 与 `Sources/HimalayaApp/**` **严禁使用 `ViewThatFits`**（规避 macOS 15 后台渲染线程调用 `MainActor` 闭包触发 `_dispatch_assert_queue_fail` 崩溃）；`HimalayaPageScaffold` 通过 `.onGeometryChange` 实测内容宽 `W` 执行确定性三阶降级：`W >= 560pt` → `.inline`（单行全槽位）；`440pt <= W < 560pt` → `.compact`（`utilitiesSlot` / `secondarySlot` 收入 `⋯` 溢出菜单）；`W < 440pt` → `.stacked`（动作槽折至标题下第二行，零文字碰撞）。最坏场景：`640pt` 窗口 + `208pt` 展开侧栏 + `1pt` 分割线 − `2×28pt` 外边距 = `375pt`。
- **唯一确定性版心几何**：
  - 5 模块统一采用**同一居中版心** `maxWidth: 720pt`，水平外边距 `28pt`，顶部 `18pt` / 底部 `24pt`，Section 纵向间距 `18pt`；页头与内容共享同一版心容器，任意窗口宽度 `>= 640pt` 下 5 页切换满足 `abs(headerTitle.minX_i − headerTitle.minX_j) < 0.5pt`（由 `--gui-smoke` 运行时断言阻断）。
  - **全高流式列表页（Logs）**：`layoutMode: .fillViewport` 共享同一版心与页头，仅列表主体纵向撑满剩余视口（`maxHeight: .infinity`）。
  - **零原生 `ScrollView`**：`Sources/HimalayaApp/**` 中任何可滚动区域必须使用 `HimalayaScrollView`（原生 `TextEditor` / `NSTableView` 必须附加 `.himalayaOverlayScrollers()` / `HimalayaOverlayScroller.enforce(on:)`），强制 `.overlay` 滚动条样式，彻底消灭外接鼠标时的 `15pt` 遗留滚动条槽。

---

## 3. 视觉系统、排版与几何契约

### 3.1 字体与字重阶梯
全站严禁在常规页面正文或行标签使用 `.bold`；正文基线为 `.regular (400)`，交互/标题强调使用 `.medium (500)` 或 `.semibold (600)`。

| 语义角色 | 字号 / 字重 | 适用场景 | 约束 |
| :--- | :--- | :--- | :--- |
| **Page Title** | `20pt Semibold` | `HimalayaPageScaffold` 主标题 | 单行不折行，`.lineLimit(1)` |
| **Hero / Card Title** | `15pt Semibold` | Hero 主标题、独立 Sheet 标题 | 配合紧凑行距 |
| **Section Index & Header** | `11pt Semibold Monospaced` + `12pt Semibold` | `HimalayaSectionHeader`（如 `01 · 网络环境检测`） | 序号固定等宽 |
| **Primary Label / Button** | `13pt Medium` / `13pt Semibold` | 列表行标签、常规输入、标准按钮 | Hero CTA `14pt Semibold` |
| **Body / Secondary** | `12pt Regular` / `12pt Medium` | 状态副行、错误提示、Segmented 文案（`12.5pt`） | 多行文本加 `lineSpacing`，禁 `.frame(height:)` 裁切字形 |
| **Badge / Caption / Micro** | `11pt Medium` / `10.5pt Semibold` | 协议徽标、时间戳、计数标签 | `10pt` 为最小可读下限 |
| **Code / Log / Port** | `12pt Regular Monospaced` | 日志流、路径、启动参数预览、端口号 | 路径长串必须 `.truncationMode(.middle)` |

### 3.2 动态数值稳定性（`.monospacedDigit()` + 锁宽槽）
- **强制等宽数字**：所有端口（如 `7897`）、延迟（`42 ms`）、百分比、流量计数、日志时间戳与版本号**必须**使用 `Text(verbatim:)` + `.monospacedDigit()`（AppKit 侧使用 `NSFont.monospacedDigitSystemFont`）。
- **锁宽 / 锁高槽位防抖**：
  - 延迟读数统一使用 `HimalayaLatencyCapsule`（`24pt` 高，与 `ProtocolBadge` 同族，默认 `defaultMinWidth = 82pt` 居中锁宽，`6pt` 状态圆点 + `6pt` 间距 + 等宽读数 `<1 ms` / `NN ms` / `NNN ms` / `1.2 s` / `— ms` / `不可达` / `HTTP`），确保数值变化时胶囊与右侧按钮零抖动。
  - 动态显隐的状态文本与动作按钮优先采用**`.hidden()` 最大占位文本撑高/撑宽 + 叠层切换**，确保切换瞬间垂直与水平位移为 `0pt`。

### 3.3 高度梯队、输入宽度 Token 与 5 步修饰符顺序铁律
- **高度梯队 Token（`HimalayaControlHeight` & `HimalayaHitTarget`）**：

| Token | 数值 | 语义边界 |
| :--- | :--- | :--- |
| `HimalayaControlHeight.standard` | `34pt` | 所有行内按钮、菜单按钮、输入框、分段控制器、状态胶囊的**视觉边框高度** |
| `HimalayaControlHeight.hero` | `40pt` | 仅限主 Hero CTA（如 Antigravity 原版直启按钮） |
| `HimalayaControlHeight.badge` | `24pt` | 只读语义徽标（`HimalayaBadge`）、协议徽标（`ProtocolBadge`）与延迟胶囊（`HimalayaLatencyCapsule`） |
| `HimalayaControlHeight.rowMin` | `48pt` | 卡片内单行设置/键值行最小高度（保证 `34pt` 控件上下各有 `7pt` 呼吸空间） |
| `HimalayaHitTarget.minimum` | `44pt` | 所有可点击控件（含图标按钮、Toggle、色板、侧边栏折叠按钮）的最小不可见热区 |
| `HimalayaFieldWidth.host` / `.port` | `204pt` / `112pt` | 单行表单地址输入框与端口输入框标准宽度；`NO_PROXY` 标签后留 `24pt` 间距填满剩余宽度，所有控件右边缘严格齐平 |

- **强制 5 步修饰符顺序**（严禁将 `minHeight: 44` 置于 `.background` / `.overlay` 之前）：
  1. `.frame(height: HimalayaControlHeight.standard)`（或 `.hero`）
  2. `.background(..., in: shape)`
  3. `.overlay(shape.strokeBorder(...))`（同心外扩 `2pt` `@FocusState` 焦点环 `HimalayaFocusRing` 亦在此层级绘制，确保贴合视觉边框而非 44pt 热区）
  4. `.frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())`
  5. `.focusEffectDisabled()`

### 3.4 同心圆角、像素对齐与双外观对比度
- **同心圆角公式**：`HimalayaRadius.cardOuter (20) == HimalayaRadius.cardInner (8) + HimalayaRadius.cardPadding (12)`；常规控件圆角 `HimalayaRadius.control = 9pt`、分段滑块 `HimalayaRadius.segmentThumb = 6.5pt`、徽标 `HimalayaRadius.badge = 12pt` 或 `Capsule(style: .circular)`；所有矩形圆角显式指定 `style: .continuous`（Squircle）。
- **物理像素对齐**：
  - SwiftUI 描边一律使用 `shape.strokeBorder(..., lineWidth:)`（向内描边，不撑大边界）。
  - AppKit / CoreGraphics 自绘描边**必须内缩半线宽**：`1.0pt` 线宽内缩 `insetBy(dx: 0.5, dy: 0.5)`，`0.5pt` 线宽内缩 `insetBy(dx: 0.25, dy: 0.25)`；水平/垂直发丝线严格按 `1.0 / (window?.backingScaleFactor ?? 2.0)` 绘制并贴合像素边界，消除 Retina 屏“双像素灰糊线”。
- **明暗双外观与高对比度适配**：
  - **禁止单色透明度硬套双外观**：浅色外观需要更高不透明度的白色衬底（`cardSurface = .white`，`controlSurface = #FBFBFC`）与清晰边框（`borderControl = black 12%`），并辅以微弱顶部高光（`topSpecular = white 95%`）和轻量投影；深色外观必须压低边框线与发丝线 Alpha（`borderSubtle = white 8.5%`，`topSpecular = white 11%`），以层级灰阶区分表面，防止白线刺眼。
  - **Hover 预合成原则**：控件悬停态严禁用半透明 `hoverNeutral`（`white 5.5%` / `black 4%`）**直接替换**不透明 `controlSurface`（暗色下透底变暗）；也严禁追加第二个 `.background(...)` 叠层。统一使用预合成不透明语义色 `HimalayaColor.controlSurfaceHover(_ isDark: Bool)`，在第 2 步单个 `.background(effectiveHovered ? controlSurfaceHover : controlSurface, in: shape)` 中切换。
  - **高对比度（`colorSchemeContrast == .increased`）**：`borderSubtle` alpha 提至 `22%`（暗）/ `20%`（亮），`borderControl` 提至 `30%`（暗）/ `28%`（亮）。

---

## 4. 全站图标与视觉语义

### 4.1 `WorkspaceModuleDescriptor` 单一真理源
- **禁止侧栏与页头双套图标分裂**：`Sources/HimalayaApp/Shell/WorkspaceModule.swift` 中的 `WorkspaceModuleDescriptor` 与 `WorkspaceModuleIconView` 是全站模块图标的唯一数据源；`SidebarNavItem` 与 `HimalayaPageScaffold` 页头同源渲染同一图标语义。
- **同源矢量 Mark 体系**：`WorkspaceModuleIconView` 统一调度 4 个纯 `Shape` 模块矢量（`ProxyModuleMark`、`AntigravityModuleMark`、`UsageModuleMark`、重绘后的 `LogsModuleMark`）+ Settings `gearshape`，同时驱动 `SidebarNavItem` 与 `HimalayaPageScaffold` 的 `20×20pt` 槽位；`HimalayaPeakMark` 仅用于品牌锁标与水印。

### 4.2 彻底淘汰 Logs 的 `apple.terminal` / `>_` 语义错位
- **终端与日志严格隔离**：`terminal` / `terminal.fill` / `apple.terminal` / `apple.terminal.fill` **严禁用于日志列表、诊断消息流或活动记录**，仅允许用于真实启动参数/命令行检视（如 `LaunchArgumentsSheet`）。
- **Logs 唯一新语义**：全站所有涉及“日志”的入口（侧栏、页头、详情栏、空态图标）统一使用重绘后的 `LogsModuleMark`（纯 `Shape` 文档清单线条几何，保留 `nonisolated func path(in:)` + `Equatable`/`Sendable`）；SF Symbol 行内场景统一使用 `list.bullet.rectangle.portrait`。全站 `Logs*` 与 `LogsModuleMark.swift` 严禁残留 `apple.terminal` 或 `>_`（受 `verifyIconAccessibilityAndNoTerminalLogs` 自动化阻断）。

### 4.3 图标辅助与无障碍配对
- 所有纯图标按钮（`HimalayaIconButton`、`HimalayaIconMenuButton`、`SidebarToggleButton`、`HimalayaHelpPopoverTrigger`）必须同时提供 `.help(...)` tooltip 与 `.accessibilityLabel(...)`（受 `verifyIconAccessibilityAndNoTerminalLogs` 自动化阻断）。
- 与文字并排渲染的装饰性图标（如卡片内行图标、已配文字的按钮前缀）必须标记 `.accessibilityHidden(true)`，防止 VoiceOver 重复播报。
- 禁止对 `Image(systemName:)` 直接套用多行文本字阶角色；系统 utility 图标统一通过 `HimalayaIcon`（`.medium` 字重、`.monochrome` 渲染模式）调度。

---

## 5. 五态交互、触感物理与动效体系

### 5.1 五态优先级模型与统一态变
所有可交互控件必须完整实现 **Default / Hover / Press / Disabled / Focus** 五态，状态解析遵循严格优先级：
**`Disabled > Pressed > Hover > Default`**，**`Focus`（键盘焦点环）正交叠加于外缘**。

- **全控件覆盖**：
  - `HimalayaPrimaryButton`、`HimalayaSecondaryButton`、`QuickFillPillButton`、`HimalayaIconButton`、`HimalayaDestructiveButton`、`StatusPill`（可点击时）。
  - `HimalayaMenuButton` & `HimalayaIconMenuButton`：完整支持 `isDisabled`、`isHovered` 视觉态变、`.menuStyle(.button)` + `.menuIndicator(.hidden)` 与 `HimalayaPressButtonStyle()`，禁止退回 `.buttonStyle(.plain)` 或 `.menuStyle(.borderlessButton)`。
  - `SegmentOptionButton`（Hover 态 + `@Namespace` `.matchedGeometryEffect` 滑动滑块）、`HimalayaSwitchToggleStyle`（响应 `@Environment(\.isEnabled)` 与 Hover）、`AccentSwatchButton`（Hover、`.help()`、`.accessibilityAddTraits(.isSelected)`）。
  - **禁用门控**：`onHover` 回调必须首先判断 `guard !isDisabled && !isLoading else { isHovered = false; return }`；禁用态统一使用 `HimalayaOpacity.disabled`（`0.48`）；已选中的 `SidebarNavItem` 禁止播放按压缩放动画。

### 5.2 按压物理禁区与焦点环（Focus Ring）规范
- **严禁亚像素垂向抖动**：`HimalayaPressButtonStyle` 严禁任何非整数 `.offset(x:/y:)`；按压物理反馈仅允许纯几何缩放 `.scaleEffect(0.975)` + 透明度 `0.88` + 背景/描边态变，杜绝 `1px` 细边框控件在非整数垂向偏移下的抗锯齿模糊（受 `verifyMenuStyleZeroSubpixelOffsetAndReduceMotion` 自动化阻断）。
- **兼容 `.focusEffectDisabled()` 的同心键盘焦点环（`HimalayaFocusRing`）**：
  - 保留 `.focusEffectDisabled()` 以屏蔽 macOS 系统锯齿方框，并同步补绘 `HimalayaFocusRing`。
  - **焦点环几何**：`focusOutset = 2pt`、`lineWidth = 2pt`、`ringRadius = controlRadius + 2pt`，以 `shape.inset(by: -2).strokeBorder(theme.accent, lineWidth: 2)`（实色控件附加 `1.5pt` 画布色衬线）绘制在第 3 步 `.overlay` 层，位于 `.frame(minHeight: HimalayaHitTarget.minimum)` **之前**，紧贴 `34pt` / `40pt` 视觉边界。
  - **显示条件（按控件类别区分）**：
    - **文本输入控件**（`TextField` / `TextEditor`，即 `.himalayaInputChrome`）：只要是第一响应者且 `controlActiveState != .inactive`，**无论鼠标点击还是 `Tab` 聚焦都常驻焦点环**。
    - **非文本控件**（`Button` / `Menu` / `Toggle` / `SegmentOptionButton` / `SidebarNavItem`）：通过 `HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()` 判定，仅在 `@FocusState` 聚焦**且**由键盘导航到达时显示；鼠标点击不显示。
    - `controlActiveState == .inactive` 时所有自定义焦点环 `opacity = 0`。
  - AppKit 表视图（`LogStreamTableView`）：激活窗口中以强调色选中行标识焦点行；窗口失焦时选中行降为中性灰。

### 5.3 三阶 `<250ms` 动效曲线与原地过渡
`HimalayaMotion` 全部 3 个 Token 时长均 `< 0.25s`，且工厂方法强制显式接收 `reduceMotion: Bool`：

| 层级 | Token 与曲线 | 适用范围 |
| :--- | :--- | :--- |
| **Tactile（微按压）** | `pressDuration = 0.10` → `.snappy(duration: 0.10, extraBounce: 0)` | 按钮按压缩放回弹、Switch 拨动 |
| **State（态变）** | `fastDuration = 0.16` → `.easeOut(duration: 0.16)` | Hover 背景切换、边框提亮、徽标淡入淡出、Titlebar 遮罩 |
| **Spatial（空间与滑块）** | `standardDuration = 0.22` → `.smooth(duration: 0.22)` | 侧栏展开/收起、`HimalayaSegmentedControl` `@Namespace` + `.matchedGeometryEffect` 滑块、卡片底部向下展开 |

- **原地内容过渡（Content Transition）**：
  - 数字、延迟、版本号与计数变更使用 `.contentTransition(reduceMotion ? .identity : .numericText())`（或静态 `.numericText()`）。
  - `LeadingIndicatorSlot` 及图标状态切换使用 `.contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))`。
  - 所有连续循环动画（如 `FeatureDemoPopoverCard`）**必须**在 `.onDisappear` 与 `controlActiveState == .inactive` 时显式停止并复位状态，禁止后台离屏持续运行 `repeatForever`。

### 5.4 环境降噪与系统触觉（Haptics）
- **双信号静默守卫**：`accessibilityReduceMotion == true` 时所有 `HimalayaMotion` 构造函数返回 `nil`、`contentTransition` 降级 `.identity`；`controlActiveState == .inactive` 时停止装饰性/循环动画、自定义焦点环 `opacity = 0`、侧栏导航内容透明度降至 `HimalayaOpacity.inactiveWindowSidebar`（`0.72`，几何位移 `0pt`）。
- **原生触觉（`HimalayaHaptics`）**：仅调用 `NSHapticFeedbackManager.defaultPerformer`，当 `accessibilityDisplayShouldReduceMotion` 为真时跳过：
  - `.alignment`（`HimalayaHaptics.snap()`）：分段器切换、Switch 拨动、表格排序切换、侧栏折叠。
  - `.generic`（`HimalayaHaptics.tap()`）：标准按钮确认、测速触发、诊断复制。
  - `.levelChange`（`HimalayaHaptics.success()`）：关键任务完成或长流程状态跨越（如环境体检全项通过、原版直启就绪、更新就绪）。

---

## 6. 动作反馈三层协议、不推挤长任务与更新零跳动

### 6.1 三层动作反馈协议
| 层级 | 耗时与场景 | 反馈方式 | 硬性禁令 |
| :--- | :--- | :--- | :--- |
| **L1 瞬时动作** | `< 150ms`（复制文本、重扫本地状态、切换偏好） | 触发控件内部 `LeadingIndicatorSlot` 原地切换为 `1.2s` 绿色 `✓`（或轻量悬浮 `HimalayaToast`） | 严禁弹出 Alert、严禁改变控件宽高或推挤相邻元素 |
| **L2 单步异步** | `150ms – 3s`（外部代理测速、读取系统代理、端口自动扫描、检查更新） | 触发控件锁定几何宽度，经过 **`150ms` 防闪烁延迟门槛**后，在固定 `14×14pt` `LeadingIndicatorSlot` 原地转为微缩 `ProgressView`（非 `LeadingIndicatorSlot` 承载的副行状态与徽标复用 `HimalayaDesign.ProbingRevealPhase(taskID:)`，绝不叠加双重 `150ms` 造成 `300ms` 迟钝）；完成后回落 `✓` 或错误信息 | 严禁 `<150ms` 闪出 Spinner；所有同组互斥控件在作业期间必须同步 `.disabled(...)` 并显示统一 `0.48` 禁用态，禁止后台静默丢弃或 Toggle 回弹 |
| **L3 多步长耗时** | `> 2s` 或多阶段流水线（5 项网络环境检测 / Pre-Launch Gate / Antigravity Homebrew 安装 / 更新包下载） | 与触发按钮垂直流彻底解耦，按 6.2 唯一分派规则呈现 | **严禁在触发按钮的上方或同一行左侧插入进度卡片或高度变化视图** |

### 6.2 不推挤长任务范式与并发安全
- **L3 唯一分派规则**：
  1. **跨卡/页面级流水线**（5 项网络环境检测 `NetworkDiagnosticsMachine`、启动门禁 `LaunchGateMachine`、Homebrew 安装 `AntigravityInstaller`）统一使用**页头 `statusSlot` 常驻 `34pt` Activity Pill + Popover**：胶囊显示当前阶段、步骤进度（如 `n/5`）与环形进度，点击打开 Popover 展示步骤明细与 Cancel；Popover 锚定在 Pill 外层固定容器上（阶段切换锚点不变），主页面位移 `0pt`。
  2. **卡片内恒定清单与向下展开**：`AntigravityNetworkCheckCard` 恒定渲染 5 行 `48pt` 诊断清单原地刷新（零动态插入行），技术详情折叠块锚定在卡片**底部向下展开**；严禁同页混用推挤式顶部进度条。
- **单飞取消与原子回滚**：
  - 所有 L2/L3 异步任务（外部代理测速、系统代理读取、本地端口扫描、5 项网络环境检测、Homebrew 安装、版本更新下载）必须持有显式 `Task` 句柄并向 UI 暴露 **Cancel**；新触发先取消旧句柄并按单调递增 `runID` / `taskID` 丢弃过期回调。
  - `NetworkDiagnosticsMachine` 显式建模 `.canceling(runID:invalidatedDuringCancel:previous:)`：取消中按钮禁用并显示「正在中止…」，未决 socket / `URLSession` 清理并收到 `.cancelSettled(runID)` 后才原子回滚至 `.completed(previous)` 或 `.untested`；若期间代理配置变更（`.invalidate`），强制归零 `.untested` 绝不沿用过期结果放行。
  - 异步 Toggle（如 Settings 中的「登录时启动」）授权失败或被拒绝时，视觉值必须回退至**ViewModel 真实已提交状态**，禁止本地乐观 `@State` 失真。
  - 严禁使用裸 `Bool` 标记并发状态；前端所有触发同一互斥组任务的按钮与 Toggle（如 ProxyHub 快速填入行与预设/端口控件、Antigravity 启动策略开关）在作业进行中同步置灰（`HimalayaOpacity.disabled = 0.48`）。
- **高频进度 1% 量化节流**：
  - 下载进度、日志流刷新与探测流在发布到 `@Observable` 状态前执行变化量化过滤：仅当阶段切换、状态文案变更或整数百分比变化 `>= 1%`（日志流按 `0.1s` 批处理并在窗口不可见时暂停刷新）时才更新 UI 状态。

### 6.3 软件更新（`SettingsUpdateStatusRowView`）恒定单行零跳动（`2pt` 底部内轨进度条）
- **恒定 `48pt` 单行槽位（同卡同构）**：`04 · 应用更新` 卡片 4 行全部维持 `48pt` 单行配置行同构（`03 · 数据与日志` 统一承载持久化偏好「用量自动刷新」与「日志输出级别」，Usage 与 Logs 页头仅保留轻量 `gearshape` 跳转设置入口）。版本行在任意状态（`.idle` / `.checking` / `.upToDate` / `.available` / `.downloading` / `.staged` / `.failed`）下**永远保持恒定 `48pt` 单行结构**：
  - **左侧**：`版本` 标签（`13pt Medium`，`l10n.settingsVersionLabel`）。
  - **右侧状态文本（`height: 18pt` 等宽锚点）**：
    - `.idle`：`0.6.1 · 14:20` / `0.6.1 · 未检查`（tooltip 展示完整上次检查说明）；
    - `.checking`：`0.6.1 · 检查中…`；
    - `.upToDate`：`0.6.1 · 已是最新`，`2.0s` 后以 `HimalayaMotion.fast` 淡回上次检查时间；
    - `.downloading`：`下载中 42%`（等宽数字）；
    - `.failed` / `.backoff`：红/琥珀色状态文案 + `.help(errorDetails)` 呈现完整错误明细。
  - **`2pt` 底部内轨进度条**：通过 `.overlay(alignment: .bottom)` 贴于行底内侧（`height: 2pt`），仅在下载/换包阶段以 `.opacity(isDownloading ? 1 : 0)` 显隐，**`0.0pt` 布局位移**。
  - 7 态全流转期间行容器、状态文本与操作按钮 `minY` 及行高变化 `< 0.5pt`（受 `--gui-smoke` 运行时断言阻断）。
- **右侧操作槽锁宽与防重复反馈**：
  - 右侧操作槽 `minWidth: 112pt, alignment: .trailing`；失败时切换为「重试」按钮；除下载期「取消」按钮外，所有分支（含 `.staged` 重启按钮）均绑定 `isDisabled: viewModel.isBusy`。
  - “已是最新”仅在状态文本处反馈，按钮不再闪绿 `✓`。

### 6.4 ProxyHub 代理状态与事件驱动单飞探测
- **卡片 01 · `01 · 代理状态`（严格 2 行 `48pt` 单行）**：
  - **第 1 行（延迟）**：左 `延迟`，右 `[HimalayaLatencyCapsule] [测速]`（彻底移除与卡片 02 重复的「当前端点 + 地址」行）。探测进行中胶囊保留上次有效读数并降为 `0.48` 透明度，进度仅在右侧「测速」按钮图标位通过 `ProbingRevealPhase`（`150ms` 门槛）原地显示且随时可点击取消。
  - **第 2 行（协议）**：左 `协议`，右 `SOCKS5` / `HTTP` / `HTTPS` 3 个 `ProtocolBadge` + 最近检测时间戳（附 `.help("上次检测")`）。
- **卡片 02 · `02 · 外部代理配置`（全卡 `48pt` 单行同构）**：
  - 行序：快速填入 / 预设 / 端口模式 / 地址（`204pt`）/ 端口（混合 `112pt` 或分协议 `SOCKS5` / `HTTP` / `HTTPS` 各 `112pt`，彻底移除端口框左侧绿点）/ `NO_PROXY`（标签后留 `24pt` 间距填满剩余宽度）；所有控件右边缘齐平同一内边线。
  - 彻底移除无价值的「检测模式（手动/自动）」开关与 `ProxyProbeMode`。
- **4 事件驱动单飞探测（零周期轮询）**：统一入口 `ProxyHubViewModel.probe(reason: ProxyProbeReason, l10n:)`（新任务取消旧 `Task`，按 `probeGeneration` 丢弃过期回调），严格仅由 4 个事件触发：① App 启动且端点合法（`.launch`）；② 端点合法提交后防抖 `600ms`（`.configCommitted`；非法草稿绝不提交且不触发探测）；③ 用户点击主窗口/菜单栏「测速」（`.manual`）；④ Antigravity 启动前门禁始终重测（`.gate`）。

---

## 7. 浮层选型矩阵与破坏性操作保护

### 7.1 四类浮层选型边界矩阵
| 浮层类型 | 适用场景 | 生命周期与外观契约 | 禁用场景 |
| :--- | :--- | :--- | :--- |
| **Popover** | 锚定控件的轻量机制说明（`FeatureDemoTrigger` / `HimalayaHelpPopoverTrigger`）、页头 Activity Pill 步骤明细、Usage 模型费率详情、自动扫描多候选代理选择 | `.transient` 点外即关，不阻塞主窗口；悬停行为遵守 7.1.1；背景跟随原生 `NSPopover` 材质，深色卡片显式 `.preferredColorScheme(.dark)` 使箭头同色（禁止浅色下“白箭头 + 黑方框”） | 长表单、破坏性确认、多段落命令检视 |
| **Sheet** | 阻塞当前窗口的专注检视或流程（如 `LaunchArgumentsSheet` 生效启动参数检视、复杂权限引导） | 使用统一 `HimalayaSheetChrome`（见 7.2），必须绑定 `Esc`（`.keyboardShortcut(.cancelAction)`）与关闭清理 | 瞬时提示、轻量单行反馈 |
| **悬浮 Toast (`HimalayaToast`)** | 非阻塞全局瞬时反馈（配置已复制、导出成功、受限地域提示、操作回退提示） | 基于 `.nonactivatingPanel`（`NSPanel`），绝不抢夺键盘焦点；支持按 CJK 加权长度动态计算停留时间与 Hover Linger（见 7.3） | 需用户决策的阻塞报错或权限引导 |
| **NSAlert / `confirmationDialog`** | 仅用于极简、单次、无列表明细的不可逆确认或致命阻塞报错 | 必须严格执行安全默认焦点规则（见 7.4） | 批量文件操作或大段只读检视 |

#### 7.1.1 悬停 Popover 状态机（`PopoverHoverPhase`）
- 常数：`hoverOpenDelayMs = 200`，`hoverCloseGraceMs = 120`。
- 单枚举 `PopoverHoverPhase`：`.idle` / `.armingOpen` / `.activeOnTrigger` / `.closingGrace` / `.activeInsidePopover`，由单个可取消 `Task` 计时，输出 `PopoverTriggerEvent` 驱动既有 `PopoverTriggerState`（其转移表受 `verifyPopoverTriggerStateMachine` 锁定）。
  - `.idle` —指针进入触发器→ `.armingOpen`；`200ms` 内离开 → `.idle`（划过不弹），满 `200ms` → `.activeOnTrigger`（发送 `hoverChanged(true)`）。
  - `.activeOnTrigger` / `.activeInsidePopover` —指针离开→ `.closingGrace`；`120ms` 内进入触发器或弹窗卡片 → 对应 active 态（取消关闭），超时 → `.idle`（发送 `hoverChanged(false)`）。
  - 点击始终发送 `clickToggled`；`.pinnedByClick` 下忽略全部悬停事件。
- 严禁在 View 层用 `isTriggerHovered` / `isCardHovered` 两个 `Bool` 拼凑。
- 全站 `?` 触发器（`FeatureDemoTrigger`、Usage 统计口径、网络体检范围说明）统一复用 `HimalayaHelpPopoverTrigger`：`24×24pt` 圆形可视、`44×44pt` 热区、完整五态与 `.accessibilityLabel`。

### 7.2 统一 Sheet Chrome 规范（`HimalayaSheetChrome`）
全站所有 Sheet（如 `LaunchArgumentsSheet`）必须共享统一的 `Sources/HimalayaDesign/Components/HimalayaSheetChrome.swift` 结构：
- **尺寸**：`HimalayaSheetSize` 两档——`.standard`（`width: 520, minHeight: 360, maxHeight: 560`）与 `.editor`（`width: 640, minHeight: 480, maxHeight: 680`，用于 `LaunchArgumentsSheet` 完整 `argv` 与 `env` 检视）。
- **Header（`52pt` 高，水平内边距 `20pt`）**：`28×28pt` 语义图标徽标 + `15pt Semibold` 标题 + 右侧固定关闭按钮 `×`（绑定 `.keyboardShortcut(.cancelAction)`），底部 `1px` `borderSubtle` 分割线。
- **Body**：可滚动内容强制包裹 `HimalayaScrollView`，`20pt` 内边距；Sheet 内所有 `TextEditor` / 代码块附加 `.himalayaOverlayScrollers()` 且开启 `.textSelection(.enabled)`。
- **Footer（`56pt` 高，水平内边距 `20pt`）**：顶部 `1px` `borderSubtle` 分割线；右侧固定 `[Cancel / Close]` + `[Primary]`；破坏性动作置于最左侧 Leading，与右侧 Cancel 之间用 `Spacer()` 物理隔离。所有 `Cancel / Close` 强制绑定 `.keyboardShortcut(.cancelAction)`。
- **参数生成容错**：`LaunchArgumentsSheet` 校验配置失败时严禁静默回退展示陈旧参数，必须通过 `HimalayaErrorCardView` 显式展示错误原因并支持一键复制。

### 7.3 悬浮 Toast 动态时长与 Hover Linger（`HimalayaToast`）
- **非抢焦点**：`Sources/HimalayaDesign/Components/HimalayaToast.swift` 采用 `NSPanel`（`[.borderless, .nonactivatingPanel]`, `level = .floating`），可见队列按 `deduplicationKey` 去重且上限 `maxVisibleCount = 3`（`.loading` 态 Toast 豁免自动淘汰与倒计时，直到切为终态）。
- **CJK 加权动态读取时长**：汉字/假名/韩文计 `1.0` 单位，ASCII/其他字符计 `0.5` 单位，停留秒数 `duration = min(6.0, max(1.5, 1.0 + units * 0.08))`；含操作按钮的 Toast 固定 `5.0s`。
- **Hover Linger（悬停延留）**：通过 `NSTrackingArea` 监听指针移入；指针悬停于 Toast 时立即暂停消失倒计时并保持全不透明，移出后延留 `1.0s` 再以 `HimalayaMotion.fast` 淡出。

### 7.4 破坏性操作保护（不可豁免安全底线）
- **AppKit `NSAlert`**：破坏性动作按钮**必须**设置 `button.hasDestructiveAction = true`，且**严禁将回车键 `"\\r"` 留给破坏性按钮**——必须显式清除危险按钮的 `keyEquivalent = ""`，将默认焦点及 `Esc`（`"\\u{1B}"`）安全落在 `Cancel` 按钮上。
- **SwiftUI `Sheet` / `confirmationDialog`**：
  - 破坏按钮使用 `HimalayaDestructiveButton` 或 `role: .destructive`，**严禁绑定 `.keyboardShortcut(.defaultAction)`**。
  - `Cancel` 按钮使用 `role: .cancel` 并绑定 `.keyboardShortcut(.cancelAction)`，且在 Sheet 打开时默认焦点落在安全控件上。
- **零弹窗原地两段式确认**：对于高频可恢复清空动作（如清空内存/日志文件），优先采用锁定宽度的显式状态机原地两段确认（`LogsClearMachine` `.idle ↔ .confirmingClear` `3.0s` 倒计时），避免模态打断与误触。

---

## 8. 实时日志流、数据表格与异常态模版

### 8.1 实时日志流与数据表格规范
- **自动跟随与上翻暂停规则**：
  - **方向契约**：`LogStreamTableView` 为**最新在顶部**（新行插入 row `0`，跟随锚点 `clipView.bounds.origin.y == 0`）。跟随态判定：`origin.y <= 2pt`；用户上翻使 `origin.y > 2pt` 时**立即暂停跟随**，新行到达时按插入行高补偿 `origin.y` 保持阅读位置不动，严禁强行拉回顶部（受 `--gui-smoke` 运行时断言阻断）。
  - **回到顶部悬浮胶囊**：暂停跟随且有新行到达时，在列表顶部居中浮现 `24pt` 高胶囊“`N` 条新日志 · 回到顶部”（`N` 用 `.monospacedDigit()`），点击滚回 `y = 0` 并恢复跟随；`filterRevision` 或搜索词变化时**必须重置至 `y = 0`** 并恢复跟随。
- **禁止单击行即覆写剪贴板**：
  - `LogStreamTableView` **严禁在单击行时静默覆写系统剪贴板**。
  - 单击仅为高亮选中（支持 `↑/↓` 键盘移动选中态并同步展开底部详情栏、`Esc` 收起详情）；复制通过显式行内/详情栏复制按钮、右键菜单或 `⌘C`（`copy(_:)` + `performKeyEquivalent`）触发，并配 L1 确认反馈。
- **过滤胶囊独立 `×` 重置**：
  - 所有激活状态的过滤胶囊（Category / Level）切换为强调色底，主标签预留等宽占位并把独立可点击 `xmark.circle.fill` 按钮置于 `.overlay(alignment: .trailing)`，点击 `×` 直接重置而不误触下拉菜单。
  - 搜索输入框内右侧输入非空时必须出现 `×` 清空按钮，并支持 `⌘F` 聚焦与两段式 `Esc`。
- **AppKit 表视图性能与令牌同步**：
  - 使用固定行高（`usesAutomaticRowHeights = false`）、增量更新（`tableView.beginUpdates()` + `CATransaction.setDisableActions(true)` 消除闪烁）与 `0.1s` 批处理刷新。
  - `LogStreamPalette` **严禁硬编码 sRGB 字面量或系统写死色**，全量接入 `HimalayaTheme` 与 `HimalayaColor`，切换 4 套强调色与明暗外观时即时同步。
- **排序表头防抖动**：表头排序按钮（`UsageSortHeaderButton`）固定预留 `chevron.down` 宽度占位（未选中时 `.opacity(0)` 隐藏占位），切换排序列时表头文字横向位移为 `0pt`。

### 8.2 四大异常态标准化模版（`HimalayaStateViews.swift`）
全站所有模块禁止各自手写风格迥异的异常占位，统一复用 `Sources/HimalayaDesign/Components/HimalayaStateViews.swift` 中的四大标准模版：

1. **空态（`HimalayaEmptyStateView`，区分 `.initial` 与 `.filtered`）**：
   - **初始空（`.initial`）**：同源模块矢量图标 + 短标题 + 可选引导说明 + 唯一主操作按钮（如「重新扫描」）。
   - **筛选结果空（`.filtered`）**：当原始数据非空但当前搜索/过滤命中数为 0 时，明确提示无匹配结果，并提供**一键「重置筛选」主按钮**。
   - **清空保护**：`Logs`「清空日志」按钮在 `entryCount == 0` 时禁用；非空时以 `LogsClearMachine`（`.idle → .confirmingClear` `3.0s` 倒计时）锁宽原地两段式确认。
2. **错误态（`HimalayaErrorCardView`）**：
   - 默认最多 2–3 行可读摘要预览，附带 `Show details / Hide details` 展开完整原文（开启 `.textSelection(.enabled)`）、右上角一键复制按钮（L1 `✓` 反馈）与原地 `Retry` 重试按钮。
3. **系统权限缺失引导态（`HimalayaPermissionGuideView`）**：
   - 当 `Usage` 模块检测到 `.permissionDenied`（如 Full Disk Access 缺失）时，呈现标准权限引导卡片：
     1. 一键打开系统设置精准深链（`Privacy_AllFiles`）并在 Finder 高亮目标应用包方便拖拽；
     2. 清晰 3 步操作提示；
     3. 前台轻量轮询 + `didBecomeActive` 自动重检，授权通过后自动触发重试闭环。
4. **离线 / 不可用降级态（`HimalayaOfflineSnapshotBadge`）**：
   - 远端定价源不可达时，**保留上次最后有效快照**供用户参考，并在 `HimalayaPageScaffold` 的 `badgeSlot` 显式挂载 `amber` 色调离线快照标记，严禁清空已有展示数据。

---

## 9. 菜单栏（StatusItem）、键盘导航与无障碍（A11y）

### 9.1 菜单栏 `StatusBarController` 契约
- **单一数据源与零空转**：`StatusBarController`（原生 `NSStatusItem` + 懒挂载 `NSPopover`）直接消费全局 `ProxyHubViewModel`、`AntigravityViewModel` 与 `AppPreferencesController`，严禁维护第二份独立状态或轮询器；Popover 关闭时立即置空 `contentViewController = nil`，零后台 DisplayLink 消耗。
- **左键单次触发与防抢焦点**：
  - `NSStatusBarButton` 绑定 `sendAction(on: [.leftMouseUp])`，彻底消除左按下 + 右抬起双触发闪烁；显示 `NSPopover` 时不调用 `makeKey()` 抢夺宿主应用或主窗口焦点（仅在用户点击「打开主窗口」时激活主窗口）。
  - Popover 内容背景保留系统 `NSPopover` 原生半透明材质，**严禁铺设不透明 `cardSurface` 导致与 Popover 顶部三角箭头出现硬色差接缝**。
- **v2 三项真实单行键值状态与错误直出**：
  - 菜单栏弹窗同步反映：① 外部代理单行（端点 + 复用 `HimalayaLatencyCapsule`，探测中淡化胶囊、进度仅在底部「测速」按钮显示）、② 5 项网络环境体检总评（`NetworkDiagnosticsMachine`）、③ Antigravity 原版合规直启状态（`DirectLaunchProcessState`）；提供「测速 / 取消」「启动 / 取消启动 Antigravity」「打开主窗口」快捷动作。
  - 在弹窗内点击测速或启动 Antigravity 失败/被门禁阻断时，**必须在弹窗内部错误槽位直出可读错误与重试/跳转入口**，严禁静默失败。

### 9.2 键盘导航、全局快捷键与输入法保护
- **标准快捷键体系**：
  - 工作区切换：`⌘1`–`⌘4` 切换主模块，`⌘,` 打开 Settings，`⌥⌘S` 折叠/展开侧边栏。
  - 应用内标准导航与检索：`⌘F` 聚焦 Logs 搜索框、`⌘[` / `⌘]` 模块访问历史后退/前进（`WorkspaceNavigationState`）、`Esc` 关闭当前 Sheet 或退出搜索焦点、`⌘C` 复制表格选中行。
- **中文输入法（IME）与表情面板保护铁律（`HimalayaKeyboardSafety.canHandleCustomKeyEvent()`）**：
  - 任何自定义按键处理（方向键、`Return`、`Backspace`、`Delete`、`Esc`）仅在同时满足以下两条时才允许执行，否则一律放行给输入法：
    1. `((NSApp.keyWindow?.firstResponder as? any NSTextInputClient)?.hasMarkedText() ?? false) == false`（无未上屏拼音/假名）；
    2. `!NSApp.windows.contains { $0.className == "NSPanelViewBridge" && $0.isVisible }`（系统表情/字符面板未打开）。
  - 严禁用 `NSEvent` local monitor 抢在 `NSTextView` 之前吞掉 `keyCode == 53`（`Esc`）。
  - **两段式 `Esc` 链**（无未上屏文本时）：搜索框聚焦且非空 → 第 1 次 `Esc` 清空；搜索框聚焦且为空 → 退出焦点；无文本焦点 → 取消清空倒计时、收起日志详情或触发 `.cancelAction` 关闭当前 Sheet。

### 9.3 无障碍（VoiceOver & 窄窗多语言）
- 分段器、自定义 Switch、色板与表视图暴露正确的 `.accessibilityRepresentation` / `.accessibilityAddTraits(.isSelected)` / `.accessibilityValue` / `.accessibilityLabel`。
- 所有包含动态标签的交互行（`AntigravityModuleView.swift`、`AntigravityNetworkCheckCard.swift`、`ProxyHubExternalCard.swift`、`LogsModuleView.swift`、`UsageModuleView.swift`、`SettingsModuleView.swift`）必须在 `640pt` 最小窗口宽度（含展开/收起侧边栏）及德语/日语长文案下无文字碰撞：禁止给含可变多语言文本的菜单或标签写死固定宽度，统一使用 `minWidth` + `layoutPriority` + `.truncationMode(.tail)`（路径类 `.middle`）。
- **Antigravity Hero 窄窗防位移规则**：`AntigravityHeroDirectLaunchCard` 通过 `.onGeometryChange` 在内宽 `< 420pt`（如 `640×560` 最小窗口 + 展开 `208pt` 侧栏）时确定性切为纵向叠放并锁定双行高度，确保 `640pt` 与 `900pt` 窗口下启动/检测按钮 `abs(Δframe.minY) < 0.5pt`。
- **Usage 表格窄窗规则**：`UsageModelsTableSectionView` 表格内宽 `T < 480pt` 时折叠次级分项列（移入行悬浮详情），仅保留 `Model Name`（`minWidth >= 140pt`）+ `Total Tokens` + `Cost`；`T >= 480pt` 展示全部列。

---

## 10. 自动化门禁映射 & Himalaya v2 验收账本

### 10.1 `DesignSystemContractTests.swift` v2 22 项契约全量映射
`Tests/HimalayaPropertyTests/DesignSystemContractTests.swift` 包含 **22 个 `@Test` 静态/运行时契约门禁**（14 项永久锁定 + 2 项 v2 重写 + 6 项 v2 新增），全部作为 `scripts/verify_all.sh` Stage 3 强阻断门禁运行：

| # | 测试函数 | 门禁校验点 | 状态 |
| :---: | :--- | :--- | :--- |
| 1 | `verifyHeightTokens` | `standard=34`, `hero=40`, `badge=24`, `rowMin=48`, `minimum=44`, `slotSize=14` | **永久锁定** |
| 2 | `verifyConcentricRadius` | `cardInner=8`, `cardPadding=12`, `cardOuter=20` | **永久锁定** |
| 3 | `verifyMotionDurations` | `pressDuration`, `fastDuration`, `standardDuration` 均 `< 0.25s` | **永久锁定** |
| 4 | `verifyMarkAndOptionEquatableConformance` | 5 个 Mark（含重绘 `LogsModuleMark`）、`HimalayaPeakMark`、`HimalayaWordmark`、`HimalayaSegmentedOption` 满足 `Equatable`/`Sendable` | **永久锁定** |
| 5 | `verifyExtendedPublicAPIs` | `fullWidth`、`isLoading`/`isConfirmed`/`isDisabled`、`compact`、`LeadingIndicatorSlot` | **永久锁定** |
| 6 | `verifyPopoverTriggerStateMachine` | `PopoverTriggerState` 纯转移表与 `isPresented` KeyPath | **永久锁定** |
| 7 | `verifyMarksZeroCanvasAndPureShape` | `Marks/` 下 5 文件、禁 `Canvas`、`: Shape`、`nonisolated func path(in` | **永久锁定** |
| 8 | `verifyComponentsDirectoryContractsAndModifierOrdering` | 禁 `Components.swift`；校验 14 个必备组件文件（含新增 `HimalayaPageScaffold`、`HimalayaBadge`、`HimalayaSheetChrome`、`HimalayaStateViews`、`HimalayaToast`）；`Components/` 全局禁 `.brightness(`/`Binding(`/`Group {`/`Canvas {`；10 个交互控件 `struct` 块内严格维持 `.frame(height:` → `.background(` → `.overlay(` → `minHeight: HimalayaHitTarget.minimum` 字面顺序 | **已扩展锁定** |
| 9 | `verifyDesignSystemScrollViewContract` | `HimalayaScrollView`、`HimalayaOverlayScroller`、`.himalayaOverlayScrollers` 与通知监听 | **永久锁定** |
| 10 | `verifyOverlayScrollerEnforcerPreventsLegacyGutter` | 强制 `.overlay` + `autohidesScrollers` + `!drawsBackground` | **永久锁定** |
| 11 | `verifySiblingFirstAcrossNestedPlatformHostsAndDeferredRescan` | `.siblingFirst` 穿透嵌套 `PlatformViewHost` 与 50ms 延迟重扫 | **永久锁定** |
| 12 | `verifyAppContainsZeroRawScrollViews` | `Sources/HimalayaApp/**` 零裸 `ScrollView` | **永久锁定** |
| 13 | `verifyShellDividerIsOpaqueAndBacked` | `shellDivider` alpha=1、禁 `borderSubtle(`、双层 `canvas`、`minWidth: 640, minHeight: 560` | **永久锁定** |
| 14 | `verifyPersistentCollapsedIconRailContract` | `collapsedRailWidth>=76`、图标中心 `38.0pt` 误差 `<0.01`、禁隐藏 rail/divider、`SidebarNavItem` 顺序 | **永久锁定** |
| 15 | `verifyProxyHubPlanAContract` | 确认外部代理纯净两卡结构（`01 · 代理状态` + `02 · 外部代理配置`，历史托管卡片与检测模式已彻底移除）；`ProxyHubModuleView` 接入 `HimalayaPageScaffold` 且禁 `StatusPill(`/`HimalayaSegmentedControl(`/`ProxySourceDeckView(`/`singBoxStatus`；卡 01 使用 `HimalayaLatencyCapsule` + `ProbingRevealPhase(taskID:)` + 零重复端点行；`TelemetryProbeActionButton` 5 步顺序；卡 02 使用 `HimalayaFieldWidth.host`/`.port` 且零 `ExternalProbeModeRowView`、零分协议绿点 | **v2 已重写** |
| 16 | `verifyUsageModuleDesignContract` | 接入 `HimalayaPageScaffold`、同源 `WorkspaceModuleIconView(moduleID: .usage)`、统一 `HimalayaHelpPopoverTrigger`、`HimalayaErrorCardView`；永久锁定禁 `NumberFormatter`、根 View `@Observable` 隔离、`LazyVStack`、`rowSnapshotCache`、`UsageSortHeaderButton` & `UsageModelCostDisclosureTrigger` 5 步顺序 | **v2 已重写** |
| 17 | `verifyUnifiedPageScaffoldAndZeroViewThatFits` | 5 个主模块（Proxy / Antigravity / Usage / Logs / Settings）全部接入 `HimalayaPageScaffold` + `WorkspaceModuleIconView`；全站 `Sources/HimalayaDesign/**` 与 `Sources/HimalayaApp/**` 零 `ViewThatFits` | **v2 新增** |
| 18 | `verifyMenuStyleZeroSubpixelOffsetAndReduceMotion` | `Sources/HimalayaDesign/**` 禁 `.menuStyle(.borderlessButton)` 与非整数亚像素 `.offset(x:/y:)`（不误伤 `.shadow(..., y: 0.75)` 与整数偏移）；`Components/` 下所有含 `.snappy(` / `.smooth(` / `.spring(` / `.scaleEffect(` / `repeatForever` 的组件必须读取 `accessibilityReduceMotion`；`HimalayaMotion` 工厂强制接收 `reduceMotion: Bool` | **v2 新增** |
| 19 | `verifyIconAccessibilityAndNoTerminalLogs` | 全部纯图标按钮组件（`HimalayaIconButton`、`HimalayaIconMenuButton`、`SidebarToggleButton`、`HimalayaHelpPopoverTrigger`）含 `.accessibilityLabel`；全站 `Logs*` / `LogStream*` / `LogsModuleMark.swift` 零 `apple.terminal` 与 `>_` | **v2 新增** |
| 20 | `verifyToastCenterZeroRetainCycle` | 非单例 `HimalayaToastCenter(presentsPanel: true)` 展示浮动 `NSPanel` 后释放，验证 `HimalayaToastCenter ↔ ToastPanelController ↔ NSHostingView ↔ ToastStackHostView` 零强引用环泄漏 | **v2 新增** |
| 21 | `verifyAppCustomButtonsPairFocusRingWithFocusEffectDisabled` | 静态扫描 `Sources/HimalayaApp/**`，凡使用 `.focusEffectDisabled()` 的自定义控件文件必须 1:1 配套引入 `HimalayaFocusRing`，阻断焦点环漏加回归 | **v2 新增** |
| 22 | `verifyZeroTwoLineSettingRows` | 校验 `HimalayaFieldWidth`/`HimalayaLatencyCapsule` 规范；`LabeledRow`/`HimalayaToggleRow` 编译期禁 `subtitle` 参数并暴露 `helpText`；`ProxyHubExternalCard` 零 `subtitle:`/`ExternalFieldRow`/`probeMode`；`AntigravityModuleView` 卡 02 生效启动参数单行无截断副行；`AntigravityNetworkCheckCard` 5 项体检严格 `48pt` 单行键值；`SettingsModuleView` 卡 03 数据与日志单行同构、卡 04 恒定 `48pt` 单行 + `2pt` 底部内轨进度条 | **v2 新增** |

**`--gui-smoke` 运行时像素几何门禁（`GUISmokeRunner.swift`）**：
- 永久保留：常驻 `76pt` Icon Rail、`1px` 不透明分割线、`38.0pt` 图标水平中心误差 `< 0.01pt`、`allOverlayScrollersOK == true`、`WindowChromeConfigurator.syncAppearance`。
- v2 新增 4 项运行时几何断言（任一违例阻断 `bash scripts/verify_all.sh --gui-smoke`）：
  1. 5 页切换满足 `abs(headerTitle.minX_i − headerTitle.minX_j) < 0.5pt`；
  2. Antigravity 在 **`640×560` 窄窗与 `900×680` 宽窗**下，网络环境检测（含跨过 `150ms` 防闪烁门槛、Spinner 展示后的 `diagnostics-running` 帧）与门禁态切换期间触发按钮 `abs(Δframe.minY) < 0.5pt`；
  3. Settings 软件更新 7 态流转期间版本号 `minY`、按钮 `minY` 与行高变化 `< 0.5pt`；
  4. Logs 上滚 `> 2pt` 后追加新行精确校验 `origin.y` 增量补偿 `abs(afterInsertY − min(maxScrollYAfterInsert, scrolledY + rowHeight)) < 1.0pt` 且展示 `24pt` 顶部回锚胶囊。

---

### 10.2 Himalaya v2 设计系统验收账本（全部 20 项闭环）

#### P0 阻塞级验收项（6 项 · 已闭环）
| 编号 | 验收项 | v2 落地实现与门禁 |
| :--- | :--- | :--- |
| **P0-1** | **全局同心 `2pt` 焦点环** | `HimalayaFocusRing` + `HimalayaFocusOrigin` 全量覆盖 `HimalayaButtons`（7 控件）、`HimalayaFormRows`、`HimalayaSegmentedControl`、`HimalayaStatusPill`、`FeatureExplainerPopover`、`SidebarNavItem` 与 `SidebarToggleButton`，严格保持第 3 步 `.overlay` 层级与 5 步字面顺序 |
| **P0-2** | **`SettingsUpdateStatusRowView` 恒定单行零跳动（`2pt` 底部内轨进度条）** | 恒定 `48pt` 单行同构 + `height: 18pt` 等宽状态文本 + `.overlay(alignment: .bottom)` `2pt` 细轨进度条（opacity 显隐、`0.0pt` 位移）+ `minWidth: 112pt` 操作槽（失败变「重试」、非取消分支绑定 `isDisabled: viewModel.isBusy`），受 `--gui-smoke` 7 态 `ΔminY < 0.5pt` & `Δheight < 0.5pt` 断言保护 |
| **P0-3** | **统一 `HimalayaSheetChrome` 与取消键** | 全站 Sheet（`LaunchArgumentsSheet` 等）统一复用 `HimalayaSheetChrome`（`52pt` Header + `HimalayaScrollView` Body + `56pt` Footer），强制 `.keyboardShortcut(.cancelAction)` 与安全默认焦点 |
| **P0-4** | **ProxyHub 互斥作业统一置灰** | `ProxyHubExternalCard` 快速填入按钮与配置控件统一绑定 `viewModel.activeJob != nil` 与 `HimalayaOpacity.disabled`（`0.48`），零静默丢弃与误触 |
| **P0-5** | **L3 长任务零推挤、可取消与菜单栏错误直出** | 5 项环境检测与 Homebrew 安装进度迁入页头 `statusSlot` Activity Pill + Popover，主画布 `ΔminY == 0pt`；所有 L2/L3 异步任务可取消并具显式 `.canceling`；`StatusBarController` 弹窗内置错误槽直出原因与重试 |
| **P0-6** | **实时日志流交互闭环** | `LogStreamTableView` / `LogsModuleView` 切筛选重置 `y = 0`；单击仅选中、`⌘C`/显式按钮复制；空列表禁用清空、非空 `LogsClearMachine` 两段确认；搜索框 `⌘F` + `×` + 两段式 `Esc`；过滤胶囊独立 `×` 重置 |

#### P1 重要体验验收项（7 项 · 已闭环）
| 编号 | 验收项 | v2 落地实现与门禁 |
| :--- | :--- | :--- |
| **P1-1** | **五页统一页壳与 Titlebar 滚动覆盖** | 5 模块全部接入 `HimalayaPageScaffold`（`720pt` 居中版心 + `28pt` 水平边距 + 同源 `WorkspaceModuleIconView`）；滚动 `<= -20pt` 淡入 `.headerView`；状态上提 ViewModel，受 `verifyUnifiedPageScaffoldAndZeroViewThatFits` 与 `--gui-smoke` 保护 |
| **P1-2** | **Hover 预合成不透明底色** | `HimalayaColor.controlSurfaceHover(_:)` 替换全部半透明 `hoverNeutral` 覆写，明暗双外观悬停单调微升且零透底 |
| **P1-3** | **全控件五态覆盖与统一 `0.48` 禁用态** | 全控件补齐 Default/Hover/Press/Disabled/Focus、`HimalayaOpacity.disabled = 0.48`、`!isDisabled && !isLoading` Hover 门控；已选中 `SidebarNavItem` 禁播按压缩放 |
| **P1-4** | **统一 `?` 触发器与 `PopoverHoverPhase`** | 全站统一 `HimalayaHelpPopoverTrigger`（`24×24pt` / `44×44pt`）与 `PopoverHoverPhase`（`200ms` 开 / `120ms` 关）；深色说明卡显式 `.preferredColorScheme(.dark)`；菜单栏保留原生 `NSPopover` 材质无箭缝 |
| **P1-5** | **代理状态胶囊稳定性与零位移校验** | `ProxyTelemetryCardView` 改名 `01 · 代理状态`，采用定宽 `HimalayaLatencyCapsule`（`82pt`）+ `TelemetryProbeActionButton` 单点 `150ms` 进度 + 4 事件驱动探测（删「检测模式」）；`ProxyHubExternalCard` 全单行 `48pt` 与 `1pt` 红/琥珀零位移描边 |
| **P1-6** | **640pt 窄窗与多语言零挤压** | `HimalayaPageScaffold` 三阶 `.onGeometryChange` 断点（禁 `ViewThatFits`）；`AntigravityHeroDirectLaunchCard` `< 420pt` 确定性叠放；`UsageModelsTableSectionView` `T < 480pt` 折叠次级列 |
| **P1-7** | **四大标准异常态与菜单栏防抢焦点** | `HimalayaStateViews.swift` 落地 4 大异常态（含 Usage FDA 权限自动重检闭环与离线快照徽标）；`LaunchArgumentsSheet` 参数失败明示错误；`StatusBarController` `[.leftMouseUp]` 单次触发且不抢焦点 |

#### P2 细节与工程审美验收项（7 项 · 已闭环）
| 编号 | 验收项 | v2 落地实现与门禁 |
| :--- | :--- | :--- |
| **P2-1** | **图标单一真理源与 Logs 矢量重绘** | `WorkspaceModuleIconView` 统一侧栏与页头图标；`LogsModuleMark.swift` 重绘为纯 `Shape` 文档清单几何，彻底清除 `apple.terminal` / `>_` |
| **P2-2** | **只读 `24pt` 徽标统一收敛** | 新增 `HimalayaBadge`（`24pt` 只读语义徽标，支持 `StatusDotTone` 与 `14pt` 微缩 Spinner），保留 `ProtocolBadge(_:reachable:)` 向后兼容 |
| **P2-3** | **动态列表渲染与虚拟化** | `UsageModelDetailPopoverCard` 费率行改动态 `ForEach`；`UsageModelsTableSectionView` 锁定 `LazyVStack` 虚拟化 |
| **P2-4** | **AppKit 表视图主题令牌同步** | `LogStreamPalette` 全量接入 `HimalayaTheme` 与 `HimalayaColor`，实时跟随 4 套强调色与明暗外观 |
| **P2-5** | **排序表头零横向抖动** | `UsageSortHeaderButton` 固定预留 `chevron.down` 宽度占位，切换排序列文字横向位移 `0pt` |
| **P2-6** | **零亚像素偏移、三阶动效与离屏静默** | 移除所有非整数 `.offset`；`HimalayaMotion` 升级三阶 `< 250ms` 曲线；`LeadingIndicatorSlot` 等所有动画组件遵循 `accessibilityReduceMotion`、`controlActiveState == .inactive` 与 `.onDisappear` 复位 |
| **P2-7** | **侧栏切换过渡与日志回顶胶囊** | `SidebarToggleButton` 统一平滑过渡；`LogsStreamCardView` 上滚 `> 2pt` 自动暂停跟随并浮现 `24pt`「`N` 条新日志 · 回到顶部」胶囊 |
