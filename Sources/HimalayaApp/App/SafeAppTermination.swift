import AppKit
import CoreFoundation
import Foundation
import HimalayaInfra

/// Unified AppKit-safe application termination helper shared by update relaunch and menu-bar Quit.
///
/// Eliminates two macOS AppKit deadlock/rejection classes:
/// 1. **Main-queue reentrancy deadlock**: Calling `NSApp.terminate(nil)` directly from inside a
///    `@MainActor Task` (which runs on `dispatch_get_main_queue`) deadlocks if
///    `applicationShouldTerminate(_:)` returns `.terminateLater`, because AppKit spins a nested
///    runloop inside `terminate:` while the serial main queue remains blocked.
/// 2. **Modal sheet / modal session silent refusal**: AppKit silently refuses `NSApp.terminate(nil)`
///    while any window has an attached sheet or while a modal session (`NSSavePanel.runModal()`) is
///    active. We synchronously unwind all attached sheets bottom-up, abort any active modal session
///    in the current context, and then dispatch `NSApp.terminate(nil)` on `CFRunLoopGetMain()` in
///    `CFRunLoopMode.defaultMode` so termination executes cleanly off `dispatch_get_main_queue`.
@MainActor
public enum SafeAppTermination {
    /// Upper bound on sheet-dismissal passes to guarantee termination even on malformed window graphs.
    public static let maxSheetDismissalIterations: Int = 32

    private static let logSource = "SafeAppTermination"

    /// Dismisses all attached sheets across `windows` (defaulting to `NSApp.windows`) strictly
    /// bottom-up (deepest nested sheet first), bounded by `maxIterations` and cycle-checked.
    @discardableResult
    public static func dismissAllAttachedSheets(
        in windows: [NSWindow]? = nil,
        maxIterations: Int = maxSheetDismissalIterations
    ) -> Int {
        let cap = max(1, maxIterations)
        var dismissed = 0
        var pass = 0
        var endedSheetIDs: Set<ObjectIdentifier> = []

        while pass < cap {
            pass += 1
            var dismissedInPass = 0
            let currentWindows = windows ?? (NSApp?.windows ?? [])

            for root in currentWindows {
                var parent = root
                var depth = 0
                var visited: Set<ObjectIdentifier> = [ObjectIdentifier(root)]

                while let sheet = parent.attachedSheet, depth < cap {
                    let sheetID = ObjectIdentifier(sheet)
                    if visited.contains(sheetID) || endedSheetIDs.contains(sheetID) {
                        break
                    }
                    visited.insert(sheetID)

                    if let deeper = sheet.attachedSheet,
                       !visited.contains(ObjectIdentifier(deeper)),
                       !endedSheetIDs.contains(ObjectIdentifier(deeper))
                    {
                        parent = sheet
                        depth += 1
                    } else {
                        parent.endSheet(sheet)
                        sheet.orderOut(nil)
                        endedSheetIDs.insert(sheetID)
                        dismissed += 1
                        dismissedInPass += 1
                        break
                    }
                }
            }

            if dismissedInPass == 0 {
                break
            }
        }

        return dismissed
    }

    /// Safely requests application termination off `dispatch_get_main_queue`:
    /// 1. Executes `beforeSchedule` synchronously (e.g. syncing SwiftUI sheet presentation state).
    /// 2. Dismisses all attached sheets bottom-up.
    /// 3. Aborts any active modal session (`NSApp.modalWindow != nil`) in the current context.
    /// 4. Enqueues `NSApp.terminate(nil)` onto `CFRunLoopGetMain()` in `defaultMode` (re-checking
    ///    and clearing any residual sheets before terminating) and wakes the main runloop.
    public static func requestSafeTermination(
        reason: String,
        beforeSchedule: (() -> Void)? = nil,
        terminateAction: (@MainActor @Sendable () -> Void)? = nil
    ) {
        beforeSchedule?()

        let initialDismissedSheets = dismissAllAttachedSheets()
        let hadModalWindow = (NSApp?.modalWindow != nil)
        if hadModalWindow {
            NSApp?.abortModal()
        }

        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Safe termination requested (reason=\(reason), dismissedSheets=\(initialDismissedSheets), abortedModal=\(hadModalWindow)); scheduling CFRunLoop(defaultMode) terminate"
        )

        let mainRunLoop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRunLoop, CFRunLoopMode.defaultMode.rawValue) {
            MainActor.assumeIsolated {
                let residualDismissedSheets = dismissAllAttachedSheets()
                let hadResidualModal = (NSApp?.modalWindow != nil)
                if hadResidualModal {
                    NSApp?.abortModal()
                }
                AppLogCenter.shared.info(
                    category: .app,
                    source: logSource,
                    "Invoking NSApp.terminate(nil) on CFRunLoop(defaultMode) (reason=\(reason), residualDismissedSheets=\(residualDismissedSheets), residualAbortedModal=\(hadResidualModal))"
                )
                if let terminateAction {
                    terminateAction()
                } else {
                    NSApp?.terminate(nil)
                }
            }
        }
        CFRunLoopWakeUp(mainRunLoop)
    }
}
