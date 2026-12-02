# Third-Party Notices

Himalaya is licensed under the MIT License.

Himalaya v2 is built purely with Swift 6, SwiftUI, and AppKit. It does **not** bundle, download, link, or manage any third-party proxy daemon binary (such as `sing-box`, Clash, or Mihomo). Client names shown in Proxy Hub presets (including Clash Verge, Mihomo, Surge, `sing-box` (External), and V2Ray) refer solely to optional default local ports for standalone external proxy clients independently installed and operated by the user.

## Public Network Diagnostic Endpoints

When the user explicitly runs the Antigravity network environment check (`NetworkDiagnosticsService`), Himalaya routes lightweight, read-only public network probes strictly through the user's configured external proxy with an explicit host allowlist and zero private Antigravity APIs, OAuth tokens, cookies, or account credentials:

- **Cloudflare Trace** (`https://cloudflare.com/cdn-cgi/trace`): Primary public egress IP and ISO country-code echo.
- **ipinfo.io** (`https://ipinfo.io/json`): Secondary fallback public egress IP and country-code echo.
- **Google Connectivity Check** (`https://connectivitycheck.gstatic.com/generate_204`) & **Google APIs Public 204 Endpoint** (`https://www.googleapis.com/generate_204`): Public HTTP `204` and HTTPS/TLS handshake connectivity checks.

Public egress IP addresses are masked by default in the UI and are never written in plaintext to application logs.

## Open-Source References & Pricing Data Sources (MIT License)

Himalaya's local read-only model usage telemetry and dynamic pricing engine incorporates architecture insights, normalization patterns, and public pricing catalog schemas from the following MIT-licensed open-source projects:

### models.dev
- Project: https://github.com/sst/models.dev
- License: MIT License
- Usage: Primary remote model pricing catalog (`https://models.dev/api.json`) and offline bundled snapshot reference.

### LiteLLM
- Project: https://github.com/BerriAI/litellm
- License: MIT License
- Usage: Secondary fallback remote model pricing catalog (`model_prices_and_context_window.json`) and tiered token cost schema reference.

### CodexBar
- Project: https://github.com/steipete/CodexBar
- License: MIT License
- Usage: Reference for idle SQLite read-only safety checks, remote pricing catalog plausibility validation, and ETag-backed catalog refresh semantics.

### Antigravity Context Window Monitor
- Project: https://github.com/AGI-is-going-to-arrive/Antigravity-Context-Window-Monitor
- License: MIT License
- Usage: Reference for Antigravity local telemetry schema conventions and token usage field semantics.

### tokscale
- Project: https://github.com/junhoyeo/tokscale
- License: MIT License
- Usage: Reference for multi-provider token cost aggregation, cache hit rate accounting, and model ID normalization heuristics.

### cc-switch
- Project: https://github.com/farion1231/cc-switch
- License: MIT License
- Usage: Reference for decode throughput (`tok/s`) qualification filtering and model pricing catalog integration patterns.

---

### MIT License Text

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
