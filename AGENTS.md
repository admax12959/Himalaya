# Himalaya (`AGENTS.md`)

- 所有面向用户的回复、说明与总结必须使用中文。
- **Host Safety Red Line**: NEVER kill, modify, re-sign, or launch host `/Applications/Antigravity.app`, `~/Applications/Antigravity.app`, or user proxy daemons; never invoke `launchctl` or touch `~/Library/LaunchAgents`. Tests must use isolated temp directories (`MockTarget.app`) and `127.0.0.1:0` only.
- **Verify & Clean**: Run `bash scripts/verify_all.sh` (Swift 6 `-warnings-as-errors`, formal/contract/E2E tests, DisplayLink safety) and clean build artifacts with `bash scripts/clean.sh --keep-app`.
