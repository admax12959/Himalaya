public import Foundation
public import HimalayaCore

public enum AntigravityInstaller {
    public static let officialDownloadURL = URL(string: "https://antigravity.google/download")!

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    public static func detectHomebrewPath() -> String? {
        let fm = FileManager.default
        for candidate in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] {
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public static func installViaHomebrew(proxyConfig: ProxyConfig) async throws {
        guard let brewPath = detectHomebrewPath() else {
            throw NSError(
                domain: "Himalaya.AntigravityInstaller",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Homebrew not found"]
            )
        }

        let params = try DirectOriginalEngine.buildLaunchParameters(config: proxyConfig)
        let env = DirectOriginalEngine.applyEnvironment(
            params.environment,
            for: proxyConfig,
            to: ProcessInfo.processInfo.environment
        )

        try Task.checkCancellation()

        let result = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: brewPath),
            arguments: ["install", "--cask", "antigravity"],
            environment: env,
            timeout: .seconds(600)
        )

        if Task.isCancelled {
            throw CancellationError()
        }

        guard result.exitCode == 0 else {
            let detail = result.timedOut
                ? "Homebrew install timed out"
                : (result.stderr.isEmpty ? "Homebrew install failed (exit \(result.exitCode))" : result.stderr)
            throw NSError(
                domain: "Himalaya.AntigravityInstaller",
                code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: detail]
            )
        }
    }
}
