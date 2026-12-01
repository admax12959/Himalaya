# Third-Party Notices

Himalaya is licensed under the MIT License.

## sing-box (Optional External Subprocess)
- Project: https://github.com/SagerNet/sing-box
- License: GNU General Public License v3.0 (GPL-3.0) with Additional Terms
- Usage: Himalaya does NOT bundle, statically link, or dynamically link `sing-box`. When requested by the user, Himalaya downloads or copies a standalone `sing-box` executable into `~/Library/Application Support/Himalaya/sing-box/bin/sing-box` and communicates with it strictly as an independent subprocess over local configuration files and standard sockets/signals.

## Open-Source References & Pricing Data Sources (MIT License)

Himalaya's model usage telemetry and dynamic pricing engine incorporates architecture insights, normalization patterns, and public pricing catalog schemas from the following MIT-licensed open-source projects:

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
