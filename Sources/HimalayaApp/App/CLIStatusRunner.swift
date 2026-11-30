import CoreFoundation
import Foundation
import HimalayaCore
import HimalayaInfra
import os

public struct CLIStatusPayload: Codable, Sendable {
    public let app: String
    public let bundleIdentifier: String
    public let appearance: String
    public let palette: String
    public let language: String
    public let sourceMode: String
    public let managedSingBoxInstalled: Bool
    public let managedSingBoxRunning: Bool
    public let managedSingBoxPort: Int
    public let proxy: ProxyConfig
    public let proxyHealth: ProxyHealthReport
    public let discoveredApps: [DiscoveredApp]
    public let runtimeExists: Bool
}

/// Non-blocking `--cli-status` JSON status emitter.
/// Pumps `RunLoop.main` + `CFRunLoopStop` instead of blocking Thread 0 on a `DispatchSemaphore`,
/// eliminating main-thread deadlock risks and `@unchecked Sendable` wrappers.
enum CLIStatusRunner {
    private static let logger = Logger(subsystem: "dev.himalaya.macos", category: "CLIStatusRunner")

    @MainActor
    static func runSynchronously() -> Int32 {
        var exitCode: Int32 = 1
        var finished = false

        Task {
            exitCode = await runAsync()
            finished = true
            CFRunLoopStop(CFRunLoopGetMain())
        }

        while !finished {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        return exitCode
    }

    nonisolated static func runAsync() async -> Int32 {
        do {
            let paths = AppSupportPaths()
            let prefs = loadJSONOrDefault(AppPreferences.self, from: paths.preferencesURL, defaultValue: AppPreferences())
            let config = loadJSONOrDefault(ProxyConfig.self, from: paths.configURL, defaultValue: ProxyConfig())
            let profile = loadJSONOrDefault(
                SingBoxProfileConfig.self,
                from: paths.singBoxProfileURL,
                defaultValue: SingBoxProfileConfig()
            )
            let sbController = ManagedSingBoxController(paths: paths)
            let sbStatus = await sbController.inspectStatus()
            let health = await ProxyHealthProbe.probe(config: config, timeoutMs: 400)
            let apps = AppDiscovery.discoverAntigravityApps()
            let runtimeExists = FileManager.default.fileExists(
                atPath: paths.runtimeAppURL(appName: "Antigravity.app").path
            )

            let payload = CLIStatusPayload(
                app: "Himalaya",
                bundleIdentifier: "dev.himalaya.macos",
                appearance: prefs.appearance.rawValue,
                palette: prefs.palette.rawValue,
                language: prefs.language.rawValue,
                sourceMode: config.sourceMode.rawValue,
                managedSingBoxInstalled: sbStatus.isInstalled,
                managedSingBoxRunning: sbStatus.isRunning,
                managedSingBoxPort: profile.listenPort,
                proxy: config,
                proxyHealth: health,
                discoveredApps: apps,
                runtimeExists: runtimeExists
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(payload)
            if let json = String(data: data, encoding: .utf8) {
                print(json)
                fflush(stdout)
            }
            return 0
        } catch {
            Self.logger.error("CLI status failed: \(error.localizedDescription, privacy: .public)")
            fputs("CLI status error: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    nonisolated private static func loadJSONOrDefault<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        defaultValue: T
    ) -> T {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return defaultValue
        }
        do {
            return try AtomicFileStore.readJSON(type, from: url)
        } catch {
            Self.logger.error(
                "Failed to read \(url.lastPathComponent, privacy: .public) at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return defaultValue
        }
    }
}
