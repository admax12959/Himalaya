# Changelog / 发布日志

All notable changes to Himalaya are documented in this file.

## [v0.12.0] - 2026-12-07

### 新增 / Added
- **多代理配置档（Proxy Profiles）**：支持最多保存 8 个独立命名代理配置档（持久化于 `proxy-profiles.json`，严格保留全局 Antigravity 启动覆盖项，不污染 `config.json` v2 Schema）；在「代理配置弹窗」支持切换/另存为/更新/删除，并在代理页顶栏与状态栏 Popover 渐进式提供一键切换。
- **终端无头 CLI 闭环**：在保留 `--cli-status` 完全兼容的基础上，新增 3 个只读无副作用命令——`--cli-env [--shell sh|fish]`（输出与当前配置一致的终端代理环境变量导出/清理语句）、`--cli-doctor [--json]`（运行 5 项公共网络诊断并返回确定性退出码）与 `--cli-usage [--range 24h|7d|14d|30d|all]`（零写入输出用量汇总与 Top 5 模型 JSON）。
- **菜单栏效率增强**：状态栏 Popover 支持多配置档快捷切换、一键复制终端代理环境变量（含 1.4s 确认反馈）以及 Antigravity App + `agy` CLI 双目标状态展示与经 Pre-Launch Gate 保护的直启/取消操作。
- **主动式原生系统通知与日预算提醒**：引入经 BFS 形式化验证的 `SentinelNotificationPolicyMachine`（仅边沿跃迁触发、15 分钟分因冷却、唤醒宽限与冷启动静默、前台代理页免打扰及恢复一次通知）与 `UsageBudgetAlertMachine`（自然日维度每日最多提醒一次）；`LiveNativeNotificationService` 内置 `.app` Bundle 运行期门禁，设置页支持悲观权限开关、授权失败回滚引导与点击通知跳转对应模块，完整覆盖五语本地化。

### 修复与优化 / Fixed & Improved
- **P3 工程瘦身与架构健康（Phase 1 净减 2,203 LOC）**：清理 `GlobeProjection` 遗留的 3D 正交投影死代码；沉淀跨模块共享原语 `HimalayaFlowLayout` 与 `HimalayaInteractiveButton`；拆解并去重 `ProxySentinelViewModel`（`+Sweep`/`+RouteTrace`/`+LeakAudit`）、`GitHubReleaseUpdater`（`+ReleaseParsing`/`+IntegrityAndSigning`/`+AtomicSwap`）、`RouteMapView`、`ProxyRoutePathView`、`LaunchArgumentsSheet`、`ProxyAIServicesCardView` 与 `ProxyLeakSentinelCardView`。

## [v0.11.1] - 2026-12-07

### 新增 / Added
- **应用内发布日志（Release Notes）**：在「设置 → 应用更新」点击发布日志按钮即可在应用内查看版本历史与更新亮点，支持跟随更新网络策略拉取、150ms 防闪动加载门禁、取消/重试与离线降级回退；GitHub Release 构建流程同步自动注入本文件对应版本变更说明。
- **用量自定义时间段原生月历**：用量页「自定义时间段」弹窗接入 macOS 原生图形化月历（`DatePicker(.graphical)`），与开始/结束日期输入框双向联动，两点即可完成区间选择。

### 修复与优化 / Fixed & Improved
- **修复升级或重启后 Antigravity 运行状态丢失**：持久化 Himalaya 托管进程会话记录（`managed-sessions.json`，含内核进程启动时间防 PID 复用）并在启动时安全接管存活实例，同时支持从旧版本首次升级的只读代理参数校验兜底与外部退出监听；绝不误接管用户手动直连打开的原版实例。
- **根治弹窗切换闪烁**：将 `HimalayaSheetChrome` 锁定为确定性固定尺寸并支持顶部固定子栏，同时将 `HimalayaSegmentedControl` 滑块动画局部隔离，彻底消除「代理连接配置」「分流与启动」「探测目标管理」切换时的整窗跳动与输入框残影。
- **规范「分流与启动」视觉与控件**：改用标准 `HimalayaSegmentedControl`，移除顶部与卡片内的径向渐变脏底色及半透明黑灰填充，统一为高对比洁净卡片表面。
- **修复左上角侧边栏按钮偶发幽灵蓝色焦点框**：将 `HimalayaFocusOrigin` 由黑名单改为严格白名单（仅真实键盘导航 `.keyDown`/`.keyUp` 或 VoiceOver 触发焦点环），消除窗口切回、关闭弹窗或视图卸载归还首响应者时的误显蓝框。
- **优化用量详情子代理标签过多溢出**：会话详情「上下文增长」标签栏收敛为「全部 + 主会话 + Top 4 高消耗子代理 + 选中项动态提权 + 原生 `更多 +N` 菜单」。

## [v0.11.0] - 2026-12-06

### 新增 / Added
- **用量 Atelier 全新界面**：重新设计用量总览、24H/7D/14D/30D/全部与自定义区间筛选、成本拆解与高消耗会话详情页。

### 修复与优化 / Fixed & Improved
- **100× 用量统计性能优化**：引入 SoA 紧凑索引与前缀和缓存架构，并实现无损精简 54.5% 代码量。
- **双架构 DisplayLink 安全与 CI 稳定性**：消除 `x86_64` `@Sendable ForEach` 执行器断言风险，并优化 3-vCPU CI 测试并发分片。
