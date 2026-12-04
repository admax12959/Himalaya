# Himalaya Engineering & Design Principles (`AGENTS.md`)

> **规则优先级（Precedence）**：全局 `~/.gemini/GEMINI.md` 为最高工作方法论原则。当本文件中的流程条款（如开源调研深度、对抗性审计触发、全谱验证范围、固定模型路由偏好）与 `GEMINI.md` 的极简无损、最小错误面或工具选型原则存在冲突时，**以 `GEMINI.md` 为准**，按任务需求与风险等级裁剪执行；但本文件的 **中文回复（§0）** 与 **Hard Host Safety Red Lines（§3）** 属于不可豁免的领域硬约束。

## 0. Collaboration & Model Routing Rules
- **中文回复（强制）**：所有面向用户的回复、说明、分析与总结**必须使用中文**。
- **对抗性审计（强制）**：涉及设计评审、代码审查、安全与回归审计等场景，**必须使用 `Carbon` 进行对抗性审计**，多视角严格审查并暴露潜在盲点。
- **低价值任务模型路由**：对于检索代码、查找文件、查看日志等低价值/机械性工作，**使用 `Hydrogen`** 执行。
- **编码任务模型路由**：编写或修改代码时，**尽量使用 `Neon High` 或 `Neon xHigh`**。
- **三次失败强制 Step Back（强制）**：当同一个问题连续尝试修复 **3 次**仍未彻底解决时，**必须停止继续打补丁并执行 Step Back**——跳出局部修改，重新审视根因、前置假设、架构设计与状态模型，得出新方案后再实施。
- **极高品味与工程审美标准**：在架构设计、代码洁净度、视觉排版与交互手感上均按极高品味把关；拒绝凑合方案、胶水补丁与粗糙 UI，追求克制、精准、优雅与细节一致。

## 1. Product & Architecture Laws
- **Open-Source First（开源优先调研，强制）**: 在进行任何设计或功能实现之前，**必须先检索成熟开源项目**，调研是否已存在相关功能或工程处理方案；优先评估直接复用、借鉴架构与处理方案、或在遵循开源许可证（必要时更新 `THIRD_PARTY_NOTICES.md`）的前提下直接移植/复用代码实现，拒绝闭门造车与重复造轮子。
- **Module-Agnostic Shell**: `AppShellView` and the top title bar MUST NEVER hardcode any business feature (such as Proxy or Antigravity). New workspace modules attach purely through `WorkspaceModule`.
- **Single Source of Truth**: `ProxyHubViewModel` owns the global `ProxyConfig` (external proxy endpoint, client presets, and live probe telemetry). Downstream modules (e.g. `Antigravity`, `Usage`, `Settings` updater) consume shared proxy state without duplicating proxy input fields.
- **Explicit State Machines Only（禁止隐式状态机）**: **严禁使用隐式状态机**（如多个松散布尔标志 `isLoading` / `isReady` / `hasError` 隐式拼凑状态与转移）。所有状态驱动逻辑**必须使用显式状态机**（强类型 `enum` 状态 + 显式转移函数）；全部 7 台核心显式有限状态机（`LaunchGateMachine`、`NetworkDiagnosticsMachine`、`SidebarMachine`、`AppPresentationPolicyMachine`、`UsageTelemetryMachine`、`PricingCatalogMachine`、`AppUpdateMachine`）必须经穷举 BFS 模型检查（`HimalayaFormalTests`）验证并在 `specs/HimalayaMachines.tla` 中完整建模。
- **Compile-Time Formal Verification & Full-Spectrum Testing**: 尽可能构建完备的验证体系——**形式化验证**（优先通过类型系统、不可达状态建模、静态约束与构建期检查，确保形式化错误在**编译时即报错阻断**）、**属性测试（Property-Based Testing）**、**单元测试（Unit Tests）**与 **E2E 测试**。
- **Proxy Topology Neutrality（代理拓扑中立）**: 严禁隐式假设宿主机处于旁路由、已开启系统代理或必有本地代理端口；显式区分外部代理（`mixed` / `split` / `socks5Only`）与透明网关/直连（`.direct`）。协议健康探测必须按协议实测（禁止仅测 SOCKS5 却宣称 HTTP 可达），严禁用「默认强制直连公网对比出口 IP」作为硬门禁（既造成直连隐私泄漏，又会在旁路由/TUN 下必然误杀）。
- **CFNetwork / SOCKS5h Anti-Bypass Invariants**: 使用 `URLSessionConfiguration.proxyConfigurations` 时 `connectionProxyDictionary` 必须为 `nil`（严禁设 `[:]`），并强制 `allowFailover = false`、`waitsForConnectivity = false`；强制远程 DNS 的关键链路必须走显式 `SOCKS5h (ATYP=0x03)` 或 `HTTP CONNECT`，且 `NWParameters` 禁止使用 `nw_parameters_create_secure_tcp` 的 disable sentinel 桥接。
- **Privacy Fail-Closed & Child Launch Boundaries**: 声明受代理策略保护的链路（诊断、子进程、更新、定价、`agy` CLI）在未获显式允许时严禁静默 fail-open 直连或隐蔽发起本机直连探针；外部代理模式下直启 Antigravity 必须具备 `socks5h://`、`--host-resolver-rules`、大小写完整代理环境变量，并在启用 `blockUDP` 时同时具备 `--disable-quic` 与 WebRTC 非代理 UDP 禁用（`.socks5Only` 严禁注入 `HTTP_PROXY`/`NODE_USE_ENV_PROXY`，`.direct` 严禁注入本地代理端口）。
- **Zero Repo PII & Private Logging Hygiene**: 源码、测试夹具与文档严禁出现真实运营商公网 IP、个人局域网段、本机绝对路径（`/Users/...`）或个人服务名（统一使用 RFC 5737 `192.0.2.0/24` / `198.51.100.0/24` / `203.0.113.0/24` 与 `127.0.0.1`）；`os.Logger` 禁止以 `privacy: .public` 输出含主目录路径、会话 ID 或明文公网 IP。

## 2. Visual & Interaction Restraint
- **Single Source of Truth (`DESIGN.md`)**: [DESIGN.md](DESIGN.md) 为 Himalaya 全站 UI/UX、统一页壳、图标语义、五态动效、动作反馈分层、浮层保护及无障碍规范的**唯一权威真理源**；此处仅保留不可豁免的核心硬边界摘要，具体规格与门禁映射以 `DESIGN.md` 为准。
- **Minimalist Clarity & Explicit UI State Machines**: 拒绝主视图副标题段落、冗余解释文案、箱中箱嵌套卡片与多 Bool 拼凑隐式状态机；复杂机制通过 `FeatureDemoTrigger` / `HimalayaHelpPopoverTrigger` 渐进披露。
- **Unified `34pt` Control Height & 5-Step Modifier Order**:
  - `HimalayaControlHeight.standard = 34`, `.hero = 40`, `.badge = 24`, `.rowMin = 48`, `HimalayaHitTarget.minimum = 44`。
  - 严禁将 `.frame(minHeight: 44)` 置于 `.background(...)` 或 `.overlay(...)` 之前；所有交互控件必须严格遵循 5 步顺序：
    1. `.frame(height: HimalayaControlHeight.standard)`（或 `.hero`）
    2. `.background(..., in: shape)`
    3. `.overlay(shape.strokeBorder(...))`（含同心外扩 `2pt` `@FocusState` 焦点环）
    4. `.frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())`
    5. `.focusEffectDisabled()`
- **Tactile Feedback, Zero-Displacement & Anti-Flicker**:
  - 禁用 `.brightness()` 与非整数垂向 `offset`；动效时长严格 `< 250ms` 且必须遵循 `accessibilityReduceMotion` 与窗口失焦静默。
  - `150ms` 异步 Spinner 防闪烁门槛；端口/延迟/计数强制 `Text(verbatim:)` + `.monospacedDigit()`；长任务与软件更新严禁推挤触发控件或造成版本号纵向跳动。
- **Unified Overlay Scrolling (Zero Raw `ScrollView`)**:
  - `Sources/HimalayaApp/**` 严禁直接使用原生 `ScrollView`，所有滚动容器必须使用 `HimalayaScrollView`（原生滚动控件附加 `.himalayaOverlayScrollers()`），受 `DesignSystemContractTests` 与 `--gui-smoke` 双重阻断保护。
- **Persistent Collapsed Icon Rail（禁止 `0pt` 隐藏侧边栏）**:
  - 收起态必须保留 `collapsedRailWidth >= trafficLightClearance` 的紧凑 Icon Rail 与 `1px` 100% 不透明 `shellDivider`，严禁 `0pt` 隐藏、`.opacity(0)` 或禁用点击；展开/收起切换图标水平中心严格锁定无跳动，受 `DesignSystemContractTests` 与 `--gui-smoke` 双重阻断保护。

## 3. Hard Host Safety Red Lines
- **NEVER** kill, modify, re-sign, or launch the host machine's installed `/Applications/Antigravity.app`, `~/Applications/Antigravity.app`, or any existing user proxy daemon.
- All direct-launch, conflict-detection, and sandbox tests MUST run inside isolated temporary directories with injected test doubles and NEVER launch, inspect, or terminate the real host Antigravity binary.
- All launch/diagnostics/conflict E2E tests MUST exclusively target ephemeral pure Swift/POSIX sandbox `MockTarget.app` bundles created inside temporary directories and local loopback sockets (`127.0.0.1:0`).
- Production code and unit/contract/E2E tests MUST NEVER invoke `launchctl` or touch the host user's `~/Library/LaunchAgents`.
- Zero swallowed exceptions, zero compiler warnings (`-warnings-as-errors`), Swift 6 strict concurrency everywhere.

## 4. Script-First Build & Artifact Hygiene
- **脚本化构建（强制）**：所有构建、打包与验证流程**必须通过 `scripts/` 下的脚本执行**，禁止依赖零散手工命令。
- **脚本化清理副产物（强制）**：构建必定产生中间副产物（如 `.build/`、`build/`、临时产物与缓存目录），**必须使用专用清理脚本及时清理副产物**，严格防止本地磁盘占用飙高。
- **擅于使用脚本**：对重复性的构建、验证、检查、清理与诊断任务，优先沉淀并调用自动化脚本，确保流程可复现、可审计、无残留。
