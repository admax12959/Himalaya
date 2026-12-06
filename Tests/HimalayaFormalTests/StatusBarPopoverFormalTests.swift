import Testing
import HimalayaCore

@Suite("StatusBar Popover Lifecycle Formal FSM & Deduplication Verification")
struct StatusBarPopoverFormalTests {

    @Test("Exhaustive BFS reachability: every reachable state is deadlock-free and can settle back to .closed")
    func exhaustiveBFSReachabilityAndDeadlockFreedom() {
        // Abstract state space collapsing openID to bounded canonical IDs (0/1/2) and transient window (active/expired)
        struct AbstractState: Hashable {
            let kind: Int // 0 = closed, 1 = open, 2 = closing
            let hasTransientWindow: Bool
        }

        func abstract(_ machine: StatusBarPopoverLifecycleMachine, nowMs: UInt64) -> AbstractState {
            let kind: Int = switch machine.state {
            case .closed: 0
            case .open: 1
            case .closing: 2
            }
            let hasWindow: Bool
            if let closedAt = machine.lastTransientCloseMs,
               nowMs >= closedAt,
               nowMs - closedAt < StatusBarPopoverLifecycleMachine.transientCloseSuppressMs
            {
                hasWindow = true
            } else {
                hasWindow = false
            }
            return AbstractState(kind: kind, hasTransientWindow: hasWindow)
        }

        var visited: Set<AbstractState> = []
        var queue: [(StatusBarPopoverLifecycleMachine, UInt64)] = [(StatusBarPopoverLifecycleMachine(), 1000)]
        var transitionsExplored = 0

        while !queue.isEmpty {
            let (current, nowMs) = queue.removeFirst()
            let key = abstract(current, nowMs: nowMs)
            guard !visited.contains(key) else { continue }
            visited.insert(key)

            let activeID = current.activeOpenID ?? 1
            let events: [(StatusBarPopoverLifecycleMachine.Event, UInt64)] = [
                (.statusButtonClicked(nowMs: nowMs + 10), nowMs + 10),
                (.statusButtonClicked(nowMs: nowMs + 250), nowMs + 250),
                (.outsideClicked(nowMs: nowMs + 10), nowMs + 10),
                (.programmaticCloseRequested, nowMs + 10),
                (.popoverDidClose(openID: activeID, nowMs: nowMs + 10), nowMs + 10),
                (.popoverDidClose(openID: activeID + 99, nowMs: nowMs + 10), nowMs + 10),
                (.visibilityDisabled, nowMs + 10)
            ]

            for (event, nextNow) in events {
                var next = current
                _ = next.transition(event)
                transitionsExplored += 1

                // Liveness / deadlock-freedom invariant: from EVERY reachable state, visibilityDisabled MUST reach .closed.
                var resetCheck = next
                _ = resetCheck.transition(.visibilityDisabled)
                #expect(resetCheck.state == .closed, "Every reachable state must cleanly settle to .closed on visibilityDisabled")

                let nextKey = abstract(next, nowMs: nextNow)
                if !visited.contains(nextKey) {
                    queue.append((next, nextNow))
                }
            }
        }

        #expect(visited.count >= 4, "Anti-vacuous-truth: BFS must explore closed/open/closing and transient window states")
        #expect(transitionsExplored >= 28, "Anti-vacuous-truth: BFS must cover all event edges")
    }

    @Test("Anti-bounce guard suppresses immediate re-open within 180ms of transient dismiss, then allows clean re-open")
    func antiBounceSuppressesTransientDoubleBounce() {
        var machine = StatusBarPopoverLifecycleMachine()

        // 1. First click opens with openID = 1
        let openEffects = machine.transition(.statusButtonClicked(nowMs: 1_000))
        #expect(openEffects == [.openPopover(openID: 1)])
        #expect(machine.state == .open(openID: 1))

        // 2. macOS .transient closes on mouseDown at t = 2_000ms
        let closeEffects = machine.transition(.popoverDidClose(openID: 1, nowMs: 2_000))
        #expect(closeEffects == [.releaseHostingTree])
        #expect(machine.state == .closed)

        // 3. leftMouseUp fires togglePopover 45ms later (< 180ms) -> MUST suppress re-open!
        let bounceEffects = machine.transition(.statusButtonClicked(nowMs: 2_045))
        #expect(bounceEffects.isEmpty, "Immediate click within 180ms after transient close must not bounce popover back open")
        #expect(machine.state == .closed)

        // 4. Subsequent intentional click opens cleanly with monotonic openID = 2
        let reopenEffects = machine.transition(.statusButtonClicked(nowMs: 2_250))
        #expect(reopenEffects == [.openPopover(openID: 2)])
        #expect(machine.state == .open(openID: 2))
    }

    @Test("Stale popoverDidClose from earlier openID cannot tear down newly opened popover")
    func stalePopoverDidCloseIsIgnored() {
        var machine = StatusBarPopoverLifecycleMachine()
        #expect(machine.transition(.statusButtonClicked(nowMs: 100)) == [.openPopover(openID: 1)])
        #expect(machine.transition(.programmaticCloseRequested) == [.closePopover(openID: 1), .releaseHostingTree])
        // Reopen before delayed didClose(openID: 1) arrives
        #expect(machine.transition(.statusButtonClicked(nowMs: 300)) == [.closePopover(openID: 1), .openPopover(openID: 2)])
        #expect(machine.state == .open(openID: 2))

        // Late delegate callback for openID: 1 arrives -> MUST be dropped!
        let staleEffects = machine.transition(.popoverDidClose(openID: 1, nowMs: 310))
        #expect(staleEffects.isEmpty)
        #expect(machine.state == .open(openID: 2))

        // Real close for openID: 2 settles cleanly
        let realClose = machine.transition(.popoverDidClose(openID: 2, nowMs: 500))
        #expect(realClose == [.releaseHostingTree])
        #expect(machine.state == .closed)
    }

    @Test("Adversarial 500-cycle rapid toggle/outside-click fuzzing preserves monotonic openID and clean closure")
    func rapidToggleAdversarialStress() {
        var machine = StatusBarPopoverLifecycleMachine()
        var now: UInt64 = 1_000
        var lastOpenID: UInt64 = 0
        var openCount = 0

        for step in 0..<500 {
            now += (step % 3 == 0) ? 200 : 30
            let effects: [StatusBarPopoverLifecycleMachine.Effect]
            switch step % 5 {
            case 0:
                effects = machine.transition(.statusButtonClicked(nowMs: now))
            case 1:
                effects = machine.transition(.outsideClicked(nowMs: now))
            case 2:
                let id = machine.activeOpenID ?? 0
                effects = machine.transition(.popoverDidClose(openID: id, nowMs: now))
            case 3:
                effects = machine.transition(.programmaticCloseRequested)
            default:
                effects = machine.transition(.visibilityDisabled)
            }
            for effect in effects {
                if case .openPopover(let id) = effect {
                    #expect(id > lastOpenID, "openID must remain strictly monotonic")
                    lastOpenID = id
                    openCount += 1
                }
            }
        }

        _ = machine.transition(.visibilityDisabled)
        #expect(machine.state == .closed)
        #expect(openCount >= 50, "Anti-vacuous-truth: fuzz loop must execute many real open cycles")
    }

    @Test("StatusBarAppearanceKey and StatusBarBadgeCacheKey enforce exact equality deduplication")
    func appearanceAndBadgeCacheKeys() {
        let a = StatusBarAppearanceKey(
            severity: .warning,
            primaryCause: .highLatency,
            shortTag: nil,
            isDarkMenuBar: true,
            language: .zhHans
        )
        let b = StatusBarAppearanceKey(
            severity: .warning,
            primaryCause: .highLatency,
            shortTag: nil,
            isDarkMenuBar: true,
            language: .zhHans
        )
        let darkSwitched = StatusBarAppearanceKey(
            severity: .warning,
            primaryCause: .highLatency,
            shortTag: nil,
            isDarkMenuBar: false,
            language: .zhHans
        )
        let langSwitched = StatusBarAppearanceKey(
            severity: .warning,
            primaryCause: .highLatency,
            shortTag: nil,
            isDarkMenuBar: true,
            language: .en
        )

        #expect(a == b)
        #expect(a != darkSwitched)
        #expect(a != langSwitched)

        let badgeKeys: Set<StatusBarBadgeCacheKey> = [
            StatusBarBadgeCacheKey(tone: .warning, isDarkMenuBar: false),
            StatusBarBadgeCacheKey(tone: .warning, isDarkMenuBar: true),
            StatusBarBadgeCacheKey(tone: .critical, isDarkMenuBar: false),
            StatusBarBadgeCacheKey(tone: .critical, isDarkMenuBar: true)
        ]
        #expect(badgeKeys.count == 4)
    }
}
