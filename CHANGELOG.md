# Changelog / 发布日志

All notable changes to Himalaya are documented in this file.

## [v0.12.0] - 2026-12-07

### 新增 / Added
- **云算力（Colab Pipeline，快捷键 `⌘5`）**：全新原生 Swift 6 云端 GPU 算力工作台，提供「一句话，一台机器」交互式机位编排卡、多 Google 账号槽位隔离、Hugging Face 模型检索与双阶段显存预估、OpenAI 兼容本地隧道（`llama-server`）、Google Drive 交互式授权挂载与安全验证、公网 Cloudflare 临时/固定隧道及 4 栏配置与凭证中心。
- **开源编程 Agent 一键接入与关机自动清理**：支持在云端 LLM 就绪后自动或手动一键导入 **Pi**、**OpenCode**、**Codex CLI**（适配 `CONFIG_PROFILE_V2` 独立配置与 profile）及 **Claude Code**（`ANTHROPIC_BASE_URL` 原生 `/v1/messages` + 原子快照回滚），并在关机、断连、应用重启恢复及退出（`⌘Q`）时自动无痕清理临时 provider 配置，不触碰用户原有默认模型与凭据。
- **启动更新提示弹窗（Next-Launch Update Prompt）**：应用启动时自动提示可用新版本，支持防误触跳过（Coyote-armed skip）、自动清理过期跳过版本及防死锁保障（#36）。
- **用量自定义区间定制月历**：重构用量自定义日期区间弹窗为全宽双端范围选择日历（#34）。

### 修复与优化 / Fixed & Improved
- **Colab 隧道与推理稳定性加固**：适配 `google-colab-cli 0.8.0` WebSocket `suppress_origin` 握手机制、自动注入 `certifi` 根证书、增加 2 秒隧道存活巡检与指数退避重连、显存自适应上下文与 FlashAttention/KV 量化、T4 首次推理 PTX JIT 预热，以及关机远程余额核验确保零僵尸计费实例。
- **TUN / 透明网关分流检测修复**：准确区分共享海外出口与双路径泄漏，减少误报（#33）。
- **用量筛选栏去重**：移除已由行内筛选栏展示的冗余诊断范围芯片（#35）。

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
