# Changelog / 发布日志

All notable changes to Himalaya are documented in this file.

## [v0.19.4] - 2026-12-17

### 修复与优化 / Fixed & Improved
- **云算力 Sniper 连续 503 阶梯退避、防封熔断与限流计数保护（Anti-Abuse 503 Backoff & Circuit Breaker）**：
  - 为 `ComputeSniperMachine` 引入连续 `capacityMiss503` 阶梯退避（前 5 次保持基础节奏；6–12 次底线 `90s`；13–20 次 `180s`；21 次及以上 `300s`，均带 ±25% 抖动；切换节奏档位不击穿当前退避底线），并在连续 `30` 次 503 后自动安全熔断（`SniperHardBlockReason.capacity503CircuitBroken`，附五语提示引导前往 Colab Web UI 核查或静置冷却），尊重 Colab 约 15 分钟的高阶卡冷却窗口并防止高频 503 循环触发反滥用风控。
  - 修复每次 `capacityMiss503` 清零 `429/412` 联合限流计数的问题（503 仅清零代理错误计数），防止穿插 503 绕过 4 次联合熔断保护；同步更新 `specs/HimalayaMachines.tla` 与形式化 BFS / 属性测试证明。
- **多槽同 IP 全局 Sniper 错峰节流（Cross-Slot Same-IP Sniper Pacing）**：
  - 在 `ComputeViewModel` 中串行化多槽位的自动 Sniper 探测（同一时刻至多一个槽位发起 `/tun/m/assign`），并在不同槽位之间强制保持至少 `15s` 静默间隔（不影响单槽计时与手动「立即尝试」，且具备时钟回拨防死锁保护）。
- **消除 4 层分配错误折叠黑盒与反滥用 403 识别（Allocation Diagnostics & Anti-Abuse 403 Detection）**：
  - 在 `colabAssignWorker` 与 `ColabSlotCoordinator.mapCLIError` 中补齐 `INELIGIBLE_RUNTIME_SPEC`、`PERMISSION_DENIED` 与 `suspected abusive / blocked from accessing Colab` 标记识别，统一精确归类为 `.denylisted403` 立即硬熔断。
  - `colabAssignWorker` 每次请求透传精确耗时 `elapsed_ms` 与 HTML 去标签、密钥脱敏后的 `body_excerpt`；`ColabCLIRunner` 在日志中完整记录原始 `status`、`elapsedMs`、`readTimeout`、`proxyErr`、`errorType`、`bodyCodes` 与摘要，并将 65s Worker IPC 超时独立日志化并映射为 `.gatewayTimeout502_504`；`ComputeViewModel` 对非 `ComputeBackendError` 异常改为 fail-closed（`.preflightRejected`）不再静默伪装为可重试 `capacity503`。

## [v0.19.3] - 2026-12-16

### 新增 / Added
- **云算力多平台 Webhook 推送通知（Multi-Platform Compute Webhook Push: Lark / Discord / WeCom / DingTalk）**：
  - 将云算力 Webhook 推送扩展支持 **飞书 / Lark**、**Discord**（彩色 Embed + `?thread_id=` 子区 + HTTP 204 解析）、**企业微信**（Markdown 卡片）与 **钉钉**（Markdown 卡片 + 可选毫秒时间戳 HMAC-SHA256 URL 加签）；四平台均执行官方 HTTPS 白名单校验（防 SSRF），保存 URL 时自动识别并切换平台，保留原有 `0600` 本地凭据存储并零迁移兼容旧版飞书配置。
  - 新增可独立勾选的事件触发开关：**抢到通知**（Sniper 抢到 / 手动分配 / 服务就绪带访问地址）、**回收通知**（远端 404 回收、隧道重连耗尽、闲置/余额/最大时长保护自动停机，排除手动停止）与 **出现问题通知**（GPU 已分配但启动/挂载失败、模型热切换失败、通道不可用、手动启动失败与 Sniper 异常终止，自动过滤 Sniper 常规 503/429 排队重试防刷屏）；同步扩展 MCP `colab_lark_webhook` 与 `colab_get_status` 字段及五语本地化。

### 修复与优化 / Fixed & Improved
- **Coding Agent 自动压缩稳定性加固（Auto-Compaction Hardening for Pi / OpenCode / Codex / Claude Code）**：
  - 将默认 `recommendedMaxTokens` 上限由 `8,192` 提升为按上下文窗口动态扩展（最高 `32,768`），避免长上下文会话自动压缩摘要在 `8K` 处截断导致 `stopReason: "length"` 失败。
  - 为 Pi（`~/.pi/agent/models.json`）注入 `llama-server` 兼容声明 `compat`（禁用 `store`/`developer` 角色/`reasoning_effort` 并指定 `max_tokens`）；为 Codex（`~/.codex/config.toml`）写入 `stream_idle_timeout_ms = 300000`、`model_context_window` 与留有 20–25% 安全裕度的 `model_auto_compact_token_limit`；为 Claude Code（`~/.claude/settings.json`）补齐 `ANTHROPIC_SMALL_FAST_MODEL` 与 Haiku/Sonnet/Opus 默认映射并确保清理时无损还原。
- **不完整分片 GGUF 校验、`dspark` 辅助文件过滤与错误根因保留（Incomplete Split-GGUF Guard & Root-Cause Error Summary）**：
  - 在 Hugging Face 目录解析与远端 `_pick_gguf_files` / GGUF Header 读取阶段拦截残缺分片（如 `00001-of-00004` 缺少后续分片）与 DeepSeek-V4.1 `dspark` 辅助权重，在下载或停掉现有服务前直接 fail-fast 报 `incomplete_gguf_shards`（不触发无意义的 `llama.cpp` 强制重拉）。
  - 优化 `_extract_workload_error_summary` 优先级，避免通用包装行挤占 500 字符日志尾预算导致真实错误根因被截断。

## [v0.19.2] - 2026-12-15

### 修复与优化 / Fixed & Improved
- **Google Drive 授权状态一致性与收尾加固（Drive Consent Lifecycle Follow-Up Hardening）**：
  - 修复验证失败（`.linkExpired`）、挂载完成（`.mounted`）、跳过（`.skipped`）、超时（`.timedOut`）与取消路径未清理过期 `activeDriveChallenge` 导致旧 OAuth 链接残留并经由 MCP `colab_get_status` / `colab_drive_consent` 泄露的问题；同步在 Drive 授权退出时自动清理已投递的 macOS 系统通知。
  - 修复超时后点击「跳过 Drive 直接连接 / 部署」（`skipDriveAndRetryBootstrap`）时 `ColabDriveConsentMachine` 仍停留在 `.timedOut` 与 `specs/HimalayaMachines.tla`（`ColabSkipDriveAfterTimeout`）不一致的问题，支持 `.timedOut -> .skipped` 干净收敛并通过 `BFS 3` / `BFS 5` 形式化验证。
  - 修复静默免弹窗自动验证（`completedImmediately` / `.verifyingMount`）与等待链接阶段在菜单栏、多机位标签和阶段进度条误报琥珀色「等待 Drive 授权」的问题，仅在 `.awaitingUserConsent` 与 `.linkExpired` 展示待授权告警，验证阶段准确展示「正在验证挂载…」。
  - 将 `.renewAuthLink` 的远端取消统一链式挂载至 `slot.pendingDriveCancelTask`，消除续链取消中途叠加超时/重试时的并发取消竞态；补齐 `ComputeDriveConsentInlineBar` 对 `[code: ...]` 错误后缀的拆分展示，并在旧版 `.llm` 历史迁移时同步清理 `saveBeforeShutdown`。

## [v0.19.1] - 2026-12-15

### 修复与优化 / Fixed & Improved
- **Google Drive 配方默认策略、存量迁移与诚实文案（Recipe-Aware Drive Default & Migration）**：
  - 将 `LLM` 配方默认 `mountDrive` 改为 `false`（`ComfyUI` 与 `Notebook` 保持 `true`），并在 `ComputePersistedState` 引入一次性版本迁移（`driveDefaultMigrationVersion = 1`），自动将旧版 `history.json` 中因全局默认值误设为 `true` 的 LLM 槽位迁移为 `false`（不覆盖迁移后用户的显式手动开启）。
  - 按配方区分 Google Drive 气泡与授权提示文案，明确说明 LLM 推理服务不读写云盘、可直接跳过；修复倒计时文案（由误导性的「后自动取消」改为「后授权超时（显卡保持计费）」）与超时恢复卡片标题/状态条（区分「Drive 授权超时」与「部署失败」）。
- **保活恢复与 Drive 授权生命周期全链路加固（Drive Consent Lifecycle, `afterBootstrap` Preservation & Anti-Race Hardening）**：
  - **`afterBootstrap` 保留（FSM + TLA+ + BFS）**：`ColabPipelineMachine.State.workloadFailed` 新增 `afterBootstrap` 标记，后置 Drive 挂载超时后点击「重试挂载 Drive」保持 `afterBootstrap: true`、点击「跳过 Drive 直接连接」直连 `.exposing` 通道，不再误杀重启已加载好的 `llama-server`（同步更新 `specs/HimalayaMachines.tla` 与 `ColabFormalTests` 穷举 BFS 证明）。
  - **验证期暂停倒计时与免弹窗自动完成**：`ColabDriveConsentMachine` 在 `.verifyingMount` 阶段暂停 120s 倒计时与超时中断，防止临近截止时腰斩 `/proc/mounts` 验证；`ColabCLIRunner` 的 `.completedImmediately` 分支不再伪造残缺 OAuth URL（返回 `authorizationURL = nil, completedImmediately = true`），免弹窗挂载直接进入静默验证并推进管线。
  - **消除「获取新链接」异步竞态**：`ComputeViewModel` 将 `.renewAuthLink` 的远端取消与新链接请求严格串行化（先 `await cancelPendingDriveMount` 再 `requestDriveMount`），彻底杜绝 fire-and-forget 取消任务反杀新请求导致打回 `.linkExpired`。
  - **后台提醒、菜单栏可见性、错误透出与日志可观测性**：收到需要浏览器交互的 Drive OAuth 链接时触发系统通知与后台 Dock 提醒；菜单栏 `StatusBarPopoverView` 与多机位标签将 `.mountingDrive`（琥珀色「等待 Drive 授权」）及 Drive 超时从泛化的「启动中… / 部署失败」独立显式透出；`ComputeDriveConsentInlineBar` 展示真实 `lastErrorDetails` 诊断详情；`applyDriveConsentEffects` 全链路写入 `logCompute` 日志。

## [v0.19.0] - 2026-12-14

### 新增 / Added
- **本机 MCP 服务与 Colab 全量操作适配（Local MCP Server & Full Colab Tool Pilot）**：
  - 零第三方依赖实现标准 MCP JSON-RPC 2.0 协议核心（`2025-03-26` / `2024-11-05`）与模块无关工具注册中心（`MCPServerRouter`），为后续接入全模块预留扩展架构。
  - 采用本机安全双进程桥接：`Himalaya.app` 默认关闭（Opt-in），在 **设置 → MCP 服务接入** 开启后监听 `~/Library/Application Support/Himalaya/mcp.sock`（`0600` 权限 + `getpeereid` 同 UID 校验，退出自动清理）；新增 `Himalaya --mcp` 标准 `stdio` 桥接入口与一键「复制 MCP 配置」按钮，支持 Antigravity、Claude Code、Codex、Cursor 等客户端无缝接入。
  - 首批完整试点 **22 项高内聚 Colab MCP 工具**（覆盖多槽位编排、配置草稿、运行启停、Sniper 抢卡控制、原地模型热切换、SSH/Cloudflare 通道与 Watchdog、Drive 授权、跨机穿梭、外部会话接管、账号列表/切换/OAuth、Coding Agent 绑定、诊断包导出与 Lark Webhook 状态/测试），严格复用 `ComputeViewModel` 单一事实来源与 FSM；停止计费 GPU 与外部会话强制要求 `confirm: true`，禁止 MCP 删除账号或读取任何明文密钥。
- **飞书 / Lark 抢卡 Webhook 实时推送（Feishu / Lark GPU Acquisition Webhook Notifications）**：
  - 在 **云算力 → 配置中心 → 密钥与令牌** 新增「飞书 / Lark 抢卡推送通知」面板，支持官方飞书（`open.feishu.cn`）与 Lark 国际版（`open.larksuite.com`）HTTPS 白名单校验、可选 HMAC-SHA256 签名校验、`0600` 凭据隔离与日志脱敏，以及一键「发送测试卡片」。
  - 在 Sniper 抢到 GPU（及可选手动启动）完成租约落盘后第一时间推送交互式卡片（含 GPU 型号、实测显存、区域、槽位/账号、模型与来源），并可选在服务 `.ready` 通道打通后追加带本机/公网访问地址的就绪卡片；支持按 `(runID, eventKind)` 去重、5xx/429 有界重试、业务错误码（`code != 0`）反假绿识别及「系统/直连 vs 跟随应用代理」网络路径切换。

## [v0.18.2] - 2026-12-12

### 新增 / Added
- **上下文长度扩展至 `512K` 与 `1M`（512K & 1M Context Length Support）**：
  - 上下文长度分段选择器统一扩展为七档（`自动 / 32K / 64K / 128K / 256K / 512K / 1M`），自适应配置中心、热切换弹窗与模型浏览器紧凑侧栏；遥测与模型详情将 `1,048,576` / `1,000,000` 精准展示为 `1M ctx`。
  - 远端 `swapd.py` 针对 `≥ 512K` 超长上下文在 `q8_0` KV 仍超显存预算时自动降级 `["q8_0", "q4_0"]`，并端到端同步 `1,048,576` 至 Pi（`models.json`）与 OpenCode（`opencode.json`）。
- **可选 Cloudflare Named Tunnel Token（Optional Cloudflare Named Tunnel Token）**：
  - 默认保持零配置 Quick Tunnel（`trycloudflare.com`）；当 Colab 共享出口 IP 触发 `api.trycloudflare.com` 限流时，可在「云算力 → 配置 → 密钥」（或 429 报错行一键「配置 Token」）可选填入自有 Cloudflare Zero Trust Tunnel Token（自动剥离粘贴的 `cloudflared service install ...` / `--token ...` 命令前缀），通过 `0600` 存储、环境变量 `TUNNEL_TOKEN` 内存注入与 `ColabHistoryRedactor` 全程脱敏，按 `remotePort` 自动解析 Cloudflare 下发的 Public Hostname 直连自家固定域名，彻底绕过 Quick Tunnel 429 限流。

### 修复与优化 / Fixed & Improved
- **Cloudflare Quick Tunnel 429 快速失败、报错去噪与冷却保护（Quick Tunnel 429 Hardening）**：
  - 扩展远端 `openCloudflareExposure` 429 识别覆盖 `status 429`、`Tunnelstore request failed`、`error code: 1015` 等新版 `cloudflared` 报错，命中 429 后于第 1 次尝试即刻中止，不再触发无意义的 `--protocol http2` 二次撞墙请求。
  - 新增 `extractCloudflareDiagnosticDetail` 在截断前剥离 `[colab]` 升级提示、`HIMALAYA_CF_PROGRESS:` 与 IPython `SystemExit` 噪音，确保日志、错误详情弹窗与 256 字符时间线始终完整保留真实错误原因。
  - 新增 `.cloudflareRateLimited429` 错误分类、五语本地化提示与 30 秒 Quick Tunnel 429 冷却保护（防止高频重试延长封禁；保存 Named Tunnel Token 后立即解除冷却），并在 Named Tunnel 漏配 Public Hostname 或 Token 无效时快速给出可操作提示。

## [v0.18.1] - 2026-12-12

### 新增 / Added
- **五档上下文长度选择器与全链路 256K 实测同步（5-Tier Context Length Selector & 256K End-to-End Truth Sync）**：
  - 在配置中心、运行态原地热切换弹窗（Hot-Swap Popover）、Spotlight 模型探索弹窗（Model Browser Sheet）及 `.workloadFailed` 保卡恢复面板统一新增五档上下文长度分段选择器（`自动 / 32K / 64K / 128K / 256K`），实时联动 KV Cache 显存估算与防溢出快速修复建议。
  - 原地热切换完成后立即消费 `bootstrapWorkload` 返回的最新 `RemoteWorkloadSnapshot`，清零陈旧 `tok/s` 与 `mmproj` 遥测并同步刷新实测上下文窗口，在首次触发 Pi / OpenCode 重绑时即双向精准写入最新 `contextWindow`（SSH 本地通道与 Cloudflare 公网通道全覆盖）；远端 `swapd.py` 自动去重 `-c` / `-ctk` / `-ctv`、按目标上下文动态调整 VRAM/KV 预算（如 96 GB G4 下 256K 直选 `q8_0` KV）、解析 `-c 0 -> model_ctx`、兼容顶层 `/props` `n_ctx` 回退并在租约恢复中无损保留上下文档位。

### 修复与优化 / Fixed & Improved
- **根治 macOS XNU `flock` 与 `google-colab-cli` SQLite `ReadWriteLock` 同路径互锁（P0 `.himalaya.lock` Cross-Process Lock Decoupling & P1 Concurrency Hardening）**：
  - **`.himalaya.lock` 锁文件解耦（P0）**：将 Himalaya 跨进程状态文件锁从 `colab-state.json.lock` 独立解耦至规范化 `realpath(parent)/<state>.himalaya.lock`（Python `_HIMALAYA_FLOCK_TABLE` 同进程可重入 + Swift `O_CLOEXEC` 并发锁），彻底消除 macOS XNU 内核上 `flock(LOCK_EX)` 与 `google-colab-cli` SQLite `BEGIN IMMEDIATE`（POSIX `fcntl` `F_SETLK`）在同文件上的同进程自死锁与 30 秒互锁，同时确保 `ColabSlotCoordinator` 在创建期 TOCTOU、符号链接或损坏 JSON 下严格 Fail-Closed 保卡。
  - **冷启动自愈、令牌冷却与裸 CLI 写隔离（P1）**：修复冷启动瞬态断网进入 `.channelUnavailable` 后后台恢复链路并严守 Carbon P0-1C 双机穿梭防双活不变量（远端 `owner_device_id` 异机归属时自动礼让至 `.handedOff`）；为临期代理 Token 刷新超时增加按账号与代理指纹隔离的失败冷却及单飞合并；为裸 CLI 回退路径（`colab new` / `colab stop` / `colab sessions`）实施临时 `--config` 写隔离与取消孤儿 GPU 回收；修复 SOCKS5 代理下远端 `ReadTimeoutError` 被误判为 `.proxyOffline` 的诊断失真。
- **`trycloudflare` 公网隧道 CF-1..CF-4 稳定性加固（`trycloudflare` Quick Tunnel Hardening）**：
  - **CF-1**：多机位端口重映射场景下，原地热切换严格对准远端 `remoteServingPort` 重启推理服务，保持本机重映射 `localPort` 与远端 `cloudflared` 零断流。
  - **CF-2**：`openCloudflareExposure` 与远端桥接日志兜底严格要求观测到 `Registered tunnel connection` 握手确认后方判定建链成功；当 Attempt 1 QUIC 被阻断时自动终止未注册进程并无缝回退至 `--protocol http2` Attempt 2，同时落盘 `remote_port`。
  - **CF-3 & CF-4**：补齐双通道故障通知、巡检死进程对账与重连 `remote_port` 失配拒绝（杜绝指向错误端口的假活公网链接），并确保在已取消的 Swift `Task` 上下文中执行 `closeCloudflareExposure` 仍能可靠清理远端孤儿 `cloudflared`（穿梭挂起保卡场景除外）。

## [v0.18.0] - 2026-12-12

### 新增 / Added
- **云算力多实例与多账号并发架构（Multi-Slot & Multi-Account Compute Concurrency）**：
  - **按账号双通道 Python Worker 池（`ColabCLIRunner`）**：将全局单例 Worker 升级为按 `accountID` 隔离的 `controlWorkers`（单 RTT `account_sync` / `usage` / `sessions` / `unassign` 快通道）与 `assignWorkers`（`assign` / `reconcile` 串行慢通道），暖 Worker 与 `--account-id` 桥接彻底脱离全局 Keychain 切槽锁，实现跨账号真并行抢卡、同账号抢卡不阻塞查余额/停机，以及 `strictNBHOnly` + 精确会话名防兄弟机位误停。
  - **形式化验证多机位协调器（`ComputeMultiSlotCoordinator` + TLA+ BFS 14 & BFS 7）**：统一收敛 1:1 `endpoint` 互斥、`PendingAllocationReservation` 分配期防跨槽偷卡、本地端口自动递增分配（跳过保留端口 `8080`）、Coding Agent 单主 LLM 节点绑定与非主节点停机保护、按账号维度计费聚合与多卡并发禁用单卡速率校准、防休眠等级最大值聚合及 `.account` Popover 互斥；`MultiSlotCoordinatorSpec` 穷举 BFS 验证 **37,324 个可达状态 / 730,665 条转移、0 违规、0 死锁**，`ComputeStageUXSpec` 穷举 BFS 验证 **432 状态 / 12,096 转移、0 违规**。
  - **槽位化 `ComputeSlotModel`、主动 1h Token 续期与无损升级迁移**：将 5 套独立 FSM、遥测模型、任务包、`(slotID, runID, generation)` 线性化守卫、SSH 429 清理状态与 412 并发诊断下沉至逐机位独立持有；新增按账号去重 `AccountLeaseKeeper` 主动续期 1 小时代理 Token 并支持冷启动并行 DAG 恢复与 `<600ms` 并行安全退出；`ComputePersistedState` 升级为 `activeRunLeases` / `armedSnipersBySlot` 与逐项容错解码，100% 无损迁移旧版单租约至机位 1，退出仅关闭全部本地隧道并保留远端 VM 与主节点归属。
  - **100× 零卡顿多机位 UI、CJK 避头尾排版与桌面快捷键流**：新增零位移（`0pt` Hover）顶部机位切换条（支持 `ScrollViewReader` 窄窗自动滚动、`⌘T` 新建 / `⌘W` 仅关闲置 / `⌃Tab` & `⌘⇧[]` 切机位）、账号负载感知自动选号与待命忙号轻提示、HTTP 412 单一主按钮一键切号重试、诚实多账号聚合余额胶囊（剔除过期陈旧余额）、配置中心独立账号健康态与一键内联设默认账号、`SentenceFlowLayout` CJK 避头尾禁则（零行首孤立标点）、外部实例非阻塞「作为新机位接管」以及菜单栏精准停机计数与 `+N` 溢出汇总。

### 变更与移除 / Changed & Removed
- **彻底移除 Cloudflare Named Tunnel，统一改为纯 Quick Tunnel（Quick Tunnel Only）**：
  - 全链路清理 `CF_TUNNEL_TOKEN`、`cfToken`、`cloudflareTunnelToken` 与 `isNamed` 命名隧道分支、配置项及预检项，统一使用每机位零配置独立 Quick Tunnel（`*.trycloudflare.com`，保留 QUIC → HTTP/2 自动回退、429 限流保护与取消远端清理），彻底消除多机位隧道令牌冲突；保留旧版 `secrets.json` 与远端 `cloudflare.json` 无损兼容解码并在下次写入时自动清理旧字段。

### 修复与优化 / Fixed & Improved
- **底层进程引擎、跨进程并发锁与渲染性能 100× 升维**：
  - `StreamingProcessSession` 升级为 Darwin 原生 `DispatchSource`（`EVFILT_PROC` + `EVFILT_READ` + 独立 timer 队列）零阻塞线程 I/O 引擎，15 并发持久子进程 0 FD 泄漏；以事件驱动零子进程隧道探活取代每小时 5,400 次 `/usr/bin/ssh -O check`；Swift 与全部 Python 桥接统一经 `colab-state.json.lock` `flock(LOCK_EX)` 做键级原子合并（40 并发写者 0 丢键）；SwiftUI 拆分 4 槽细粒度去重 UX 观测属性与事件驱动不可变缓存投影，根治 120Hz 拖拽重绘风暴与菜单栏 3Hz 全弹窗重绘，实现 `ComputeModelBrowserSheet` 真 `LazyVStack` 虚拟化与暗色 Alpenglow 高对比度（`8.85:1`）。
- **多轮独立 Carbon 双边对抗性审计（0 P0 / 0 P1 / 0 P2）与双架构全量门禁**：
  - 经开发期 5 阶段审计与发布前独立双边 Carbon 红队循环（UX/性能 + 稳定性/并发 + 5 张 2x Retina 实机视觉 QA），全面清零 `startAndWaitReady` 超时死锁、Unknown VRAM 弹窗覆写抢卡动作、晚归分配取消幽灵卡、40GB 拒收窗口劫持、代理池粘性重置、非默认账号假绿、关窗快捷键拦截及 3-vCPU CI 定时抖动等全部 P0/P1/P2 隐患。
  - 全量 **778 项** 形式化/属性/契约/E2E 测试、Swift 6 `-warnings-as-errors` 零警告编译、Universal（`arm64 + x86_64`）TN2206 签名及 **151,390** 项 DisplayLink 形式化安全门禁（0 违规）100% 通过。

## [v0.17.1] - 2026-12-11

### 新增 / Added
- **统一 Spotlight 级模型探索弹窗（Unified Spotlight-Style Model Browser Sheet）**：
  - 新增基于 `HimalayaSheetChrome` 的 `ComputeModelBrowserSheet`，接入 Hugging Face `/api/models` 分类、趋势与排序发现 API，支持按代理/密钥代际隔离的缓存指纹、部分 `429` 限流防脏缓存与引用计数取消传播，并补齐 5 语言 L10n。
- **SSH HTTP 429 远端僵尸 `sshd` 安全清理自愈与余额保护开关（SSH 429 Zombie `sshd` Reaper & Balance Floor Toggle）**：
  - 新增基于远端 `owner.lock` 与 `starttime` 校验的僵尸 `sshd` 安全回收自愈（支持 `.handedOff` 优雅让渡零误杀），在通道遭遇 HTTP 429 时自动恢复；同步清晰化余额保护底线 UI/L10n 并新增「关闭」开关。

### 修复与优化 / Fixed & Improved
- **GGUF/`IQ*` 显存双端对齐、`llama.cpp` 自适应刷新、脱敏错误透传与日志隔离（GGUF/`IQ*` Alignment, `llama.cpp` Auto-Refresh, Redacted Error Propagation & Log Isolation）**：
  - Swift/Python 双端统一过滤 `DFlash2`、`refusal-direction`、`*-vocab.gguf` 等辅助文件并增加相对体积护栏，对齐 `IQ*` 多档候选与 `mmproj` 显存估算，严禁显式量化静默升降级；新增 `llama.cpp` 新架构单次自适应刷新（`b13190`）、远端错误详情全链路脱敏透传与 `0o600` 落盘，以及 `AppLogCenter` 测试环境（含 symlink 解析）防污染宿主日志。
  - 集成 POSIX `SIGPIPE` 唤醒管道、Socket 与应用启动防崩加固；通过双边 Carbon 对抗性审计（0 P0 / 0 P1 / 0 P2），全量 725 项测试与 `arm64 + x86_64` DisplayLink 形式化安全门禁 100% 通过。

## [v0.17.0] - 2026-12-11

### 新增 / Added
- **模式 A 双机同登 Google 账号跨机主控穿梭（Mode A Cross-Device Primary Shuttle）**：
  - 将 `ColabPipelineMachine` 扩展为 18 态 FSM（新增 `.parkedForShuttle` 与 `.handedOff`），在远端以 `owner.lock`（`fcntl.flock`）+ 单调 `lease_epoch` CAS + 五合一远端真值实现跨机主控权仲裁，引入防克隆 `device_id` 并保留本地 `kernel_id` 零泄漏。
  - Guard 严格执行正面授权 Fail-Closed，确保休眠、切网与冷启动期间零偷抢、零误释放；提供穿梭挂起纯保活与离线宽限 UI 交互及五语 L10n，同时支持 `v0.16.0` 老实机无损升级兼容（含 `cloudflared.log` 兜底与旧版 Watchdog 宽限兼容）。
- **`llama.cpp` 推理引擎与控制面 P0 升级（`llama.cpp` Inference & Control-Plane P0 Upgrades）**：
  - 默认启用 `-ngl 999` 满载 GPU 层、`mmproj` 自动识别与 T4 `f16` 优先；在 VM 端以纯 Python 标准库实现 GGUF v2/v3 二进制头 Range 解析（支持 Qwen3.5 混合线性注意力与 MTP）。
  - 升级拉取与启动链路：`git ls-remote` 优先检测、并行安装下载、`hf_xet` 快速路径自动回退 4 路续传、动态 KV `f16 -> q8_0` / MTP OOM 回退、双重防静默 CPU 校验、预热 `/props` `n_ctx` 与实测 `tok/s`，以及拦截 25 项保留 Flag 的安全 `Extra llama-server args`。
  - 补齐 GCP 43 Region 解析、更新费率表与单卡实测校准，并将 `testedCLIVersion` 推进至 `0.8.1`（兼容 `0.8.0`）。

### 修复与优化 / Fixed & Improved
- **根治 Dual-FSM 隧道重连卡死与健康 SSH 误杀，通过 Carbon 审计与 709 项全量门禁**：
  - 根除 Cloudflare 活跃期间重连导致 Dual-FSM 永久卡死 `.recoveringTunnel` 的状态机失步问题，以及 `nw_path_satisfied` 路径波动误杀健康 SSH 隧道的问题。
  - 通过 Carbon 多轮强制对抗性审计（0 P0 / 0 P1 / 0 P2），全量 709 项测试（含双机耦合全状态空间 BFS、8 进程真实 `flock` 并发竞争与 200 轮双机交错属性测试）100% 通过。

## [v0.16.0] - 2026-12-10

### 新增 / Added
- **Colab 100× 高可用防误释放底座（Phase 0 · 唯一释放令牌与跨账号重启租约恢复）**：
  - 引入类型级唯一释放凭证 `UserReleaseToken`（绑定目标 `endpoint` 与显式用户动作源），封死一切非用户授权的隐式 `unassign`；新增 `.workloadFailed` 保卡恢复态，挂载超时、模型拉取失败、OOM 或误按 `Esc` 均 100% 保留已计费 GPU 并支持原地重试或跳过云盘部署。
  - 默认执行「零自杀」策略（`maxRunMinutes = 0` 不限时、`idleShutdownMinutes = 0` 不闲置关机），余额地板采用增量基线避免重复扣减且仅告警不杀卡；应用退出与 Sparkle 升级在 `applicationShouldTerminate` 首行同步置位 `markAppTerminating()`，全阶段（含分配竞态落地）零远端 `unassign` / 零关闭 Cloudflare，并通过原子落盘 `ActiveRunLease` 支持跨账号冷启动精准重连，同时硬阻断活跃租约账号误删。
- **断网、休眠唤醒与代理切换全自动隧道自愈（Phase 1）**：
  - 接入防抖 `NWPathMonitor`、系统唤醒（`didWakeNotification`）与代理变更事件总线：5 次快速重连耗尽进入 `.channelUnavailable` 后自动转入 `30s → 60s` 后台持续巡检自愈，网络恢复即刻清零退避、重置常驻 Python worker 池并秒级重建通道。
  - `isLocalTunnelAlive` 升级为 `ControlMaster` `ssh -O check` 端到端探活（1.5s 超时自动回收）；`verifyEndpointAbsentTwice` 实施两次间隔权威 `list_assignments` 确认（超时或空响应严格 `.inconclusive` 保卡）；`proxy_guard.py` 注入跨平台 TCP `SO_KEEPALIVE`、全量封印 `colab_cli` 的 `State.prune_session`（含 `driveMountBridge` 与只读会话快照隔离），并以独立退出码 `4` 区分钥匙串故障与 `Client.assign` 拦截。
- **远端 `swapd.py` 事务化原地热切换守护进程（Phase 2）**：
  - 将模型部署与热切换升级为远端脱离 SSH 会话的 `swapd.py` 单飞守护进程（`fcntl.flock` + 单调 `swap.epoch` + `swap.cancel` + 原子 `workload.json` 状态机）：基于 `(pid, pgid, /proc/<pid>/stat starttime)` 防 PID 复用清理进程组并核验端口与显存释放，新模型启动崩溃或 OOM 时自动按 `prev_spec.json` 回滚旧模型并恢复就绪。
  - 新增 `ColabModelSwapMachine` `.reconciling` 远端真相收敛态（8s 取消超时与传输闪断均自动对齐远端真实运行模型/量化并同步重绑 Coding Agent）；多段断点续传切换至独立 `.part.<idx>` 分片与磁盘清理联动；Coding Agent 配置写入升级为 Himalaya 独立命名槽位 + 备份 TOCTOU 校验。
- **原生 SOCKS5h Hugging Face 元数据引擎与显存估算统一（Phase 3）**：
  - `SharedProxyHTTPTransport` 升级为纯 `NWConnection` 原生 SOCKS5h + TLS SNI + 同源重定向与 4 MiB 安全上限，彻底消除代理环境下 `URLSession` 元数据拉取静默失败；`HuggingFaceCatalogClient` 接入 `?blobs=true` 单次精确字节获取（超限自动回退 `/tree`）、按代理路由隔离缓存键、移除负缓存与无权重 `304` 锁死、支持 Token `401/403` 匿名回退与密钥变更即时清缓存。
  - 全面支持 GGUF 别名与多模态旁路过滤、AWQ/GPTQ `I32` 打包权重、DeepSeek MLA、滑动窗口注意力（SWA）及多模态嵌套 `text_config` KV 估算；解耦 `kvCacheGB == nil` 杜绝有效权重误报「元数据缺失」，前后端统一采用硬件实测 `usableVRAMGiB` 预算公式，新增非 GGUF 仓库 `.incompatibleFormat` 启动前硬阻断、拉取中 Loading 态与 `CanonicalHFRepoID` 大小写无关规范化。

### 修复与优化 / Fixed & Improved
- **Carbon 对抗性审计边界清零与双架构全量验证**：修复 `swapd.py` 停服后取消且回滚失败残留死进程 PID、同模型跨量化热切换（同 alias）对账误判、多段 `.part.<idx>` 孤儿分片磁盘回收、`driveMountBridge` / `colab sessions` 状态防误删、`ComputeModelSwapTarget` URL 规范化及 `executeStopAndVerify` 无令牌 Fail-Closed 校验等 6 项深水区边界；全量 687 项形式化/属性/契约/E2E 测试与 `arm64 + x86_64` 双架构 DisplayLink 反汇编安全门禁 100% 通过。

## [v0.15.3] - 2026-12-10

### 修复与优化 / Fixed & Improved
- **根治应用升级重启后同账号令牌轮换导致的 `activeAccountNotAdopted` 锁死与接管中断**：
  - `ColabSlotCoordinator` 在 `switch-slot` 命中 `activeAccountNotAdopted` 时自动执行只读 `colab whoami` 邮箱核验：确认当前钥匙串令牌属于同一托管账号时自动归档同步至该账号隔离槽并无缝放行重启接管；异账号或未知外部令牌仍严格 Fail-Closed 保护。
  - 为 `ComputeCheckFailureKind` 新增独立 `.notAdopted`（「未纳管」）状态，不再与钥匙串加锁（`.locked`）混用误报。
  - 在配置中心「账号」页已有账号且命中 `.notAdopted` 时直接展示 **「纳管本机已登录账号」** 一键恢复按钮，并补齐同账号轮换自动对账与异账号 Fail-Closed 回归测试。

## [v0.15.2] - 2026-12-10

### 修复与优化 / Fixed & Improved
- **根治 Google Drive 挂载 `SyntaxError` 报错与异常吞没**：
  - 修复 `ColabPythonBridgeScripts.driveMountBridge` 非原始多行字符串将 FUSE 校验脚本中的 `\n` 提前展开为真实换行导致的远端 `SyntaxError`，恢复云盘授权与挂载验证。
  - 捕获并保留 `driveMountBridge` hook 异常（OAuth 401/代理离线/Keyring 故障不再被误判为 `remote_mount_error`），同时在发起与确认双阶段记录脱敏诊断日志并优雅排空 `stderr`。
- **根治热切换假绿成功（`colab exec` 退出码恒 `0`）与 GGUF 旁路小权重误选**：
  - 为 `bootstrapWorkload` 与 `extendWatchdogDeadline` 补齐 `HIMALAYA_WORKLOAD_READY` 标记及 `HIMALAYA_WORKLOAD_ERR:` / IPython `Traceback`/`SystemExit` 失败拦截，彻底杜绝远端 `llama-server` 崩溃却假绿显示就绪与 502。
  - 在 Swift（`HuggingFaceCatalogClient`）与远端 Python（`_pick_gguf_files`）两端统一过滤 `MTP`、`dflash`、`draft`、`eagle3`、`medusa`、`lora`、`adapter`、`vocab`、`tokenizer`、`projector`、`imatrix.gguf` 等辅助文件并增加 25% 主干体积护栏（零误杀 `RWKV-Eagle-7B` 与 `imatrix/` 量化目录），补齐 `/tree/main?recursive=true` 与非标准量化多分片兜底，并升级 `customModelMetadataCache` v2 自动淘汰毒化与倒挂缓存。
  - 修复 `extendWatchdogDeadline` 心跳文件路径（`/tmp/himalaya-heartbeat`），并为远端 PID 管理补齐 Linux 僵尸进程检测与 `PermissionError` 防护。
- **支持保卡「重新加载当前模型」与热切换弹窗实时 Hugging Face 搜索**：
  - 新增 `allowReloadCurrent` 与热切换弹窗底部 **「重新加载当前模型」** 一键恢复入口，升级重启接管实时 GPU 后可直接原地重载当前模型而无需释放机器；同步修复恢复失败后点击重试被 `.sameAsCurrent` 静默拦截的问题。
  - 为原地热切换弹窗接入 250ms 防抖 Hugging Face GGUF 实时搜索、去重、忙态保护与 `knownGated` 缺失 Token Fail-Closed 拦截；修复 ComfyUI 误带 `library=gguf` 链接、主按钮 `.disabled()` 视觉失真及回车误选旧查询结果问题。
- **Cloudflare 隧道稳定性、故障披露与推理模型识别加固**：
  - Cloudflare Quick Tunnel 增加 `--protocol http2` 自动回退、分段进度保活、429 限流止损与双轮合并日志；在通道栏失败态新增可滚动错误详情弹窗（含 SSH 通道对等披露）。
  - 扩展单引号 Python 字典与 Colab Runtime Proxy Token 日志脱敏规则；`detectsReasoningSupport` 新增 `Qwen4`、`GLM-4.5/4.6/4.7/Z1`、`gpt-oss`、`Magistral`、`MiniMax-M1` 并排除非推理 `Qwen3-Coder`。经全量 Carbon 对抗性审计、262 项测试与 DisplayLink 正式门禁验证通过。

## [v0.15.1] - 2026-12-09

### 修复与优化 / Fixed & Improved
- **根治抢算力「立即申请」按钮点击失效、死按钮与过渡重叠**：
  - 为 `ComputeStageCardView`、`Compute/` 与 `HimalayaDesign/Components/` 全量 17 个视图的装饰性边框/高光/焦点环 `.overlay` 补齐 `.allowsHitTesting(false)`，彻底移除压在 `[停止]`/`[立即申请]` 上方的整卡 `_NSShapeHitTestingView`，并让 `HimalayaToast` 在隐藏/空队列时 Fail-Closed 置 `ignoresMouseEvents = true` 杜绝右下角透明层拦截。
  - 修复 `pipeline == .failed` 且 `sniper == .armed`（每日定时窗口跨天顺延或失败页开启未来窗口）时 `ComputeStageCardView` 误渲染 `activeSniperBody` 与启用态死按钮 `[立即申请]` 的问题，统一优先路由至 `armedSniperBody` 与 `sniperScheduleEditFooter`。
  - 修复抢算力等待期间按 `⌘↩` 误取消抢算力的问题（现直接触发 `triggerSniperNow()`），收紧 `triggerSniperNow()` 非等待态为安全 no-op、补齐手动探测日志与按钮 `isLoading` 即时反馈，以真实本轮抖动/退避总秒数驱动倒计时进度条，并将状态动画收窄至 `stageBody` 消除右下角 `[取消]`/`[立即申请]` 切换重影。
  - 新增 5 组行为回归测试与静态 `.overlay` 反空真契约门禁（覆盖立即抢卡与定时窗口抢卡），经 Carbon Review 与 `arm64 + x86_64` 双架构 DisplayLink 门禁全量验证通过。

## [v0.15.0] - 2026-12-09

### 新增 / Added
- **Colab CLI 全生命周期引导中心（零内置 · 代理加速）**：新增单画布 `ComputeToolchainSheet`（`520×460`）与通用 `NetworkRouteStrip`，面向非研发用户打通 **首次安装 / 升级与切回兼容版 / 原地修复（`--reinstall`） / 分层卸载（L1 仅卸工具保登录、L2 先在应用内悲观执行 `purge-all-slots` 清除本机 Google 登录、L3 共享 `uv` 保护） / 卸载后重装（L1 自动找回原登录、L2 无缝衔接 Google 登录、自动清除失效自定义路径）** 全部闭环。
- **零 TCC 终端通道、凭据严格隔离与真实网络预检**：抽取 `TerminalScriptLauncher`（`0700` 权限、防符号链接穿越、退出自清理 `trap`、支持遵循用户终端偏好并安全回退）；代理加速仅导出白名单 `host:port` 大小写环境变量（零凭据落盘、绝不注入未确认默认端口），并通过 `ProxyAwareHTTPClient` 对 `astral.sh` / `github.com` / `pypi.org` 执行三端点并发真实 HEAD 预检；单次 Python 探针同步校验 17 项私有桥接符号，移除无消费方的本机 `cloudflared` 探测，并新增运行中互斥门禁 `ComputeToolchainMutationGate` 与钥匙串 ACL 琥珀恢复提示。
- **支持「闲置不关闭 / 最长运行不限（永久保留实例）」**：云算力主舞台闲置气泡与配置中心「花费保护」均新增 `0`（「不自动关闭 / 不限」）选项；远端看门狗与本地守卫同步跳过闲置/超时强停，且每次会话开机快照当次 `maxRunMinutes`（运行中修改默认保护不会误杀正在运行的「不限」实例，且续期截止时间优先于累计运行时长）。

### 修复与优化 / Fixed & Improved
- **修复模型选择弹窗「收藏钮」点击无刷新**：为 `ComputeViewModel` 中 `isFavoriteBuiltInModel`、`isFavoriteCustomModel`、`customModelEntry`、`sniperBestHoursSummary` 与 `resolvedArtifactSyncBaseDirectoryDisplayPath` 的 `@ObservationIgnored` 缓存读取补齐 `access(keyPath:)`，恢复 SwiftUI `@Observable` 实时重绘。
- **修复点击侧边栏「云算力」停留在设置页的问题**：为 `AppShellView` 与 `SidebarNavItem` 新增 `onModuleTapped` 回调及按压反馈，无论当前停留在云算力配置中心还是从其他模块切回「云算力」，点击侧边栏均回到云算力主页（同步适配 Antigravity 详情页回主舱）。
- **修复首次默认同值代理（Clash Verge `127.0.0.1:7897`）确认短路死锁**：`ProxyHubViewModel` 在自动查找代理、导入系统代理与端点预设赋值后统一调用 `confirmCurrentConfig()` 并通知下游刷新路由，消除首次安装卡死「尚未设置网络代理」的问题。
- **专用 SSH 密钥隔离与 69 项生命周期/安全回归测试**：隔离云算力 SSH 密钥至专用 `himalaya_colab_ed25519`（`75742fc`），新增覆盖状态机、凭据防泄露 Canary、脚本沙盒实跑、L1/L2/L3 卸载重装、收藏追踪与不限保留的 69 项非空真属性/契约测试（全量 261 项测试与 DisplayLink 反汇编门禁 100% 通过）。

## [v0.14.0] - 2026-12-09

### 新增 / Added
- **定时时间窗 GPU 抢算力（Scheduled GPU Sniper）**：新增 `ComputeSniperMachine`，支持跨午夜与夏令时（DST）安全的时间窗预约抢卡、常驻 Python 分配 worker、幽灵会话自动对账、显存安全降级梯队、防 App Nap / 空闲休眠活动断言及本地分时段胜率统计。
- **双通道常态共存与保卡优先恢复（Preserve-GPU-First）**：彻底解耦本地 SSH 与会话生命周期 Cloudflare 隧道（先可用先就绪，永不因通道失败自动释放已抢到的 GPU）；新增 `.channelUnavailable` 保卡恢复卡、一键复制 4 KiB 脱敏诊断包与完整筛选日志，以及 `Python CLI 链路` 说明入口。
- **保卡原地热切换模型（In-Place Model Hot-Swap）**：引入与管道/隧道正交的 `ColabModelSwapMachine`，在不释放 GPU 且不断开通道的前提下原地切换同配方模型与量化档位；支持实测显存 + KV Cache 预算门禁、分层磁盘清理（保护活跃 `mmap` 进程组与 Drive 符号链接）、保留看门狗截止时间与下载心跳、结构化远端错误码（`HIMALAYA_WORKLOAD_ERR:`），以及切模后自动重绑已导入的 Coding Agent。
- **自定义收藏模型元数据跨重启持久化**：将 `customModelMetadataCache` 纳入容错（lossy）持久化，消除代理冷启动竞态导致的负缓存锁死，支持按仓库并发预取并在启动、代理同步、收藏与弹窗打开时自动补全缺失元数据。

### 修复与优化 / Fixed & Improved
- **Colab 子系统代码减半与热路径提速**：在零功能、零体验减损的前提下将 Colab 生产代码精简 **52.1%**（`42,316 → 20,288` 行）；预编译全量诊断/日志脱敏正则（诊断包提速 **~86×–140×**），复用常驻 worker 处理控制面 RPC，启用 SSH `ControlMaster` 复用与压缩传输加速 60s 产物同步，合并工具链单进程探针 + 2s `stat` 缓存，升级 HF 元数据并发拉取与单遍 UTF-8 JSONC 解析，远端大权重支持 4 段分块校验并行下载，并隔离 `modelSwapProgress` / 1Hz 叶子视图与 Popover 触发器消除 `@Observable` 重绘风暴。
- **形式化不变量证明、15 项反例根治与全历史 Bug 属性测试**：将 `PreflightSpec` 升级为真实全状态空间 BFS 并优化联合 `BFS 5` 提速 **~11×–15.7×**；根治外接 GPU 刷新+取消接管隐身计费、热切换意外取消死锁、分配中取消 fail-open 漏停卡、`lockedShutdownEndpoints` 毒化重启恢复、重启 Cloudflare 违背通道就绪不变量、重启恢复覆盖 GPU 型号、Watchdog 续期锁死、Sniper 429/412 交替绕过熔断与 DST 边界等 15 项真实反例；新增覆盖全部历史 Colab Bug 与 15 项反例的 18 组随机属性测试套件（3,744+ 轮验证）。

## [v0.13.3] - 2026-12-08

### 新增 / Added
- **Colab 生产级内核心跳保活（8 分钟周期）**：在运行态每 8 分钟通过 `proxy_guard.py` 发送极简 `colab exec` 内核心跳，防止 GPU 满载的 SSH 后台任务因内核无活动被 Colab 误判闲置回收；与闲置自动关机看门狗（`/tmp/himalaya-watchdog.heartbeat`）完全正交，且严守 `Client.assign` 防误开 CPU 机红线；同步修复 `ColabSlotCoordinator` 对已回收会话（`appears to be lost (404/401)`）误判 OAuth 过期的问题。
- **零远程依赖的 SSH 增量产物本地同步**：基于远端标准库 `python3` + 48 KiB base64 JSONL 分片流 + SHA-256 校验与原子 `rename(2)`，持续将 ComfyUI / Notebook 产物增量拉回本机（支持活跃写入保护、目录排除、可配置 `1m/3m/5m` 周期与目标目录、手动立即同步、关机前 12s 有界兜底抢救，以及断连/结算页本地产物入口）。

### 修复与优化 / Fixed & Improved
- **重构云算力「配置与凭证」中心**：移除页头「检查全部」按钮、正文顶部「一切就绪」横幅与重复分类标题；检查升级为事件驱动（进入未检/非就绪/超过 300s 过期自动复检，密钥/账号/SSH 变更自动联动）；「费用护栏」实现零检查 UI。
- **重塑「正在自动抢算力」与「最近运行」卡片体验**：取消红/黄双层套娃卡片、主卡暖色渐变底与非计费态「未在计费」噪音；自动抢算力收敛为单卡平铺（GPU 标题、行内 44pt 间隔下拉菜单、accent 进度条、按真实后端错误区分 `503` 缺货与 `412/400` 摘要、底部「停止 / 立即申请」双按钮）；`HimalayaErrorCardView` 仅在存在技术日志详情时显示复制按钮；「最近运行」改用 `ConcentricCard` 与行首状态点包裹，空态及非待机态自动隐藏。
- **消除滚动顶部白色横条与设置页版本行时间戳歧义**：移除 `MainStageChromeBar` 冗余滚动材质/分隔线/阴影，仅保留 `HimalayaPageScaffold` 紧贴滚动区上沿的原生发丝线；设置页版本行常态隐藏孤立时间戳并将其保留于 tooltip 中。

## [v0.13.2] - 2026-12-08

### 修复与优化 / Fixed & Improved
- **根治应用内升级重启卡死（主队列重入死锁 + 模态 Sheet 拒退）**：抽出统一的 `SafeAppTermination` 安全退出原语，在请求 `NSApp.terminate(nil)` 前自底向上卸载所有附着 Sheet、在当前上下文终止活动模态会话（如 `NSSavePanel.runModal()`），再经 `CFRunLoopPerformBlock(defaultMode)` 脱离串行主队列触发退出；同步将 `HimalayaAppDelegate.applicationShouldTerminate(_:)` 升级为非主队列看门狗兜底 + 空闲 Compute `.terminateNow` 快速通道，彻底解决设置页与启动更新弹窗升级时卡在 100% 不重启的问题。
- **重塑启动更新弹窗空间美学与交互细节**：为 `HimalayaSheetChrome` 新增位于正文与底部按钮栏之间的独立全宽 `statusStrip` 进度层，将下载与换包进度条从按钮栏解耦，消除拥挤与文案复读；升级锁定期真实禁用关闭按钮并保持顶部图标与已校验徽章的绿色一致性；修复确认态主按钮透明度误置灰及设置页更新日志按钮竞态入口。
- **补齐升级全链路诊断日志与退出刷盘保障**：在检查更新、下载/校验/暂存、安排原子换包、安全退出与冷启动回读 `last-swap.log` / `last-swap-error.txt` 各关键节点写入结构化 `AppLogCenter` 日志；应用退出前增加有界同步日志刷盘；修复 `ColabSlotCoordinator` 无待处理 OAuth 时误触发 Python/Keychain 回滚探测并将 `flushPendingPersistence()` 前移防止截断丢盘。

## [v0.13.1] - 2026-12-07

### 新增 / Added
- **云算力自动「抢算力」重试机制**：针对云端 GPU 库存紧张场景，支持在待机态预先开启或在分配失败（`503`/库存不足/A100 显存筛选耗尽等未计费状态）后一键启动自动定时重试；支持 `30 秒 / 1 分钟 / 2 分钟 / 5 分钟` 间隔热切换，界面实时展示当前重试轮次（如 `第 X/30 次`）、倒计时与进度条、立即重试、一键「终止抢算力」及达上限自动终止状态，并与侧边栏与菜单栏琥珀色状态脉冲联动。
- **云算力模型收藏与自定义仓库管理**：模型选择弹窗新增内联「自定义添加」表单（支持校验并持久化 `org/repo` 仓库及可选显示别名），支持对内置预设、我的自定义模型及 Hugging Face 实时检索结果一键星标收藏与分组展示，无需每次手动重复输入。
- **日志模块新增「云算力」分类筛选与侧边栏顺序优化**：侧边栏将「云算力（`⌘4`）」调整至「日志（`⌘5`）」之前；日志筛选栏新增独立 `云算力` 分类，并将云算力全链路运行日志归入该分类，点击查看云算力日志可直接精准定位。

### 修复与优化 / Fixed & Improved
- **修复云算力与设置页宽屏左侧偏置布局**：将「云算力」与「设置」页面宽度策略统一升级为 `.workbench`，与顶栏右轨及其他工作台模块对齐，消除宽屏右侧大面积留白。
- **优化云算力错误提示卡片与模型弹窗交互**：去重失败态标题与错误摘要，首行直接呈现人类可读的真实故障原因而非折叠在技术详情中；校准 `HimalayaErrorCardView` 头部垂直对齐与内边距；加宽模型弹窗至 `360pt` 补齐完整占位提示与滚动列表，并全量改用 `HimalayaFocusRing` 消除 macOS 默认系统蓝框焦点残留。

## [v0.13.0] - 2026-12-07

### 新增 / Added
- **多通道应用更新体系（正式版 / 测试版 / 抢先版）**：在「设置 → 应用更新」新增 3 档更新通道切换（`Stable` 仅正式版、`Beta` 含 Beta/RC/正式版、`Nightly` 含 Nightly/Alpha/Beta/RC/正式版），支持按通道隔离 ETag 缓存、切回严格通道自动清理不合规暂存包、更新弹窗与发布日志精准展示 `Nightly`/`Alpha`/`Beta`/`RC` 阶段徽章，并升级 5 阶段发布流水线（`release.yml` + `scripts/cut_release.sh` + `Info.plist` 内嵌 `HimalayaReleaseVersion` 防预发布版本更新死循环）。
- **Hugging Face 自定义 GGUF 模型实时检索与凭证获取引导**：模型选择弹窗新增 250ms 防抖实时 GGUF 仓库搜索与 `org/repo` 快捷回车确认；HF / Cloudflare 凭证配置新增 5 语种分步获取指引与一键浏览器直达链接；ComfyUI 新增 `uv` 依赖加速与按选定仓库自动下载主权重文件。

### 修复与优化 / Fixed & Improved
- **根治显存溢出主线程冻结与 `SentenceFlowLayout` 崩溃**：重构 `ComputeVRAMSpectrumView` 为外层固定轨道测宽并归一化溢出段比例，同时为 `SentenceFlowLayout` 补齐 `isFinite` 防崩溃校验、单胶囊宽钳位与 `LayoutCache`，彻底消除选择超显存 GPU 后卡片无限撑宽卡顿并闪退的问题。
- **100× Colab 运行时性能与并发尾延迟优化**：`ColabToolchainResolver` 升级为单次 JSON 探测 + Actor 缓存；解除 `ColabSlotCoordinator` 对长耗时工作负载的全局 `slotLock` 阻塞；停机验证下沉为单进程长连指数退避并禁止轮询重发 `unassign`；环境 7 项自检升级为并行扇出；多片 GGUF 支持并发 `Range` 断点续传；`.llm`/`.notebook` 改为先下载启动再挂 Drive 消除人工等待期 GPU 空转。
- **100× 稳定性、凭据与配置安全加固**：打通 OAuth/Drive/Slot 全链路 `withTaskCancellationHandler` 可取消原语；应用退出升级为 2.5s 有界 `.terminateLater` 统一清理并支持 Keyring `pending_backup` 启动自愈；彻底移除 `colab exec --env` 本地 `argv` 明文参数并新增冷启动历史目录兜底脱敏；修复跨 FSM 死锁、双击 `Esc` 误报未计费、余额未知 Fail-Closed（附一键刷新余额）、真实 GGUF 仓无 `config.json` 退化 `.unknown`、Coding Agent 并发重入与损坏账本 Fail-Closed 保护，以及 Rich Traceback 尾部真实异常行保留。
- **UI 交互与可访问性精修**：拆分 `@Observable ComputeLiveTelemetryModel` 隔离 1Hz 高频重绘；修复点击打开 Popover 180ms 误关与嵌套 `?` 帮助窗自杀、640pt 窄窗溢出、菜单栏停止/异常状态语义及配置中心悲观保存报错回滚。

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
