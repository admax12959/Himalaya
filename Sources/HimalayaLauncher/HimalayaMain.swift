import Darwin
import Foundation
import HimalayaFeatures

@main
struct HimalayaEntry {
    @MainActor
    static func main() {
        let args = CommandLine.arguments

        if args.contains("--cli-status") {
            let exitCode = CLIStatusRunner.runSynchronously()
            exit(exitCode)
        }
        if args.contains("--cli-env") {
            let exitCode = CLICommandsRunner.runEnvSynchronously()
            exit(exitCode)
        }
        if args.contains("--cli-doctor") {
            let exitCode = CLICommandsRunner.runDoctorSynchronously()
            exit(exitCode)
        }
        if args.contains("--cli-usage") {
            let exitCode = CLICommandsRunner.runUsageSynchronously()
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
