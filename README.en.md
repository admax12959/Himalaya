<div align="center">

<img src="docs/assets/app-icon.png" width="96" height="96" alt="Himalaya App Icon" />

# Himalaya

### Run Antigravity on macOS without TUN mode or app patching — plus Proxy Hub, Local Token FinOps & Colab GPU Orchestration

[简体中文](README.md) | English

[![Latest Release](https://img.shields.io/github/v/release/admax12959/Himalaya?style=flat-square&color=D97706)](https://github.com/admax12959/Himalaya/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/admax12959/Himalaya/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/admax12959/Himalaya/actions/workflows/ci.yml)
[![Platform](https://img.shields.io/badge/macOS-14%2B%20Universal%20(arm64%20%2B%20x86__64)-111827?style=flat-square&logo=apple&logoColor=white)](https://github.com/admax12959/Himalaya/releases/latest)
[![Swift](https://img.shields.io/badge/Swift%206-Strict%20Concurrency-F05138?style=flat-square&logo=swift&logoColor=white)](Package.swift)
[![License](https://img.shields.io/github/license/admax12959/Himalaya?style=flat-square&color=2563EB)](LICENSE)

[**Download DMG**](https://github.com/admax12959/Himalaya/releases/latest) · [**Why Himalaya**](#why-himalaya) · [**Core Workflows**](#core-workflows) · [**Quick Start**](#quick-start) · [**Contribute**](#join-the-community) · [**FAQ**](#faq)

<br />

<img src="docs/assets/social-preview.png" width="880" alt="Himalaya — Native macOS Companion for Antigravity" />

</div>

---

## The Pain Points Himalaya Eliminates

If you use **Antigravity** (Google Antigravity App & CLI) alongside **Claude Code, Codex CLI, OpenCode, or Pi** on macOS behind a local proxy:

1. **Global TUN breaks your Mac, while unproxied leaks break Antigravity**: System proxies miss Chromium/QUIC/WebRTC traffic, global TUN breaks corporate VPNs and local dev servers, and patched/re-signed launchers risk TOS violations and break on every update.
2. **Guessing why requests stall or 403**: Without real-time endpoint probing and leak diagnostics, you never know whether your proxy port, egress region, IPv6 route, or upstream TLS is failing.
3. **Flying blind on token burn & speed**: Long sessions quietly trigger `>200K` context surcharges, cache misses, and subagent cost amplification without local visibility into TTFT or tok/s.
4. **Colab GPU friction**: Running open GGUF models or ComfyUI on Google Colab and wiring them cleanly into coding agents shouldn't take two hours of brittle shell scripts or risk orphan billing.

**Himalaya** solves all four in one pure **Swift 6 + SwiftUI + AppKit** native macOS app — **zero Electron, zero C11 helper binaries, zero TUN drivers, zero CDP, and zero modification** to `Antigravity.app`.

---

## Why Himalaya?

| Capability | **Himalaya** | Global TUN Mode | Patched / Re-signed App | Manual CLI Flags |
| :--- | :---: | :---: | :---: | :---: |
| **Leaves VPN / Localhost / Other Mac Apps Untouched** | ✅ App-scoped only | ❌ System-wide interference | ✅ | ✅ |
| **100% TOS-Compliant (Zero Bundle Modification)** | ✅ Untouched official `.app` | ✅ | ❌ Broken signature & risk | ✅ |
| **QUIC / WebRTC / DNS Leak Guard + Pre-Launch Gate** | ✅ 5-probe fail-closed gate | ⚠️ Fragile rules | ⚠️ Opaque | ❌ Easy to miss |
| **Proxy Presets & Live Telemetry (Clash / Surge / sing-box)** | ✅ One-click import & curves | ⚠️ Network takeover | ❌ Hardcoded | ❌ Manual |
| **Local Read-Only Token / Cost / Cache / TTFT FinOps** | ✅ Built-in (zero upload) | ❌ | ❌ | ❌ |
| **Colab GPU Pipeline + Coding Agent Auto-Cleanup** | ✅ One-click import & restore | ❌ | ❌ | ❌ |

---

## Core Workflows

### 1. Antigravity — 100% TOS-Compliant Direct Launcher (App & CLI)
- Launches untouched `/Applications/Antigravity.app` strictly via standard Chromium proxy/QUIC/WebRTC flags and POSIX proxy env vars.
- Fail-closed **5-probe pre-launch safety gate** (local proxy handshake, proxied egress IP/region, public HTTPS/TLS health, DNS/protocol leak policy, single-instance conflict check) + transparent argument inspection + restart session reattach.

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/antigravity-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/antigravity-light.png" />
    <img src="docs/assets/antigravity-dark.png" width="820" alt="Himalaya Antigravity Direct Launcher" />
  </picture>
</div>

### 2. Proxy Hub & Leak Sanctuary
- Built-in presets for **Clash Verge, Mihomo, Surge, external `sing-box`, V2Ray, and Custom**; one-click macOS system proxy import, fast local port scan, smart paste, saved profiles, and Menu Bar quick popover.
- Real-time P50/P95/jitter/uptime latency charts for `antigravity.google`, Google, OpenAI, Anthropic, and GitHub, plus TUN-aware IPv6 & dual-path leak auditing.

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/proxy-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/proxy-light.png" />
    <img src="docs/assets/proxy-dark.png" width="820" alt="Himalaya Proxy Hub" />
  </picture>
</div>

### 3. Usage Atelier — Local Read-Only Token & FinOps Analytics
- Zero cloud uploads. Tracks spend, prompt cache hit rate & savings, `>200K` context surcharges, subagent amplification, TTFT, and decode speed (`tok/s`) backed by `models.dev` / `LiteLLM` pricing with offline fallback and CSV export.

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/usage-requests-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/usage-requests-light.png" />
    <img src="docs/assets/usage-requests-dark.png" width="840" alt="Himalaya Usage Telemetry" />
  </picture>
</div>

### 4. Cloud Compute — Google Colab GPU & Coding Agents
- "One sentence, one GPU machine" orchestration with multi-account isolation, real-time Hugging Face GGUF search, two-stage VRAM spectrum estimation, `llama-server` local OpenAI tunnel, ComfyUI (`uv`), and Cloudflare tunnels.
- One-click import & clean automatic rollback on stop/disconnect/quit for **Claude Code, Codex CLI, OpenCode, and Pi**.

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/compute-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/compute-light.png" />
    <img src="docs/assets/compute-dark.png" width="820" alt="Himalaya Cloud Compute" />
  </picture>
</div>

---

## Quick Start

1. Download `Himalaya-v*-macos-universal.dmg` (`arm64` + `x86_64`, macOS 14+) from [**GitHub Releases**](https://github.com/admax12959/Himalaya/releases/latest) and drag **Himalaya.app** to **Applications**.
2. Clear Gatekeeper quarantine once (open-source ad-hoc Apple TN2206 signing):
   ```bash
   xattr -dr com.apple.quarantine /Applications/Himalaya.app
   ```
3. Or build & verify locally from source (Xcode 16+ / Swift 6):
   ```bash
   git clone https://github.com/admax12959/Himalaya.git && cd Himalaya
   bash scripts/bundle.sh --dmg
   bash scripts/verify_all.sh
   ```

---

## Join the Community

Contributions of all kinds are welcome — you don't need to write Swift to help shape Himalaya:
- **Report edge cases & feature ideas** in [Issues](https://github.com/admax12959/Himalaya/issues) or [Discussions](https://github.com/admax12959/Himalaya/discussions) (proxy setups, pricing updates, coding agent integrations).
- **Contribute code**: Cleanly layered into `HimalayaCore`, `HimalayaInfra`, `HimalayaDesign`, and `HimalayaApp`. Run `bash scripts/verify_all.sh` before opening a PR.
- **Support the project**: Give the repo a ⭐ **Star** to help other **Antigravity** macOS users discover Himalaya!

---

## FAQ

<details>
<summary><strong>Does Himalaya modify Antigravity.app?</strong></summary>

No — zero patching, zero copying, zero re-signing, zero injection. It launches the untouched official app with inspectable standard Chromium flags and POSIX proxy env vars.
</details>

<details>
<summary><strong>Does Himalaya upload usage logs or keys?</strong></summary>

No. Usage analytics are 100% local read-only, and credentials stay in macOS Keychain.
</details>

---

See [CHANGELOG.md](CHANGELOG.md), [LICENSE](LICENSE) (MIT), and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
