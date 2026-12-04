# Himalaya macOS 设计与交互规范（`DESIGN.md`）

> **文档定位**：本文档定义 Himalaya 的视觉系统、窗口壳层、布局几何、交互物理、动作反馈与无障碍规范，是全站 UI/UX 设计的**单一真理源（Single Source of Truth）**。测试清单、重构记录与底层并发实现不收录于本文档。

---

## 1. 设计哲学与核心铁律

### 1.1 原生 macOS 克制美学
- **内容优先，零修饰噪音**：主工作区禁止解释性副标题段落、冗余二级说明卡片及“箱中箱”嵌套卡片（Card-in-Card）。
- **单一视觉真理源**：同一实体的状态、端口或操作结果在同一个视口内只呈现一次，严禁在页头胶囊、卡片角落与底部状态条重复展示。
- **零位移优先**：点击或悬停任何控件时，触发控件自身的屏幕坐标（`minX` / `minY`）不得因异步状态变化或反馈插入而发生位移。

### 1.2 显式 UI 状态驱动
- 交互与异步呈现状态必须由强类型单枚举状态机驱动，禁止用多个松散布尔标志隐式拼凑页面与控件状态。
- 所有视觉过渡与状态切换保持确定性，避免依赖动态多轮试算布局造成抖动。

### 1.3 最小错误面与渐进披露
- **最小错误面**：不暴露冗余配置开关与中间指标；空态、错误态或未就绪态通过固定槽位或标准异常态承载，禁止条件显隐造成版面纵向跳变。
- **渐进披露**：复杂机制（启动门禁、UDP 阻断、原版直启、网络体检范围、用量统计口径）统一收拢在 `HimalayaHelpPopoverTrigger` / `FeatureDemoTrigger` 中按需披露，保持主视图克制。

### 1.4 单行配置行与同卡同构原则
- **配置行（Setting Row）一律 `48pt` 单行**：
  - 左侧为 `13pt Medium` 主标签（`textPrimary`），右侧为对齐卡片内边距的控件，全行单一基线、行高锁定 `HimalayaControlHeight.rowMin (48pt)`。
  - 严禁副标题行：格式提示放入输入框 `placeholder`，技术细节放入左侧标签的 tooltip（`.help(...)`），机制说明集中在卡片或关键控件旁按需披露，禁止每行各挂一个 `?`。
  - **零位移校验反馈**：输入非法时通过 `1pt` 红色描边提示（不改线宽、`0.0pt` 位移），错误文案挂 tooltip 与无障碍值；协议探测告警使用 `1pt` 琥珀色描边。严禁在行内插入错误文本行或底部错误汇总区。
- **数据实体行（Entity Row）边界与同卡同构**：
  - 固定双行仅允许用于实时数据实体：Antigravity Hero 门禁状态槽（文本块垂直居中对齐 `40pt` Hero CTA）、Usage 模型汇总表行，以及 Usage 请求日志表在窄窗 `.compactTwoLine` 模态下的固定双行 5 列（第二行仅承载实时指标，禁止静态解释文案）。
  - **同卡同构**：同一张 `ConcentricCard` 内要么全部是单行行项、要么全部是双行数据实体行（Usage 请求日志表全表统一处于 `38pt` 单行或 `50pt` 双行），严禁单行与双行同卡混排。

---

## 2. 信息架构、窗口 Chrome 与统一页壳

### 2.1 模块无关两栏壳层
- **壳层与业务解耦**：侧边栏与顶部 Chrome 条不硬编码任何业务模块，全部工作区通过统一模块注册表接入。
- **窗口几何与外观**：
  - 启用全尺寸内容视图、透明隐藏系统标题栏与 `.unifiedCompact` 工具栏，居中系统红绿灯；窗口拖拽仅由顶部拖拽区承载（禁止背景拖动）。
  - **默认启动尺寸**：`1080×680`（展开侧栏后右侧舞台 `871pt`，工作台表格净宽 `791pt`，开箱即可完整呈现单行 10 列数据表）。
  - **最小窗口尺寸**：`640×560`。
  - 窗口根容器与右侧主舞台始终铺设不透明 `HimalayaColor.canvas(isDark)` 衬底，并同步窗口外观与底色，防止切页或切换明暗外观时透底闪烁。

### 2.2 持久化折叠 Icon Rail 与 `1px` 分割线
- **禁止 `0pt` 隐藏侧边栏**：收起态必须保留可点击、可读的紧凑 Icon Rail，严禁隐藏、零宽或禁用交互。
- **锁定几何常数（`AppShellMetrics`）**：

| Token | 数值 | 几何不变式 |
| :--- | :--- | :--- |
| `expandedRailWidth` | `208pt` | 展开态固定宽度 |
| `collapsedRailWidth` | `76pt` | 必须 `>= trafficLightClearance`（`76pt`） |
| `titlebarHeight` | `40pt` | 顶部红绿灯与拖拽区高度 |
| `railOuterPadding` | `16pt` | 侧栏左右外边距 |
| `navItemHorizontalPadding` | `12pt` | 导航项水平内边距 |
| `navIconSlotSize` | `20pt` | 导航图标槽位边长 |
| `brandMarkLeadingPadding` | `26pt` | 品牌标左侧起距 |
| `brandMarkSlotSize` | `24pt` | 品牌标槽位边长 |

- **图标水平中心锁定公式**（展开/收起切换误差 `< 0.01pt`）：
  - `collapsedCenter = collapsedRailWidth / 2 == 38.0pt`
  - `navIconCenter = railOuterPadding (16) + navItemHorizontalPadding (12) + navIconSlotSize / 2 (10) == 38.0pt`
  - `brandMarkCenter = brandMarkLeadingPadding (26) + brandMarkSlotSize / 2 (12) == 38.0pt`
- **全高 `1px` 不透明分割线**：`HimalayaColor.shellDivider(isDark)`（alpha 恒为 `1.0`）贯穿侧栏与主舞台全高，收起态同样常驻。
- **单活动树切换**：主舞台始终只挂载当前活动模块（禁止多页面隐藏叠层保活）；需跨切页保留的筛选、滚动锚点与折叠态保存在对应 ViewModel 或导航状态中。

### 2.3 Titlebar 滚动覆盖与底层防闪
- 内容区向上滚动超过 `20pt`（`scrollOffset <= -20.0pt`）时，顶部 `40pt` Chrome 条以 `HimalayaMotion.fast` 淡入 `.headerView` 窗口内材质；底缘在浅色激活态使用 `1px` 物理发丝线 + `2pt` 轻柔投影（`black 4%`），深色或窗口失焦态关闭投影仅留 `1px` 发丝线。

### 2.4 统一页壳 `HimalayaPageScaffold` 与左锚定画布
- **统一页头与槽位顺序**：全部 5 个工作区模块共享 `HimalayaPageScaffold`，子页面禁止私造大标题或自定义外边距。页头自左向右严格遵循命名槽位顺序：
  `[leadingIcon (20pt)] + [title (20pt Semibold)] + [badgeSlot] + Spacer + [statusSlot] + [utilitiesSlot] + [secondarySlot] + [primarySlot]`
  - Proxy 页头保持纯净，仅渲染 `[leadingIcon + title]`。
  - Antigravity 在窄窗 `.stacked` 断点下预留恒定高度动作行，防止活动胶囊显隐造成内容纵向跳动。
- **确定性三阶页头响应式断点**（基于内容宽度 `W`）：
  - `W >= 560pt` → `.inline`（单行全槽位）；
  - `440pt <= W < 560pt` → `.compact`（工具与次动作收进 `⋯` 溢出菜单）；
  - `W < 440pt` → `.stacked`（动作槽折至标题下第二行，零文字碰撞）。
- **统一左锚定 + 两档内容宽度策略（`HimalayaPageWidthPolicy`）**：
  - 全站 5 个模块**统一左对齐锚定**于侧边栏分割线右侧 `28pt`（水平外边距 `28pt`、顶部 `18pt`、底部 `24pt`、Section 间距 `18pt`），取消居中窄版心漂浮；在任意窗口宽度 `>= 640pt`（含超宽屏）下切换模块，页头主标题横坐标满足 `abs(headerTitle.minX_i − headerTitle.minX_j) < 0.5pt`。
  - **`.reading`（`readingMaxWidth = 760pt`，默认）**：适用于表单与配置流页面（Proxy / Antigravity / Settings），紧贴侧栏零裂沟，同时避免宽屏下“左标签 + 右控件”横向拉散。
  - **`.workbench`（`maxWidth: .infinity`）**：适用于高密度数据工作台页面（Usage / Logs），随窗口自然铺满可用宽度，零无意义留白。
  - **全高流式视口（`.fillViewport`）**：Logs 共享同一左锚定页头与外边距，主体列表纵向撑满剩余视口。
- **统一悬浮滚动条**：全站可滚动区域统一使用 `HimalayaScrollView` 或悬浮滚动条强制约束（`.overlay`），消除外接鼠标时的 `15pt` 遗留滚动槽。

---

## 3. 视觉系统、排版与几何契约

### 3.1 字体与字重阶梯
正文基线为 `.regular (400)`，强调使用 `.medium (500)` 或 `.semibold (600)`，常规正文与行标签禁用 `.bold`。

| 语义角色 | 字号 / 字重 | 适用场景 | 约束 |
| :--- | :--- | :--- | :--- |
| **Page Title** | `20pt Semibold` | `HimalayaPageScaffold` 主标题 | 单行截断不折行 |
| **Hero / Card Title** | `15pt Semibold` | Hero 主标题、Sheet 标题 | 配合紧凑行距 |
| **Section Index & Header** | `11pt Semibold Mono` + `12pt Semibold` | 卡片分区头（如 `01 · 网络环境检测`） | 序号固定等宽 |
| **Primary Label / Button** | `13pt Medium` / `13pt Semibold` | 行标签、输入框、标准按钮 | Hero CTA 使用 `14pt Semibold` |
| **Body / Secondary** | `12pt Regular` / `12pt Medium` | 状态副行、错误摘要、Segmented 文案（`12.5pt`） | 多行文本不固定死高度裁切字形 |
| **Badge / Caption / Micro** | `11pt Medium` / `10.5pt Semibold` | 徽标、时间戳、表头、双行辅助指标 | `10pt` 为最小可读下限 |
| **Code / Log / Port** | `12pt Regular Monospaced` | 日志流、路径、启动参数、端口号 | 长路径中间省略（`.middle`） |

### 3.2 动态数值稳定性
- **等宽数字**：所有端口、延迟、百分比、Token 数、费用、时间戳与版本号强制使用等宽数字（`.monospacedDigit()` / `NSFont.monospacedDigitSystemFont`）。
- **锁宽 / 锁高防抖**：
  - 延迟读数统一使用 `HimalayaLatencyCapsule`（`24pt` 高，最小锁宽 `82pt`，`6pt` 状态点 + `6pt` 间距 + 等宽读数），数值跳动时不推挤相邻按钮。
  - 动态显隐的状态文本与操作按钮通过固定槽位或占位撑宽保持 `0pt` 水平/垂直位移。

### 3.3 高度梯队、输入宽度与 5 步修饰符顺序
| Token | 数值 | 语义边界 |
| :--- | :--- | :--- |
| `HimalayaControlHeight.standard` | `34pt` | 行内按钮、菜单按钮、输入框、分段控制器、活动胶囊的**视觉边框高度** |
| `HimalayaControlHeight.hero` | `40pt` | 仅限主 Hero CTA（如 Antigravity 原版直启按钮） |
| `HimalayaControlHeight.badge` | `24pt` | 只读语义徽标（`HimalayaBadge`）、协议徽标与延迟胶囊 |
| `HimalayaControlHeight.rowMin` | `48pt` | 卡片内单行配置/键值行最小高度（上下各留 `7pt` 呼吸空间） |
| `HimalayaHitTarget.minimum` | `44pt` | 所有可点击控件的最小热区高度/宽度 |
| `HimalayaFieldWidth.host` / `.port` | `204pt` / `112pt` | 单行表单地址与端口标准宽；`NO_PROXY` 标签后留 `24pt` 间距填满剩余宽度，所有控件右边缘齐平 |

- **5 步修饰符顺序铁律**（严禁将 `44pt` 热区置于 `.background` / `.overlay` 之前）：
  1. `.frame(height: HimalayaControlHeight.standard)`（或 `.hero`）
  2. `.background(..., in: shape)`
  3. `.overlay(shape.strokeBorder(...))`（含同心外扩 `2pt` `HimalayaFocusRing`）
  4. `.frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())`
  5. `.focusEffectDisabled()`

### 3.4 同心圆角、像素对齐与双外观对比度
- **同心圆角公式**：`HimalayaRadius.cardOuter (20) == HimalayaRadius.cardInner (8) + HimalayaRadius.cardPadding (12)`；常规控件圆角 `9pt`、分段滑块 `6.5pt`、徽标 `12pt` 或胶囊形；所有矩形圆角使用 `.continuous`（Squircle）。
- **物理像素对齐**：SwiftUI 描边向内绘制（`strokeBorder`）；自绘 AppKit/CoreGraphics 描边内缩半线宽；发丝线严格按 `1.0 / backingScaleFactor` 对齐像素边界，避免 Retina 双像素发虚。
- **明暗双外观与高对比度**：
  - 浅色外观使用高不透明白色卡片衬底（`#FFFFFF`）、清晰控件描边（`black 12%`）与微弱顶部高光及轻影；深色外观压低边框与发丝线透明度，靠表面灰阶分层，防止白线刺眼。
  - **Hover 预合成**：控件悬停底色统一使用预合成不透明语义色 `HimalayaColor.controlSurfaceHover(isDark)`，禁止用半透明色直接替换底色或叠第二层背景。
  - **高对比度模式**：`borderSubtle` 提至 `22%`（暗）/ `20%`（亮），`borderControl` 提至 `30%`（暗）/ `28%`（亮）。

---

## 4. 全站图标与视觉语义

### 4.1 图标单一真理源
- 侧边栏导航项与 `HimalayaPageScaffold` 页头共享同一套模块图标语义（`20×20pt` 槽位）：Proxy、Antigravity、Usage、Logs 四个纯几何矢量 Mark 与 Settings `gearshape`；品牌山峰 Mark 仅用于品牌锁标与水印。

### 4.2 日志语义与终端图标隔离
- 终端图标（`terminal` / `apple.terminal` / `>_`）仅允许用于真实命令行/启动参数检视，严禁用于日志列表、日志导航或活动记录。
- 日志入口、页头、详情与空态统一使用文档清单线条几何（`LogsModuleMark` / `list.bullet.rectangle.portrait`）。

### 4.3 图标无障碍配对
- 所有纯图标按钮必须同时具备 `.help(...)` tooltip 与 `.accessibilityLabel(...)`。
- 与文字并排渲染的装饰性图标必须标记 `.accessibilityHidden(true)`，避免 VoiceOver 重复朗读。

---

## 5. 五态交互、触感物理与动效体系

### 5.1 五态优先级模型
所有可交互控件必须完整覆盖 **Default / Hover / Press / Disabled / Focus** 五态，状态解析优先级严格为：
**`Disabled > Pressed > Hover > Default`**，**`Focus` 焦点环正交叠加于外缘**。
- 禁用态统一使用 `HimalayaOpacity.disabled (0.48)`，且禁用或加载态期间屏蔽悬停高亮；已选中的侧边栏导航项不播按压缩放。
- 下拉菜单按钮统一使用按钮样式并隐藏系统杂乱箭头，完整呈现 Hover/Press/Disabled/Focus 五态。

### 5.2 按压物理与同心焦点环（`HimalayaFocusRing`）
- **禁止亚像素垂向位移**：按压反馈仅使用纯几何缩放（`0.975`）、透明度（`0.88`）与底色/描边态变，禁用非整数 `.offset` 与 `.brightness`。
- **同心键盘焦点环**：禁用系统锯齿焦点框后，在第 3 步 `.overlay` 层补绘 `2pt` 外扩、`2pt` 线宽、圆角 `controlRadius + 2pt` 的同心主题色焦点环（实色控件附 `1.5pt` 画布衬线）：
  - **文本输入控件**：获得焦点且窗口激活时常驻显示（无论鼠标或键盘进入）；
  - **非文本控件**：仅在键盘导航聚焦且窗口激活时显示，鼠标点击不显示；
  - **窗口失焦时**：所有自定义焦点环隐藏，AppKit 表视图选中行降为中性灰。

### 5.3 三阶 `<250ms` 动效曲线与原地过渡
| 层级 | Token 与曲线 | 适用场景 |
| :--- | :--- | :--- |
| **Tactile（微按压）** | `pressDuration = 0.10s`（`.snappy`, 无回弹） | 按钮按压回弹、Switch 拨动 |
| **State（态变）** | `fastDuration = 0.16s`（`.easeOut`） | Hover 态变、描边提亮、徽标显隐、Titlebar 覆盖 |
| **Spatial（空间）** | `standardDuration = 0.22s`（`.smooth`） | 侧栏折叠、分段滑块滑动、卡片底部展开 |

- 动态数字与计数使用 `.numericText()` 原地过渡；图标态变使用 `.symbolEffect(.replace)`。
- 任何连续循环动画在视图离开屏幕或窗口失焦时必须立即停止并复位。

### 5.4 环境降噪与触觉反馈（Haptics）
- **双信号静默**：开启「减弱动态效果（Reduce Motion）」时所有动效曲线降级为无动画、过渡降级为 `.identity` 并跳过触觉反馈；窗口失焦时停止装饰动画、隐藏焦点环、侧边栏内容透明度降至 `0.72`（`0pt` 位移）。
- **触觉分级**：
  - `.alignment`：分段器切换、Switch 拨动、表格排序切换、侧栏折叠；
  - `.generic`：按钮确认、测速触发、复制操作；
  - `.levelChange`：关键长流程完成（体检全通过、直启就绪、更新就绪）。

---

## 6. 动作反馈三层协议、不推挤长任务与模块稳定契约

### 6.1 三层动作反馈协议
| 层级 | 耗时与场景 | 反馈方式 | 硬性禁令 |
| :--- | :--- | :--- | :--- |
| **L1 瞬时动作** | `< 150ms`（复制、重扫本地状态、偏好切换） | 触发控件内部固定 `14×14pt` 图标位原地切为 `1.2s` 绿色 `✓`（或轻量 `HimalayaToast`） | 禁弹窗打断、禁改变控件尺寸或推挤邻居 |
| **L2 单步异步** | `150ms – 3s`（代理测速、读取系统代理、端口扫描、检查更新） | 锁宽触发控件；跨过 **`150ms` 防闪烁门槛**后在原地显示微缩进度环，结束后回落 `✓` 或错误；同组互斥控件同步置灰 `0.48` | 禁 `<150ms` 闪出 Spinner；禁重复叠加两重 `150ms` 延迟 |
| **L3 多步长耗时** | `> 2s` 或多阶段流水线（5 项网络体检、启动门禁、Homebrew 安装、更新下载） | 与触发按钮垂直流解耦，遵循 6.2 规范 | 严禁在触发按钮上方或同行左侧插入推挤视图 |

### 6.2 不推挤长任务与并发节流
- **跨卡流水线**：5 项网络体检、启动门禁与安装进度统一收拢在页头 `statusSlot` 常驻 `34pt` Activity Pill + Popover 中展示步骤进度与取消按钮，主画布 `0pt` 位移。
- **卡片内恒定清单**：Antigravity 5 项体检清单恒定渲染 5 行 `48pt` 原地刷新，技术详情仅从卡片底部向下展开。
- **可取消与防过期**：所有 L2/L3 异步作业均提供取消入口，新触发先取消旧作业并丢弃过期回调；异步开关授权失败时必须回退至真实已提交状态。
- **高频更新节流**：下载进度按整数百分比 `>= 1%` 量化发布，日志流按 `0.1s` 批处理并在窗口不可见时暂停刷新。

### 6.3 软件更新恒定单行零跳动
- Settings 的 `03 · 数据与日志` 集中承载持久化偏好（用量自动刷新、日志输出级别）；Usage 与 Logs 页头仅保留轻量 `gearshape` 跳转入口。
- `04 · 应用更新` 全卡保持 `48pt` 单行同构；版本行在全部 7 种更新状态（空闲 / 检查中 / 已是最新 / 有更新 / 下载中 / 待重启 / 失败）下维持恒定高度与垂直坐标（`< 0.5pt`）：
  - 左侧 `版本` 标签，右侧 `18pt` 等宽状态文本 + 锁宽 `minWidth: 112pt` 操作槽（失败变「重试」，非取消分支在忙碌期统一禁用；“已是最新”仅在状态文本处反馈，按钮不闪绿 `✓`）；
  - 下载/换包进度以贴底 `2pt` 内轨进度条（`.overlay(alignment: .bottom)` + opacity 显隐）呈现，`0.0pt` 布局位移。

### 6.4 Proxy 状态卡与事件驱动单飞探测
- **卡 `01 · 代理状态`（2 行 `48pt` 单行）**：
  - 第 1 行「延迟」：`[HimalayaLatencyCapsule] [测速]`；探测中淡化胶囊为 `0.48`，进度仅在右侧「测速」按钮原地按 `150ms` 门槛展示且可随时取消。
  - 第 2 行「协议」：`SOCKS5` / `HTTP` / `HTTPS` 三枚 `ProtocolBadge` + 最近检测时间。
- **卡 `02 · 外部代理配置`（全卡 `48pt` 单行同构）**：行序为快速填入 / 预设 / 端口模式 / 地址（`204pt`）/ 端口（`112pt`）/ `NO_PROXY`（填满剩余宽度），所有控件右边缘齐平。
- **4 事件驱动单飞探测（零周期后台轮询）**：仅在启动且端点合法、配置合法提交防抖 `600ms`、手动点击测速、以及 Antigravity 启动前门禁四个时机触发。

---

## 7. 浮层选型矩阵与破坏性操作保护

### 7.1 四类浮层边界
| 浮层类型 | 适用场景 | 生命周期与外观契约 | 禁用场景 |
| :--- | :--- | :--- | :--- |
| **Popover** | 机制说明、页头活动明细、模型费率详情、多候选代理选择 | `.transient` 点外即关；跟随原生 `NSPopover` 材质，深色卡片显式匹配深色外观确保箭头无色差 | 长表单、破坏性确认、长命令检视 |
| **Sheet** | 专注检视与阻塞流程（如启动参数检视） | 复用 `HimalayaSheetChrome`，强制 `Esc` 关闭与关闭清理 | 瞬时提示 |
| **Toast（`HimalayaToast`）** | 非阻塞全局瞬时反馈（复制、导出、回退提示） | 非激活浮层（不抢键盘焦点）；按 CJK 加权长度算时长并支持悬停延留 | 需决策的阻塞报错 |
| **Alert / 确认框** | 极简、单次不可逆确认或致命报错 | 必须执行安全默认焦点规则（7.4） | 批量操作或大段只读检视 |

#### 7.1.1 悬停 Popover 触发规则
- 指针悬停 `200ms` 后打开（快速划过不误弹），移出后给予 `120ms` 缓冲宽限期以便移入浮层卡片；点击则切换锁定展开态，锁定态忽略悬停事件。
- 全站 `?` 按钮统一为 `24×24pt` 可视、`44×44pt` 热区的 `HimalayaHelpPopoverTrigger`。

### 7.2 统一 Sheet Chrome（`HimalayaSheetChrome`）
- **两档尺寸**：`.standard`（`520×360..560`）与 `.editor`（`640×480..680`）。
- **三段结构**：`52pt` Header（`28×28pt` 图标徽标 + `15pt Semibold` 标题 + `×` 关闭键 + 底分割线）+ `HimalayaScrollView` Body（`20pt` 内边距，代码块可选中文本）+ `56pt` Footer（顶分割线，右侧 `[Cancel / Close] + [Primary]`，破坏性动作置于最左侧物理隔离）。
- 参数或配置校验失败时必须明示错误卡片并提供复制，严禁静默回退展示过期内容。

### 7.3 悬浮 Toast 时长与悬停延留
- 非激活浮动面板，按去重键合并，同时最多显示 `3` 条（加载态 Toast 不自动超时淘汰）。
- **CJK 加权动态停留**：汉字/假名/韩文计 `1.0` 单位，ASCII 计 `0.5` 单位，`duration = clamp(1.0 + units * 0.08, 1.5, 6.0)` 秒；带操作按钮固定 `5.0s`。
- **Hover Linger**：指针悬停暂停倒计时，移出后延留 `1.0s` 再淡出。

### 7.4 破坏性操作保护
- 破坏性按钮严禁绑定默认回车键（`Return`），默认焦点与 `Esc` 必须落在安全取消按钮上。
- 高频可恢复清空动作（如清空日志）优先使用锁宽原地两段式确认（`3.0s` 倒计时），避免模态弹窗打断。

---

## 8. 实时日志流、数据表格与异常态模版

### 8.1 实时日志流与数据表格
- **自动跟随与上翻暂停（Logs）**：最新日志置顶（锚点 `origin.y <= 2pt`）。用户上翻超过 `2pt` 时立即暂停跟随，新行插入时按行高精确补偿滚动偏移保持阅读位置不动，并在顶部居中浮现 `24pt`「`N` 条新日志 · 回到顶部」悬浮胶囊；筛选条件或搜索词变化时重置回顶部并恢复跟随。
- **选中与复制分离**：单击列表行仅高亮选中并更新详情，**严禁单击即静默覆写系统剪贴板**；复制须经显式按钮、右键菜单或 `⌘C` 触发并给 L1 反馈。
- **过滤胶囊独立 `×` 重置**：激活态过滤胶囊切换主题强调底色，并在右侧叠层提供独立可点击 `×` 按钮直接重置而不误开菜单；搜索框非空时右侧显示 `×` 清空按钮。
- **表格性能与外观**：采用固定行高 AppKit 虚拟化表视图，配色全量跟随 `HimalayaTheme` / `HimalayaColor` 实时响应 4 套主题强调色与明暗外观。
- **排序表头零抖动**：SwiftUI 排序表头固定预留排序箭头占位，切换排序列时表头文字 `0pt` 横向位移。

### 8.2 四大标准异常态模版
全站统一复用四类标准状态视图，禁止各页私造占位样式：
1. **空态（`HimalayaEmptyStateView`）**：区分 `.initial`（初始无数据 + 引导与唯一主动作）与 `.filtered`（筛选无命中 + 一键重置筛选）。
2. **错误态（`HimalayaErrorCardView`）**：默认 2–3 行摘要，可展开完整可选中原文，配一键复制与原地重试。
3. **权限引导态（`HimalayaPermissionGuideView`）**：缺失系统文件权限时提供直达系统设置深链、Finder 定位高亮、3 步指引及回前台自动重检闭环。
4. **离线降级态（`HimalayaOfflineSnapshotBadge`）**：远端定价不可达时保留最后有效快照，在页头 `badgeSlot` 挂载琥珀色离线标记，绝不清空既有展示。

---

## 9. 菜单栏、键盘导航与窄窗适配

### 9.1 菜单栏弹窗契约
- 与主窗口共享同一数据源，零独立轮询；关闭弹窗即释放内容视图，零后台空闲消耗。
- 左键抬起单次触发（防止双闪）；弹出时不抢夺宿主应用或主窗口焦点（仅点击「打开主窗口」时激活主窗口）；内容保留原生 `NSPopover` 半透明材质，避免与顶部箭头产生色差接缝。
- 呈现代理状态、网络体检总评与 Antigravity 直启状态三项紧凑信息与快捷动作；操作失败或被门禁阻断时必须在弹窗内部错误槽直接展示原因与重试/跳转入口。

### 9.2 键盘导航、快捷键与输入法保护
- **标准快捷键**：`⌘1`–`⌘4` 切工作区、`⌘,` 打开设置、`⌥⌘S` 折叠侧栏、`⌘F` 聚焦日志搜索、`⌘[`/`⌘]` 导航历史前进后退、`⌘C` 复制表格选中行、`Esc` 退出或关闭。
- **输入法（IME）与表情面板保护**：存在未上屏拼音/假名或系统字符面板打开时，一律放行按键给输入法，禁止拦截方向键、`Return`、`Backspace`、`Esc`。
- **两段式 `Esc` 链**：搜索框聚焦且非空 → 清空文本；搜索框聚焦且为空 → 退出焦点；无文本焦点 → 取消清空倒计时、收起详情或关闭当前 Sheet。

### 9.3 无障碍与窄窗多语言适配
- 所有自定义控件正确暴露选中态、语义值与标签；含可变多语言文案的控件禁止写死固定宽度，使用 `minWidth` + 布局优先级 + 合理省略，确保 `640pt` 最小窗口与德语/日语长文案零碰撞。
- **Antigravity Hero 窄窗防位移**：内宽 `< 420pt` 时确定性切为纵向叠放并锁定双行高度，避免状态变化推挤按钮。
- **Usage 模型汇总表窄窗规则**：表宽 `< 480pt` 时折叠次级分项列（移入悬浮详情），保留模型名（`minWidth >= 140pt`）+ 总 Token + 费用。
- **Usage 请求日志表零横向滚动双模态规则**：
  - 彻底禁用水平滚动条（`hasHorizontalScroller = false`），表宽始终严格等于视口可用宽度；
  - 由显式枚举状态 `UsageRequestTableLayoutMode` 根据可见列总最小宽与视口宽度确定性切换：
    - **宽窗单行（`.wideSingleLine`，行高 `38pt`）**：视口宽度 `>= minimumTotalWidth`（默认 10 列为 `764pt`）时单行展示全部可见列，`.model` 列弹性吸收全部富余宽度；
    - **窄窗无损双行（`.compactTwoLine`，行高 `50pt`）**：视口宽度不足时自动切为 5 列固定双行（`时间 · 模型`、`速度 / 首字`、`命中率 / 缓存量`、`输入÷输出 / 总计`、`成本 / 总耗时`），所有指标零丢失、零截断，并在极窄窗（`640pt`）按比例压缩辅列保护模型名可读性。
