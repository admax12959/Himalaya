# Himalaya

一款可扩展的原生 macOS 14+ 个人工作台平台，采用 **Swift 6（Strict Concurrency）**、**SwiftUI + AppKit** 与独立 **POSIX C11** 免 TUN 隔离引擎构建。

## 内置模块
- **代理（Proxy Hub）**：同时支持「内置托管 `sing-box`（可编辑 `2081` 模板 + 节点/订阅一键合成 + LaunchAgent 自启）」与「外部已有代理（系统代理读取 / `<350ms` 自动扫描 / 智能粘贴 / 混合与分协议端口）」。
- **Antigravity**：零修改原版 App、免 TUN、零 CDP、启动前门禁防泄漏的旗舰启动器，支持隔离重签副本与官方/Homebrew 安装引导。
- **设置（Settings）**：外观主题、4 套强调色板、五语界面与工作区偏好。

## 构建与全量验收

```bash
# 一键运行 6 阶段构建、形式化 BFS / 属性 / 契约 / E2E 测试与打包校验
bash scripts/verify_all.sh

# 打包签名 Himalaya.app 与 Himalaya.dmg + SHA-256
bash scripts/bundle.sh --dmg

# 无头状态检查与 2x Retina 离线 UI 截图自检
build/Himalaya.app/Contents/MacOS/Himalaya --cli-status
build/Himalaya.app/Contents/MacOS/Himalaya --dump-ui-snapshots ./snapshots
```

## 开源协议
MIT License — 详见 [LICENSE](LICENSE) 与 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
