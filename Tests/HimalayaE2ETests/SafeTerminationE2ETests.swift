import Foundation
import Testing

@Suite("Isolated AppKit RunLoop Safe Termination E2E", .serialized)
struct SafeTerminationE2ETests {

    private static let harnessSource: String = #"""
    import AppKit
    import CoreFoundation
    import Foundation
    import os

    @MainActor
    final class SafeTerminationHarnessDelegate: NSObject, NSApplicationDelegate {
        private final class ReplyGate: @unchecked Sendable {
            private struct State {
                var didReply = false
                var timer: (any DispatchSourceTimer)?
            }
            private let state = OSAllocatedUnfairLock(initialState: State())

            func attachTimer(_ timer: any DispatchSourceTimer) {
                let cancelNow = state.withLock { st -> Bool in
                    if st.didReply { return true }
                    st.timer = timer
                    return false
                }
                if cancelNow { timer.cancel() }
            }

            func claimReply() -> Bool {
                let res = state.withLock { st -> (Bool, (any DispatchSourceTimer)?) in
                    guard !st.didReply else { return (false, nil) }
                    st.didReply = true
                    let t = st.timer
                    st.timer = nil
                    return (true, t)
                }
                res.1?.cancel()
                return res.0
            }
        }

        let scenario: String
        var willTerminateCalled = false
        var shouldTerminateCalled = false
        var rootWindow: NSWindow?
        var sheet1: NSWindow?
        var sheet2: NSWindow?
        var modalWindow: NSWindow?
        var dismissalOrder: [String] = []
        var activeTimers: [any DispatchSourceTimer] = []

        private nonisolated static func makeGlobalTimer(
            delayMs: Int,
            onFire: @escaping @Sendable () -> Void
        ) -> any DispatchSourceTimer {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + .milliseconds(delayMs))
            timer.setEventHandler {
                onFire()
            }
            return timer
        }

        private final class WeakSelfBox: @unchecked Sendable {
            weak var delegate: SafeTerminationHarnessDelegate?
            init(_ delegate: SafeTerminationHarnessDelegate) { self.delegate = delegate }
        }

        init(scenario: String) {
            self.scenario = scenario
        }

        private func dismissAllAttachedSheets(maxIterations: Int = 32) -> Int {
            var dismissed = 0
            var pass = 0
            while pass < maxIterations {
                pass += 1
                var inPass = 0
                for root in NSApp.windows {
                    var parent = root
                    var depth = 0
                    var visited: Set<ObjectIdentifier> = [ObjectIdentifier(root)]
                    while let sheet = parent.attachedSheet, depth < maxIterations {
                        let sid = ObjectIdentifier(sheet)
                        if visited.contains(sid) { break }
                        visited.insert(sid)
                        if let deeper = sheet.attachedSheet, !visited.contains(ObjectIdentifier(deeper)) {
                            parent = sheet
                            depth += 1
                        } else {
                            if !sheet.title.isEmpty {
                                dismissalOrder.append(sheet.title)
                            }
                            parent.endSheet(sheet)
                            sheet.orderOut(nil)
                            dismissed += 1
                            inPass += 1
                            break
                        }
                    }
                }
                if inPass == 0 { break }
            }
            return dismissed
        }

        private func requestSafeTermination() {
            _ = dismissAllAttachedSheets()
            if NSApp.modalWindow != nil {
                NSApp.abortModal()
            }
            let mainRL = CFRunLoopGetMain()
            CFRunLoopPerformBlock(mainRL, CFRunLoopMode.defaultMode.rawValue) {
                MainActor.assumeIsolated {
                    _ = self.dismissAllAttachedSheets()
                    if NSApp.modalWindow != nil {
                        NSApp.abortModal()
                    }
                    NSApp.terminate(nil)
                }
            }
            CFRunLoopWakeUp(mainRL)
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            switch scenario {
            case "terminate-later-main-actor", "terminate-later-watchdog":
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(30))
                    self.requestSafeTermination()
                }

            case "nested-sheets-bottom-up":
                let root = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                    styleMask: [.titled, .closable],
                    backing: .buffered,
                    defer: false
                )
                root.title = "root"
                root.orderBack(nil)
                let s1 = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                s1.title = "sheet1"
                let s2 = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 180, height: 120),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                s2.title = "sheet2"
                self.rootWindow = root
                self.sheet1 = s1
                self.sheet2 = s2
                root.beginSheet(s1, completionHandler: nil)
                s1.beginSheet(s2, completionHandler: nil)

                Task { @MainActor in
                    let deadline = ContinuousClock.now + .milliseconds(2_000)
                    while ContinuousClock.now < deadline {
                        if root.attachedSheet === s1 && s1.attachedSheet === s2 { break }
                        try? await Task.sleep(for: .milliseconds(15))
                    }
                    guard root.attachedSheet === s1, s1.attachedSheet === s2 else {
                        fputs("ERROR: nested sheets were not attached\n", stderr)
                        exit(2)
                    }
                    self.requestSafeTermination()
                }

            case "modal-session-abort":
                let panel = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 260, height: 140),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                panel.title = "modal-panel"
                self.modalWindow = panel

                let selfBox = WeakSelfBox(self)
                let timer = Self.makeGlobalTimer(delayMs: 80) {
                    let mainRL = CFRunLoopGetMain()
                    CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
                        MainActor.assumeIsolated {
                            guard NSApp.modalWindow != nil else {
                                fputs("ERROR: modalWindow was nil\n", stderr)
                                exit(3)
                            }
                            selfBox.delegate?.requestSafeTermination()
                        }
                    }
                    CFRunLoopWakeUp(mainRL)
                }
                activeTimers.append(timer)
                timer.resume()

                let response = NSApp.runModal(for: panel)
                panel.orderOut(nil)
                guard response == .abort else {
                    fputs("ERROR: expected .abort modal response, got \(response.rawValue)\n", stderr)
                    exit(4)
                }

            default:
                fputs("ERROR: unknown scenario \(scenario)\n", stderr)
                exit(9)
            }
        }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            shouldTerminateCalled = true
            switch scenario {
            case "terminate-later-main-actor":
                let gate = ReplyGate()
                let deliverOnce: @Sendable () -> Void = {
                    guard gate.claimReply() else { return }
                    let mainRL = CFRunLoopGetMain()
                    CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
                        MainActor.assumeIsolated {
                            NSApp.reply(toApplicationShouldTerminate: true)
                        }
                    }
                    CFRunLoopWakeUp(mainRL)
                }
                let watchdog = Self.makeGlobalTimer(delayMs: 2_000) {
                    deliverOnce()
                }
                gate.attachTimer(watchdog)
                watchdog.resume()

                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    deliverOnce()
                }
                return .terminateLater

            case "terminate-later-watchdog":
                let gate = ReplyGate()
                let deliverOnce: @Sendable () -> Void = {
                    guard gate.claimReply() else { return }
                    let mainRL = CFRunLoopGetMain()
                    CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
                        MainActor.assumeIsolated {
                            NSApp.reply(toApplicationShouldTerminate: true)
                        }
                    }
                    CFRunLoopWakeUp(mainRL)
                }
                let watchdog = Self.makeGlobalTimer(delayMs: 150) {
                    deliverOnce()
                }
                gate.attachTimer(watchdog)
                watchdog.resume()
                // Deliberately never complete normal cleanup; off-main watchdog must rescue exit
                return .terminateLater

            case "nested-sheets-bottom-up":
                guard rootWindow?.attachedSheet == nil, sheet1?.attachedSheet == nil else {
                    fputs("ERROR: attached sheets still present in applicationShouldTerminate\n", stderr)
                    exit(5)
                }
                guard dismissalOrder == ["sheet2", "sheet1"] else {
                    fputs("ERROR: expected bottom-up order [sheet2, sheet1], got \(dismissalOrder)\n", stderr)
                    exit(6)
                }
                return .terminateNow

            case "modal-session-abort":
                guard NSApp.modalWindow == nil else {
                    fputs("ERROR: modalWindow still active in applicationShouldTerminate\n", stderr)
                    exit(7)
                }
                return .terminateNow

            default:
                return .terminateNow
            }
        }

        func applicationWillTerminate(_ notification: Notification) {
            willTerminateCalled = true
            print("E2E_OK:\(scenario)")
            fflush(stdout)
        }
    }

    @main
    struct HarnessMain {
        @MainActor
        static func main() {
            let scenario = CommandLine.arguments.dropFirst().first ?? ""
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let delegate = SafeTerminationHarnessDelegate(scenario: scenario)
            app.delegate = delegate
            app.run()
        }
    }
    """#

    @Test("E2E (AppKit RunLoop): Task{@MainActor} + .terminateLater + off-main watchdog + nested sheets + abortModal all terminate cleanly without deadlock")
    func verifyIsolatedAppKitRunLoopSafeTerminationScenarios() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-safe-term-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("SafeTerminationHarness.swift")
        let binaryURL = tempDir.appendingPathComponent("SafeTerminationHarness")
        try Data(Self.harnessSource.utf8).write(to: sourceURL)

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        compile.arguments = [
            "-swift-version", "6",
            "-parse-as-library",
            "-framework", "AppKit",
            "-framework", "CoreFoundation",
            sourceURL.path,
            "-o", binaryURL.path
        ]
        let compileErr = Pipe()
        compile.standardError = compileErr
        try compile.run()
        compile.waitUntilExit()
        let compileStderr = String(data: compileErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(compile.terminationStatus == 0, "Failed compiling isolated AppKit harness: \(compileStderr)")

        let scenarios = [
            "terminate-later-main-actor",
            "terminate-later-watchdog",
            "nested-sheets-bottom-up",
            "modal-session-abort"
        ]

        for scenario in scenarios {
            let proc = Process()
            proc.executableURL = binaryURL
            proc.arguments = [scenario]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let exitSem = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in exitSem.signal() }

            try proc.run()
            let waitResult = exitSem.wait(timeout: .now() + .seconds(8))
            if waitResult == .timedOut {
                proc.terminate()
                _ = exitSem.wait(timeout: .now() + .seconds(2))
                Issue.record("AppKit safe termination scenario '\(scenario)' deadlocked/timed out (>8s)")
                continue
            }

            let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            #expect(proc.terminationStatus == 0, "Scenario '\(scenario)' failed with status \(proc.terminationStatus): stderr=\(stderr)")
            #expect(stdout.contains("E2E_OK:\(scenario)"), "Scenario '\(scenario)' did not complete applicationWillTerminate: stdout=\(stdout) stderr=\(stderr)")
        }
    }
}
