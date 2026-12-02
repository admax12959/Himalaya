# Himalaya

A native, extensible macOS 14+ personal workspace platform built purely with **Swift 6 (Strict Concurrency)**, **SwiftUI**, and **AppKit** — zero C11 binaries, zero TUN, zero CDP, and zero modification to third-party app bundles.

## Modules
- **Proxy Hub**: Focused external proxy control center supporting client presets (Clash Verge, Mihomo, Surge, external `sing-box`, V2Ray, Custom), one-click macOS system proxy import, fast local port auto-scan, smart paste, mixed & split ports, `NO_PROXY` rules, and real-time SOCKS5/HTTP/HTTPS telemetry.
- **Antigravity**: 100% TOS-compliant direct launcher (`DirectOriginalEngine`) that launches the unmodified original `Antigravity.app` strictly via standard Chromium proxy/QUIC/WebRTC flags and POSIX proxy environment variables — zero copy, zero re-signing, zero injection. Includes an explicit **5-probe public-network environment check** (`NetworkDiagnosticsMachine`: local proxy handshake & latency, proxied egress IP & region check, public HTTPS/TLS connectivity, DNS & protocol leak policy audit, and read-only single-instance conflict check), fail-closed pre-launch gate (`LaunchGateMachine`), effective launch arguments inspection (`LaunchArgumentsSheet`), and official download / Homebrew onboarding.
- **Usage**: Local read-only token, cache hit rate, TTFT, decode speed, and cost telemetry backed by public pricing catalogs (`models.dev` / `LiteLLM`) with offline snapshot fallback.
- **Logs**: Fixed-row-height virtualized AppKit log stream for Himalaya's own lifecycle and diagnostic events (`app`, `proxy`, `diagnostics`, `antigravity`, `storage`, `system`) with level/category filtering, `⌘F` search, and export.
- **Settings**: Appearance, 4 accent palettes, 5-language localization (EN / 简体中文 / 繁體中文 / 日本語 / Deutsch), Launch at Login, and GitHub Release self-update.

## Build, Verify & Clean

```bash
# Run full 5-stage build, formal BFS / property / contract / sandbox E2E tests, bundle & CLI verification
bash scripts/verify_all.sh

# Include live GUI Smoke geometric & overlay-scroller verification
bash scripts/verify_all.sh --gui-smoke

# Build signed Himalaya.app + verified Himalaya.dmg + SHA-256
bash scripts/bundle.sh --dmg

# Headless diagnostics & 2x Retina UI snapshots
build/Himalaya.app/Contents/MacOS/Himalaya --cli-status
build/Himalaya.app/Contents/MacOS/Himalaya --dump-ui-snapshots ./snapshots

# Clean intermediate build artifacts (keep build/Himalaya.app & .dmg) or remove everything (--all)
bash scripts/clean.sh --keep-app
```

## License
MIT License — see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
