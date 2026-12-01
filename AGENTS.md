# Himalaya Engineering & Design Principles (`AGENTS.md`)

## 0. Collaboration & Model Routing Rules
- **中文回复（强制）**：所有面向用户的回复、说明、分析与总结**必须使用中文**。
- **双模型对抗性审计（强制）**：涉及设计评审、代码审查、安全与回归审计等场景，**必须基于 `Carbon` 与 `Argon` 双模型进行对抗性审计**，交叉验证并暴露潜在盲点。
- **低价值任务模型路由**：对于检索代码、查找文件、查看日志等低价值/机械性工作，**使用 `Hydrogen`** 执行。
- **编码任务模型路由**：编写或修改代码时，**尽量使用 `Neon High` 或 `Neon xHigh`**。
- **三次失败强制 Step Back（强制）**：当同一个问题连续尝试修复 **3 次**仍未彻底解决时，**必须停止继续打补丁并执行 Step Back**——跳出局部修改，重新审视根因、前置假设、架构设计与状态模型，得出新方案后再实施。
- **极高品味与工程审美标准**：在架构设计、代码洁净度、视觉排版与交互手感上均按极高品味把关；拒绝凑合方案、胶水补丁与粗糙 UI，追求克制、精准、优雅与细节一致。

## 1. Product & Architecture Laws
- **Open-Source First（开源优先调研，强制）**: 在进行任何设计或功能实现之前，**必须先检索成熟开源项目**，调研是否已存在相关功能或工程处理方案；优先评估直接复用、借鉴架构与处理方案、或在遵循开源许可证（必要时更新 `THIRD_PARTY_NOTICES.md`）的前提下直接移植/复用代码实现，拒绝闭门造车与重复造轮子。
- **Module-Agnostic Shell**: `AppShellView` and the top title bar MUST NEVER hardcode any business feature (such as Proxy or Antigravity). New workspace modules attach purely through `WorkspaceModule`.
- **Single Source of Truth**: `ProxyHubViewModel` owns the global `ProxyConfig` and `SingBoxProfileConfig`. Downstream modules (e.g. `Antigravity`) consume shared proxy state without duplicating proxy input fields.
- **Explicit State Machines Only（禁止隐式状态机）**: **严禁使用隐式状态机**（如多个松散布尔标志 `isLoading` / `isReady` / `hasError` 隐式拼凑状态与转移）。所有状态驱动逻辑**必须使用显式状态机**（强类型 `enum` 状态 + 显式转移函数）；所有安全关键流程（`LaunchGateMachine`, `RuntimeBuildMachine`, `OriginalAppGuardMachine`, `ManagedSingBoxMachine`）必须为纯显式有限状态机，经穷举 BFS 模型检查（`HimalayaFormalTests`）验证并在 `specs/HimalayaMachines.tla` 中完整建模。
- **Compile-Time Formal Verification & Full-Spectrum Testing**: 尽可能构建完备的验证体系——**形式化验证**（优先通过类型系统、不可达状态建模、静态约束与构建期检查，确保形式化错误在**编译时即报错阻断**）、**属性测试（Property-Based Testing）**、**单元测试（Unit Tests）**与 **E2E 测试**。

## 2. Visual & Interaction Restraint
- **Minimalist Clarity**: No subtitles, explanatory paragraphs, redundant secondary captions, or nested box-in-box cards on primary views. Use hover-triggered progressive disclosure (`FeatureDemoTrigger`) for complex mechanisms.
- **Unified `34pt` Control Height & Visual/Hit-Target Separation**:
  - `HimalayaControlHeight.standard = 34`, `.hero = 40`, `.badge = 24`, `.rowMin = 48`, `HimalayaHitTarget.minimum = 44`.
  - NEVER place `.frame(minHeight: 44)` before `.background(...)` or `.overlay(...)`.
  - Mandatory modifier order on all interactive controls:
    1. `.frame(height: HimalayaControlHeight.standard)` (or `.hero`)
    2. `.background(..., in: shape)`
    3. `.overlay(shape.strokeBorder(...))`
    4. `.frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())`
    5. `.focusEffectDisabled()`
- **Tactile Feedback & Anti-Flicker**:
  - Use `HimalayaPressButtonStyle` (transform + opacity only, `0.10s easeOut`, no `.brightness()`).
  - Delay loading `ProgressView` spinners by `150ms` so `<150ms` actions never flicker.
  - Show a `1.2s` green `✓` in-place confirmation for zero-delta actions (scan, import, validate, rebuild, probe).
  - Use `Text(verbatim:)` + `.monospacedDigit()` for port numbers and latencies.
- **Unified Overlay Scrolling (Zero Raw `ScrollView`)**:
  - macOS switches `NSScrollView` to `.legacy` (rendering an opaque 15pt scrollbar gutter) whenever an external mouse is connected or "Show scroll bars: Always" is enabled.
  - All scrollable containers in `Sources/HimalayaApp/**` MUST use `HimalayaScrollView` (and apply `.himalayaOverlayScrollers()` to native scroll-backed controls such as `TextEditor`); raw `ScrollView` is forbidden in app views.
  - Guarded by both `DesignSystemContractTests` and `--gui-smoke` anti-regression checks.
- **Persistent Collapsed Icon Rail（禁止 0pt 隐藏侧边栏）**:
  - 侧边栏收起态严禁将左栏设为 `0pt`、`.opacity(0)`、`.allowsHitTesting(false)` 或隐藏全高竖直分割线。
  - 收起态必须保留宽度不小于红绿灯安全区（`AppShellMetrics.collapsedRailWidth >= AppShellMetrics.trafficLightClearance`）的紧凑 Icon Rail 与 1px 100% 不透明 `shellDivider`，所有工作区模块图标（含底部设置）及状态圆点必须保持可见、可点击、带 tooltip，且展开/收起切换时图标水平中心严格锁定无跳动。
  - 受 `DesignSystemContractTests` 静态契约与 `--gui-smoke` 真窗口运行时门禁双重阻断保护。

## 3. Hard Host Safety Red Lines
- **NEVER** kill, modify, re-sign, or launch the host machine's installed `/Applications/Antigravity.app`, `~/Applications/Antigravity.app`, or any existing user proxy service (e.g., `sb-1`).
- All runtime copy/re-sign tests MUST run inside isolated temporary directories and NEVER launch the real Antigravity binary.
- All traffic interception / UDP blocking / gate launcher E2E tests MUST exclusively target our self-built `MockTarget.app` (`himalaya_test_target`).
- Unit/contract tests MUST NEVER invoke `launchctl` against the host user's `~/Library/LaunchAgents`.
- Zero swallowed exceptions, zero compiler warnings (`-warnings-as-errors`, `-Wall -Wextra -Werror`), Swift 6 strict concurrency everywhere.

## 4. Script-First Build & Artifact Hygiene
- **脚本化构建（强制）**：所有构建、打包与验证流程**必须通过 `scripts/` 下的脚本执行**，禁止依赖零散手工命令。
- **脚本化清理副产物（强制）**：构建必定产生中间副产物（如 `.build/`、`build/`、临时产物与缓存目录），**必须使用专用清理脚本及时清理副产物**，严格防止本地磁盘占用飙高。
- **擅于使用脚本**：对重复性的构建、验证、检查、清理与诊断任务，优先沉淀并调用自动化脚本，确保流程可复现、可审计、无残留。
