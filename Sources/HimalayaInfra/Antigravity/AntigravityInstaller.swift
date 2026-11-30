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

        let host = proxyConfig.formattedHostForURL
        var env = ProcessInfo.processInfo.environment
        env["ALL_PROXY"] = "socks5h://\(host):\(proxyConfig.effectiveSocksPort)"
        env["HTTP_PROXY"] = "http://\(host):\(proxyConfig.effectiveHttpPort)"
        env["HTTPS_PROXY"] = "http://\(host):\(proxyConfig.effectiveHttpsPort)"
        env["NO_PROXY"] = proxyConfig.noProxy

        let result: (Int32, String) = await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: brewPath)
            proc.arguments = ["install", "--cask", "antigravity"]
            proc.environment = env
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = Pipe()
            do {
                try proc.run()
            } catch {
                return (-1, error.localizedDescription)
            }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(data: errData, encoding: .utf8) ?? "")
        }.value

        guard result.0 == 0 else {
            throw NSError(
                domain: "Himalaya.AntigravityInstaller",
                code: Int(result.0),
                userInfo: [NSLocalizedDescriptionKey: result.1.isEmpty ? "Homebrew install failed" : result.1]
            )
        }
    }
}
