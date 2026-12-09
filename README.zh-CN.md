<div align="center">

<img src="docs/assets/app-icon.png" width="96" height="96" alt="Himalaya 应用图标" />

# Himalaya

### 免全局 TUN、零修改原版包，专为中国 macOS 开发者打造的 Antigravity 伴侣工作台

简体中文 | [English](README.en.md)

[![Latest Release](https://img.shields.io/github/v/release/admax12959/Himalaya?style=flat-square&color=D97706&label=%E6%9C%80%E6%96%B0%E7%89%88%E6%9C%AC)](https://github.com/admax12959/Himalaya/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/admax12959/Himalaya/ci.yml?branch=main&style=flat-square&label=CI%20%E9%AA%8C%E8%AF%81)](https://github.com/admax12959/Himalaya/actions/workflows/ci.yml)
[![Platform](https://img.shields.io/badge/macOS-14%2B%20Universal%20(M%20%E7%B3%BB%E5%88%97%20%2B%20Intel)-111827?style=flat-square&logo=apple&logoColor=white)](https://github.com/admax12959/Himalaya/releases/latest)
[![Swift](https://img.shields.io/badge/Swift%206-100%25%20%E5%8E%9F%E7%94%9F%E6%9E%84%E5%BB%BA-F05138?style=flat-square&logo=swift&logoColor=white)](Package.swift)
[![License](https://img.shields.io/github/license/admax12959/Himalaya?style=flat-square&color=2563EB&label=%E5%BC%80%E6%BA%90%E5%8D%8F%E8%AE%AE)](LICENSE)

[**立即下载 DMG**](https://github.com/admax12959/Himalaya/releases/latest) · [**解决什么痛点**](#你是不是也每天被这些问题折磨) · [**方案对比**](#为什么选择-himalaya) · [**核心场景**](#四大核心场景) · [**30 秒上手**](#30-秒快速上手) · [**参与共建**](#加入我们一起共建-himalaya) · [**常见问题**](#常见问题)

<br />

<img src="docs/assets/social-preview.png" width="880" alt="Himalaya — Antigravity 原生 macOS 伴侣工作台" />

</div>

---

## 你是不是也每天被这些问题折磨？

如果你在 **macOS** 上高频使用 **Antigravity（Google Antigravity App / CLI）**，以及 **Claude Code、Codex CLI、OpenCode、Pi** 等 AI 编程工具，下面这 4 个场景你一定深有体会：

1. **开全局 TUN 太折磨，不开 TUN 又连不上还怕风控**
   只开系统代理，Antigravity 底层仍可能走直连、QUIC（UDP）或 WebRTC 暴露真实出口，轻则报地区限制、断连转圈，重则触发风控；可一旦开全局 TUN 虚拟网卡，微信/飞书卡顿、公司 VPN 冲突、本地开发端口抽风、MacBook 掉电发烫全来了。至于网上的「魔改壳 / 重签包」，既怕违反 TOS 封号，官方一更新还直接失效。
2. **节点到底稳不稳、有没有漏 IP，全靠盲猜**
   写代码写到一半突然卡死或报 403，完全分不清是本地代理端口没通、节点延迟抖动，还是 IPv6 / DNS / 双路径泄漏；换个代理客户端（Clash Verge / Mihomo / Surge / sing-box）又要满世界重新改端口和 `NO_PROXY`。
3. **AI 编程 Token 和成本是一笔糊涂账**
   额度莫名其妙就烧完了，根本不知道是哪次会话触发了 **`>200K` 超长上下文翻倍计费**、哪次 Prompt 缓存突然失效、还是某个子 Agent 在后台疯狂空转，更不知道各模型真实的首字延迟（TTFT）与解码速度（tok/s）。
4. **手里有 Colab GPU 想跑开源大模型或 ComfyUI，配置过程太劝退**
   想把 Google Colab 算力跑起来的 `Qwen3`、`DeepSeek`、`Llama` 接到 **Claude Code / Codex CLI / OpenCode / Pi** 上省钱写代码，结果光查显存够不够、找 GGUF、搭隧道、改本地配置、防忘关机扣费就能折腾两小时。

**Himalaya 就是为了把这 4 件脏活累活彻底清零而生的** —— 纯 **Swift 6 + SwiftUI + AppKit** 原生打造，**零 Electron、零 C11 外部二进制、免 TUN、零修改原版应用包**，一个轻量 Mac 应用全部搞定。

---

## 为什么选择 Himalaya？

| 对比维度 | **Himalaya（推荐）** | 开启全局 TUN 虚拟网卡 | 魔改 / 重签原版 App | 手敲终端代理命令 |
| :--- | :---: | :---: | :---: | :---: |
| **是否影响微信 / 飞书 / 公司 VPN / 本地开发** | ✅ **完全不影响**（仅作用于 Antigravity） | ❌ 容易冲突、拖慢内网与本地服务 | ✅ 不影响 | ✅ 不影响 |
| **是否修改原版 `Antigravity.app`（合规安全）** | ✅ **零修改 / 零重签 / 零注入**（100% 合规） | ✅ 零修改 | ❌ 破坏签名，存在风控与更新失效风险 | ✅ 零修改 |
| **防 QUIC (UDP) / WebRTC / DNS 泄漏** | ✅ **自动封堵 + 启动前 5 项安检门禁** | ⚠️ 依赖复杂规则集，易误漏 | ⚠️ 不可审计 | ❌ 极易漏配参数 |
| **主流代理客户端零门槛接入** | ✅ 一键读系统代理 / 端口扫描 / 预设秒切 | ⚠️ 需接管系统网卡 | ❌ 往往硬编码 | ❌ 每次手动维护 |
| **本地 Token / 成本 / 缓存命中与速度分析** | ✅ **内置纯本地只读体检仪** | ❌ 无 | ❌ 无 | ❌ 无 |
| **Colab 云端 GPU & 四大编程 Agent 一键接入** | ✅ **一句话开机器 + 关机无痕清理** | ❌ 无 | ❌ 无 | ❌ 需手动折腾脚本 |

---

## 四大核心场景

### 1. Antigravity 合规一键直启 —— 5 道安检通过再启动，告别盲盒连网

- **零修改原版直启**：不复制、不修补、不重签 `/Applications/Antigravity.app`，严格使用 Chromium 官方标准代理与防泄漏参数（`--proxy-server`、`--proxy-bypass-list`、`--disable-quic`、`--force-webrtc-ip-handling-policy=disable_non_proxied_udp`）与标准 POSIX 环境变量直启，同时支持 **App 与 CLI 双模式**。
- **启动前 5 项安全门禁（Fail-Closed）**：启动前自动核验 ① 本地代理握手延迟 → ② 经代理公网出口 IP 与地域 → ③ 公共 HTTPS/TLS 连通性 → ④ DNS 与协议防泄漏策略 → ⑤ 单实例只读冲突检查；任何一项不达标即明确提示原因并拦截，不再「赌运气」。
- **全程透明 + 重启无感接管**：点击右上角「参数」即可审阅每一条生效启动参数；更新或重启 Himalaya 后自动接管已在运行的托管实例，且绝不误触你手动直连打开的原版窗口。

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/antigravity-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/antigravity-light.png" />
    <img src="docs/assets/antigravity-dark.png" width="820" alt="Himalaya Antigravity 合规一键直启与启动前 5 项检测" />
  </picture>
</div>

---

### 2. 代理中心 & 防泄漏雷达 —— 10 秒接管现有代理，节点稳不稳一眼看穿

- **10 秒无缝接入**：内置 **Clash Verge、Mihomo、Surge、外部 `sing-box`、V2Ray** 与自定义预设；支持**一键导入 macOS 系统代理**、**本地代理端口自动扫描**、**智能粘贴**以及**多组代理配置方案（Profiles）** 秒切。
- **看得见的 AI 服务实时探活**：持续监测 `antigravity.google`、`www.googleapis.com`、`api.openai.com`、`api.anthropic.com`、`api.github.com` 的实时延迟曲线（P50 / P95 / 抖动 / 可用率），支持自定义探测点、链路追踪与 **macOS 菜单栏状态快控**。
- **真·防泄漏审计**：同步 `NO_PROXY` 与 `host-resolver-rules` 避免本地/局域网流量乱绕；精准检测 IPv6 与双路径泄漏，并能智能区分 TUN/透明网关共享海外出口，大幅降低误报。

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/proxy-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/proxy-light.png" />
    <img src="docs/assets/proxy-dark.png" width="820" alt="Himalaya 代理中心 — Antigravity 实时延迟曲线与 5 节点探测" />
  </picture>
</div>

---

### 3. 本地用量体检（Usage Atelier）—— 揪出烧钱元凶，每一分额度花得明明白白

- **100% 本地只读，绝不上传**：不连第三方统计后端、不传提示词；本地直读统计 **总费用、Prompt 缓存命中率、缓存净省金额、`>200K` 超长上下文附加费、子 Agent 成本放大倍数、首字延迟（TTFT）与解码速度（tok/s）**。
- **多维度钻取与导出**：内置 `models.dev` / `LiteLLM` 公开定价表（断网自动回退离线快照）；支持当天 / 24H / 7 天 / 14 天 / 30 天 / 全部与**图形化双端范围日历**筛选，支持总览、会话（含子 Agent 拆解）、请求明细一键切换与 CSV 导出。

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/usage-requests-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/usage-requests-light.png" />
    <img src="docs/assets/usage-requests-dark.png" width="840" alt="Himalaya 用量分析 — 单次请求 Token、缓存命中率与解码速度明细" />
  </picture>
</div>

<details>
<summary><strong>点击展开：查看「用量总览（成本归因 + 离群分布 + 缓存净省）」完整截图</strong></summary>
<br />
<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/usage-overview-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/usage-overview-light.png" />
    <img src="docs/assets/usage-overview-dark.png" width="840" alt="Himalaya 用量总览仪表盘" />
  </picture>
</div>
</details>

---

### 4. 云算力（Colab GPU Pipeline）—— 「一句话，一台云端 GPU」，一键接入四大编程 Agent

- **像说人话一样编排云端 GPU**：支持 Google Colab 多账号槽位隔离、余额未知自动保护防超支、Google Drive 交互式授权挂载与闲置自动保存关机。
- **搜模型、算显存、开隧道全自动**：应用内实时检索 **Hugging Face GGUF** 模型并给出**双阶段显存频谱预估**（彻底告别盲目启动 OOM），自动拉起 `llama-server` OpenAI 兼容本地隧道或 **ComfyUI（`uv` 加速）**，按需一键开启 Cloudflare 公网隧道。
- **Colab 工具引导安装、更新与卸载**：Himalaya 不内置任何二进制。首次使用时在「云算力」点「安装 Colab 工具…」，会在系统终端里用 Astral 官方安装脚本把 Google 官方 `google-colab-cli`（锁定为已验证版本）装进你的用户目录，约 1–3 分钟、无需密码、不改动系统自带 Python；下载前会先真实检测网络，可一键「自动查找代理 / 导入系统代理」，直连受阻时也可在你明确勾选后改用第三方国内镜像。之后在「配置中心 → Colab 工具」随时更新、修复、改用自选的 `colab` 文件，或卸载（默认保留 Google 登录，重装免登；也可勾选同时清除本机登录）。
- **四大开源编程 Agent 一键接入 & 无痕清理**：云端模型就绪后一键导入 **Claude Code、Codex CLI、OpenCode、Pi**；当你停机、断连或退出 Himalaya（`⌘Q`）时，自动远程核验停机防僵尸计费，并无痕恢复本地配置文件，绝不破坏原有默认模型与密钥。

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/compute-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/compute-light.png" />
    <img src="docs/assets/compute-dark.png" width="820" alt="Himalaya 云算力 — 一句话编排 Colab GPU 与显存频谱预估" />
  </picture>
</div>

---

### 更多贴心工程细节
- **高性能诊断日志 & 无头 CLI**：固定行高虚拟化 AppKit 日志流，支持 `⌘F` 检索、按级别/模块过滤与导出；命令行执行 `Himalaya --cli-status` 可直接输出非阻塞 JSON 状态便于脚本集成。
- **原生体验 & 三通道升级**：支持浅色/深色/跟随系统、4 套强调色板、**5 种界面语言**（简体中文 / 繁體中文 / English / 日本語 / Deutsch）、登录自启，以及 **正式版（Stable）/ 测试版（Beta）/ 抢先版（Nightly）** 三通道应用内更新与应用内发布日志。

---

## 工作原理解析

```mermaid
flowchart LR
    U["用户（macOS 14+）"] --> H["Himalaya（纯原生 Swift 6）"]
    H --> P["代理中心 Proxy Hub<br/>Clash / Mihomo / Surge / sing-box"]
    P --> G{"启动前 5 项安全门禁<br/>握手 · 出口 · TLS · 防泄漏 · 单实例"}
    G -- "全部通过" --> AG["原版未修改 Antigravity.app / CLI<br/>仅传标准代理与防泄漏参数"]
    G -- "发现泄漏或异常" --> B["阻断启动并给出精准排障指引"]
    H --> US["本地只读用量分析<br/>Token · 缓存 · TTFT · 成本（零上传）"]
    H --> C["Colab 云端 GPU 编排<br/>HF GGUF · llama-server · ComfyUI"]
    C --> A["一键无痕接入 & 关机还原<br/>Claude Code · Codex · OpenCode · Pi"]
```

---

## 30 秒快速上手

### 方式一：直接下载 Universal DMG（推荐）

1. 前往 [**GitHub Releases**](https://github.com/admax12959/Himalaya/releases/latest) 下载最新版 `Himalaya-v*-macos-universal.dmg`（同时原生支持 **Apple Silicon M 系列** 与 **Intel Mac**，要求 **macOS 14+**）。
2. 双击打开 DMG，将 **Himalaya.app** 拖入 **应用程序（Applications）** 文件夹。
3. **首次打开解除 macOS 隔离标记**（开源版本采用 Apple TN2206 自签名，未购买付费开发者公证）：
   ```bash
   xattr -dr com.apple.quarantine /Applications/Himalaya.app
   ```
4. 打开 **Himalaya** → 在「代理」页一键读取或选择你的代理软件端口 → 切到 **Antigravity** 页点击「一键启动」即可！

### 方式二：从源码自行构建（完全透明可审计）

环境要求：**macOS 14+** 与 **Xcode 16+ / Swift 6 工具链**。

```bash
git clone https://github.com/admax12959/Himalaya.git
cd Himalaya

# 一键打包签名 Himalaya.app 与 Himalaya.dmg（含 SHA-256 校验）
bash scripts/bundle.sh --dmg

# 或运行完整 5 阶段验收（Swift 6 严格编译 + 形式化 BFS / 属性 / 契约 / 沙盒 E2E + DisplayLink 安全审计）
bash scripts/verify_all.sh

# 清理中间构建产物（保留 build/Himalaya.app 与 .dmg；全部清理请用 --all）
bash scripts/clean.sh --keep-app
```

---

## 安全与隐私承诺

我们深知开发者对「代理」与「AI 账号工具」最看重的就是安全与信任，Himalaya 从第一行代码起就坚守 5 条红线：

- **零侵入原版应用**：绝不复制、补丁、重签或注入 `Antigravity.app`，所有启动参数均可在界面中明文核查。
- **零数据回传**：没有任何统计/遥测上报服务器；用量统计纯本地只读，API Token 与凭证全部托管于 macOS 系统钥匙串（Keychain）。
- **Fail-Closed 宁拦勿漏**：启动前检测不通过或云算力余额未知时绝不放行、绝不误报绿灯。
- **形式化与自动化门禁**：核心状态机经过形式化 BFS 可达性验证、属性测试、架构安全契约测试与 CI 自动化检验。
- **100% MIT 开源**：每一行代码都可审查，你随时可以亲自本地编译运行。

---

## 加入我们，一起共建 Himalaya！

Himalaya 正在快速演进，**无论你是否会写 Swift，都能成为这个项目的共建者**！

### 路线图（Roadmap · 欢迎认领与投票）
- [x] Antigravity App / CLI 合规直启 + 5 项启动前安全门禁 + 重启无感接管
- [x] Proxy Hub 主流客户端预设 + 实时延迟曲线 + TUN 感知防泄漏审计 + 菜单栏快控
- [x] Usage Atelier 本地只读 FinOps + 子 Agent 成本拆解 + 自定义区间日历
- [x] Colab 云算力「一句话开机器」+ HF GGUF 实时搜索 + 四大编程 Agent 一键无痕接入
- [x] Stable / Beta / Nightly 三通道应用内更新
- [ ] **Homebrew Cask 正式上架**（`brew install --cask himalaya`）
- [ ] **更多国内高频代理客户端与复杂分流场景实测适配**
- [ ] **支持接入更多开源 AI 编程 Agent 与本地/云端推理后端**
- [ ] **社区共建的排障指南、省钱最佳实践与模型定价校验**

### 你可以这样参与进来
| 你的角色 | 你可以做什么（零门槛！） |
| :--- | :--- |
| **日常用户 / 体验官** | 点亮右上角 ⭐ **Star** 让更多搜 `Antigravity` 的朋友看到项目；把你的真实网络环境、代理客户端问题或顺手建议发到 [**Issues**](https://github.com/admax12959/Himalaya/issues) 或 [**Discussions**](https://github.com/admax12959/Himalaya/discussions)。 |
| **AI 编程重度玩家** | 分享你的 Antigravity / Claude Code / Codex / Colab 省钱工作流、新模型定价校准、热门 GGUF 推荐或希望接入的新 Agent。 |
| **文档与多语言贡献者** | 完善排障手册、补充使用技巧，或协助打磨繁中 / 英文 / 日文 / 德文界面文案。 |
| **Swift / macOS 开发者** | 欢迎直接提 PR！代码清晰分层为 `HimalayaCore`（纯状态机与模型）、`HimalayaInfra`（网络/进程/存储）、`HimalayaDesign`（设计系统）、`HimalayaApp`（界面）；提交前运行 `bash scripts/verify_all.sh` 确保全绿即可。 |

> **如果你觉得 Himalaya 帮到了你**：请给仓库点一颗 ⭐ **Star**，也欢迎分享给身边同样在用 **Antigravity** 或折腾 **macOS 代理 / AI 编程** 的朋友 —— 你的每一次 Star、Issue 和转发，都是项目持续打磨的最大动力！

---

## 常见问题

<details>
<summary><strong>Q1：用 Himalaya 启动 Antigravity 会不会违反 TOS 或导致封号？</strong></summary>

不会。Himalaya 绝不修改、重签或注入 `Antigravity.app` 任何文件，也不启用 CDP 或修改账号凭据；它仅通过 Chromium 官方标准代理开关（禁用 QUIC / 非代理 UDP）与 POSIX 环境变量启动你本机已安装的官方原版应用，并在启动前帮你提前拦截可能导致风控的出口/泄漏异常。
</details>

<details>
<summary><strong>Q2：首次打开为什么 macOS 提示「无法验证开发者」或「已损坏」？</strong></summary>

因为 Himalaya 目前是纯个人开源项目，发布包采用 Apple TN2206 自签名，尚未购买付费 Apple Developer 账号公证；macOS Gatekeeper 会对浏览器下载的文件自动打上 `com.apple.quarantine` 隔离标签。只需在终端执行一次：
```bash
xattr -dr com.apple.quarantine /Applications/Himalaya.app
```
即可正常打开；你也可以克隆仓库审计源码后运行 `bash scripts/bundle.sh --dmg` 在本机自行构建。
</details>

<details>
<summary><strong>Q3：支持哪些代理软件？必须开 TUN 模式吗？</strong></summary>

支持所有提供标准本地 HTTP / SOCKS5 端口的代理软件，并内置 **Clash Verge、Mihomo、Surge、外部 `sing-box`、V2Ray** 与自定义预设。**完全不需要开启全局 TUN 模式** —— 不会影响微信、飞书、公司 VPN 或本地开发服务。
</details>

<details>
<summary><strong>Q4：为什么叫 Himalaya？和搜索 Antigravity 有什么关系？</strong></summary>

Himalaya（喜马拉雅）最初就是为了解决中国地区 macOS 开发者日常使用 **Google Antigravity** 时的代理、防泄漏、用量统计与云端算力痛点而诞生的原生工作台，你可以把它理解为「专为 Antigravity 生态打造的瑞士军刀」。
</details>

<details>
<summary><strong>Q5：云算力一键接入会覆盖我原本的 Claude Code / Codex / OpenCode / Pi 配置吗？</strong></summary>

不会。Himalaya 使用独立 profile 与原子快照备份机制，仅在云端模型运行时注入临时端点；一旦停机、断连或退出 Himalaya，就会自动无痕清理并还原原状，不触碰你原有的默认模型和个人 API Key。
</details>

<details>
<summary><strong>Q6：云算力提示「安装 Colab 工具」，会动我的系统环境吗？卸载干净吗？</strong></summary>

不会动系统环境。安装在你能看到的系统终端里进行，只写入用户目录（`~/.local`），不需要管理员密码，也不改动 macOS 自带的 Python；全程使用你在代理中心明确保存过的代理（从不注入未确认的默认端口），终端窗口关闭后脚本自动删除。若你已用 Homebrew / pipx / conda 等方式装过 `colab`，Himalaya 会直接识别使用，并且绝不删除你自己安装的文件。卸载只移除 Himalaya 装的 Colab 工具，默认保留 Google 登录；勾选「同时清除本机 Google 登录」时会先在 App 内清除登录，成功后才执行卸载。
</details>

---

## 更新日志与开源协议

- 完整版本更新历史见 [CHANGELOG.md](CHANGELOG.md)。
- 基于 **MIT License** 开源 — 详见 [LICENSE](LICENSE) 与 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
