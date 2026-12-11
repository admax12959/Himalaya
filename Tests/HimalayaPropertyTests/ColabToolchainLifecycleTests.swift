import AppKit
import Darwin
import Foundation
import os
import Testing
import HimalayaCore
import HimalayaDesign
@testable import HimalayaInfra
@testable import HimalayaFeatures

// MARK: - Shared fixtures (pure; nothing here touches the host: no Terminal, no network, no Keychain)

private enum TC {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let uvPath = "/u/.local/bin/uv"

    static func report(
        colab: String? = "/u/.local/bin/colab", python: String? = "/u/tools/google-colab-cli/bin/python",
        version: String? = "0.8.0", source: ColabToolchainInstallSource = .uvManaged,
        pySocks: Bool = true, missing: [String] = [], keyringAvailable: Bool = true, keyringTimedOut: Bool = false,
        uv: String? = TC.uvPath, compat: ColabToolchainCompatibility? = nil
    ) -> ComputeToolchainReport {
        ComputeToolchainReport(
            colabExecutablePath: colab, cliPythonPath: python, colabVersion: version, hasPySocks: pySocks,
            cloudflaredPath: nil, sshKeyStatus: .ed25519Ready, isKeyringAvailable: keyringAvailable,
            missingBridgeSymbols: missing, installSource: source, isKeyringTimedOut: keyringTimedOut,
            uvExecutablePath: uv, uvVersion: uv == nil ? nil : "0.5.11", compatibility: compat
        )
    }

    static func installed(_ version: String = "0.8.0", source: ColabToolchainInstallSource = .uvManaged,
                          colab: String = "/u/.local/bin/colab", keyringAvailable: Bool = true, keyringTimedOut: Bool = false) -> ComputeToolchainReport {
        report(colab: colab, version: version, source: source, keyringAvailable: keyringAvailable, keyringTimedOut: keyringTimedOut)
    }

    static func notInstalled(uv: Bool = false, keyringAvailable: Bool = true, keyringTimedOut: Bool = false) -> ComputeToolchainReport {
        report(colab: nil, python: nil, version: nil, source: .unknown, keyringAvailable: keyringAvailable, keyringTimedOut: keyringTimedOut, uv: uv ? uvPath : nil)
    }

    static func snapshot(_ runID: String, _ op: ColabToolchainOperationKind, step: Int, states: [String]? = nil, exit: Int? = nil,
                         failure: ColabToolchainFailureCode? = nil, uvSkipped: Bool = false, uvRemaining: Int? = nil) -> ColabToolchainProgressSnapshot {
        ColabToolchainProgressSnapshot(runID: runID, operation: op.tag, step: step, totalSteps: op.totalSteps, stepStates: states,
                                       exitCode: exit, failureCode: failure, uvWasSkipped: uvSkipped, uvToolsRemainingCount: uvRemaining, updatedAt: t0)
    }

    /// `[.install, .reinstallAfterUninstall, .upgrade, .switchToCompatible, .repair, .uninstall(false), .uninstall(true)]`.
    static let allOperations: [ColabToolchainOperationKind] = [
        .install, .reinstallAfterUninstall, .upgrade(targetVersion: "0.8.0"), .switchToCompatible(targetVersion: "0.8.0"),
        .repair, .uninstall(purgeAccounts: false), .uninstall(purgeAccounts: true),
    ]
}

private extension ColabToolchainSetupMachine {
    var isRunning: Bool { if case .running = canvas { true } else { false } }
    var runningSteps: [ColabToolchainStepStatus]? { if case .running(_, _, let s, _, _, _, _, _) = canvas { s } else { nil } }
    var runningOKProbes: Int? { if case .running(_, _, _, _, let ok, _, _, _) = canvas { ok } else { nil } }
    var runningExit: Int? { if case .running(_, _, _, _, _, _, let e, _) = canvas { e } else { nil } }
    var runningRunID: String? { if case .running(let id, _, _, _, _, _, _, _) = canvas { id } else { nil } }
    var failedCode: ColabToolchainFailureCode? { if case .failed(_, let c, _) = canvas { c } else { nil } }
    var isReady: Bool { if case .ready = canvas { true } else { false } }
    var readyKeychainACLNeeded: Bool? { if case .ready(_, _, _, _, _, let k) = canvas { k } else { nil } }

    struct Done: Equatable {
        let operation: ColabToolchainOperationKind
        let recovered: String?
        let hasActiveAccount: Bool
        let keychainACLNeeded: Bool
        let uvHint: Bool
        let didPurge: Bool
    }

    var done: Done? {
        if case .completed(let op, let rec, let active, let acl, let hint, let purged) = canvas {
            Done(operation: op, recovered: rec, hasActiveAccount: active, keychainACLNeeded: acl, uvHint: hint, didPurge: purged)
        } else { nil }
    }

    var installFlags: (isReinstall: Bool, uvPresent: Bool)? {
        if case .install(let r, let uv) = canvas { (r, uv) } else { nil }
    }

    var confirm: (purge: Bool, purging: Bool, error: ColabToolchainFailureCode?, purged: Bool, emails: [String])? {
        if case .confirmUninstall(let p, let e, let purging, let err, let purged) = canvas { (p, purging, err, purged, e) } else { nil }
    }
}


/// `#expect` wraps its expression in a closure, which cannot call mutating members of a local `var`; evaluate first, assert here.
private func check(_ condition: Bool, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(condition, comment, sourceLocation: sourceLocation)
}

// MARK: - 1. Core: ColabToolchainSetupMachine

@Suite("Colab Toolchain Setup Machine · Core FSM invariants")
struct ColabToolchainSetupMachineTests {

    // MARK: Install

    @Test("01. First install runs 3 steps; uvWasSkipped true/false is reflected step-by-step and only a verified probe completes it")
    func firstInstallThreeStepsWithAndWithoutUVSkip() {
        var visited = 0
        for skipped in [false, true] {
            var m = ColabToolchainSetupMachine(report: TC.notInstalled(uv: skipped), now: TC.t0)
            #expect(m.installFlags?.isReinstall == false)
            #expect(m.installFlags?.uvPresent == skipped)
            check(m.begin(.install, runID: "inst-1", now: TC.t0, logPath: "/tmp/colab-setup.log"))
            #expect(m.runningSteps == [.active, .pending, .pending])

            let first = skipped ? "skipped" : "done"
            check(m.apply(TC.snapshot("inst-1", .install, step: 2, states: [first, "active", "pending"], uvSkipped: skipped)))
            #expect(m.runningSteps == [skipped ? .skipped : .done, .active, .pending])
            #expect(m.hasObservedProgress)

            // Nothing is green until the terminal reports exit 0 (a live terminal was observed).
            check(m.reportProbe(runID: "inst-1", report: TC.installed(), activeAccountEmail: nil))
            #expect(m.isRunning && m.done == nil)

            check(m.apply(TC.snapshot("inst-1", .install, step: 4, states: [first, "done", "done"], exit: 0, uvSkipped: skipped)))
            #expect(m.runningSteps == [skipped ? .skipped : .done, .done, .done])
            #expect(m.runningExit == 0)
            check(m.reportProbe(runID: "inst-1", report: TC.installed(), activeAccountEmail: nil))
            #expect(m.done?.operation == .install)
            #expect(m.done?.hasActiveAccount == false)
            visited += 1
        }
        #expect(visited == 2)
    }

    @Test("02. Snapshot without stepStates falls back to a monotonic step cursor; finished marks every step done")
    func snapshotStepCursorFallback() {
        var m = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
        check(m.begin(.install, runID: "r", now: TC.t0))
        check(m.apply(TC.snapshot("r", .install, step: 2)))
        #expect(m.runningSteps == [.done, .active, .pending])
        check(m.apply(TC.snapshot("r", .install, step: 3)))
        #expect(m.runningSteps == [.done, .done, .active])
        check(m.apply(TC.snapshot("r", .install, step: 4, exit: 0)))
        #expect(m.runningSteps == [.done, .done, .done])
        // A malformed stepStates array (wrong length / unknown token) must be ignored, never trusted.
        var bad = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
        check(bad.begin(.install, runID: "r", now: TC.t0))
        check(bad.apply(TC.snapshot("r", .install, step: 1, states: ["done", "bogus", "pending"])))
        #expect(bad.runningSteps == [.active, .pending, .pending])
    }

    @Test("03. Install without any observed terminal progress needs two consecutive passing probes; a failing probe resets the streak")
    func installProbeStreakWithoutObservedProgress() {
        var m = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
        check(m.begin(.install, runID: "r", now: TC.t0))
        check(m.reportProbe(runID: "r", report: TC.installed(), activeAccountEmail: nil))
        #expect(m.runningOKProbes == 1 && m.isRunning)
        check(m.reportProbe(runID: "r", report: TC.notInstalled(), activeAccountEmail: nil))
        #expect(m.runningOKProbes == 0 && m.isRunning)
        check(m.reportProbe(runID: "r", report: TC.installed(), activeAccountEmail: nil))
        #expect(m.runningOKProbes == 1 && m.done == nil)
        check(m.reportProbe(runID: "r", report: TC.installed(), activeAccountEmail: nil))
        #expect(m.done?.operation == .install)
    }

    @Test("04. Snapshot failure codes and non-zero exits map to .failed; exit 0 with an unhealthy probe is .verificationFailed (never green)")
    func failureMappingAndVerificationFailed() {
        var a = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
        check(a.begin(.install, runID: "r", now: TC.t0))
        check(a.apply(TC.snapshot("r", .install, step: 2, failure: .networkUnreachable)))
        #expect(a.failedCode == .networkUnreachable)

        var b = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
        check(b.begin(.install, runID: "r", now: TC.t0))
        check(b.apply(TC.snapshot("r", .install, step: 2, exit: 7)))
        #expect(b.failedCode == .cliInstallFailed)

        var c = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
        check(c.openUninstall(accountEmails: []))
        check(c.begin(.uninstall(purgeAccounts: false), runID: "u", now: TC.t0))
        check(c.apply(TC.snapshot("u", .uninstall(purgeAccounts: false), step: 2, exit: 1)))
        #expect(c.failedCode == .uninstallFailed)

        var d = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
        check(d.begin(.install, runID: "r", now: TC.t0))
        check(d.apply(TC.snapshot("r", .install, step: 4, exit: 0)))
        check(d.reportProbe(runID: "r", report: TC.report(missing: ["colab_cli.client:Client.unassign"]), activeAccountEmail: nil))
        #expect(d.failedCode == .verificationFailed)
    }

    // MARK: Upgrade / switch

    @Test("05. Upgrade & switch-to-compatible demand the exact target version (matrix of 2 targets x 3 probe versions)")
    func upgradeAndSwitchRequireExactTargetVersion() {
        let targets = ["0.8.0", "0.8.1"], probes = ["0.8.0", "0.8.1", "0.8.2"]
        var matches = 0, mismatches = 0
        let makers: [(String) -> ColabToolchainOperationKind] = [
            { ColabToolchainOperationKind.upgrade(targetVersion: $0) },
            { ColabToolchainOperationKind.switchToCompatible(targetVersion: $0) },
        ]
        for makeOp in makers {
            for target in targets {
                for probe in probes {
                    let op = makeOp(target)
                    var m = ColabToolchainSetupMachine(report: TC.installed("0.7.5"), now: TC.t0)   // updateAvailable → .needsAction
                    #expect(!m.isReady)
                    check(m.begin(op, runID: "r", now: TC.t0))
                    #expect(m.runningSteps?.count == 2)
                    check(m.apply(TC.snapshot("r", op, step: 3, exit: 0)))
                    check(m.reportProbe(runID: "r", report: TC.installed(probe), activeAccountEmail: nil))
                    if target == probe { #expect(m.done?.operation == op); matches += 1 }
                    else { #expect(m.failedCode == .verificationFailed); #expect(m.done == nil); mismatches += 1 }
                }
            }
        }
        #expect(matches == 4 && mismatches == 8)
    }

    @Test("06. Switch back from an incompatible 0.9.0: probe still on 0.9.0 / below target / PySocks-missing never completes")
    func switchBackFromIncompatibleFailsClosed() {
        let op = ColabToolchainOperationKind.switchToCompatible(targetVersion: "0.8.0")
        let stillBad: [ComputeToolchainReport] = [
            TC.installed("0.9.0"), TC.installed("0.7.9"),
            TC.report(version: "0.8.0", compat: .missingPySocks),
            TC.report(version: "0.8.0", missing: ["colab_cli.state:StateStore"]),
        ]
        for bad in stillBad {
            var m = ColabToolchainSetupMachine(report: TC.installed("0.9.0"), now: TC.t0)
            check(m.begin(op, runID: "r", now: TC.t0))
            check(m.apply(TC.snapshot("r", op, step: 3, exit: 0)))
            check(m.reportProbe(runID: "r", report: bad, activeAccountEmail: nil))
            #expect(m.failedCode == .verificationFailed)
        }
        var ok = ColabToolchainSetupMachine(report: TC.installed("0.9.0"), now: TC.t0)
        check(ok.begin(op, runID: "r", now: TC.t0))
        check(ok.apply(TC.snapshot("r", op, step: 3, exit: 0)))
        check(ok.reportProbe(runID: "r", report: TC.installed("0.8.0"), activeAccountEmail: nil))
        #expect(ok.done?.operation == op)
        // Mid-run (exit unknown) a mismatching probe only keeps waiting; it neither completes nor fails.
        var waiting = ColabToolchainSetupMachine(report: TC.installed("0.9.0"), now: TC.t0)
        check(waiting.begin(op, runID: "r", now: TC.t0))
        check(waiting.reportProbe(runID: "r", report: TC.installed("0.9.0"), activeAccountEmail: nil))
        #expect(waiting.isRunning && waiting.runningOKProbes == 0)
    }

    // MARK: Repair (4s false-green guard)

    @Test("07. .repair never turns green from stale on-disk 0.8.0 probes; only exit == 0 plus a passing probe completes it")
    func repairBlocksFourSecondFalseGreen() {
        var m = ColabToolchainSetupMachine(report: TC.installed("0.8.0"), now: TC.t0)
        #expect(m.isReady)
        check(m.begin(.repair, runID: "rep", now: TC.t0))
        var accepted = 0
        for i in 1...12 {
            check(m.reportProbe(runID: "rep", report: TC.installed("0.8.0"), activeAccountEmail: "a@x.com"))
            accepted += 1
            #expect(m.isRunning, "probe #\(i) must not complete a live repair")
            #expect(m.done == nil)
            #expect(m.runningOKProbes == i)
        }
        #expect(accepted == 12)
        // Terminal alive but not finished: still no completion, no matter how many probes agree.
        check(m.apply(TC.snapshot("rep", .repair, step: 1, states: ["active", "pending"])))
        for _ in 0..<5 { check(m.reportProbe(runID: "rep", report: TC.installed("0.8.0"), activeAccountEmail: nil)) }
        #expect(m.isRunning && m.done == nil)
        // Finish line.
        check(m.apply(TC.snapshot("rep", .repair, step: 3, states: ["done", "done"], exit: 0)))
        check(m.reportProbe(runID: "rep", report: TC.installed("0.8.0"), activeAccountEmail: "a@x.com"))
        #expect(m.done?.operation == .repair)
        #expect(m.done?.recovered == nil, "repair never claims a recovered sign-in")
    }

    @Test("08. Any run that has observed terminal progress (upgrade, install) also requires exit 0; hasObservedProgress resets per run")
    func observedProgressRequiresExitZero() {
        let op = ColabToolchainOperationKind.upgrade(targetVersion: "0.8.0")
        var m = ColabToolchainSetupMachine(report: TC.installed("0.7.5"), now: TC.t0)
        check(m.begin(op, runID: "a", now: TC.t0))
        #expect(!m.hasObservedProgress)
        check(m.apply(TC.snapshot("a", op, step: 1)))
        #expect(m.hasObservedProgress)
        for _ in 0..<6 { check(m.reportProbe(runID: "a", report: TC.installed("0.8.0"), activeAccountEmail: nil)) }
        #expect(m.isRunning && m.done == nil)
        check(m.cancel())
        check(m.begin(op, runID: "b", now: TC.t0))
        #expect(!m.hasObservedProgress, "a new run starts without inherited observation state")
    }

    // MARK: Uninstall L1 → reinstall

    @Test("09. L1 uninstall keeps the sign-in; returnToOverview enters reinstall mode and the reinstall recovers the account")
    func l1UninstallThenReinstallRecoversLogin() {
        var m = ColabToolchainSetupMachine(report: TC.installed(source: .uvManaged), now: TC.t0)
        check(m.openUninstall(accountEmails: ["a@x.com"]))
        #expect(m.confirm?.purge == false && m.confirm?.emails == ["a@x.com"] && m.confirm?.purged == false)
        check(!m.begin(.uninstall(purgeAccounts: true), runID: "x", now: TC.t0), "L2 must not start from an L1 confirmation")
        let l1 = ColabToolchainOperationKind.uninstall(purgeAccounts: false)
        check(m.begin(l1, runID: "u1", now: TC.t0))
        #expect(m.runningSteps?.count == 2)
        check(m.apply(TC.snapshot("u1", l1, step: 3, exit: 0, uvRemaining: 2)))
        check(m.reportProbe(runID: "u1", report: TC.notInstalled(uv: true), activeAccountEmail: "a@x.com", uvInstalledByHimalaya: true))
        #expect(m.done == .init(operation: l1, recovered: nil, hasActiveAccount: true, keychainACLNeeded: false, uvHint: false, didPurge: false))
        #expect(m.lastUninstallPurgedAccounts == false)

        check(m.returnToOverview(report: TC.notInstalled(uv: true), now: TC.t0))
        #expect(m.installFlags?.isReinstall == true && m.installFlags?.uvPresent == true)
        let re = ColabToolchainOperationKind.reinstallAfterUninstall
        check(m.begin(re, runID: "re1", now: TC.t0))
        #expect(m.runningSteps?.count == 3)
        check(m.apply(TC.snapshot("re1", re, step: 4, exit: 0, uvSkipped: true)))
        check(m.reportProbe(runID: "re1", report: TC.installed(), activeAccountEmail: "a@x.com"))
        #expect(m.done == .init(operation: re, recovered: "a@x.com", hasActiveAccount: true, keychainACLNeeded: false, uvHint: false, didPurge: false))
        #expect(m.lastUninstallPurgedAccounts == nil)
    }

    // MARK: Uninstall L2 → reinstall

    @Test("10. L2 refuses the terminal until the in-app purge succeeded; a failed purge blocks it; success unlocks it")
    func l2PurgeGatesTerminalLaunch() {
        let l2 = ColabToolchainOperationKind.uninstall(purgeAccounts: true)
        var m = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
        check(m.openUninstall(accountEmails: ["a@x.com", "b@x.com"]))
        check(m.setPurgeAccounts(true))
        check(!m.begin(l2, runID: "t0", now: TC.t0), "accountsPurged == false must refuse the L2 terminal")
        check(!m.beginPurge(runID: ""), "an empty purge runID is rejected")
        check(m.beginPurge(runID: "p1"))
        #expect(m.confirm?.purging == true)
        check(!m.setPurgeAccounts(false), "toggle is frozen while purging")
        check(!m.begin(l2, runID: "t1", now: TC.t0), "no terminal while the purge is in flight")
        check(!m.finishPurge(runID: "stale", error: nil))
        #expect(m.confirm?.purging == true)

        check(m.finishPurge(runID: "p1", error: .accountPurgeFailed))
        #expect(m.confirm?.error == .accountPurgeFailed && m.confirm?.purged == false && m.confirm?.purging == false)
        check(!m.begin(l2, runID: "t2", now: TC.t0), "finishPurge(error:) must keep the terminal blocked")
        check(!m.finishPurge(runID: "p1", error: nil), "a purge result is consumed exactly once")

        check(m.beginPurge(runID: "p2"), "retry is allowed after a failure")
        check(m.finishPurge(runID: "p2", error: nil))
        #expect(m.confirm?.purged == true && m.confirm?.error == nil)
        check(!m.setPurgeAccounts(false), "an executed purge can never be toggled back")
        check(!m.beginPurge(runID: "p3"))
        check(m.begin(l2, runID: "t3", now: TC.t0))
    }

    @Test("11. cancel() aborts an in-flight purge with .cancelled and drops the late purge completion")
    func cancelAbortsInFlightPurge() {
        var m = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
        check(m.openUninstall(accountEmails: ["a@x.com"]))
        check(m.setPurgeAccounts(true))
        check(m.beginPurge(runID: "p"))
        check(m.cancel())
        #expect(m.confirm?.error == .cancelled && m.confirm?.purging == false && m.confirm?.purged == false)
        check(!m.finishPurge(runID: "p", error: nil), "late completion of a cancelled purge is stale")
        #expect(m.confirm?.purged == false)
        check(!m.cancel(), "nothing left to cancel")
    }

    @Test("12. L2 uninstall → reinstall: no login to recover, hasActiveAccount == false hands over to OAuth, didPurgeAccounts is carried")
    func l2UninstallThenReinstallRequiresFreshLogin() {
        let l2 = ColabToolchainOperationKind.uninstall(purgeAccounts: true)
        var m = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
        check(m.openUninstall(accountEmails: ["a@x.com"]))
        check(m.setPurgeAccounts(true))
        check(m.beginPurge(runID: "p"))
        check(m.finishPurge(runID: "p", error: nil))
        check(m.begin(l2, runID: "u2", now: TC.t0))
        check(m.apply(TC.snapshot("u2", l2, step: 3, exit: 0, uvRemaining: 0)))
        check(m.reportProbe(runID: "u2", report: TC.notInstalled(uv: true), activeAccountEmail: nil))
        #expect(m.done == .init(operation: l2, recovered: nil, hasActiveAccount: false, keychainACLNeeded: false, uvHint: false, didPurge: true))
        #expect(m.lastUninstallPurgedAccounts == true)

        check(m.returnToOverview(report: TC.notInstalled(uv: true), now: TC.t0))
        #expect(m.installFlags?.isReinstall == true)
        let re = ColabToolchainOperationKind.reinstallAfterUninstall
        check(m.begin(re, runID: "re2", now: TC.t0))
        check(m.apply(TC.snapshot("re2", re, step: 4, exit: 0)))
        // Even if a stale credential showed up, a purged sign-in is never "recovered".
        check(m.reportProbe(runID: "re2", report: TC.installed(), activeAccountEmail: "ghost@x.com"))
        #expect(m.done?.recovered == nil)
        #expect(m.done?.didPurge == true)

        // A machine restored in "reinstall after L2" mode (public restoring initializer) behaves identically.
        var fresh = ColabToolchainSetupMachine(canvas: .install(isReinstallAfterUninstall: true, uvAlreadyPresent: true), lastUninstallPurgedAccounts: true)
        check(fresh.begin(re, runID: "re3", now: TC.t0))
        check(fresh.apply(TC.snapshot("re3", re, step: 4, exit: 0)))
        check(fresh.reportProbe(runID: "re3", report: TC.installed(), activeAccountEmail: nil))
        #expect(fresh.done == .init(operation: re, recovered: nil, hasActiveAccount: false, keychainACLNeeded: false, uvHint: false, didPurge: true))
    }

    // MARK: L3 uv hint

    @Test("13. showUVManualCleanupHint truth table: only (uninstall && uvByHimalaya && !homebrew && remaining == 0)")
    func l3UVManualCleanupHintTruthTable() {
        var total = 0, trueCount = 0
        let remainings: [Int?] = [nil, 0, 1, 3]
        for purge in [false, true] {
            let op = ColabToolchainOperationKind.uninstall(purgeAccounts: purge)
            for byHimalaya in [false, true] {
                for brew in [false, true] {
                    for remaining in remainings {
                        var m = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
                        check(m.openUninstall(accountEmails: []))
                        if purge { check(m.setPurgeAccounts(true)); check(m.beginPurge(runID: "p")); check(m.finishPurge(runID: "p", error: nil)) }
                        check(m.begin(op, runID: "u", now: TC.t0))
                        check(m.apply(TC.snapshot("u", op, step: 3, exit: 0, uvRemaining: remaining)))
                        check(m.reportProbe(runID: "u", report: TC.notInstalled(uv: true), activeAccountEmail: nil, uvInstalledByHimalaya: byHimalaya, uvIsHomebrewManaged: brew))
                        let expected = byHimalaya && !brew && remaining == 0
                        #expect(m.done?.uvHint == expected, "purge=\(purge) himalaya=\(byHimalaya) brew=\(brew) remaining=\(String(describing: remaining))")
                        total += 1; if m.done?.uvHint == true { trueCount += 1 }
                    }
                }
            }
        }
        #expect(total == 32 && trueCount == 2, "exactly one true cell per uninstall level")
    }

    @Test("14. The uv hint is never shown for non-uninstall operations, even with every uv condition satisfied")
    func uvHintNeverForInstallOperations() {
        for op in TC.allOperations where !op.isUninstall {
            var m: ColabToolchainSetupMachine
            switch op {
            case .install, .reinstallAfterUninstall: m = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
            default: m = ColabToolchainSetupMachine(report: TC.installed("0.8.0"), now: TC.t0)
            }
            check(m.begin(op, runID: "r", now: TC.t0))
            check(m.apply(TC.snapshot("r", op, step: 4, exit: 0, uvRemaining: 0)))
            check(m.reportProbe(runID: "r", report: TC.installed(), activeAccountEmail: nil, uvInstalledByHimalaya: true, uvIsHomebrewManaged: false))
            #expect(m.done?.uvHint == false, "\(op.tag)")
        }
    }

    // MARK: Dual install

    @Test("15. Dual `colab`: uninstall passes only if previousSource ∈ {uv,pipx} && exit == 0 && installSource changed (full 5x2x5 matrix)")
    func dualInstallUninstallVerdictMatrix() {
        let sources: [ColabToolchainInstallSource] = [.uvManaged, .pipx, .externalManaged, .customPath, .unknown]
        let l1 = ColabToolchainOperationKind.uninstall(purgeAccounts: false)
        var completed = 0, failed = 0, waiting = 0
        for previous in sources {
            for exit in [nil, 0] as [Int?] {
                for after in sources {
                    var m = ColabToolchainSetupMachine(report: TC.installed(source: previous), now: TC.t0)
                    #expect(m.isReady)
                    check(m.openUninstall(accountEmails: []))
                    #expect(m.previousSource == previous)
                    check(m.begin(l1, runID: "u", now: TC.t0))
                    if let exit { check(m.apply(TC.snapshot("u", l1, step: 3, exit: exit))) }
                    // Another (Homebrew) `colab` is left behind on the PATH.
                    check(m.reportProbe(runID: "u", report: TC.installed(source: after, colab: "/opt/homebrew/bin/colab"), activeAccountEmail: nil))
                    let shouldPass = exit == 0 && (previous == .uvManaged || previous == .pipx) && after != previous
                    if shouldPass { #expect(m.done?.operation == l1); completed += 1 }
                    else if exit == 0 { #expect(m.failedCode == .verificationFailed); failed += 1 }
                    else { #expect(m.isRunning && m.done == nil && m.runningOKProbes == 0); waiting += 1 }
                }
            }
        }
        // uv/pipx x exit 0 x 4 changed sources = 8 passes; 25 exit-0 combos total; 25 exit-less combos.
        #expect(completed == 8 && failed == 17 && waiting == 25)
    }

    @Test("16. Uninstall with nothing left on disk passes without an exit code (no previous-source dependency)")
    func uninstallPassesWhenNothingRemains() {
        let l1 = ColabToolchainOperationKind.uninstall(purgeAccounts: false)
        var m = ColabToolchainSetupMachine(report: TC.installed(source: .customPath), now: TC.t0)
        check(m.openUninstall(accountEmails: []))
        check(m.begin(l1, runID: "u", now: TC.t0))
        check(m.reportProbe(runID: "u", report: TC.notInstalled(), activeAccountEmail: nil))
        #expect(m.runningOKProbes == 1)
        check(m.reportProbe(runID: "u", report: TC.notInstalled(), activeAccountEmail: nil))
        #expect(m.done?.operation == l1)
    }

    // MARK: Keychain ACL amber state

    @Test("17. keychainACLNeeded: timed-out OR unavailable keyring is amber on .ready and non-uninstall .completed; never after an uninstall")
    func keychainACLAmberTruthTable() {
        var cells = 0, amber = 0
        for timedOut in [false, true] {
            for available in [true, false] {
                let expected = timedOut || !available
                // .ready
                let ready = ColabToolchainSetupMachine(report: TC.installed(keyringAvailable: available, keyringTimedOut: timedOut), now: TC.t0)
                #expect(ready.readyKeychainACLNeeded == expected, "ready timedOut=\(timedOut) available=\(available)")
                // non-uninstall completed
                var rep = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
                check(rep.begin(.repair, runID: "r", now: TC.t0))
                check(rep.apply(TC.snapshot("r", .repair, step: 3, exit: 0)))
                check(rep.reportProbe(runID: "r", report: TC.installed(keyringAvailable: available, keyringTimedOut: timedOut), activeAccountEmail: nil))
                #expect(rep.done?.keychainACLNeeded == expected, "repair completed timedOut=\(timedOut) available=\(available)")
                // uninstall completed: always false
                let l1 = ColabToolchainOperationKind.uninstall(purgeAccounts: false)
                var un = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
                check(un.openUninstall(accountEmails: []))
                check(un.begin(l1, runID: "u", now: TC.t0))
                check(un.apply(TC.snapshot("u", l1, step: 3, exit: 0)))
                check(un.reportProbe(runID: "u", report: TC.notInstalled(keyringAvailable: available, keyringTimedOut: timedOut), activeAccountEmail: nil))
                #expect(un.done?.keychainACLNeeded == false)
                cells += 1; if expected { amber += 1 }
            }
        }
        #expect(cells == 4 && amber == 3)
    }

    // MARK: Linearizability & liveness

    @Test("18. Stale runID callbacks (probe / snapshot / failure) are ignored after cancel + restart; the new run is unaffected")
    func staleRunIDCallbacksAreDropped() {
        var m = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
        check(m.begin(.install, runID: "A", now: TC.t0))
        check(m.cancel())
        #expect(m.failedCode == .cancelled)
        check(!m.begin(.repair, runID: "X", now: TC.t0), "a failed canvas may only retry the same operation")
        check(m.begin(.install, runID: "B", now: TC.t0))

        check(!m.reportProbe(runID: "A", report: TC.installed(), activeAccountEmail: nil))
        check(!m.apply(TC.snapshot("A", .install, step: 4, exit: 0)))
        check(!m.reportFailure(runID: "A", code: .terminalLaunchFailed))
        #expect(m.runningRunID == "B" && m.runningOKProbes == 0 && m.runningExit == nil)
        // A snapshot for another operation of the same run id is equally foreign.
        check(!m.apply(TC.snapshot("B", .repair, step: 2, exit: 0)))
        #expect(m.runningExit == nil)

        check(m.reportFailure(runID: "B", code: .terminalLaunchFailed))
        #expect(m.failedCode == .terminalLaunchFailed)
        // Late callbacks after a terminal state are dropped too.
        check(!m.reportProbe(runID: "B", report: TC.installed(), activeAccountEmail: nil))
        check(!m.apply(TC.snapshot("B", .install, step: 4, exit: 0)))
        #expect(m.failedCode == .terminalLaunchFailed)
        check(!m.begin(.install, runID: "", now: TC.t0), "empty run identifiers are rejected")
    }

    @Test("19. cancel() leaves the running state from every operation; tick(now:) fails a 900s-old run with .timedOut (boundary exact)")
    func cancelAndTickGuaranteeLiveness() {
        var exited = 0
        for op in TC.allOperations {
            var m: ColabToolchainSetupMachine
            switch op {
            case .install, .reinstallAfterUninstall: m = ColabToolchainSetupMachine(report: TC.notInstalled(), now: TC.t0)
            case .uninstall(let purge):
                m = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
                check(m.openUninstall(accountEmails: []))
                if purge { check(m.setPurgeAccounts(true)); check(m.beginPurge(runID: "p")); check(m.finishPurge(runID: "p", error: nil)) }
            default: m = ColabToolchainSetupMachine(report: TC.installed("0.8.0"), now: TC.t0)
            }
            var timed = m
            check(m.begin(op, runID: "r", now: TC.t0))
            #expect(m.isRunning)
            check(m.cancel())
            #expect(m.failedCode == .cancelled && !m.isRunning)
            exited += 1

            check(timed.begin(op, runID: "r", now: TC.t0))
            check(!timed.tick(now: TC.t0.addingTimeInterval(899.9)))
            #expect(timed.isRunning)
            check(timed.tick(now: TC.t0.addingTimeInterval(Double(ColabToolchainPolicy.maxWaitingDurationSeconds))))
            #expect(timed.failedCode == .timedOut)
            check(!timed.tick(now: TC.t0.addingTimeInterval(5_000)), "tick is a no-op outside .running")
        }
        #expect(exited == 7)
        #expect(ColabToolchainPolicy.maxWaitingDurationSeconds == 900)
    }

    @Test("20. refresh() never yanks running / completed / confirm pages; returnToOverview() never leaves a running canvas")
    func passiveRefreshIsNonDestructive() {
        var m = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
        check(m.refresh(report: TC.installed("0.7.5"), now: TC.t0), "ready/needsAction refresh is allowed")
        #expect(!m.isReady)

        check(m.openUninstall(accountEmails: ["a@x.com"]))
        let confirm = m.canvas
        check(!m.refresh(report: TC.notInstalled(), now: TC.t0))
        #expect(m.canvas == confirm)

        let l1 = ColabToolchainOperationKind.uninstall(purgeAccounts: false)
        check(m.begin(l1, runID: "u", now: TC.t0))
        let running = m.canvas
        check(!m.refresh(report: TC.installed(), now: TC.t0))
        check(!m.returnToOverview(report: TC.installed(), now: TC.t0))
        #expect(m.canvas == running)

        check(m.apply(TC.snapshot("u", l1, step: 3, exit: 0)))
        check(m.reportProbe(runID: "u", report: TC.notInstalled(), activeAccountEmail: nil))
        let completed = m.canvas
        #expect(m.done != nil)
        check(!m.refresh(report: TC.installed(), now: TC.t0))
        #expect(m.canvas == completed)
        check(m.returnToOverview(report: TC.installed(), now: TC.t0))
        #expect(m.isReady, "user-driven return resolves from the fresh report")
    }

    @Test("21. Compatibility classification: recommended operation, launch permission and health agree for every state")
    func compatibilityContracts() {
        let tested = ColabToolchainPolicy.testedCLIVersion
        let cases: [(ColabToolchainCompatibility, op: ColabToolchainOperationKind?, allows: Bool, healthy: Bool)] = [
            (.evaluate(hasExecutable: false, hasPython: false, version: nil, missingSymbols: [], hasPySocks: false, requiresPySocks: false), .install, false, false),
            (.evaluate(hasExecutable: true, hasPython: false, version: tested, missingSymbols: [], hasPySocks: true, requiresPySocks: false), .repair, false, false),
            (.evaluate(hasExecutable: true, hasPython: true, version: tested, missingSymbols: [], hasPySocks: true, requiresPySocks: false), nil, true, true),
            (.evaluate(hasExecutable: true, hasPython: true, version: "0.8.3", missingSymbols: [], hasPySocks: true, requiresPySocks: false), nil, true, true),
            (.evaluate(hasExecutable: true, hasPython: true, version: "0.7.0", missingSymbols: [], hasPySocks: true, requiresPySocks: false), .upgrade(targetVersion: tested), true, false),
            (.evaluate(hasExecutable: true, hasPython: true, version: "0.9.0", missingSymbols: [], hasPySocks: true, requiresPySocks: false), .switchToCompatible(targetVersion: tested), false, false),
            (.evaluate(hasExecutable: true, hasPython: true, version: tested, missingSymbols: ["colab_cli.client:Client"], hasPySocks: true, requiresPySocks: false), .switchToCompatible(targetVersion: tested), false, false),
            (.evaluate(hasExecutable: true, hasPython: true, version: nil, missingSymbols: [], hasPySocks: true, requiresPySocks: false), .switchToCompatible(targetVersion: tested), false, false),
            (.evaluate(hasExecutable: true, hasPython: true, version: tested, missingSymbols: [], hasPySocks: false, requiresPySocks: true), .repair, false, false),
        ]
        for (compat, op, allows, healthy) in cases {
            #expect(compat.recommendedOperation == op, "\(compat)")
            #expect(compat.allowsLaunch == allows, "\(compat)")
            #expect(compat.isHealthy == healthy, "\(compat)")
        }
        #expect(cases.count == 9)
        #expect(ColabToolchainPolicy.requiredPrivateSymbols.contains("colab_cli.client:Client.unassign"))
        #expect(ColabToolchainPolicy.requiredPrivateSymbols.contains("colab_cli.client:Client.list_assignments"))
        #expect(Set(ColabToolchainPolicy.requiredPrivateSymbols).count == ColabToolchainPolicy.requiredPrivateSymbols.count)
    }
}

// MARK: - 2. Mutation gate & launch gate

@Suite("Colab Toolchain Mutation Gate & Launch Gate")
struct ColabToolchainGateTests {

    private enum Expectation { case allowed, blocked, sessionLostOnlyUninstallForbidden }

    /// Exhaustive switch: adding a pipeline state without deciding its gate behaviour breaks compilation.
    private static func expectation(_ s: ColabPipelineMachine.State) -> Expectation {
        switch s {
        case .idle, .receipt, .failed: .allowed
        case .sessionLost: .sessionLostOnlyUninstallForbidden
        case .preflight, .allocating, .mountingDrive, .bootstrapping, .workloadFailed, .exposing, .channelUnavailable, .ready,
             .recoveringTunnel, .reattaching, .parkedForShuttle, .handedOff, .windingDown, .canceling: .blocked
        }
    }

    private static let states: [ColabPipelineMachine.State] = [
        .idle,
        .preflight(runID: 1),
        .allocating(runID: 1, attempt: 1),
        .mountingDrive(runID: 1, endpoint: "m-s-1", afterBootstrap: false),
        .mountingDrive(runID: 1, endpoint: "m-s-1", afterBootstrap: true),
        .bootstrapping(runID: 1, endpoint: "m-s-1", pendingDriveMount: false),
        .exposing(runID: 1, endpoint: "m-s-1"),
        .channelUnavailable(runID: 1, endpoint: "m-s-1"),
        .ready(runID: 1, endpoint: "m-s-1", readyConfirmationActive: false),
        .ready(runID: 1, endpoint: "m-s-1", readyConfirmationActive: true),
        .recoveringTunnel(runID: 1, endpoint: "m-s-1", attempt: 2),
        .reattaching(runID: 1, endpoint: "m-s-1", origin: .externalTakeover),
        .reattaching(runID: 1, endpoint: "m-s-1", origin: .appRestartRecovery),
        .parkedForShuttle(endpoint: "m-s-1", keepaliveActive: true, leaseEpoch: 1),
        .parkedForShuttle(endpoint: "m-s-1", keepaliveActive: false, leaseEpoch: 2),
        .handedOff(endpoint: "m-s-1", toDeviceName: "Mac B", leaseEpoch: 3),
        .windingDown(runID: 1, endpoint: "m-s-1", saveToDrive: true),
        .canceling(runID: 1, kind: .newRunPreBilling),
        .canceling(runID: 1, kind: .inFlightAllocation),
        .canceling(runID: 1, kind: .newRunBilled(endpoint: "m-s-1")),
        .canceling(runID: 1, kind: .reattachDetachment(endpoint: "m-s-1", origin: .externalTakeover)),
        .receipt(endpoint: "m-s-1", durationSeconds: 60, costCU: 1.0, savedToDrive: false),
        .sessionLost(endpoint: "m-s-1", reason: .remoteNotFound404, costCU: 0.5),
        .sessionLost(endpoint: "m-s-1", reason: .tunnelReconnectExhausted, costCU: 0.5),
        .sessionLost(endpoint: "m-s-1", reason: .proxyGuardBlockedAssign, costCU: 0.5),
        .failed(reason: .preflightRejected),
        .failed(reason: .allocationCapacity503),
    ]

    private func reason(_ s: ColabPipelineMachine.State, _ op: ColabToolchainOperationKind, sniper: Bool = false, swap: Bool = false, oauth: Bool = false, drive: Bool = false) -> ComputeToolchainMutationBlockReason? {
        ComputeToolchainMutationGate.blockReason(pipelineState: s, isSniperActive: sniper, isModelSwapBusy: swap, isOAuthActive: oauth, isDriveConsentActive: drive, operation: op)
    }

    @Test("22. Every pipeline state x every operation: idle/receipt/failed allow, running states block, sessionLost allows all but uninstall")
    func pipelineStateMatrix() {
        var allowed = 0, blocked = 0, sessionLostForbidden = 0
        for state in Self.states {
            for op in TC.allOperations {
                let r = reason(state, op)
                switch Self.expectation(state) {
                case .allowed: #expect(r == nil, "\(state) \(op.tag)"); allowed += 1
                case .blocked: #expect(r == .pipelineActive, "\(state) \(op.tag)"); blocked += 1
                case .sessionLostOnlyUninstallForbidden:
                    if op.isUninstall { #expect(r == .sessionLostUninstallForbidden, "\(state) \(op.tag)"); sessionLostForbidden += 1 }
                    else { #expect(r == nil, "\(state) \(op.tag)"); allowed += 1 }
                }
            }
        }
        #expect(Self.states.count * TC.allOperations.count == allowed + blocked + sessionLostForbidden)
        #expect(allowed > 0 && blocked > 0 && sessionLostForbidden == 3 * 2, "non-vacuous coverage of all three verdict classes")
    }

    @Test("23. Sniper / model swap / OAuth / Drive consent each block every operation in an otherwise idle pipeline, with fixed priority")
    func sideChannelBlockersAndPriority() {
        var visited = 0
        for op in TC.allOperations {
            #expect(reason(.idle, op) == nil)
            #expect(reason(.idle, op, sniper: true) == .sniperActive)
            #expect(reason(.idle, op, swap: true) == .modelSwapBusy)
            #expect(reason(.idle, op, oauth: true) == .oauthActive)
            #expect(reason(.idle, op, drive: true) == .driveConsentActive)
            // Priority: sniper > swap > oauth > drive, and all of them outrank the pipeline state.
            #expect(reason(.ready(runID: 1, endpoint: "e", readyConfirmationActive: false), op, sniper: true, swap: true, oauth: true, drive: true) == .sniperActive)
            #expect(reason(.idle, op, swap: true, oauth: true, drive: true) == .modelSwapBusy)
            #expect(reason(.idle, op, oauth: true, drive: true) == .oauthActive)
            #expect(reason(.preflight(runID: 1), op, drive: true) == .driveConsentActive)
            #expect(reason(.sessionLost(endpoint: "e", reason: .remoteNotFound404, costCU: 0), op, oauth: true) == .oauthActive)
            visited += 1
        }
        #expect(visited == 7)
    }

    private func gateInput(account: ComputeAccountSummary? = ComputeAccountSummary(id: "a", email: "a@x.com", isActive: true, isExpired: false, lastKnownBalanceCU: 50),
                           online: Bool = true, cliAvailable: Bool = true, keyring: Bool = true, mutating: Bool = false) -> ComputeGateInput {
        ComputeGateInput(config: ComputeDraftConfig.defaultConfig(for: .llm), model: nil, guards: ComputeGuardsConfig(), activeAccount: account,
                         isNetworkOnline: online, isCLIToolchainAvailable: cliAvailable, isKeyringUnlocked: keyring,
                         sshKeyStatus: .ed25519Ready, hasHFToken: true, isToolchainMutationInProgress: mutating)
    }

    @Test("24. Launch gate: isToolchainMutationInProgress blocks with .toolchainBusy and outranks every downstream blocker (offline stays first)")
    func launchGateToolchainBusyPrecedence() {
        #expect(!ComputeLaunchGateEvaluator.evaluate(gateInput()).isBlocked, "baseline must be launchable so the busy block is meaningful")
        #expect(ComputeLaunchGateEvaluator.evaluate(gateInput(mutating: true)) == .blocked(.toolchainBusy))

        // Downstream blockers are hidden behind the busy state ...
        let broken: [ComputeGateInput] = [
            gateInput(cliAvailable: false, mutating: true), gateInput(keyring: false, mutating: true),
            gateInput(account: nil, mutating: true),
            gateInput(account: ComputeAccountSummary(id: "a", email: "a@x.com", isActive: true, isExpired: true), mutating: true),
        ]
        for input in broken { #expect(ComputeLaunchGateEvaluator.evaluate(input) == .blocked(.toolchainBusy)) }
        // ... and surface again the moment the mutation ends.
        #expect(ComputeLaunchGateEvaluator.evaluate(gateInput(cliAvailable: false)) == .blocked(.cliToolchainUnavailable))
        #expect(ComputeLaunchGateEvaluator.evaluate(gateInput(keyring: false)) == .blocked(.keyringLocked))
        #expect(ComputeLaunchGateEvaluator.evaluate(gateInput(account: nil)) == .blocked(.noActiveAccount))
        // Network offline is evaluated before the toolchain state (nothing to launch without a route).
        #expect(ComputeLaunchGateEvaluator.evaluate(gateInput(online: false, mutating: true)) == .blocked(.networkOffline))
    }
}

// MARK: - 3. Infra: credential isolation, script contract, launcher, preflight, resolver, purge

private func makeTempRoot(_ label: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-toolchain-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func posixMode(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions].flatMap { ($0 as? NSNumber)?.intValue }
}

private let allProxyKeys = ["ALL_PROXY", "all_proxy", "HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "NO_PROXY", "no_proxy"]

private func mixedProxy(port: Int = 7897) -> ProxyConfig {
    ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: port)
}

private func exportedKeys(in text: String) -> Set<String> {
    var keys = Set<String>()
    for chunk in text.components(separatedBy: CharacterSet(charactersIn: ";\n")) {
        let t = chunk.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("export ") else { continue }
        let rest = t.dropFirst("export ".count)
        if let eq = rest.firstIndex(of: "=") { keys.insert(String(rest[..<eq])) }
    }
    return keys
}

/// First statement inside `name() {` (the line right after the opening brace), trimmed.
private func firstStatement(ofFunction name: String, in script: String) -> String? {
    guard let r = script.range(of: "\(name)() {\n") else { return nil }
    return script[r.upperBound...].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map { $0.trimmingCharacters(in: .whitespaces) }
}

@Suite("Colab Toolchain Installer · credential isolation & script contract")
struct ColabToolchainInstallerContractTests {

    private let canary = "CANARY-sk-live-7f3a9c0d-NEVER-LEAK"

    private func canaryConfig() -> ProxyConfig {
        var cfg = mixedProxy()
        cfg.noProxy = canary
        cfg.selectedSourceAppPath = "/Applications/\(canary).app"
        cfg.launchOverrides.customEnvironment = ["HIMALAYA_CANARY": canary]
        cfg.launchOverrides.customAppArguments = ["--canary=\(canary)"]
        cfg.launchOverrides.customAgyArguments = [canary]
        cfg.launchOverrides.customAgyPath = "/tmp/\(canary)"
        return cfg
    }

    @Test("25. Canary: proxy env, terminal script and manual command carry only validated host/port — never unrelated config secrets")
    func canaryNeverLeaks() throws {
        let root = try makeTempRoot("canary"); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppSupportPaths(rootURL: root)
        let cfg = canaryConfig()

        let plan = try ColabToolchainInstallerService.buildInstallerProxyEnvironment(config: cfg)
        #expect(plan.environment.count == allProxyKeys.count, "mixed proxy exports all eight variables")
        #expect(!plan.environment.values.contains { $0.contains(canary) })
        #expect(plan.environment["NO_PROXY"] == "localhost,127.0.0.1,::1", "NO_PROXY is the fixed loopback list, not the user's noProxy text")

        var scripts = 0, manuals = 0
        for op in TC.allOperations {
            for mirror in [false, true] {
                let script = try ColabToolchainInstallerService.buildTerminalScript(operation: op, runID: "run-canary", proxyConfig: cfg, useChinaMirror: mirror, installSource: .uvManaged, paths: paths)
                #expect(!script.scriptContents.contains(canary), "\(op.tag) mirror=\(mirror)")
                #expect(!script.windowTitle.contains(canary))
                #expect(!script.proxyEnvironment.environment.values.contains { $0.contains(canary) })
                scripts += 1
                let manual = try ColabToolchainInstallerService.buildManualCopyCommand(operation: op, proxyConfig: cfg, useChinaMirror: mirror, installSource: .uvManaged)
                #expect(!manual.contains(canary), "\(op.tag) mirror=\(mirror)")
                manuals += 1
            }
        }
        #expect(scripts == 14 && manuals == 14)
    }

    @Test("26. Unsafe proxy input is rejected: '@' userinfo, whitespace, quotes/metacharacters, and every out-of-range port in every port mode")
    func unsafeProxyInputRejected() throws {
        let hosts = ["user:\(canary)@127.0.0.1", "127.0.0.1 evil", "a b", "host;rm -rf ~", "h'o", "ho\"st", "$(id)", "a`b`", "host\nnext", "127.0.0.1/path", ""]
        var rejected = 0
        for host in hosts {
            let cfg = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: host, mixedPort: 7897)
            do { _ = try ColabToolchainInstallerService.buildInstallerProxyEnvironment(config: cfg) }
            catch let e as ColabToolchainInstallerError {
                rejected += 1
                #expect(!(e.errorDescription ?? "").contains(canary), "error text must never echo the offending userinfo")
                continue
            }
            Issue.record("host \(host.debugDescription) was accepted")
        }
        #expect(rejected == hosts.count)

        var badPorts = 0
        for port in [0, -1, 65_536, 99_999] {
            let configs = [
                ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: port),
                ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "127.0.0.1", socksPort: port),
                ProxyConfig(routingMode: .externalProxy, portMode: .split, host: "127.0.0.1", socksPort: 1080, httpPort: port, httpsPort: 8889),
                ProxyConfig(routingMode: .externalProxy, portMode: .split, host: "127.0.0.1", socksPort: 1080, httpPort: 8888, httpsPort: port),
            ]
            for cfg in configs {
                #expect(throws: ColabToolchainInstallerError.self) { _ = try ColabToolchainInstallerService.buildInstallerProxyEnvironment(config: cfg) }
                badPorts += 1
            }
        }
        #expect(badPorts == 16)
        // The same inputs also stop the script / manual command builders (single validation boundary).
        let bad = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 0)
        let root = try makeTempRoot("badport"); defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: ColabToolchainInstallerError.self) {
            _ = try ColabToolchainInstallerService.buildTerminalScript(operation: .install, runID: "r", proxyConfig: bad, useChinaMirror: false, installSource: .uvManaged, paths: AppSupportPaths(rootURL: root))
        }
        #expect(throws: ColabToolchainInstallerError.self) {
            _ = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .install, proxyConfig: bad, useChinaMirror: false)
        }
    }

    @Test("27. Unconfirmed proxy (hasExplicitProxyConfig: false) never injects the default 7897; confirmed config exports both cases of every variable")
    func unconfirmedProxyNeverInjectsDefaultPort() throws {
        let root = try makeTempRoot("explicit"); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppSupportPaths(rootURL: root)
        let cfg = mixedProxy(port: 7897)

        for op in TC.allOperations {
            let off = try ColabToolchainInstallerService.buildTerminalScript(operation: op, runID: "r-off", proxyConfig: cfg, hasExplicitProxyConfig: false, useChinaMirror: false, installSource: .uvManaged, paths: paths)
            #expect(!off.scriptContents.contains("7897"), "\(op.tag)")
            #expect(off.proxyEnvironment.environment.isEmpty)
            #expect(Set(off.proxyEnvironment.unsetKeys) == Set(DirectOriginalEngine.managedProxyEnvironmentKeys))
            #expect(Set(off.proxyEnvironment.unsetKeys).isSuperset(of: allProxyKeys))
            #expect(exportedKeys(in: off.scriptContents).isDisjoint(with: allProxyKeys))
            #expect(off.scriptContents.contains("PROXY_ON=0"))
            let manualOff = try ColabToolchainInstallerService.buildManualCopyCommand(operation: op, proxyConfig: cfg, hasExplicitProxyConfig: false, useChinaMirror: false)
            #expect(!manualOff.contains("7897") && exportedKeys(in: manualOff).isDisjoint(with: allProxyKeys), "\(op.tag)")
        }

        let on = try ColabToolchainInstallerService.buildTerminalScript(operation: .install, runID: "r-on", proxyConfig: cfg, useChinaMirror: false, installSource: .uvManaged, paths: paths)
        #expect(Set(on.proxyEnvironment.environment.keys) == Set(allProxyKeys))
        #expect(exportedKeys(in: on.scriptContents).isSuperset(of: allProxyKeys), "script exports upper- AND lower-case variables")
        #expect(on.scriptContents.contains("export http_proxy=http://127.0.0.1:7897"))
        #expect(on.scriptContents.contains("export HTTPS_PROXY=http://127.0.0.1:7897"))
        #expect(on.scriptContents.contains("PROXY_ON=1"))
        let manual = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .install, proxyConfig: cfg, useChinaMirror: false)
        #expect(exportedKeys(in: manual).isSuperset(of: allProxyKeys), "macOS libcurl reads only lowercase; uv reads uppercase: export both")

        // SOCKS5-only exports ALL_PROXY=socks5h and keeps the HTTP variables unset; direct routing exports nothing.
        let socks = try ColabToolchainInstallerService.buildInstallerProxyEnvironment(config: ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080))
        #expect(socks.environment["ALL_PROXY"] == "socks5h://127.0.0.1:1080" && socks.environment["all_proxy"] == "socks5h://127.0.0.1:1080")
        #expect(socks.environment["HTTP_PROXY"] == nil && socks.unsetKeys.contains("HTTP_PROXY") && socks.unsetKeys.contains("https_proxy"))
        let direct = try ColabToolchainInstallerService.buildInstallerProxyEnvironment(config: ProxyConfig(routingMode: .direct))
        #expect(direct.environment.isEmpty && Set(direct.unsetKeys) == Set(DirectOriginalEngine.managedProxyEnvironmentKeys) && Set(direct.unsetKeys).isSuperset(of: allProxyKeys))
        // IPv6 hosts are bracketed.
        let v6 = try ColabToolchainInstallerService.buildInstallerProxyEnvironment(config: ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "::1", mixedPort: 7897))
        #expect(v6.environment["HTTP_PROXY"] == "http://[::1]:7897")
    }

    @Test("28. Script hardening: unset BASH_ENV ENV, terminal-state signal lock, EXIT cleanup, no tracing, valid bash syntax for every operation/source")
    func scriptHardeningAndSyntax() async throws {
        let root = try makeTempRoot("syntax"); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppSupportPaths(rootURL: root)
        var checked = 0
        let variants: [(ColabToolchainOperationKind, ColabToolchainInstallSource)] = [
            (.install, .uvManaged), (.reinstallAfterUninstall, .uvManaged), (.upgrade(targetVersion: "0.8.0"), .externalManaged),
            (.switchToCompatible(targetVersion: "0.8.0"), .externalManaged), (.repair, .pipx),
            (.uninstall(purgeAccounts: false), .uvManaged), (.uninstall(purgeAccounts: true), .pipx),
        ]
        for (op, source) in variants {
            for mirror in [false, true] {
                let plan = try ColabToolchainInstallerService.buildTerminalScript(operation: op, runID: "run-\(checked)", proxyConfig: mixedProxy(), useChinaMirror: mirror, installSource: source, paths: paths)
                let s = plan.scriptContents
                #expect(s.hasPrefix("#!/bin/bash\n"))
                #expect(s.contains("unset BASH_ENV ENV ALL_PROXY"), "inherited startup files / proxy variables must be dropped first")
                for fn in ["fail", "on_cancel", "finish_ok"] {
                    #expect(firstStatement(ofFunction: fn, in: s) == "trap '' INT TERM HUP", "\(fn) must lock the terminal state before anything else")
                }
                let cleanupDef = try #require(s.range(of: "cleanup_ephemeral() {"))
                let exitTrap = try #require(s.range(of: "trap cleanup_ephemeral EXIT"))
                let cancelTrap = try #require(s.range(of: "trap on_cancel INT TERM HUP"))
                #expect(cleanupDef.lowerBound < exitTrap.lowerBound && exitTrap.lowerBound < cancelTrap.lowerBound)
                let cleanupLine = s[cleanupDef.lowerBound...].prefix { $0 != "\n" }
                #expect(cleanupLine.contains("rm -f -- \"$0\"") && cleanupLine.contains("$PROGRESS.tmp.$$") && cleanupLine.contains("$INSTALLER"))
                #expect(!s.contains("set -x") && !s.contains("xtrace") && !s.contains("eval "))
                #expect(s.contains("STATES=(" + Array(repeating: "pending", count: op.totalSteps).joined(separator: " ") + ")"), "script step count matches the FSM")
                #expect(s.contains("OP='\(op.tag)'") || s.contains("OP=\(op.tag)"))
                #expect(s.contains("UV_PYTHON_INSTALL_MIRROR") == (mirror && op.requiresNetwork))

                let file = root.appendingPathComponent("syntax-\(checked).sh")
                try AtomicFileStore.writeAtomically(Data(s.utf8), to: file, permissions: 0o700)
                let out = await AsyncProcessRunner.run(executable: URL(fileURLWithPath: "/bin/bash"), arguments: ["-n", file.path], environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(10))
                #expect(out.exitCode == 0 && !out.timedOut, "bash -n failed for \(op.tag): \(out.stderr)")
                checked += 1
            }
        }
        #expect(checked == 14)
    }

    @Test("29. Injection & unsafe-input rejection: run identifiers, versions, data-directory paths and unsupported uninstall sources")
    func injectionRejected() throws {
        let root = try makeTempRoot("inject"); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppSupportPaths(rootURL: root)
        func build(_ op: ColabToolchainOperationKind = .install, runID: String = "ok-1", source: ColabToolchainInstallSource = .uvManaged, paths: AppSupportPaths? = nil) throws -> ColabToolchainScriptPlan {
            try ColabToolchainInstallerService.buildTerminalScript(operation: op, runID: runID, proxyConfig: mixedProxy(), useChinaMirror: false, installSource: source, paths: paths ?? AppSupportPaths(rootURL: root))
        }
        var rejected = 0
        for bad in ["", "a;rm -rf ~", "a b", "a$(id)", "a'b", "../x", "x\n", String(repeating: "a", count: 65), "résumé"] {
            do { _ = try build(runID: bad) } catch let e as ColabToolchainInstallerError { #expect(e == .invalidRunID(bad)); rejected += 1; continue }
            Issue.record("runID \(bad.debugDescription) accepted")
        }
        #expect(rejected == 9)
        #expect(throws: Never.self) { _ = try build(runID: String(repeating: "a", count: 64)) }

        for bad in ["0.8.0; rm", "", "0", "a.b", "0..8", "0.8.0.0.1", "0.8.0$(x)", "0.8.0\n"] {
            #expect(throws: ColabToolchainInstallerError.self) { _ = try build(.upgrade(targetVersion: bad)) }
            #expect(throws: ColabToolchainInstallerError.self) { _ = try build(.switchToCompatible(targetVersion: bad)) }
        }
        for source in [ColabToolchainInstallSource.externalManaged, .customPath, .unknown] {
            #expect(throws: ColabToolchainInstallerError.unsupportedUninstallSource(source)) { _ = try build(.uninstall(purgeAccounts: false), source: source) }
            #expect(throws: ColabToolchainInstallerError.unsupportedUninstallSource(source)) { _ = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .uninstall(purgeAccounts: false), proxyConfig: mixedProxy(), useChinaMirror: false, installSource: source) }
        }
        let weird = URL(fileURLWithPath: "/tmp/himalaya\nweird", isDirectory: true)
        #expect(throws: ColabToolchainInstallerError.self) { _ = try build(paths: AppSupportPaths(rootURL: weird)) }
        let traversal = URL(fileURLWithPath: "/tmp/a/../b", isDirectory: true)
        _ = traversal   // standardized away by URL; the guard above covers raw control characters
        _ = paths
    }

    @Test("30. Manual copy command contract: uv bootstrap, exact pinned version, --reinstall only for repair, mirror flags only when confirmed, uninstall per source")
    func manualCommandContract() throws {
        let cfg = mixedProxy()
        let install = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .install, proxyConfig: cfg, useChinaMirror: false)
        #expect(install.contains("command -v uv") && install.contains("https://astral.sh/uv/install.sh"))
        #expect(install.contains("uv tool install --managed-python --force --with PySocks google-colab-cli==\(ColabToolchainPolicy.testedCLIVersion)"))
        #expect(!install.contains("--reinstall") && !install.contains("--index-url") && !install.contains("UV_PYTHON_INSTALL_MIRROR"))
        let repair = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .repair, proxyConfig: cfg, useChinaMirror: false)
        #expect(repair.contains("--force --reinstall --with PySocks"))
        let mirror = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .install, proxyConfig: cfg, useChinaMirror: true)
        #expect(mirror.contains("--index-url") && mirror.contains("UV_PYTHON_INSTALL_MIRROR") && mirror.contains("UV_INSTALLER_GITHUB_BASE_URL"))
        let pinned = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .upgrade(targetVersion: "0.8.1"), proxyConfig: cfg, useChinaMirror: false)
        #expect(pinned.contains("google-colab-cli==0.8.1"))
        let uv = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .uninstall(purgeAccounts: false), proxyConfig: cfg, useChinaMirror: true, installSource: .uvManaged)
        #expect(uv.hasSuffix("uv tool uninstall google-colab-cli") && !uv.contains("PROXY") && !uv.contains("_proxy") && !uv.contains("curl"))
        let pipx = try ColabToolchainInstallerService.buildManualCopyCommand(operation: .uninstall(purgeAccounts: true), proxyConfig: cfg, useChinaMirror: false, installSource: .pipx)
        #expect(pipx.hasSuffix("pipx uninstall google-colab-cli"))
        #expect(!install.contains("\n"), "single line so a paste cannot run partially")
    }
}

// MARK: - 3b. Real script execution against a fake `uv` (sandboxed HOME, no network, no Terminal, no tty)

@Suite("Colab Toolchain Installer · script → snapshot end-to-end (fake uv)", .serialized)
struct ColabToolchainScriptExecutionTests {

    private struct Sandbox {
        let root: URL, home: URL, paths: AppSupportPaths, fakeRoot: URL
        var uvLog: URL { fakeRoot.appendingPathComponent("uv-calls.log") }
    }

    /// Fake `uv`: logs argv, keeps an on-disk tool tree under `fakeRoot`, never touches the network.
    private func makeSandbox(listOutput: String = "", uninstallExit: Int = 0, preseedTool: Bool = false) throws -> Sandbox {
        let root = try makeTempRoot("exec")
        let home = root.appendingPathComponent("home", isDirectory: true)
        let fakeRoot = root.appendingPathComponent("fake-uv", isDirectory: true)
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeRoot, withIntermediateDirectories: true)
        if preseedTool {
            try FileManager.default.createDirectory(at: fakeRoot.appendingPathComponent("tools/google-colab-cli/bin", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: fakeRoot.appendingPathComponent("bin", isDirectory: true), withIntermediateDirectories: true)
        }
        let uv = """
        #!/bin/sh
        R='\(fakeRoot.path)'
        echo "$*" >> "$R/uv-calls.log"
        case "$1 $2" in
          "tool dir") if [ "$3" = "--bin" ]; then echo "$R/bin"; else echo "$R/tools"; fi; exit 0 ;;
          "tool install")
            mkdir -p "$R/tools/google-colab-cli/bin" "$R/bin"
            printf '#!/bin/sh\\nexit 0\\n' > "$R/tools/google-colab-cli/bin/python"; chmod +x "$R/tools/google-colab-cli/bin/python"
            printf '#!/bin/sh\\nexit 0\\n' > "$R/bin/colab"; chmod +x "$R/bin/colab"
            exit 0 ;;
          "tool uninstall") [ \(uninstallExit) -eq 0 ] && rm -rf "$R/tools/google-colab-cli" "$R/bin/colab"; exit \(uninstallExit) ;;
          "tool list") printf '%s' '\(listOutput)'; exit 0 ;;
        esac
        [ "$1" = "--version" ] && { echo "uv 0.5.11 (fake)"; exit 0; }
        exit 0
        """
        try AtomicFileStore.writeAtomically(Data(uv.utf8), to: bin.appendingPathComponent("uv"), permissions: 0o700)
        let paths = AppSupportPaths(rootURL: root.appendingPathComponent("support", isDirectory: true))
        try paths.ensureComputeDirectories()
        return Sandbox(root: root, home: home, paths: paths, fakeRoot: fakeRoot)
    }

    /// Runs the generated script with `bash` under the sandboxed HOME. Only success paths are executed (the failure path
    /// blocks on `/dev/tty` by design, which a test must never wait on).
    private func run(_ plan: ColabToolchainScriptPlan, in box: Sandbox) async throws -> SubprocessOutput {
        let file = box.root.appendingPathComponent("script-\(plan.runID).command")
        try AtomicFileStore.writeAtomically(Data(plan.scriptContents.utf8), to: file, permissions: 0o700)
        let out = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/bash"), arguments: [file.path],
            environment: ["HOME": box.home.path, "PATH": "/usr/bin:/bin", "TERM": "dumb", "TMPDIR": box.root.path], timeout: .seconds(30)
        )
        #expect(!out.timedOut)
        #expect(!FileManager.default.fileExists(atPath: file.path), "the script deletes itself on exit")
        return out
    }

    @Test("31. install (uv already present): exit 0 snapshot decodes, uv step is skipped, provenance records the pinned version, FSM completes from it")
    func installWithExistingUV() async throws {
        let box = try makeSandbox(); defer { try? FileManager.default.removeItem(at: box.root) }
        let plan = try ColabToolchainInstallerService.buildTerminalScript(operation: .install, runID: "run-install", proxyConfig: ProxyConfig(routingMode: .direct), useChinaMirror: false, installSource: .uvManaged, paths: box.paths)
        let out = try await run(plan, in: box)
        #expect(out.exitCode == 0, "stderr: \(out.stderr)")

        let snap = try #require(ColabToolchainInstallerService.readProgressSnapshot(paths: box.paths))
        #expect(snap.runID == "run-install" && snap.operation == "install" && snap.exitCode == 0 && snap.failureCode == nil)
        #expect(snap.step == 4 && snap.totalSteps == 3 && snap.uvWasSkipped)
        #expect(snap.stepStates == ["skipped", "done", "done"])
        let prov = try #require(ColabToolchainInstallerService.readInstallProvenance(paths: box.paths))
        #expect(prov.installedVersion == ColabToolchainPolicy.testedCLIVersion && prov.uvInstalledByHimalaya == false && prov.installMethod == "uv-tool")

        let calls = try String(contentsOf: box.uvLog, encoding: .utf8)
        #expect(calls.contains("tool install --managed-python --force --with PySocks google-colab-cli==\(ColabToolchainPolicy.testedCLIVersion)"))
        #expect(!calls.contains("--reinstall") && !calls.contains("--index-url"))

        // The very snapshot the script wrote drives the FSM to a completed state (script ↔ machine contract).
        var m = ColabToolchainSetupMachine(report: TC.notInstalled(uv: true), now: TC.t0)
        check(m.begin(.install, runID: "run-install", now: TC.t0))
        check(m.apply(snap))
        #expect(m.runningSteps == [.skipped, .done, .done])
        check(m.reportProbe(runID: "run-install", report: TC.installed(), activeAccountEmail: nil))
        #expect(m.done?.operation == .install)
    }

    @Test("32. repair passes --reinstall; mirror confirmation adds the mirror index; upgrade pins the requested version")
    func repairMirrorAndUpgradeArguments() async throws {
        var seen = 0
        for (op, mirror, expectedFragment, forbidden) in [
            (ColabToolchainOperationKind.repair, false, "--force --reinstall --with PySocks google-colab-cli==\(ColabToolchainPolicy.testedCLIVersion)", "--index-url"),
            (.upgrade(targetVersion: "0.8.1"), true, "--index-url https://pypi.tuna.tsinghua.edu.cn/simple google-colab-cli==0.8.1", "--reinstall"),
        ] {
            let box = try makeSandbox(); defer { try? FileManager.default.removeItem(at: box.root) }
            let plan = try ColabToolchainInstallerService.buildTerminalScript(operation: op, runID: "run-\(op.tag)", proxyConfig: ProxyConfig(routingMode: .direct), useChinaMirror: mirror, installSource: .uvManaged, paths: box.paths)
            let out = try await run(plan, in: box)
            #expect(out.exitCode == 0, "stderr: \(out.stderr)")
            let calls = try String(contentsOf: box.uvLog, encoding: .utf8)
            #expect(calls.contains(expectedFragment), "\(calls)")
            #expect(!calls.contains(forbidden))
            let snap = try #require(ColabToolchainInstallerService.readProgressSnapshot(paths: box.paths))
            #expect(snap.operation == op.tag && snap.exitCode == 0 && snap.totalSteps == 2 && snap.step == 3)
            seen += 1
        }
        #expect(seen == 2)
    }

    @Test("33. L1 uninstall: exit 0 snapshot reports the remaining uv tool count (0 vs 1) that feeds the L3 hint")
    func uninstallReportsRemainingUVToolCount() async throws {
        var seen: [Int?] = []
        for (list, expected) in [("", 0), ("ruff v0.4.0\n- ruff\n", 1)] {
            let box = try makeSandbox(listOutput: list, preseedTool: true); defer { try? FileManager.default.removeItem(at: box.root) }
            let op = ColabToolchainOperationKind.uninstall(purgeAccounts: false)
            let plan = try ColabToolchainInstallerService.buildTerminalScript(operation: op, runID: "run-un", proxyConfig: ProxyConfig(routingMode: .direct), useChinaMirror: true, installSource: .uvManaged, paths: box.paths)
            #expect(!plan.scriptContents.contains("UV_PYTHON_INSTALL_MIRROR"), "uninstall never needs the network or mirrors")
            let out = try await run(plan, in: box)
            #expect(out.exitCode == 0, "stderr: \(out.stderr)")
            let snap = try #require(ColabToolchainInstallerService.readProgressSnapshot(paths: box.paths))
            #expect(snap.operation == "uninstallL1" && snap.exitCode == 0 && snap.failureCode == nil)
            #expect(snap.uvToolsRemainingCount == expected)
            seen.append(snap.uvToolsRemainingCount)
            let calls = try String(contentsOf: box.uvLog, encoding: .utf8)
            #expect(calls.contains("tool uninstall google-colab-cli"))
            #expect(!calls.contains("tool install"))

            // End-to-end into the FSM + L3 hint (Himalaya-installed uv, only when no other uv tool remains).
            var m = ColabToolchainSetupMachine(report: TC.installed(), now: TC.t0)
            check(m.openUninstall(accountEmails: []))
            check(m.begin(op, runID: "run-un", now: TC.t0))
            check(m.apply(snap))
            check(m.reportProbe(runID: "run-un", report: TC.notInstalled(uv: true), activeAccountEmail: nil, uvInstalledByHimalaya: true))
            #expect(m.done?.uvHint == (expected == 0))
        }
        #expect(seen == [0, 1])
    }
}

// MARK: - 3c. TerminalScriptLauncher

@Suite("Terminal Script Launcher · 0700, symlink rejection, zero real terminal")
struct TerminalScriptLauncherContractTests {

    @MainActor private final class OpenerLog { var urls: [URL] = [] }
    private struct OpenerFailure: Error, Equatable {}

    @Test("34. writeCommandScript: .command file and directory are 0700, content exact, filename prefix confined")
    func scriptAndDirectoryArePrivate() throws {
        let root = try makeTempRoot("launcher"); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("launch", isDirectory: true)
        let body = "#!/bin/bash\necho hi\n"
        let url = try TerminalScriptLauncher.writeCommandScript(contents: body, filePrefix: "colab-toolchain", in: dir)
        #expect(posixMode(url) == 0o700 && posixMode(dir) == 0o700)
        #expect(url.pathExtension == "command" && url.lastPathComponent.hasPrefix("colab-toolchain-"))
        #expect(url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(try String(contentsOf: url, encoding: .utf8) == body)
        #expect(!FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("nope").path))

        var rejected = 0
        for bad in ["", "../escape", "a/b", "a b", "x;y", "a\nb"] {
            #expect(throws: TerminalScriptLaunchError.self) { _ = try TerminalScriptLauncher.writeCommandScript(contents: body, filePrefix: bad, in: dir) }
            rejected += 1
        }
        #expect(rejected == 6)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1, "rejected prefixes write nothing")
    }

    @Test("35. A symlinked script directory is refused and the link target stays untouched")
    func symlinkedDirectoryRefused() throws {
        let root = try makeTempRoot("launcher-link"); defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(throws: TerminalScriptLaunchError.self) {
            _ = try TerminalScriptLauncher.writeCommandScript(contents: "#!/bin/bash\n", filePrefix: "colab-toolchain", in: link)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    @Test("36. open(): the injected opener receives the 0700 script; the real terminal resolver is never consulted; opener failures clean up and propagate")
    @MainActor
    func openUsesInjectedOpenerOnly() async throws {
        let root = try makeTempRoot("launcher-open"); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("launch", isDirectory: true)
        let resolverCalls = OSAllocatedUnfairLock(initialState: 0)
        let log = OpenerLog()

        let url = try await TerminalScriptLauncher.open(
            contents: "#!/bin/bash\nexit 0\n", filePrefix: "colab-toolchain", scriptDirectory: dir, terminalPreference: .systemDefault,
            terminalAppURL: nil, terminalAppResolver: { _ in resolverCalls.withLock { $0 += 1 }; return nil },
            terminalOpener: { u in log.urls.append(u) }
        )
        #expect(log.urls == [url])
        #expect(resolverCalls.withLock { $0 } == 0)
        #expect(posixMode(url) == 0o700 && FileManager.default.fileExists(atPath: url.path))

        do {
            _ = try await TerminalScriptLauncher.open(
                contents: "#!/bin/bash\n", filePrefix: "colab-toolchain", scriptDirectory: dir, terminalPreference: .systemDefault,
                terminalAppResolver: { _ in resolverCalls.withLock { $0 += 1 }; return nil },
                terminalOpener: { u in log.urls.append(u); throw OpenerFailure() }
            )
            Issue.record("opener failure must propagate")
        } catch let e as OpenerFailure { #expect(e == OpenerFailure()) }
        #expect(log.urls.count == 2)
        #expect(!FileManager.default.fileExists(atPath: log.urls[1].path), "a script whose launch failed is removed")
        #expect(resolverCalls.withLock { $0 } == 0)
    }

    @Test("37. Installer launchScript hands the exact plan to the opener; launch failures map to .terminalLaunchFailed")
    @MainActor
    func installerLaunchScriptContract() async throws {
        let root = try makeTempRoot("launcher-plan"); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppSupportPaths(rootURL: root.appendingPathComponent("support", isDirectory: true))
        let dir = root.appendingPathComponent("launch", isDirectory: true)
        let plan = try ColabToolchainInstallerService.buildTerminalScript(operation: .install, runID: "run-launch", proxyConfig: ProxyConfig(routingMode: .direct), useChinaMirror: false, installSource: .uvManaged, paths: paths)
        let log = OpenerLog()
        var captured: String?
        let url = try await ColabToolchainInstallerService.launchScript(plan: plan, paths: paths, scriptDirectory: dir, terminalOpener: { u in
            log.urls.append(u); captured = try? String(contentsOf: u, encoding: .utf8)
        })
        #expect(log.urls == [url] && captured == plan.scriptContents)
        #expect(FileManager.default.fileExists(atPath: paths.computeDirectoryURL.path), "compute directory exists before the script runs")
        #expect(posixMode(url) == 0o700)

        do {
            _ = try await ColabToolchainInstallerService.launchScript(plan: plan, paths: paths, scriptDirectory: dir, terminalOpener: { _ in throw OpenerFailure() })
            Issue.record("expected terminalLaunchFailed")
        } catch let e as ColabToolchainInstallerError {
            if case .terminalLaunchFailed = e {} else { Issue.record("wrong error \(e)") }
        }
    }

    @Test("38. Terminal app resolution is pure with injected providers: default .command handler wins, missing apps resolve to nil")
    func terminalResolutionIsInjectable() {
        let handler = URL(fileURLWithPath: "/Applications/Fake.app", isDirectory: true)
        let viaHandler = TerminalScriptLauncher.resolveTerminalAppURL(for: .systemDefault, bundleURLProvider: { _ in nil }, defaultCommandHandlerProvider: { handler }, fileExists: { _ in true })
        #expect(viaHandler == handler.standardizedFileURL)
        let fallback = TerminalScriptLauncher.resolveTerminalAppURL(for: .systemDefault, bundleURLProvider: { _ in nil }, defaultCommandHandlerProvider: { nil }, fileExists: { $0 == TerminalScriptLauncher.defaultTerminalAppURL.path })
        #expect(fallback?.path == TerminalScriptLauncher.defaultTerminalAppURL.path)
        #expect(TerminalScriptLauncher.resolveTerminalAppURL(for: .ghostty, bundleURLProvider: { _ in nil }, defaultCommandHandlerProvider: { nil }, fileExists: { _ in false }) == nil)
        #expect(TerminalScriptLauncher.resolveTerminalAppURL(for: .terminal, bundleURLProvider: { _ in nil }, fileExists: { _ in false }) == nil)
    }
}

// MARK: - 3d. Network pre-flight & route strip

private final class ProbeLog: @unchecked Sendable {
    struct Call: Sendable { let url: URL; let route: HTTPProxyRoute }
    private let lock = OSAllocatedUnfairLock<[Call]>(initialState: [])
    var calls: [Call] { lock.withLock { $0 } }
    func record(_ url: URL, _ route: HTTPProxyRoute) { lock.withLock { $0.append(Call(url: url, route: route)) } }
    func probe(failing hosts: Set<String> = []) -> ColabToolchainInstallerService.HeadProbe {
        { [self] url, route, _ in record(url, route); return !hosts.contains(url.host ?? "") }
    }
}

@Suite("Colab Toolchain Network Pre-flight · 7 route states, fail-closed")
struct ColabToolchainPreflightTests {
    private typealias Service = ColabToolchainInstallerService
    private let socksOnly = ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080)
    private let split = ProxyConfig(routingMode: .externalProxy, portMode: .split, host: "127.0.0.1", socksPort: 1080, httpPort: 8888, httpsPort: 8889)

    @Test("39. .unconfigured: an unconfirmed default proxy is never probed")
    func unconfiguredNeverProbes() async {
        let log = ProbeLog()
        let route = await Service.preflightNetworkRoute(proxyConfig: mixedProxy(), hasExplicitConfig: false, mirrorConfirmed: true, headProbe: log.probe())
        #expect(route == .unconfigured)
        #expect(log.calls.isEmpty)
        #expect(!route.canLaunchNetworkMutation)
    }

    @Test("40. HTTP proxy: all three endpoints answer → .proxyReady(endpoint); any one failing → .proxyUnreachable; probes go through the app proxy route")
    func httpProxyRoutes() async {
        let log = ProbeLog()
        let ready = await Service.preflightNetworkRoute(proxyConfig: split, hasExplicitConfig: true, mirrorConfirmed: false, headProbe: log.probe())
        #expect(ready == .proxyReady(endpoint: "127.0.0.1:8889"))
        #expect(Set(log.calls.map(\.url)) == Set(Service.preflightEndpoints) && log.calls.count == 3)
        for call in log.calls {
            if case .appProxy(let cfg, let transport) = call.route { #expect(cfg == split && transport == .httpConnect) }
            else { Issue.record("route must be the explicit app proxy, got \(call.route)") }
        }
        for failing in ["astral.sh", "github.com", "pypi.org"] {
            let route = await Service.preflightNetworkRoute(proxyConfig: split, hasExplicitConfig: true, mirrorConfirmed: true, headProbe: ProbeLog().probe(failing: [failing]))
            #expect(route == .proxyUnreachable(endpoint: "127.0.0.1:8889"), "\(failing) down")
        }
    }

    @Test("41. SOCKS5-only: verified only when every endpoint answers over the socks5 transport")
    func socks5OnlyRoutes() async {
        let log = ProbeLog()
        let verified = await Service.preflightNetworkRoute(proxyConfig: socksOnly, hasExplicitConfig: true, mirrorConfirmed: false, headProbe: log.probe())
        #expect(verified == .socks5Only(endpoint: "127.0.0.1:1080", verified: true))
        #expect(log.calls.count == 3)
        for call in log.calls { if case .appProxy(_, let t) = call.route { #expect(t == .socks5) } else { Issue.record("expected app proxy route") } }
        let unverified = await Service.preflightNetworkRoute(proxyConfig: socksOnly, hasExplicitConfig: true, mirrorConfirmed: false, headProbe: ProbeLog().probe(failing: ["github.com"]))
        #expect(unverified == .socks5Only(endpoint: "127.0.0.1:1080", verified: false))
    }

    @Test("42. Direct routing: .directReady only on real reachability; otherwise .directBlocked carries the explicit mirror confirmation")
    func directRoutes() async {
        let direct = ProxyConfig(routingMode: .direct)
        let log = ProbeLog()
        #expect(await Service.preflightNetworkRoute(proxyConfig: direct, hasExplicitConfig: true, mirrorConfirmed: false, headProbe: log.probe()) == .directReady)
        #expect(log.calls.count == 3 && log.calls.allSatisfy { $0.route == .direct })
        #expect(await Service.preflightNetworkRoute(proxyConfig: direct, hasExplicitConfig: true, mirrorConfirmed: false, headProbe: ProbeLog().probe(failing: ["astral.sh"])) == .directBlocked(mirrorConfirmed: false))
        #expect(await Service.preflightNetworkRoute(proxyConfig: direct, hasExplicitConfig: true, mirrorConfirmed: true, headProbe: ProbeLog().probe(failing: ["pypi.org"])) == .directBlocked(mirrorConfirmed: true))
    }

    @Test("43. Invalid proxy settings fail closed without probing; a hung probe is bounded by the deadline")
    func invalidConfigAndHungProbe() async {
        let log = ProbeLog()
        let badHTTP = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "bad host", mixedPort: 7897)
        let r1 = await Service.preflightNetworkRoute(proxyConfig: badHTTP, hasExplicitConfig: true, mirrorConfirmed: false, headProbe: log.probe())
        let badSocks = ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "bad host", socksPort: 1080)
        let r2 = await Service.preflightNetworkRoute(proxyConfig: badSocks, hasExplicitConfig: true, mirrorConfirmed: false, headProbe: log.probe())
        if case .proxyUnreachable = r1 {} else { Issue.record("expected proxyUnreachable, got \(r1)") }
        if case .socks5Only(_, let verified) = r2 { #expect(!verified) } else { Issue.record("expected unverified socks5Only, got \(r2)") }
        #expect(log.calls.isEmpty && !r1.canLaunchNetworkMutation && !r2.canLaunchNetworkMutation)

        let hung: Service.HeadProbe = { _, _, _ in try? await Task.sleep(for: .seconds(60)); return true }
        let clock = ContinuousClock(); let start = clock.now
        let route = await Service.preflightNetworkRoute(proxyConfig: ProxyConfig(routingMode: .direct), hasExplicitConfig: true, mirrorConfirmed: false, headProbe: hung, timeoutSeconds: 0.2)
        #expect(route == .directBlocked(mirrorConfirmed: false))
        #expect(clock.now - start < .seconds(5), "a hung HEAD must never stall the pre-flight")
    }

    @Test("44. canLaunchNetworkMutation is fail-closed for all route variants; the strip layout never shows green for a non-launchable route")
    func launchPermissionAndStripLayout() {
        let routes: [ColabToolchainPreflightRoute] = [
            .unconfigured, .checking, .proxyReady(endpoint: "127.0.0.1:7897"), .proxyUnreachable(endpoint: "127.0.0.1:7897"),
            .socks5Only(endpoint: "127.0.0.1:1080", verified: true), .socks5Only(endpoint: "127.0.0.1:1080", verified: false),
            .directReady, .directBlocked(mirrorConfirmed: true), .directBlocked(mirrorConfirmed: false),
        ]
        var launchable = 0
        for route in routes {
            let expected: Bool
            switch route {
            case .proxyReady, .directReady, .socks5Only(_, verified: true), .directBlocked(mirrorConfirmed: true): expected = true
            case .unconfigured, .checking, .proxyUnreachable, .socks5Only(_, verified: false), .directBlocked(mirrorConfirmed: false): expected = false
            }
            #expect(route.canLaunchNetworkMutation == expected, "\(route)")
            let layout = NetworkRouteStripLayout.resolve(route)
            if !route.canLaunchNetworkMutation { #expect(layout.tone != .green, "\(route) must never look healthy") }
            #expect(layout.showsMirrorToggle == { if case .directBlocked = route { true } else { false } }(), "\(route)")
            if case .checking = route { #expect(layout.tone == nil && layout.buttons.isEmpty && layout.menu.isEmpty) }
            else { #expect(layout.tone != nil && !(layout.buttons + layout.menu).isEmpty, "\(route) must offer a way forward") }
            if expected { launchable += 1 }
        }
        #expect(launchable == 4 && routes.count == 9)

        #expect(NetworkRouteStripLayout.resolve(.unconfigured).buttons == [.autoDetect, .importSystem])
        #expect(NetworkRouteStripLayout.resolve(.proxyReady(endpoint: "e")).tone == .green)
        #expect(NetworkRouteStripLayout.resolve(.socks5Only(endpoint: "e", verified: true)).tone == .green)
        #expect(NetworkRouteStripLayout.resolve(.socks5Only(endpoint: "e", verified: false)).tone == .amber)
        #expect(NetworkRouteStripLayout.resolve(.directReady).tone == .neutral)
        #expect(NetworkRouteStripLayout.resolve(.proxyUnreachable(endpoint: "e")).buttons.contains(.recheck))
        #expect(NetworkRouteStripLayout.resolve(.directBlocked(mirrorConfirmed: false)).tone == .amber)
    }
}

// MARK: - 3e. Resolver

@Suite("Colab Toolchain Resolver · search order, private-symbol fail-closed, no cloudflared")
struct ColabToolchainResolverContractTests {

    @Test("45. defaultSearchDirectories: environment HOME's .local/bin and .cargo/bin precede PATH; relative HOME is ignored; duplicates collapse")
    func searchDirectoryOrder() {
        let dirs = ColabToolchainResolver.defaultSearchDirectories(environment: ["HOME": "/tmp/fakehome", "PATH": "/opt/a/bin:/opt/b/bin::/tmp/fakehome/.local/bin"]).map(\.path)
        #expect(Array(dirs.prefix(2)) == ["/tmp/fakehome/.local/bin", "/tmp/fakehome/.cargo/bin"])
        let local = dirs.firstIndex(of: "/tmp/fakehome/.local/bin"), a = dirs.firstIndex(of: "/opt/a/bin"), b = dirs.firstIndex(of: "/opt/b/bin")
        #expect(local != nil && a != nil && b != nil)
        if let local, let a, let b { #expect(local < a && a < b) }
        #expect(dirs.filter { $0 == "/tmp/fakehome/.local/bin" }.count == 1)
        #expect(Set(dirs).count == dirs.count)
        #expect(dirs.contains("/opt/homebrew/bin") && dirs.contains("/usr/local/bin") && dirs.contains("/usr/bin"))

        let relative = ColabToolchainResolver.defaultSearchDirectories(environment: ["HOME": "relative/home", "PATH": "/opt/a/bin"]).map(\.path)
        #expect(!relative.contains { $0.contains("relative/home") })
        #expect(relative.first?.hasSuffix("/.local/bin") == true)
        let noHome = ColabToolchainResolver.defaultSearchDirectories(environment: [:]).map(\.path)
        #expect(noHome.first?.hasSuffix("/.local/bin") == true && noHome.contains("/usr/bin"))
    }

    @Test("46. A fresh Himalaya-managed colab in ~/.local/bin wins over an older one on PATH (post-install verification can't loop)")
    func freshManagedInstallWinsOverPathCopy() async throws {
        let root = try makeTempRoot("resolver-order"); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true), old = root.appendingPathComponent("old-bin", isDirectory: true)
        let localBin = home.appendingPathComponent(".local/bin", isDirectory: true)
        for d in [localBin, old] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let py = root.appendingPathComponent("python-fake")
        try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: py, permissions: 0o700)
        for d in [localBin, old] { try AtomicFileStore.writeAtomically(Data("#!\(py.path)\n".utf8), to: d.appendingPathComponent("colab"), permissions: 0o700) }

        let resolver = ColabToolchainResolver(processRunner: ToolchainProbeStubs.healthyRunner(version: "0.8.0"))
        let snap = await resolver.resolve(environment: ["HOME": home.path, "PATH": old.path])
        #expect(snap.colabExecutableURL?.standardizedFileURL == localBin.appendingPathComponent("colab").standardizedFileURL)
        #expect(snap.colabCLIVersion == "0.8.0" && snap.missingSymbols.isEmpty)
    }

    @Test("47. Every one of the required private symbols, when missing, makes the toolchain incompatible; the probe script audits all of them")
    func missingPrivateSymbolFailsClosed() async throws {
        let root = try makeTempRoot("resolver-symbols"); defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let py = bin.appendingPathComponent("py")
        try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: py, permissions: 0o700)
        try AtomicFileStore.writeAtomically(Data("#!\(py.path)\n".utf8), to: bin.appendingPathComponent("colab"), permissions: 0o700)
        let env = ["HOME": root.path, "PATH": bin.path]

        let symbols = ColabToolchainPolicy.requiredPrivateSymbols
        #expect(symbols.count >= 15)
        // The audit script handed to Python names every required symbol.
        let scripts = OSAllocatedUnfairLock<[String]>(initialState: [])
        let capture: ColabToolchainResolver.ProcessRunner = { _, args, _, _ in
            if args.first == "-c", args.count > 1 { scripts.withLock { $0.append(args[1]) } }
            return SubprocessOutput(exitCode: 0, stdout: #"{"socks":true,"certifi":null,"version":"0.8.0","missingSymbols":[]}"# + "\n", stderr: "")
        }
        let baseline = await ColabToolchainResolver(processRunner: capture).resolve(searchPaths: [bin], environment: env)
        let script = try #require(scripts.withLock { $0.first })
        for symbol in symbols { #expect(script.contains("\"\(symbol)\""), "audit script misses \(symbol)") }
        #expect(ColabToolchainCompatibility.evaluate(hasExecutable: true, hasPython: baseline.cliPythonURL != nil, version: baseline.colabCLIVersion, missingSymbols: baseline.missingSymbols, hasPySocks: baseline.pySocksAvailable, requiresPySocks: false) == .compatible(version: "0.8.0"))

        var failedClosed = 0
        for symbol in symbols {
            let snap = await ColabToolchainResolver(processRunner: ToolchainProbeStubs.healthyRunner(version: "0.8.0", missingSymbols: [symbol])).resolve(searchPaths: [bin], environment: env)
            #expect(snap.missingSymbols == [symbol])
            let verdict = ColabToolchainCompatibility.evaluate(hasExecutable: true, hasPython: snap.cliPythonURL != nil, version: snap.colabCLIVersion, missingSymbols: snap.missingSymbols, hasPySocks: snap.pySocksAvailable, requiresPySocks: false)
            #expect(verdict == .incompatible(version: "0.8.0", missingSymbols: [symbol]))
            #expect(!verdict.allowsLaunch)
            let report = ComputeToolchainReport(colabExecutablePath: snap.colabExecutableURL?.path, cliPythonPath: snap.cliPythonURL?.path, colabVersion: snap.colabCLIVersion, hasPySocks: snap.pySocksAvailable, cloudflaredPath: nil, sshKeyStatus: .ed25519Ready, isKeyringAvailable: true, missingBridgeSymbols: snap.missingSymbols)
            #expect(!report.isColabCLIReady)
            failedClosed += 1
        }
        #expect(failedClosed == symbols.count)

        // A probe that cannot answer (no JSON / crash / timeout) proves nothing: every symbol counts as missing.
        for out in [SubprocessOutput(exitCode: 0, stdout: "", stderr: ""), SubprocessOutput(exitCode: 1, stdout: "Traceback", stderr: "boom"), SubprocessOutput(exitCode: 0, stdout: "not json\n", stderr: "")] {
            let snap = await ColabToolchainResolver(processRunner: { _, _, _, _ in out }).resolve(searchPaths: [bin], environment: env)
            #expect(Set(snap.missingSymbols) == Set(symbols))
            #expect(!snap.pySocksAvailable)
        }
    }

    @Test("48. cloudflaredURL is always nil, even when an executable cloudflared sits on the search path")
    func cloudflaredIsNeverProbed() async throws {
        let root = try makeTempRoot("resolver-cf"); defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let cf = bin.appendingPathComponent("cloudflared")
        try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: cf, permissions: 0o700)
        #expect(FileManager.default.isExecutableFile(atPath: cf.path))
        let snap = await ColabToolchainResolver(processRunner: ToolchainProbeStubs.healthyRunner()).resolve(customCloudflaredPath: cf.path, searchPaths: [bin], environment: ["HOME": root.path, "PATH": bin.path])
        #expect(snap.cloudflaredURL == nil)
        #expect(snap.colabExecutableURL == nil, "no colab on the path → nothing is reported ready")
    }
}

// MARK: - 3f. ColabSlotCoordinator.purgeAllAccountsAndKeychain (injected bridge runner: the real Keychain is never touched)

@Suite("Colab Slot Coordinator · L2 purge pessimism", .serialized)
struct ColabSlotCoordinatorPurgeTests {

    private final class BridgeLog: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<[[String]]>(initialState: [])
        var calls: [[String]] { lock.withLock { $0 } }
        func record(_ args: [String]) { lock.withLock { $0.append(args) } }
        var purgeCalls: [[String]] { calls.filter { $0.contains("purge-all-slots") } }
        func knownIDs(of args: [String]) -> Set<String> {
            var out = Set<String>()
            for (i, a) in args.enumerated() where a == "--known" && i + 1 < args.count { out.insert(args[i + 1]) }
            return out
        }
    }

    private struct Fixture {
        let root: URL, paths: AppSupportPaths, coordinator: ColabSlotCoordinator, log: BridgeLog
        let outside: URL
    }

    private func makeFixture(bridge: SubprocessOutput) throws -> Fixture {
        let root = try makeTempRoot("purge")
        let paths = AppSupportPaths(rootURL: root.appendingPathComponent("support", isDirectory: true))
        try paths.ensureBaseDirectories()
        try paths.ensureComputeDirectories()
        let accountsDir = paths.computeAccountsDirectoryURL
        try FileManager.default.createDirectory(at: accountsDir, withIntermediateDirectories: true)
        let registry = #"{"schemaVersion":1,"accounts":[{"id":"acct-A","email":"alpha@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(Data(registry.utf8), to: accountsDir.appendingPathComponent("accounts.json"), permissions: 0o600)
        for id in ["acct-A", "acct-ORPHAN"] {
            let d = accountsDir.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try AtomicFileStore.writeAtomically(Data("{}".utf8), to: d.appendingPathComponent("colab-state.json"), permissions: 0o600)
        }
        // A symlinked account directory must be unlinked, never followed.
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("precious.txt"))
        try FileManager.default.createSymbolicLink(at: accountsDir.appendingPathComponent("acct-LINK"), withDestinationURL: outside)

        let log = BridgeLog()
        let runner: ColabToolchainResolver.ProcessRunner = { _, args, _, _ in log.record(args); return bridge }
        let snapshot = ColabToolchainSnapshot(colabExecutableURL: URL(fileURLWithPath: "/usr/bin/true"), cliPythonURL: URL(fileURLWithPath: "/usr/bin/python3"), pySocksAvailable: true)
        let coordinator = ColabSlotCoordinator(
            paths: paths, proxyConfigProvider: { ProxyConfig(routingMode: .direct) }, toolchainProvider: { snapshot },
            processRunner: runner, baseEnvironmentProvider: { ["PATH": "/usr/bin:/bin"] }, homeDirectoryURL: root.appendingPathComponent("home", isDirectory: true), logCenter: nil
        )
        return Fixture(root: root, paths: paths, coordinator: coordinator, log: log, outside: outside)
    }

    @Test("49. Bridge failure (bad exit / garbage / timeout) throws and deletes nothing: registry, account dirs and symlinks stay put")
    func failedBridgeIsPessimistic() async throws {
        let failures: [SubprocessOutput] = [
            SubprocessOutput(exitCode: 1, stdout: #"{"ok":false,"error_code":"purge_failed","error_type":"RuntimeError"}"# + "\n", stderr: ""),
            SubprocessOutput(exitCode: 0, stdout: "garbage", stderr: ""),
            SubprocessOutput(exitCode: -1, stdout: "", stderr: "", timedOut: true),
        ]
        var thrown = 0
        for bridge in failures {
            let fx = try makeFixture(bridge: bridge); defer { try? FileManager.default.removeItem(at: fx.root) }
            do { try await fx.coordinator.purgeAllAccountsAndKeychain(); Issue.record("purge must throw when the bridge fails") }
            catch { thrown += 1 }
            let accountsDir = fx.paths.computeAccountsDirectoryURL
            #expect(fx.log.purgeCalls.count == 1, "the purge bridge was really invoked")
            #expect(FileManager.default.fileExists(atPath: accountsDir.appendingPathComponent("accounts.json").path))
            #expect(FileManager.default.fileExists(atPath: accountsDir.appendingPathComponent("acct-A/colab-state.json").path))
            #expect(FileManager.default.fileExists(atPath: accountsDir.appendingPathComponent("acct-ORPHAN/colab-state.json").path))
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: accountsDir.appendingPathComponent("acct-LINK").path)) != nil)
        }
        #expect(thrown == 3)
    }

    @Test("50. Bridge success removes accounts.json and every compute/accounts child (orphans, symlinks unlinked without following); all known slot ids reach the bridge")
    func successfulPurgeClearsRegistryAndOrphans() async throws {
        let fx = try makeFixture(bridge: SubprocessOutput(exitCode: 0, stdout: #"{"ok":true}"# + "\n", stderr: ""))
        defer { try? FileManager.default.removeItem(at: fx.root) }
        try await fx.coordinator.purgeAllAccountsAndKeychain()

        let call = try #require(fx.log.purgeCalls.first)
        #expect(fx.log.purgeCalls.count == 1 && call.last == "purge-all-slots")
        #expect(fx.log.knownIDs(of: call) == ["acct-A", "acct-ORPHAN", "acct-LINK"], "registry ids ∪ orphan directories name every Keychain slot to purge")

        let accountsDir = fx.paths.computeAccountsDirectoryURL
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: accountsDir.path)) ?? ["<unreadable>"]
        #expect(remaining.isEmpty, "left behind: \(remaining)")
        #expect(!FileManager.default.fileExists(atPath: accountsDir.appendingPathComponent("accounts.json").path))
        #expect(try String(contentsOf: fx.outside.appendingPathComponent("precious.txt"), encoding: .utf8) == "keep", "symlink targets are never followed")
    }

    @Test("51. The real purge-all-slots bridge script (fake in-memory keyring module): clears known slots, active token and pending backup; keeps unrelated and unknown entries; is idempotent")
    func purgeBridgeScriptSemantics() async throws {
        let root = try makeTempRoot("purge-bridge"); defer { try? FileManager.default.removeItem(at: root) }
        let site = root.appendingPathComponent("site", isDirectory: true), home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let keyring = """
        import json, os
        class PasswordDeleteError(Exception): pass
        def _p(): return os.environ["FAKE_KEYRING_PATH"]
        def _load():
            return json.load(open(_p())) if os.path.exists(_p()) else {}
        def _save(d): json.dump(d, open(_p(), "w"))
        def get_password(s, u): return _load().get(s + "::" + u)
        def set_password(s, u, v):
            d = _load(); d[s + "::" + u] = v; _save(d)
        def delete_password(s, u):
            d = _load(); k = s + "::" + u
            if k not in d: raise PasswordDeleteError("missing")
            del d[k]; _save(d)
        """
        try AtomicFileStore.writeAtomically(Data(keyring.utf8), to: site.appendingPathComponent("keyring.py"), permissions: 0o600)
        let store = root.appendingPathComponent("keyring.json")
        let seeded: [String: String] = [
            "google-colab-cli::oauth_token": "ACTIVE",
            "dev.himalaya.colab.slot::acct-A": "A", "dev.himalaya.colab.slot::acct-B": "B",
            "dev.himalaya.colab.slot::unknown-slot": "KEEP-unknown",
            "dev.himalaya.colab.slot::__himalaya_pending_add_backup__": "PENDING",
            "some-other-service::user": "KEEP-other",
        ]
        try JSONEncoder().encode(seeded).write(to: store)

        let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }
        let py = try #require(python.map { URL(fileURLWithPath: $0) }, "python3 is required for the bridge-script contract")
        let env = ["HOME": home.path, "PATH": "/usr/bin:/bin", "PYTHONPATH": site.path, "FAKE_KEYRING_PATH": store.path]
        let args = ["-c", ColabPythonBridgeScripts.keyringSlotBridge, "--known", "acct-A", "--known", "acct-B", "purge-all-slots"]

        let first = await AsyncProcessRunner.run(executable: py, arguments: args, environment: env, timeout: .seconds(20))
        #expect(first.exitCode == 0 && first.stdout.contains("\"ok\":true") && first.stdout.contains("\"purged_slots\":2"), "stdout=\(first.stdout) stderr=\(first.stderr)")
        let after = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: store))
        #expect(Set(after.keys) == ["dev.himalaya.colab.slot::unknown-slot", "some-other-service::user"])

        let second = await AsyncProcessRunner.run(executable: py, arguments: args, environment: env, timeout: .seconds(20))
        #expect(second.exitCode == 0 && second.stdout.contains("\"ok\":true"), "missing entries count as already purged")
    }
}

// MARK: - 4. ViewModel end-to-end (mock backend · injected terminal opener, HEAD probe, tick & purge timeout)

@MainActor
private final class NoopActivity: SystemActivityAsserting {
    func updateActivity(mode: SystemActivityAssertionMode, reason: String) {}
}

/// Drives the real `ComputeViewModel` toolchain flow. The injected `toolchainTerminalOpener` plays the terminal: it reads the
/// generated script (run id / operation), then the test writes progress snapshots exactly like the script would.
@MainActor
private final class ToolchainHarness {
    struct Opened { let runID: String; let op: String; let text: String }

    let vm: ComputeViewModel
    let backend: MockComputeBackendService
    let paths: AppSupportPaths
    let root: URL
    private(set) var opened: [Opened] = []

    init(report: ComputeToolchainReport, customColabPath: String? = nil, purgeTimeoutMs: Int = 30_000,
         headProbeSucceeds: Bool = true, purgeDelayMs: Int? = nil, purgeError: ComputeBackendError? = nil) async throws {
        let root = try makeTempRoot("vm")
        let paths = AppSupportPaths(rootURL: root)
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setToolchainReportOverride(report)
        if let customColabPath { await backend.setCustomColabPath(customColabPath) }
        await backend.setPurgeAllAccountsDelayMs(purgeDelayMs)
        await backend.setPurgeAllAccountsError(purgeError)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, paths: paths, logCenter: AppLogCenter(capacity: 32), enableIO: false,
            l10nProvider: { L10n(.zhHans) }, activityController: NoopActivity()
        )
        vm.toolchainTickInterval = .milliseconds(15)
        vm.toolchainPurgeTimeoutMs = purgeTimeoutMs
        vm.toolchainHeadProbe = { _, _, _ in headProbeSucceeds }
        self.root = root; self.paths = paths; self.backend = backend; self.vm = vm
        vm.toolchainTerminalOpener = { [unowned self] url in await self.didOpen(url) }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    private func didOpen(_ url: URL) async {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: url)
        await backend.recordExternalToolchainEvent("opener")
        opened.append(Opened(runID: Self.value("RUN_ID", in: text), op: Self.value("OP", in: text), text: text))
    }

    private static func value(_ key: String, in text: String) -> String {
        for line in text.split(separator: "\n") where line.hasPrefix("\(key)=") {
            return String(line.dropFirst(key.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        }
        return ""
    }

    func writeProgress(_ o: Opened, step: Int, states: [String], exit: Int? = nil, uvRemaining: Int? = nil) throws {
        let snap = ColabToolchainProgressSnapshot(
            runID: o.runID, operation: o.op, step: step, totalSteps: states.count, stepStates: states, exitCode: exit,
            failureCode: nil, uvWasSkipped: false, uvToolsRemainingCount: uvRemaining, updatedAt: Date()
        )
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try AtomicFileStore.writeAtomically(enc.encode(snap), to: ColabToolchainInstallerService.progressFileURL(paths: paths), permissions: 0o600)
    }

    func waitUntil(timeout: Duration = .seconds(8), _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Opens the sheet and (for network operations) waits for the HEAD pre-flight to unlock the primary button.
    func openSheetAndWaitForRoute() async -> Bool {
        vm.openToolchainManager()
        vm.refreshToolchainRoute()
        return await waitUntil { self.vm.toolchainRoute.canLaunchNetworkMutation }
    }

    /// Script has started (first snapshot seen) → flip the backend's disk state → terminal reports exit 0.
    func finishRun(_ o: Opened, states: [String], backendReport: ComputeToolchainReport, uvRemaining: Int? = nil) async throws -> Bool {
        try writeProgress(o, step: 2, states: states.map { _ in "active" }.enumerated().map { $0.offset == 0 ? "active" : "pending" })
        guard await waitUntil({ self.vm.toolchainMachine.hasObservedProgress }) else { return false }
        await backend.setToolchainReportOverride(backendReport)
        try writeProgress(o, step: states.count + 1, states: states, exit: 0, uvRemaining: uvRemaining)
        return await waitUntil { self.vm.toolchainMachine.done != nil }
    }

    func events(_ names: Set<String>) async -> [String] { await backend.recordedToolchainEvents().filter { names.contains($0) } }
}

private let healthyL1Report = TC.installed(source: .uvManaged)

@Suite("Colab Toolchain ViewModel · end-to-end lifecycle", .serialized)
@MainActor
struct ColabToolchainViewModelLifecycleTests {

    @Test("52. First install end-to-end: busy gate during the run, script uses the confirmed proxy, only exit 0 completes, exactly-once refresh afterwards")
    func firstInstallEndToEnd() async throws {
        let h = try await ToolchainHarness(report: TC.notInstalled()); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        #expect(h.vm.isFirstRunToolchainMissing)
        #expect(h.vm.launchGateVerdict == .blocked(.cliToolchainUnavailable))
        #expect(await h.openSheetAndWaitForRoute())
        #expect(h.vm.toolchainMachine.installFlags?.isReinstall == false)

        h.vm.startToolchainOperation(.install)
        #expect(h.vm.isToolchainMutationInProgress, "the lock is taken synchronously, before the terminal opens")
        #expect(h.vm.launchGateVerdict == .blocked(.toolchainBusy))
        #expect(await h.waitUntil { h.opened.count == 1 })
        let o = h.opened[0]
        #expect(o.op == "install" && !o.runID.isEmpty && h.vm.toolchainMachine.runningRunID == o.runID)
        #expect(o.text.contains("export HTTPS_PROXY=http://127.0.0.1:7897"), "the saved proxy is what the terminal uses")
        #expect(await h.backend.recordedPrepareToolchainMutationCount() == 1)

        try h.writeProgress(o, step: 2, states: ["done", "active", "pending"])
        #expect(await h.waitUntil { h.vm.toolchainMachine.runningSteps == [.done, .active, .pending] })
        // The CLI already looks healthy on disk, but the live terminal has not finished: never green yet.
        await h.backend.setToolchainReportOverride(TC.installed())
        try await Task.sleep(for: .milliseconds(200))
        #expect(h.vm.toolchainMachine.isRunning && h.vm.toolchainMachine.done == nil)
        #expect(h.vm.launchGateVerdict == .blocked(.toolchainBusy))

        try h.writeProgress(o, step: 4, states: ["done", "done", "done"], exit: 0)
        #expect(await h.waitUntil { h.vm.toolchainMachine.done != nil })
        let done = try #require(h.vm.toolchainMachine.done)
        #expect(done.operation == .install && done.recovered == "researcher@example.com" && done.hasActiveAccount)

        #expect(await h.waitUntil { await h.backend.recordedInvalidateToolchainCacheCount() >= 1 && h.vm.toolchainReport?.compatibility.isHealthy == true })
        #expect(!h.vm.isToolchainMutationInProgress && !h.vm.isFirstRunToolchainMissing && !h.vm.launchGateVerdict.isBlocked)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await h.backend.recordedInvalidateToolchainCacheCount() == 1, "post-run refresh is settled exactly once")
        #expect(h.opened.count == 1)
    }

    @Test("53. L1 uninstall keeps the sign-in (no purge call); the reinstall afterwards recovers the account")
    func l1UninstallThenReinstall() async throws {
        let h = try await ToolchainHarness(report: healthyL1Report); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        h.vm.openToolchainManager()
        #expect(h.vm.toolchainMachine.isReady)
        h.vm.requestToolchainUninstall()
        #expect(h.vm.toolchainMachine.confirm?.purge == false)
        h.vm.confirmToolchainUninstall()
        #expect(await h.waitUntil { h.opened.count == 1 })
        #expect(h.opened[0].op == "uninstallL1")
        #expect(exportedKeys(in: h.opened[0].text).isDisjoint(with: allProxyKeys), "uninstall needs no network and therefore exports no proxy")

        #expect(try await h.finishRun(h.opened[0], states: ["done", "done"], backendReport: TC.notInstalled(uv: true), uvRemaining: 1))
        #expect(h.vm.toolchainMachine.done?.operation == .uninstall(purgeAccounts: false))
        #expect(h.vm.toolchainMachine.done?.didPurge == false && h.vm.toolchainMachine.done?.hasActiveAccount == true)
        #expect(await h.backend.recordedPurgeAllAccountsCallCount() == 0)
        #expect(await h.waitUntil { h.vm.toolchainReport?.compatibility == .notInstalled })
        #expect(h.vm.accounts.map(\.email) == ["researcher@example.com"], "L1 leaves the Google sign-in untouched")

        h.vm.returnToolchainToOverview()
        #expect(h.vm.toolchainMachine.installFlags?.isReinstall == true)
        #expect(await h.waitUntil { h.vm.toolchainRoute.canLaunchNetworkMutation })
        h.vm.startToolchainOperation(.reinstallAfterUninstall)
        #expect(await h.waitUntil { h.opened.count == 2 })
        #expect(h.opened[1].op == "reinstallAfterUninstall" && h.opened[1].runID != h.opened[0].runID)
        #expect(try await h.finishRun(h.opened[1], states: ["done", "done", "done"], backendReport: TC.installed()))
        let done = try #require(h.vm.toolchainMachine.done)
        #expect(done.operation == .reinstallAfterUninstall && done.recovered == "researcher@example.com" && done.didPurge == false)
        #expect(await h.waitUntil { h.vm.toolchainReport?.compatibility.isHealthy == true })
    }

    @Test("54. L2 uninstall: purgeAllAccountsAndKeychain() strictly precedes prepare and the terminal; the reinstall then needs a fresh sign-in")
    func l2PurgesBeforeTerminalThenReinstallNeedsLogin() async throws {
        let h = try await ToolchainHarness(report: healthyL1Report); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        #expect(h.vm.accounts.count == 1)
        h.vm.openToolchainManager()
        h.vm.requestToolchainUninstall()
        h.vm.setToolchainPurgeAccounts(true)
        h.vm.confirmToolchainUninstall()
        #expect(h.vm.toolchainMachine.confirm?.purging == true)
        #expect(h.vm.isToolchainMutationInProgress, "an in-flight account purge also holds the launch gate")
        #expect(await h.waitUntil { h.opened.count == 1 })

        #expect(await h.events(["purge", "prepare", "opener"]) == ["purge", "prepare", "opener"], "purge → quiesce → terminal, never reordered")
        #expect(await h.backend.recordedPurgeAllAccountsCallCount() == 1)
        #expect(h.vm.accounts.isEmpty, "local account state is cleared as soon as the purge really succeeded")
        #expect(h.opened[0].op == "uninstallL2")

        #expect(try await h.finishRun(h.opened[0], states: ["done", "done"], backendReport: TC.notInstalled(uv: true), uvRemaining: 0))
        #expect(h.vm.toolchainMachine.done?.didPurge == true && h.vm.toolchainMachine.done?.hasActiveAccount == false)
        #expect(await h.waitUntil { h.vm.toolchainReport?.compatibility == .notInstalled })
        #expect(h.vm.accounts.isEmpty)

        h.vm.returnToolchainToOverview()
        #expect(h.vm.toolchainMachine.installFlags?.isReinstall == true)
        #expect(await h.waitUntil { h.vm.toolchainRoute.canLaunchNetworkMutation })
        h.vm.startToolchainOperation(.reinstallAfterUninstall)
        #expect(await h.waitUntil { h.opened.count == 2 })
        #expect(try await h.finishRun(h.opened[1], states: ["done", "done", "done"], backendReport: TC.installed()))
        let done = try #require(h.vm.toolchainMachine.done)
        #expect(done.recovered == nil && done.hasActiveAccount == false && done.didPurge == true, "no sign-in to recover → the page hands over to Google sign-in")
        #expect(await h.waitUntil { h.vm.toolchainReport?.compatibility.isHealthy == true })
        #expect(h.vm.accounts.isEmpty)
        #expect(await h.backend.recordedPurgeAllAccountsCallCount() == 1, "reinstall never purges again")
    }

    @Test("55. L2 purge failure never opens the terminal and keeps the accounts; a retry after fixing the cause proceeds")
    func l2PurgeFailureBlocksTerminal() async throws {
        let h = try await ToolchainHarness(report: healthyL1Report, purgeError: .backendFailure(code: "purge_failed")); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        h.vm.openToolchainManager()
        h.vm.requestToolchainUninstall()
        h.vm.setToolchainPurgeAccounts(true)
        h.vm.confirmToolchainUninstall()
        #expect(await h.waitUntil { h.vm.toolchainMachine.confirm?.error == .accountPurgeFailed })
        #expect(h.vm.toolchainMachine.confirm?.purged == false && h.vm.toolchainMachine.confirm?.purging == false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.opened.isEmpty)
        #expect(await h.events(["purge", "prepare", "opener"]) == ["purge"])
        #expect(!h.vm.isToolchainMutationInProgress, "a failed purge releases the launch gate")
        #expect(h.vm.accounts.count == 1, "pessimistic: nothing is cleared locally when the backend purge failed")

        await h.backend.setPurgeAllAccountsError(nil)
        h.vm.confirmToolchainUninstall()
        #expect(await h.waitUntil { h.opened.count == 1 })
        #expect(h.opened[0].op == "uninstallL2")
        #expect(await h.events(["purge", "prepare", "opener"]) == ["purge", "purge", "prepare", "opener"])
    }

    @Test("56. L2 purge timeout surfaces .timedOut without the terminal; a late successful purge still clears local state but never starts the uninstall")
    func l2PurgeTimeoutBlocksTerminal() async throws {
        let h = try await ToolchainHarness(report: healthyL1Report, purgeTimeoutMs: 60, purgeDelayMs: 500); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        h.vm.openToolchainManager()
        h.vm.requestToolchainUninstall()
        h.vm.setToolchainPurgeAccounts(true)
        h.vm.confirmToolchainUninstall()
        #expect(await h.waitUntil { h.vm.toolchainMachine.confirm?.error == .timedOut })
        #expect(h.opened.isEmpty && !h.vm.isToolchainMutationInProgress)
        #expect(h.vm.toolchainMachine.confirm?.purged == false)

        #expect(await h.waitUntil(timeout: .seconds(5)) { h.vm.accounts.isEmpty }, "reality wins: the purge did complete in the backend")
        try await Task.sleep(for: .milliseconds(200))
        #expect(h.opened.isEmpty, "a purge that finished after the timeout must not launch the terminal on its own")
        #expect(h.vm.toolchainMachine.confirm?.error == .timedOut && h.vm.toolchainMachine.confirm?.purged == false)
        #expect(await h.events(["prepare", "opener"]).isEmpty)
    }

    @Test("57. Guided network reinstall clears a stale customColabPath first; uninstall leaves the user's custom path alone")
    func guidedReinstallClearsStaleCustomPath() async throws {
        let broken = TC.report(colab: "/old/colab", python: nil, version: nil, source: .customPath, uv: nil)
        let h = try await ToolchainHarness(report: broken, customColabPath: "/old/colab"); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        h.vm.recheckToolchain()
        #expect(await h.waitUntil { h.vm.customColabPath == "/old/colab" }, "the VM mirrors the backend's effective path")
        #expect(await h.openSheetAndWaitForRoute())
        guard case .needsAction = h.vm.toolchainMachine.canvas else { Issue.record("expected .needsAction, got \(h.vm.toolchainMachine.canvas)"); return }

        h.vm.startToolchainOperation(.repair)
        #expect(await h.waitUntil { h.opened.count == 1 })
        #expect(await h.events(["updatePath", "prepare", "opener"]) == ["updatePath", "prepare", "opener"])
        #expect(await h.backend.recordedUpdateCustomColabPathCalls() == [nil])
        #expect(await h.backend.currentCustomColabPath() == nil)
        #expect(h.vm.customColabPath == nil)

        let h2 = try await ToolchainHarness(report: healthyL1Report, customColabPath: "/mine/colab"); defer { h2.cleanup() }
        await h2.vm.bootstrapIfNeeded()
        h2.vm.openToolchainManager()
        h2.vm.requestToolchainUninstall()
        h2.vm.confirmToolchainUninstall()
        #expect(await h2.waitUntil { h2.opened.count == 1 })
        #expect(await h2.backend.recordedUpdateCustomColabPathCalls().isEmpty, "uninstall (no network) never rewrites the custom path")
    }

    @Test("58. Busy gate: .toolchainBusy during the run, closing the sheet degrades to the stage footer, cancel frees the lock at once and refreshes the cache")
    func busyGateDegradeAndCancel() async throws {
        let h = try await ToolchainHarness(report: healthyL1Report); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        #expect(!h.vm.launchGateVerdict.isBlocked, "baseline: launchable, so the busy verdict below is caused by the mutation")
        #expect(await h.openSheetAndWaitForRoute())
        h.vm.startToolchainOperation(.repair)
        #expect(await h.waitUntil { h.opened.count == 1 })
        #expect(h.vm.toolchainMachine.isRunning)
        #expect(h.vm.launchGateVerdict == .blocked(.toolchainBusy))
        #expect(!h.vm.isToolchainDegradedToStageFooter)

        h.vm.activeSheet = nil
        #expect(h.vm.isToolchainDegradedToStageFooter, "closing the sheet never cancels; it degrades to the stage footer")
        #expect(h.vm.toolchainMachine.isRunning && h.vm.launchGateVerdict == .blocked(.toolchainBusy))

        let invalidatedBefore = await h.backend.recordedInvalidateToolchainCacheCount()
        let forcedBefore = await h.backend.recordedInspectForceRefreshCount()
        h.vm.cancelToolchainWait()
        #expect(!h.vm.isToolchainMutationInProgress, "the lock is released synchronously on cancel")
        #expect(h.vm.toolchainMachine.failedCode == .cancelled || h.vm.toolchainMachine.isReady)
        #expect(h.vm.launchGateVerdict != .blocked(.toolchainBusy))

        #expect(await h.waitUntil {
            let invalidated = await h.backend.recordedInvalidateToolchainCacheCount()
            let forced = await h.backend.recordedInspectForceRefreshCount()
            return invalidated > invalidatedBefore && forced > forcedBefore
        }, "cancel invalidates the cache and re-inspects")
        #expect(await h.waitUntil { h.vm.toolchainMachine.isReady }, "with the sheet closed a cancelled run returns to the overview")
        let inspects = await h.backend.recordedInspectToolchainCount()
        try await Task.sleep(for: .milliseconds(250))
        #expect(await h.backend.recordedInspectToolchainCount() == inspects, "the poll loop stopped with the run")
        #expect(h.opened.count == 1)
    }

    @Test("59. Liveness: a run older than 900s ends with .timedOut and releases the gate even if the terminal never reports")
    func runTimesOutAndReleasesGate() async throws {
        let h = try await ToolchainHarness(report: healthyL1Report); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        #expect(await h.openSheetAndWaitForRoute())
        h.vm.startToolchainOperation(.repair)
        #expect(await h.waitUntil { h.opened.count == 1 })
        #expect(h.vm.toolchainMachine.isRunning)
        h.vm.clockProvider = { Date().addingTimeInterval(Double(ColabToolchainPolicy.maxWaitingDurationSeconds) + 1) }
        #expect(await h.waitUntil { h.vm.toolchainMachine.failedCode == .timedOut })
        #expect(!h.vm.isToolchainMutationInProgress)
        #expect(await h.waitUntil { await h.backend.recordedInvalidateToolchainCacheCount() >= 1 })
    }

    @Test("60. Mutation gate in the ViewModel: an active pipeline refuses install/repair/uninstall without touching the terminal")
    func activePipelineBlocksMutations() async throws {
        let h = try await ToolchainHarness(report: healthyL1Report); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        h.vm.openToolchainManager()
        #expect(h.vm.toolchainMachine.isReady)
        h.vm.setMountDrive(false)
        h.vm.requestStartRun()
        #expect(await h.waitUntil { h.vm.pipelineMachine.state != .idle })

        h.vm.startToolchainOperation(.repair)
        #expect(h.vm.toolchainMutationBlockReason == .pipelineActive)
        #expect(!h.vm.isToolchainMutationInProgress)
        h.vm.requestToolchainUninstall()
        #expect(h.vm.toolchainMutationBlockReason == .pipelineActive)
        #expect(h.vm.toolchainMachine.confirm == nil, "the uninstall confirmation is not even offered while a session runs")
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.opened.isEmpty)
        let prepared = await h.backend.recordedPrepareToolchainMutationCount()
        let purged = await h.backend.recordedPurgeAllAccountsCallCount()
        #expect(prepared == 0 && purged == 0)
        await h.vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("61. Fail-closed network: an unreachable route keeps the primary action disabled; nothing is launched, uninstall (offline) is unaffected")
    func unreachableRouteBlocksNetworkOperations() async throws {
        let h = try await ToolchainHarness(report: TC.notInstalled(), headProbeSucceeds: false); defer { h.cleanup() }
        await h.vm.bootstrapIfNeeded()
        h.vm.openToolchainManager()
        h.vm.refreshToolchainRoute()
        #expect(await h.waitUntil { if case .proxyUnreachable = h.vm.toolchainRoute { true } else { false } })
        #expect(!h.vm.toolchainRoute.canLaunchNetworkMutation)
        h.vm.startToolchainOperation(.install)
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.opened.isEmpty && !h.vm.isToolchainMutationInProgress)
        #expect(h.vm.toolchainMachine.installFlags != nil, "the canvas stays on the install page")
        #expect(await h.backend.recordedPrepareToolchainMutationCount() == 0)
    }
}

// MARK: - 5. Observation regression: favorite / saved-model reads must register for observation (stale star button bug)

@Suite("ComputeViewModel · observation tracking of favorites & cached projections", .serialized)
@MainActor
struct ComputeViewModelObservationRegressionTests {

    private func makeVM() async throws -> (ComputeViewModel, URL) {
        let root = try makeTempRoot("vm-observe")
        let paths = AppSupportPaths(rootURL: root)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(proxyHub: proxyHub, backend: MockComputeBackendService(simulatedDelayMs: 1), paths: paths,
                                  logCenter: AppLogCenter(capacity: 16), enableIO: false, l10nProvider: { L10n(.zhHans) }, activityController: NoopActivity())
        return (vm, root)
    }

    /// Reads via `read`, performs `mutate`, and reports whether `onChange` fired (the exact contract SwiftUI relies on).
    private func fires<T>(_ read: () -> T, after mutate: () -> Void) -> Bool {
        let flag = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = read() } onChange: { flag.withLock { $0 = true } }
        mutate()
        return flag.withLock { $0 }
    }

    @Test("62. isFavoriteBuiltInModel / isFavoriteCustomModel reads are invalidated by their toggles, in both directions")
    func favoriteReadsAreObservable() async throws {
        let (vm, root) = try await makeVM(); defer { try? FileManager.default.removeItem(at: root) }
        let builtIn = try #require(ComputeModelCatalog.builtInModels.first)
        let repo = "bartowski/Qwen2.5-14B-Instruct-GGUF"

        #expect(!vm.isFavoriteBuiltInModel(builtIn.id))
        #expect(fires({ vm.isFavoriteBuiltInModel(builtIn.id) }, after: { vm.toggleFavoriteBuiltInModel(builtIn.id) }), "starring a built-in model must notify")
        #expect(vm.isFavoriteBuiltInModel(builtIn.id), "the toggle really changed the value (non-vacuous)")
        #expect(fires({ vm.isFavoriteBuiltInModel(builtIn.id) }, after: { vm.toggleFavoriteBuiltInModel(builtIn.id) }), "un-starring must notify as well")
        #expect(!vm.isFavoriteBuiltInModel(builtIn.id))

        #expect(!vm.isFavoriteCustomModel(repoID: repo, recipe: .llm))
        #expect(fires({ vm.isFavoriteCustomModel(repoID: repo, recipe: .llm) }, after: { vm.toggleFavoriteCustomModel(repoID: repo, recipe: .llm) }), "starring a custom model must notify")
        #expect(vm.isFavoriteCustomModel(repoID: repo, recipe: .llm))
        #expect(fires({ vm.isFavoriteCustomModel(repoID: repo, recipe: .llm) }, after: { vm.toggleFavoriteCustomModel(repoID: repo, recipe: .llm) }), "un-starring must notify as well")
        #expect(!vm.isFavoriteCustomModel(repoID: repo, recipe: .llm))
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("63. customModelEntry, sniperBestHoursSummary and resolvedArtifactSyncBaseDirectoryDisplayPath register their dependencies")
    func cachedProjectionsAreObservable() async throws {
        let (vm, root) = try await makeVM(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = "owner/Custom-Model-GGUF"

        #expect(vm.customModelEntry(repoID: repo, recipe: .llm) == nil)
        #expect(fires({ vm.customModelEntry(repoID: repo, recipe: .llm) }, after: { _ = vm.addCustomModel(repoID: repo, recipe: .llm, selectImmediately: false) }))
        #expect(vm.customModelEntry(repoID: repo, recipe: .llm) != nil)

        let other: ColabAccelerator = vm.draftConfig.accelerator == .l4 ? .t4 : .l4
        #expect(fires({ vm.sniperBestHoursSummary }, after: { vm.selectAccelerator(other) }), "the cached summary depends on draftConfig")
        #expect(vm.draftConfig.accelerator == other)

        let before = vm.resolvedArtifactSyncBaseDirectoryDisplayPath
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-observe-artifacts-\(UUID().uuidString)", isDirectory: true).path
        #expect(fires({ vm.resolvedArtifactSyncBaseDirectoryDisplayPath }, after: { vm.artifactSyncConfig.localBaseDirectoryPath = target }))
        #expect(vm.resolvedArtifactSyncBaseDirectoryDisplayPath != before)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }
}

// MARK: - 6. Unlimited idle / max-run (0) & Sidebar return-to-home (#53 / #59 / #64)

@Suite("Compute Unlimited Guards & Sidebar Home Navigation (#53 / #59)", .serialized)
@MainActor
struct ComputeUnlimitedGuardsAndNavigationTests {

    private func makeVM(
        backend: MockComputeBackendService = MockComputeBackendService(simulatedDelayMs: 2)
    ) async throws -> (ComputeViewModel, MockComputeBackendService, URL) {
        let root = try makeTempRoot("unlimited-vm")
        let paths = AppSupportPaths(rootURL: root)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, paths: paths, logCenter: AppLogCenter(capacity: 16), enableIO: false,
            l10nProvider: { L10n(.zhHans) }, activityController: NoopActivity()
        )
        return (vm, backend, root)
    }

    @Test("64. ComputeGuardsConfig & ComputeDraftConfig: <= 0 maps to 0 (unlimited/never), 1..<min clamps to min, >max clamps to max, Codable round-trips 0")
    func unlimitedGuardClampingAndCodable() throws {
        // Explicit clamp helpers
        for raw in [-100, -1, 0] {
            #expect(ComputeGuardsConfig.clampIdleMinutes(raw) == ComputeGuardsConfig.neverIdleShutdownMinutes)
            #expect(ComputeGuardsConfig.clampMaxRunMinutes(raw) == ComputeGuardsConfig.unlimitedMaxRunMinutes)
        }
        #expect(ComputeGuardsConfig.neverIdleShutdownMinutes == 0)
        #expect(ComputeGuardsConfig.unlimitedMaxRunMinutes == 0)

        for raw in [1, 4] {
            #expect(ComputeGuardsConfig.clampIdleMinutes(raw) == ComputeGuardsConfig.minIdleMinutes)
            #expect(ComputeGuardsConfig.clampMaxRunMinutes(raw) == ComputeGuardsConfig.minRunMinutes)
        }
        #expect(ComputeGuardsConfig.clampIdleMinutes(30) == 30)
        #expect(ComputeGuardsConfig.clampMaxRunMinutes(240) == 240)
        #expect(ComputeGuardsConfig.clampIdleMinutes(99_999) == ComputeGuardsConfig.maxIdleMinutes)
        #expect(ComputeGuardsConfig.clampMaxRunMinutes(99_999) == ComputeGuardsConfig.maxRunMinutesLimit)

        // Init & didSet
        var guards = ComputeGuardsConfig(maxRunMinutes: 0, balanceFloorCU: 5.0, defaultIdleMinutes: -3)
        #expect(guards.maxRunMinutes == 0 && guards.defaultIdleMinutes == 0)
        guards.maxRunMinutes = 7; guards.defaultIdleMinutes = 2
        #expect(guards.maxRunMinutes == ComputeGuardsConfig.minRunMinutes && guards.defaultIdleMinutes == ComputeGuardsConfig.minIdleMinutes)
        guards.maxRunMinutes = -1; guards.defaultIdleMinutes = 0
        #expect(guards.maxRunMinutes == 0 && guards.defaultIdleMinutes == 0)

        var draft = ComputeDraftConfig.defaultConfig(for: .llm)
        draft.idleShutdownMinutes = -5
        #expect(draft.idleShutdownMinutes == 0)
        draft.idleShutdownMinutes = 3
        #expect(draft.idleShutdownMinutes == ComputeGuardsConfig.minIdleMinutes)
        draft.idleShutdownMinutes = 0
        #expect(draft.idleShutdownMinutes == 0)

        // Codable round-trip preserves 0
        let enc = JSONEncoder(); let dec = JSONDecoder()
        let decodedGuards = try dec.decode(ComputeGuardsConfig.self, from: enc.encode(guards))
        let decodedDraft = try dec.decode(ComputeDraftConfig.self, from: enc.encode(draft))
        #expect(decodedGuards.maxRunMinutes == 0 && decodedGuards.defaultIdleMinutes == 0)
        #expect(decodedDraft.idleShutdownMinutes == 0)
    }

    @Test("65. ColabCLIRunner: idle=0 & maxRun=0 emit IDLE_TIMEOUT_S = 0 / MAX_RUN_SECONDS = 0, scrub stale deadline file, and extendWatchdogDeadline emits none")
    func cliRunnerUnlimitedWatchdogScript() async throws {
        let root = try makeTempRoot("cli-unlimited"); defer { try? FileManager.default.removeItem(at: root) }
        let pyPath = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }
        let py = try #require(pyPath.map { URL(fileURLWithPath: $0) })

        let home = root.appendingPathComponent("home", isDirectory: true)
        let siteDir = root.appendingPathComponent("site", isDirectory: true)
        let paths = AppSupportPaths(rootURL: root.appendingPathComponent("support", isDirectory: true))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)
        try paths.ensureBaseDirectories()
        try paths.ensureComputeDirectories()

        let keyringFile = root.appendingPathComponent("keyring.json")
        let token = #"{"token":"acc-unlim","refresh_token":"rt-unlim","client_id":"cid"}"#
        try AtomicFileStore.writeAtomically(
            try JSONEncoder().encode(["google-colab-cli::oauth_token": token, "dev.himalaya.colab.slot::acct-U": token]),
            to: keyringFile, permissions: 0o600
        )
        let reg = #"{"schemaVersion":1,"accounts":[{"id":"acct-U","email":"u@example.com","isActive":true,"isExpired":false}]}"#
        try AtomicFileStore.writeAtomically(Data(reg.utf8), to: paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json"), permissions: 0o600)
        // Persisted maxRunMinutes = 0 so `maxRunMinutesOverride: nil` also picks up 0.
        try AtomicFileStore.writeAtomically(
            Data(#"{"guardsConfig":{"maxRunMinutes":0,"balanceFloorCU":5.0,"defaultIdleMinutes":0,"defaultCloudflareMinutes":0}}"#.utf8),
            to: paths.computeHistoryFileURL, permissions: 0o600
        )

        let keyringPy = """
        import json, os
        class PasswordDeleteError(Exception): pass
        def _p(): return os.environ["FAKE_KEYRING_PATH"]
        def _load(): return json.load(open(_p())) if os.path.exists(_p()) else {}
        def _save(d): json.dump(d, open(_p(), "w"))
        def get_password(s, u): return _load().get(s + "::" + u)
        def set_password(s, u, v): d = _load(); d[s + "::" + u] = v; _save(d)
        def delete_password(s, u):
            d = _load(); k = s + "::" + u
            if k not in d: raise PasswordDeleteError("missing")
            del d[k]; _save(d)
        """
        try AtomicFileStore.writeAtomically(Data(keyringPy.utf8), to: siteDir.appendingPathComponent("keyring.py"), permissions: 0o600)

        let capturedBootstrap = root.appendingPathComponent("bootstrap.py")
        let capturedExtend = root.appendingPathComponent("extend.py")
        let fakeColab = root.appendingPathComponent("colab")
        let colabPy = """
        #!\(py.path)
        import base64, re, sys
        args = sys.argv[1:]
        if "exec" in args:
            src = sys.stdin.read()
            if "WATCHDOG_CFG_FILE" in src or "HIMALAYA_SWAPD_LAUNCHED:" in src:
                m = re.search(r'base64\\.b64decode\\("([A-Za-z0-9+/=]+)"\\)', src)
                payload = base64.b64decode(m.group(1)).decode("utf-8") if m else src
                open("\(capturedBootstrap.path)", "w", encoding="utf-8").write(payload)
                print('HIMALAYA_WORKLOAD_PROGRESS:{"stage":"healthChecking","fraction":1.0}')
                sys.exit(0)
            if "HIMALAYA_WATCHDOG_DEADLINE" in src:
                open("\(capturedExtend.path)", "w", encoding="utf-8").write(src)
                sys.exit(0)
        sys.exit(2)
        """
        try AtomicFileStore.writeAtomically(Data(colabPy.utf8), to: fakeColab, permissions: 0o700)

        let colabPkgDir = siteDir.appendingPathComponent("colab_cli", isDirectory: true)
        try FileManager.default.createDirectory(at: colabPkgDir, withIntermediateDirectories: true)
        try AtomicFileStore.writeAtomically(Data("".utf8), to: colabPkgDir.appendingPathComponent("__init__.py"), permissions: 0o600)
        try AtomicFileStore.writeAtomically(
            Data("class Client:\n    def assign(self, *args, **kwargs): return None\n".utf8),
            to: colabPkgDir.appendingPathComponent("client.py"),
            permissions: 0o600
        )
        try AtomicFileStore.writeAtomically(
            Data("import subprocess, sys\ndef main():\n    sys.exit(subprocess.run([\"\(fakeColab.path)\"] + sys.argv[1:]).returncode)\n".utf8),
            to: colabPkgDir.appendingPathComponent("cli.py"),
            permissions: 0o600
        )

        let baseEnv = ["PATH": "/usr/bin:/bin", "PYTHONPATH": siteDir.path, "FAKE_KEYRING_PATH": keyringFile.path]
        let snap = ColabToolchainSnapshot(colabExecutableURL: fakeColab, cliPythonURL: py, pySocksAvailable: true)
        let proxy = ProxyConfig(routingMode: .direct)
        let coord = ColabSlotCoordinator(paths: paths, proxyConfigProvider: { proxy }, toolchainProvider: { snap }, baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: home, logCenter: nil)
        let runner = ColabCLIRunner(paths: paths, slotCoordinator: coord, secretStore: ComputeSecretStore(paths: paths), proxyConfigProvider: { proxy }, toolchainProvider: { snap }, baseEnvironmentProvider: { baseEnv }, homeDirectoryURL: home, logCenter: nil)

        var draft = ComputeDraftConfig.defaultConfig(for: .llm)
        draft.idleShutdownMinutes = 0
        draft.mountDrive = false

        try await runner.bootstrapWorkload(accountID: "acct-U", sessionName: "sess-unlim", config: draft, maxRunMinutesOverride: nil) { _ in }
        let script = try String(contentsOf: capturedBootstrap, encoding: .utf8)
        #expect(script.contains("IDLE_TIMEOUT_S = 0"))
        #expect(script.contains("MAX_RUN_SECONDS = 0"))

        try await runner.extendWatchdogDeadline(accountID: "acct-U", sessionName: "sess-unlim", additionalSeconds: 7200)
        let extendScript = try String(contentsOf: capturedExtend, encoding: .utf8)
        #expect(extendScript.contains("HIMALAYA_WATCHDOG_DEADLINE:none"))

        // Execute the generated `_install_watchdog` and `extend` logic in a sandboxed directory (pre-seeded with a stale deadline file)
        let sandbox = root.appendingPathComponent("watchdog-sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let evalOut = await AsyncProcessRunner.run(
            executable: py,
            arguments: [
                "-c",
                """
                import ast, io, json, os, sys
                sb = sys.argv[3]
                dl_path = os.path.join(sb, "wd.deadline")
                hb_path = os.path.join(sb, "wd.heartbeat")
                cfg_path = os.path.join(sb, "wd.json")
                pid_path = os.path.join(sb, "wd.pid")
                script_path = os.path.join(sb, "wd.py")
                ready_path = os.path.join(sb, "wd.ready")
                log_path = os.path.join(sb, "wd.log")
                open(dl_path, "w").write("12345.0\\n")

                src = open(sys.argv[1]).read()
                tree = ast.parse(src)
                sub = __import__("subprocess")
                ns = {
                    "os": os, "sys": sys, "json": json, "time": __import__("time"), "textwrap": __import__("textwrap"), "subprocess": sub,
                    "MAX_RUN_SECONDS": 0, "IDLE_TIMEOUT_S": 0, "PRESERVE_WATCHDOG_DEADLINE": False,
                    "WATCHDOG_DEADLINE_FILE": dl_path, "HEARTBEAT_FILE": hb_path, "WATCHDOG_CFG_FILE": cfg_path,
                    "WATCHDOG_PID_FILE": pid_path, "WATCHDOG_SCRIPT_FILE": script_path, "WORKLOAD_READY_FILE": ready_path, "WATCHDOG_LOG_FILE": log_path,
                    "_emit": lambda *a, **kw: None, "_is_pid_alive": lambda *a: False, "_read_pid_file": lambda *a: None,
                    "_stop_pid_file": lambda *a, **kw: None, "_remove_workload_ready_file": lambda: None,
                    "_touch_heartbeat": lambda: open(hb_path, "w").write("1\\n"), "_discover_runtime_addr": lambda: None,
                    "DEVNULL": sub.DEVNULL, "_POP_ENV_CODES": {},
                }
                for node in tree.body:
                    if isinstance(node, ast.FunctionDef) and node.name == "_install_watchdog":
                        exec(compile(ast.Module(body=[node], type_ignores=[]), "<wd>", "exec"), ns, ns)
                        break
                # Stop right before Popen launches the background loop
                sub.Popen = lambda *a, **kw: type("P", (), {"pid": 99999, "poll": lambda self: None})()
                ns["_install_watchdog"]()
                assert not os.path.exists(dl_path), "stale deadline file must be removed when unlimited"
                cfg = json.load(open(cfg_path))
                assert cfg["deadline_epoch"] is None and cfg["idle_timeout_s"] == 0, cfg

                # Now run the generated extendWatchdogDeadline script mapped onto our sandbox paths
                ext = open(sys.argv[2]).read()
                ext = ext.replace('"/tmp/himalaya-watchdog.deadline"', json.dumps(dl_path))
                ext = ext.replace('"/tmp/himalaya-heartbeat"', json.dumps(hb_path))
                ext = ext.replace('"/tmp/himalaya-watchdog.json"', json.dumps(cfg_path))
                if os.path.exists(hb_path): os.remove(hb_path)
                buf = io.StringIO()
                old = sys.stdout; sys.stdout = buf
                try: exec(compile(ext, "<ext>", "exec"), {})
                finally: sys.stdout = old
                assert buf.getvalue().strip() == "HIMALAYA_WATCHDOG_DEADLINE:none", buf.getvalue()
                assert os.path.isfile(hb_path), "extendWatchdogDeadline must refresh HEARTBEAT_FILE"
                assert not os.path.exists(dl_path), "extend must not recreate a finite deadline when unlimited"
                """,
                capturedBootstrap.path, capturedExtend.path, sandbox.path
            ],
            environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(10)
        )
        #expect(evalOut.exitCode == 0 && !evalOut.timedOut, "stderr: \(evalOut.stderr)")
    }

    @Test("66. ComputeViewModel unlimited guards: allocate & reattach leave watchdogDeadlineAt == nil, guards never trip on time, extend is a no-op, sniper preserves 0, summary shows Idle=never")
    func viewModelUnlimitedLifecycle() async throws {
        let external = ColabServerSession(
            endpoint: "m-s-ext-unlim", sessionName: nil, accelerator: .t4, hardwareLabel: "T4",
            isHighMem: false, origin: .externalBrowser, estimatedCUPerHour: 1.9, ageMinutes: 5, accountID: "preview-acct-1"
        )
        let backend = MockComputeBackendService(sessions: [external], simulatedDelayMs: 2)
        let (vm, _, root) = try await makeVM(backend: backend); defer { try? FileManager.default.removeItem(at: root) }
        await vm.bootstrapIfNeeded()

        vm.guardsConfig.maxRunMinutes = 0
        vm.setIdleShutdownMinutes(0)
        vm.setMountDrive(false)

        // copyConfigurationSummary reflects Idle=never (non-vacuous: flip to 30m to contrast)
        vm.copyConfigurationSummary()
        #expect((NSPasteboard.general.string(forType: .string) ?? "").contains("Idle=never"))
        vm.setIdleShutdownMinutes(30)
        vm.copyConfigurationSummary()
        #expect((NSPasteboard.general.string(forType: .string) ?? "").contains("Idle=30m"))
        vm.setIdleShutdownMinutes(0)

        // 1. Direct launch with maxRunMinutes == 0
        vm.requestStartRun()
        for _ in 0..<200 {
            if vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.isActiveRunMaxRunUnlimited)
        #expect(vm.watchdogDeadlineAt == nil)
        #expect(vm.effectiveRemainingSeconds == nil)

        // High elapsed seconds must NEVER trip maxRun guard
        vm.setMeterTelemetryForTesting(elapsedSeconds: 86_400 * 7, billedCostCU: 1.0)
        #expect(vm.evaluateRunningCostGuards(now: Date().addingTimeInterval(86_400 * 7)) == false)
        #expect(vm.pipelineMachine.isRunning)

        // extendActiveSessionWatchdog is a strict no-op when unlimited
        vm.extendActiveSessionWatchdog()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await backend.recordedExtendWatchdogDeadlineCallCount() == 0)
        #expect(vm.watchdogDeadlineAt == nil)
        #expect(vm.renewalPhase == .idle)

        await vm.shutdownLocalSubprocessesOnAppTerminate()

        // 2. Reattach (external takeover) with maxRunMinutes == 0 also keeps watchdogDeadlineAt == nil
        let (vmRe, _, rootRe) = try await makeVM(backend: MockComputeBackendService(sessions: [external], simulatedDelayMs: 2))
        defer { try? FileManager.default.removeItem(at: rootRe) }
        await vmRe.bootstrapIfNeeded()
        vmRe.guardsConfig.maxRunMinutes = 0
        vmRe.requestTakeoverExternalSession(endpoint: external.endpoint)
        for _ in 0..<200 {
            if case .ready = vmRe.pipelineMachine.state, vmRe.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vmRe.pipelineMachine.isRunning)
        #expect(vmRe.watchdogDeadlineAt == nil)
        #expect(vmRe.isActiveRunMaxRunUnlimited)
        await vmRe.shutdownLocalSubprocessesOnAppTerminate()

        // 3. Windowed sniper with extendIdleGuardOnGrab == true preserves idle=0 and maxRun=0
        let (vmSniper, backendSniper, rootSniper) = try await makeVM(backend: MockComputeBackendService(simulatedDelayMs: 2))
        defer { try? FileManager.default.removeItem(at: rootSniper) }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 1, hour: 2, minute: 0))!
        vmSniper.calendar = cal
        vmSniper.clockProvider = { now }
        vmSniper.sniperTickDuration = .milliseconds(5)
        await vmSniper.bootstrapIfNeeded()
        vmSniper.setMountDrive(false)
        vmSniper.setIdleShutdownMinutes(0)
        vmSniper.guardsConfig.maxRunMinutes = 0
        let schedule = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 240, recurrence: .once))
        vmSniper.updateSniperScheduleConfig(SniperScheduleConfig(enabled: true, schedule: schedule, cadence: .balanced, extendIdleGuardOnGrab: true))
        vmSniper.startWindowedSniper()
        for _ in 0..<200 {
            if vmSniper.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vmSniper.pipelineMachine.isRunning)
        #expect(vmSniper.activeExecutionConfig?.idleShutdownMinutes == 0)
        #expect(vmSniper.activeRunMaxRunMinutesOverride == nil)
        #expect(vmSniper.isActiveRunMaxRunUnlimited)
        #expect(vmSniper.watchdogDeadlineAt == nil)
        #expect(await backendSniper.recordedLastBootstrapMaxRunMinutesOverride() == nil)
        await vmSniper.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("67. Sidebar / shortcut module selection always notifies onModuleHomeRequested (even when already selected) and returns Compute from configCenter to stage")
    func sidebarReSelectionReturnsComputeHome() async throws {
        let (vm, _, root) = try await makeVM(); defer { try? FileManager.default.removeItem(at: root) }
        let nav = WorkspaceNavigationState()
        var events: [WorkspaceModuleID] = []
        nav.onModuleHomeRequested = { moduleID in
            events.append(moduleID)
            if moduleID == .compute, vm.activeRoute != .stage {
                vm.returnToStageFromConfigCenter()
            }
        }

        // Switching from .proxy to .compute fires the home callback and records history
        vm.openConfigCenter(pane: .costGuards)
        #expect(vm.activeRoute == .configCenter)
        nav.select(.compute)
        #expect(nav.selectedModule == .compute)
        #expect(nav.backStack == [.proxy])
        #expect(vm.activeRoute == .stage)
        #expect(events == [.compute])

        // Re-selecting .compute while ALREADY on .compute still fires onModuleHomeRequested and returns from configCenter to stage without duplicating history
        vm.openConfigCenter(pane: .account)
        #expect(vm.activeRoute == .configCenter)
        nav.select(.compute)
        #expect(nav.selectedModule == .compute)
        #expect(nav.backStack == [.proxy], "re-selecting current module must not push duplicate history")
        #expect(vm.activeRoute == .stage)
        #expect(events == [.compute, .compute])
    }

    @Test("68. B1 regression: applying a same-value 127.0.0.1:7897 detected candidate (or system proxy) when hasExplicitConfig == false flips it to true, notifies onConfigChanged, and unlocks .proxyReady")
    func sameDefaultProxyCandidateConfirmsExplicitConfigAndUnlocksRoute() async throws {
        let root = try makeTempRoot("b1-same-default"); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppSupportPaths(rootURL: root)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false, overrideHasExplicitConfig: false, autoStartTasks: false
        )
        #expect(!proxyHub.hasExplicitConfig)
        #expect(proxyHub.config == ProxyConfig())

        var configChangedCount = 0
        proxyHub.onConfigChanged = { configChangedCount += 1 }
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: MockComputeBackendService(simulatedDelayMs: 2), paths: paths,
            logCenter: AppLogCenter(capacity: 16), enableIO: false, l10nProvider: { L10n(.zhHans) }, activityController: NoopActivity()
        )
        vm.toolchainHeadProbe = { _, _, _ in true }

        // Baseline: unconfigured proxy never probes and stays .unconfigured
        vm.refreshToolchainRoute()
        #expect(vm.toolchainRoute == .unconfigured)

        // Apply a Clash Verge 127.0.0.1:7897 candidate identical to the in-memory default ProxyConfig()
        proxyHub.applyDetectedCandidate(DetectedProxyCandidate(
            preset: .clashVerge, host: "127.0.0.1", portMode: .mixed, socksPort: 7897, httpPort: 7897, httpsPort: 7897, latencyMs: 2
        ))
        #expect(proxyHub.hasExplicitConfig)
        #expect(configChangedCount == 1)

        vm.refreshToolchainRoute()
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if case .proxyReady = vm.toolchainRoute { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.toolchainRoute == .proxyReady(endpoint: "127.0.0.1:7897"))
        #expect(vm.toolchainRoute.canLaunchNetworkMutation)

        // Same-value importFromSystemProxy when unconfirmed also flips hasExplicitConfig and notifies onConfigChanged
        let sysSnap = SystemProxySnapshot(host: "127.0.0.1", portMode: .mixed, socksPort: 7897, httpPort: 7897, httpsPort: 7897)
        let sysHub = ProxyHubViewModel(
            paths: paths, enableIO: false, overrideHasExplicitConfig: false, autoStartTasks: false,
            systemProxyReader: { sysSnap }
        )
        var sysChangedCount = 0
        sysHub.onConfigChanged = { sysChangedCount += 1 }
        #expect(!sysHub.hasExplicitConfig)
        sysHub.importFromSystemProxy(l10n: L10n(.zhHans))
        let sysDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < sysDeadline {
            if sysHub.hasExplicitConfig && sysChangedCount == 1 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sysHub.hasExplicitConfig && sysChangedCount == 1)
    }

    @Test("69. M1 regression: running session snapshots maxRunMinutes (immune to mid-run guardsConfig edits), and +2h renewal deadline outranks liveElapsedSeconds")
    func activeRunMaxRunSnapshotAndExtendedDeadlinePrecedence() async throws {
        // Part A: Start unlimited (maxRunMinutes == 0), then edit guardsConfig.maxRunMinutes = 60 mid-run → active session stays unlimited and never trips
        let (vm, _, root) = try await makeVM(); defer { try? FileManager.default.removeItem(at: root) }
        await vm.bootstrapIfNeeded()
        vm.guardsConfig.maxRunMinutes = 0
        vm.setMountDrive(false)

        vm.requestStartRun()
        for _ in 0..<200 {
            if vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.isActiveRunMaxRunUnlimited)
        #expect(vm.watchdogDeadlineAt == nil)

        // Mid-run config edit must neither flip isActiveRunMaxRunUnlimited nor trigger local shutdown at elapsed=7200s
        vm.guardsConfig.maxRunMinutes = 60
        #expect(vm.isActiveRunMaxRunUnlimited)
        #expect(vm.watchdogDeadlineAt == nil)
        vm.setMeterTelemetryForTesting(elapsedSeconds: 7_200, billedCostCU: 1.0)
        #expect(vm.evaluateRunningCostGuards(now: Date().addingTimeInterval(7_200)) == false)
        #expect(vm.pipelineMachine.isRunning)
        await vm.shutdownLocalSubprocessesOnAppTerminate()

        // Part B: Finite start (60m) + extendActiveSessionWatchdog (+2h) → elapsed >= 60m does NOT stop early; only now >= extendedDeadline stops
        let (vmFin, backendFin, rootFin) = try await makeVM(); defer { try? FileManager.default.removeItem(at: rootFin) }
        let tStart = Date(timeIntervalSince1970: 1_800_000_000)
        vmFin.clockProvider = { tStart }
        await vmFin.bootstrapIfNeeded()
        vmFin.guardsConfig.maxRunMinutes = 60
        vmFin.setMountDrive(false)

        vmFin.requestStartRun()
        for _ in 0..<200 {
            if vmFin.pipelineMachine.isRunning && vmFin.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vmFin.pipelineMachine.isRunning && !vmFin.isActiveRunMaxRunUnlimited)
        let initialDeadline = try #require(vmFin.watchdogDeadlineAt)
        #expect(abs(initialDeadline.timeIntervalSince(tStart) - 3600) < 1.0)

        vmFin.extendActiveSessionWatchdog()
        for _ in 0..<200 {
            if (vmFin.watchdogDeadlineAt ?? initialDeadline) > initialDeadline { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backendFin.recordedExtendWatchdogDeadlineCallCount() == 1)
        let extendedDeadline = try #require(vmFin.watchdogDeadlineAt)
        #expect(abs(extendedDeadline.timeIntervalSince(initialDeadline) - 7200) < 1.0)

        // Elapsed exceeds original 60m (and even past initialDeadline), yet before extendedDeadline → MUST NOT wind down
        vmFin.setMeterTelemetryForTesting(elapsedSeconds: 4_000, billedCostCU: 1.0)
        #expect(vmFin.evaluateRunningCostGuards(now: initialDeadline.addingTimeInterval(300)) == false)
        #expect(vmFin.pipelineMachine.isRunning)

        // Crossing the extended deadline MUST trigger wind-down
        #expect(vmFin.evaluateRunningCostGuards(now: extendedDeadline.addingTimeInterval(1)) == true)
        await vmFin.shutdownLocalSubprocessesOnAppTerminate()
    }
}
