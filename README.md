# Himalaya

A native, extensible macOS 14+ personal workspace platform built with **Swift 6**, **SwiftUI + AppKit**, and a **POSIX C11** zero-TUN proxy isolation engine.

## Modules
- **Proxy Hub**: Global TUN-free proxy control center supporting both **Managed `sing-box`** (editable `2081` JSON template, node/subscription compiler, LaunchAgent autostart) and **External Proxies** (one-click macOS system proxy import, `<350ms` auto-scan, smart paste, mixed & split ports).
- **Antigravity**: Zero-modification, zero-TUN, zero-CDP, pre-launch fail-closed launcher for Antigravity with isolated re-signed runtime copies and download/Homebrew onboarding.
- **Settings**: Clean appearance, accent palette, localization (EN / 简体中文 / 繁體中文 / 日本語 / Deutsch), and workspace preferences.

## Build & Verify

```bash
# Run full 6-stage build, formal/property/contract/E2E tests, bundle & CLI verification
bash scripts/verify_all.sh

# Build signed Himalaya.app + verified Himalaya.dmg + SHA-256
bash scripts/bundle.sh --dmg

# Headless diagnostics & 2x Retina UI snapshots
build/Himalaya.app/Contents/MacOS/Himalaya --cli-status
build/Himalaya.app/Contents/MacOS/Himalaya --dump-ui-snapshots ./snapshots
```

## License
MIT License — see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
