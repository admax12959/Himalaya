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
    public let proxy: ProxyConfig
    public let proxyHealth: ProxyHealthReport
    public let discoveredApps: [DiscoveredApp]
}

/// Non-blocking `--cli-status` JSON status emitter.
/// Pumps `RunLoop.main` + `CFRunLoopStop` with a bounded monotonic watchdog instead of blocking
/// Thread 0 on a `DispatchSemaphore`, and supports `--app-support-dir <path>` + `--skip-app-discovery`
/// for hermetic verification without touching host `~/Library/Application Support/Himalaya` or `/Applications`.
public enum CLIStatusRunner {
    struct Options: Sendable, Equatable {
        var appSupportDirectory: URL?
        var skipAppDiscovery: Bool

        init(appSupportDirectory: URL? = nil, skipAppDiscovery: Bool = false) {
            self.appSupportDirectory = appSupportDirectory
            self.skipAppDiscovery = skipAppDiscovery
        }

        static func parse(arguments: [String]) throws -> Options {
            var options = Options()
            var index = 1
            while index < arguments.count {
                let arg = arguments[index]
                if arg == "--app-support-dir" {
                    guard index + 1 < arguments.count else {
                        throw OptionError.missingValue("--app-support-dir")
                    }
                    let rawPath = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !rawPath.isEmpty, !rawPath.hasPrefix("--") else {
                        throw OptionError.missingValue("--app-support-dir")
                    }
                    options.appSupportDirectory = URL(fileURLWithPath: rawPath, isDirectory: true)
                    index += 2
                    continue
                }
                if arg.hasPrefix("--app-support-dir=") {
                    let rawPath = String(arg.dropFirst("--app-support-dir=".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !rawPath.isEmpty else {
                        throw OptionError.missingValue("--app-support-dir")
                    }
                    options.appSupportDirectory = URL(fileURLWithPath: rawPath, isDirectory: true)
                    index += 1
                    continue
                }
                if arg == "--skip-app-discovery" {
                    options.skipAppDiscovery = true
                    index += 1
                    continue
                }
                index += 1
            }
            return options
        }
    }

    enum OptionError: Error, LocalizedError, Sendable {
        case missingValue(String)

        var errorDescription: String? {
            switch self {
            case .missingValue(let flag):
                return "Missing non-empty path value for \(flag)"
            }
        }
    }

    private struct ErrorPayload: Codable, Sendable {
        let app: String
        let status: String
        let error: String
    }

    @MainActor
    private final class CompletionBox {
        var exitCode: Int32?
    }

    private static let logger = Logger(subsystem: "dev.himalaya.macos", category: "CLIStatusRunner")
    public static let defaultWatchdogTimeoutSeconds: TimeInterval = 8.0

    @MainActor
    internal static func runWithWatchdog(
        timeoutSeconds: TimeInterval,
        label: String,
        onTimeout: @MainActor (String) -> Void,
        work: @escaping @Sendable () async -> Int32
    ) -> Int32 {
        let box = CompletionBox()
        let boundedTimeout = max(0.1, timeoutSeconds)
        let deadlineUptime = ProcessInfo.processInfo.systemUptime + boundedTimeout

        let worker = Task { @MainActor in
            let code = await work()
            guard box.exitCode == nil else { return }
            box.exitCode = code
            CFRunLoopStop(CFRunLoopGetMain())
        }

        while box.exitCode == nil {
            let remaining = deadlineUptime - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                worker.cancel()
                let timeoutMessage = String(format: "%@ timed out after %.1fs", label, boundedTimeout)
                Self.logger.error("\(timeoutMessage, privacy: .public)")
                onTimeout(timeoutMessage)
                return 124
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: min(0.05, remaining)))
        }

        return box.exitCode ?? 1
    }

    @MainActor
    public static func runSynchronously(
        arguments: [String] = CommandLine.arguments,
        timeoutSeconds: TimeInterval = defaultWatchdogTimeoutSeconds
    ) -> Int32 {
        let options: Options
        do {
            options = try Options.parse(arguments: arguments)
        } catch {
            let message = error.localizedDescription
            emitErrorJSON(status: "invalid_arguments", message: message)
            fputs("CLI status argument error: \(message)\n", stderr)
            fflush(stderr)
            return 2
        }

        return runWithWatchdog(
            timeoutSeconds: timeoutSeconds,
            label: "CLI status",
            onTimeout: { timeoutMessage in
                emitErrorJSON(status: "timeout", message: timeoutMessage)
                fputs("CLI status error: \(timeoutMessage)\n", stderr)
                fflush(stderr)
            },
            work: {
                await runAsync(options: options)
            }
        )
    }

    nonisolated static func runAsync(options: Options = Options()) async -> Int32 {
        do {
            let paths = AppSupportPaths(rootURL: options.appSupportDirectory)
            let prefs = loadJSONOrDefault(AppPreferences.self, from: paths.preferencesURL, defaultValue: AppPreferences())
            let config = loadJSONOrDefault(ProxyConfig.self, from: paths.configURL, defaultValue: ProxyConfig())
            let health = await ProxyHealthProbe.probe(config: config, timeoutMs: 400)
            let apps = options.skipAppDiscovery ? [] : AppDiscovery.discoverAntigravityApps()

            let payload = CLIStatusPayload(
                app: "Himalaya",
                bundleIdentifier: "dev.himalaya.macos",
                appearance: prefs.appearance.rawValue,
                palette: prefs.palette.rawValue,
                language: prefs.language.rawValue,
                proxy: config,
                proxyHealth: health,
                discoveredApps: apps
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
            let message = error.localizedDescription
            Self.logger.error("CLI status failed: \(message, privacy: .private)")
            emitErrorJSON(status: "error", message: message)
            fputs("CLI status error: \(message)\n", stderr)
            fflush(stderr)
            return 1
        }
    }

    nonisolated private static func emitErrorJSON(status: String, message: String) {
        let payload = ErrorPayload(app: "Himalaya", status: status, error: message)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(payload), let json = String(data: data, encoding: .utf8) {
            print(json)
            fflush(stdout)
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
                "Failed to read \(url.lastPathComponent, privacy: .public) at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return defaultValue
        }
    }
}
