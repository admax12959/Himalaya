# Himalaya (`AGENTS.md`)

- 所有面向用户的回复、说明与总结必须使用中文。
- **Host Safety Red Line**: NEVER kill, modify, re-sign, or launch host `/Applications/Antigravity.app`, `~/Applications/Antigravity.app`, or user proxy daemons; never invoke `launchctl` or touch `~/Library/LaunchAgents`. Tests must use isolated temp directories (`MockTarget.app`) and `127.0.0.1:0` only.
- **Verify & Clean**: Run `bash scripts/verify_all.sh` (Swift 6 `-warnings-as-errors`, formal/contract/E2E tests, DisplayLink safety) and clean build artifacts with `bash scripts/clean.sh --keep-app`.

## Frontend & State Engineering Constraints
- **Interaction Feel**:
  - **Coyote time**: Keep grace/hysteresis windows on hover dismissals (`PopoverHoverPhase`), toast hover-linger, input debounce, and narrow-window sidebar collapse; never snap-close or thrash on 1px boundary jitter.
  - **Hitstop**: Hold brief in-place confirmation (`LeadingIndicatorSlot` `✓` or settled status text) so completed actions feel registered, without blocking follow-up input or shifting layout.
  - **Impact frame**: Pair crisp `<250ms` press/state transitions (`HimalayaMotion` + pure scale/surface delta) with `HimalayaHaptics`; forbid `.brightness()` flash and subpixel `.offset`, and respect `accessibilityReduceMotion`.
  - **Perceived latency**: Gate async spinners behind `150ms` (`LeadingIndicatorSlot` / `ProbingRevealPhase`, never stack double delays); virtualize large lists and throttle high-frequency progress updates.
- **Responsiveness & IA**:
  - **Optimistic UI (bounded)**: Apply instant UI updates only for pure local preferences; for OS permissions, invalid config drafts, launch gates, and destructive clears, stay pessimistic/truth-backed and roll back cleanly on failure.
  - **Graceful degradation**: Never crash, blank out, or erase last-known-good data when network, permissions, or `640pt` window width degrade; surface explicit offline/permission states and deterministic `.onGeometryChange` fallbacks.
  - **Progressive disclosure**: Keep primary surfaces single-line and clutter-free; defer mechanics to `HimalayaHelpPopoverTrigger`, deep inspection to `HimalayaSheetChrome`, and verbose errors to expandable `HimalayaErrorCardView`.
  - **Information scent**: Make outcomes predictable before clicking—unified module icons, `.help` + `.accessibilityLabel` on every icon-only button, format hints in placeholders, and explicit action verbs.
- **Concurrency, State & Verification**:
  - **Liveness**: Every in-flight async state must have a bounded path to completion or user-exposed `Cancel` (with explicit canceling teardown); zero infinite spinners or refresh livelocks.
  - **Deadlock freedom**: Model state lifecycles as explicit `enum` FSMs where every reachable state can progress or reset; never block `@MainActor` on background locks or re-enter actors in render/DisplayLink closures.
  - **Linearizability**: Stamp async operations with monotonic `runID`/`taskID`/`probeGeneration` and drop stale completions; serialize disk mutations via `FIFOPersistenceQueue` + `AtomicFileStore`.
  - **Vacuously true (anti-false-green)**: Enforce fail-closed defaults (never treat empty/untested/stale state as healthy or allowed), and require every scan/property test to assert non-empty target coverage and real side-effect invocations.
