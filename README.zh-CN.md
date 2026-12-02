# Himalaya

一款可扩展的原生 macOS 14+ 个人工作台平台，纯 **Swift 6（Strict Concurrency）**、**SwiftUI** 与 **AppKit** 构建——零 C11 二进制、免 TUN、零 CDP、对原版第三方应用包零修改。

## 内置模块
- **代理（Proxy Hub）**：纯粹的外部代理配置与实时遥测中心，支持主流客户端预设（Clash Verge / Mihomo / Surge / `sing-box`（外部）/ V2Ray / 自定义）、一键读取 macOS 系统代理、本地端口自动扫描、智能粘贴、混合与分协议端口、`NO_PROXY` 规则及 SOCKS5/HTTP/HTTPS 实时探活。
- **Antigravity**：100% TOS 合规的原版直启工作区，基于 `DirectOriginalEngine` 仅通过标准 Chromium 命令行开关（`--proxy-server`、`--proxy-bypass-list`、`--disable-quic`、`--force-webrtc-ip-handling-policy=disable_non_proxied_udp`）与标准 POSIX 代理环境变量直启原版 `Antigravity.app`——**零复制、零修改、零重签、零注入**。内置显式状态机驱动的 **5 项纯公共网络层环境检测**（`NetworkDiagnosticsMachine`：本地代理握手与延迟、经代理公网出口 IP 与地域评估、公共 HTTPS/TLS 连通性、DNS 与协议泄漏策略检查、原版单实例只读冲突检查）、启动前门禁（`LaunchGateMachine`）、生效启动参数查看（`LaunchArgumentsSheet`）以及官网/Homebrew 安装引导。
- **用量（Usage）**：本地只读扫描模型 Token、缓存命中率、TTFT、解码速度与估算成本，接入 `models.dev` / `LiteLLM` 公开定价源并支持离线快照降级。
- **日志（Logs）**：基于固定行高虚拟化 AppKit 表格的实时诊断日志流，覆盖 6 类应用自身事件（`app` / `proxy` / `diagnostics` / `antigravity` / `storage` / `system`），支持按级别/分类筛选、`⌘F` 检索与一键导出。
- **设置（Settings）**：外观主题、4 套强调色板、五语界面（EN / 简体中文 / 繁體中文 / 日本語 / Deutsch）、登录时启动与 GitHub Release 应用内更新。

## 构建、全量验收与副产物清理

```bash
# 一键运行 5 阶段构建、形式化 BFS / 属性 / 契约 / 沙盒 E2E 测试、签名校验与 --cli-status 验证
bash scripts/verify_all.sh

# 附加运行实时 GUI Smoke 几何与覆盖滚动条门禁
bash scripts/verify_all.sh --gui-smoke

# 打包签名 Himalaya.app 与 Himalaya.dmg + SHA-256
bash scripts/bundle.sh --dmg

# 无头状态检查与 2x Retina 离线 UI 截图自检
build/Himalaya.app/Contents/MacOS/Himalaya --cli-status
build/Himalaya.app/Contents/MacOS/Himalaya --dump-ui-snapshots ./snapshots

# 清理中间构建副产物（保留 build/Himalaya.app 与 .dmg；全部清理请用 --all）
bash scripts/clean.sh --keep-app
```

## 开源协议
MIT License — 详见 [LICENSE](LICENSE) 与 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
