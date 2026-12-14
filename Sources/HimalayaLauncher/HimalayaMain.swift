import Darwin
import Foundation
import HimalayaFeatures

@main
struct HimalayaEntry {
    @MainActor
    static func main() {
        // Process-wide defense-in-depth: ignore SIGPIPE so peer socket or pipe closure
        // never terminates the desktop app; POSIX write sites handle EPIPE directly.
        _ = Darwin.signal(SIGPIPE, SIG_IGN)

        let args = CommandLine.arguments

        if args.contains("--cli-status") {
            let exitCode = CLIStatusRunner.runSynchronously()
            exit(exitCode)
        }

        if args.contains("--mcp") {
            let exitCode = MCPServerController.runStdioBridge(arguments: args)
            exit(exitCode)
        }

        if args.contains("--gui-smoke") {
            GUISmokeRunner.run()
        }

        if let idx = args.firstIndex(of: "--dump-ui-snapshots"), idx + 1 < args.count {
            let dirURL = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            do {
                try SnapshotRenderer.renderAll(to: dirURL)
                print("Rendered \(SnapshotRenderer.standardSpecs.count) 2x Retina snapshots to \(dirURL.path)")
                exit(0)
            } catch {
                fputs("Snapshot error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        HimalayaDesktopApp.main()
    }
}
