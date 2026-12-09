import Foundation
import HimalayaCore
import HimalayaInfra

/// Fake `ColabToolchainResolver.ProcessRunner` factories. The resolver's combined Python probe is fail-closed
/// (a probe without a JSON verdict marks every private symbol missing), so tests that need a "healthy" CLI must
/// answer the `-c` probe explicitly. Nothing here spawns a real process.
enum ToolchainProbeStubs {
    /// Answers the combined Python probe (`python -c ...`) with a healthy verdict and every other invocation (uv `--version`) with empty success.
    /// `version == nil` makes the resolver fall back to executing the fake `colab version`.
    static func healthyRunner(
        version: String? = nil,
        missingSymbols: [String] = [],
        pySocks: Bool = true,
        onProbe: (@Sendable () -> Void)? = nil
    ) -> ColabToolchainResolver.ProcessRunner {
        let payload: String = {
            let object: [String: Any] = [
                "socks": pySocks,
                "certifi": NSNull(),
                "version": version.map { $0 as Any } ?? NSNull(),
                "missingSymbols": missingSymbols,
            ]
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }()
        return { _, args, _, _ in
            if args.first == "-c" {
                onProbe?()
                return SubprocessOutput(exitCode: 0, stdout: payload + "\n", stderr: "")
            }
            return SubprocessOutput(exitCode: 0, stdout: "", stderr: "")
        }
    }
}
