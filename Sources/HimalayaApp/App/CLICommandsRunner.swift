import Foundation
import HimalayaCore
import HimalayaInfra
import os

/// Shell syntax for `--cli-env` output.
public enum CLIEnvShell: String, Sendable, Equatable, CaseIterable {
    case sh
    case fish
}

/// Time range window for `--cli-usage` output.
public enum CLIUsageRange: String, Sendable, Equatable, CaseIterable {
    case hours24 = "24h"
    case days7 = "7d"
    case days14 = "14d"
    case days30 = "30d"
    case all = "all"

    public var preset: UsageRangePreset {
        switch self {
        case .hours24: return .last24h
        case .days7: return .days7
        case .days14: return .days14
        case .days30: return .days30
        case .all: return .all
        }
    }
}

/// Structured JSON payload for `--cli-doctor --json`.
public struct CLIDoctorPayload: Codable, Sendable, Equatable {
    public struct Probe: Codable, Sendable, Equatable {
        public let id: Int
        public let name: String
        public let severity: String
        public let summary: String
        public let latencyMs: Int?
        public let egressCountryCode: String?
        public let blockReason: String?
        public let detailLines: [String]
    }

    public let app: String
    public let verdict: String
    public let passed: Bool
    public let blockReason: String?
    public let endpointSummary: String
    public let elapsedMs: Int
    public let probes: [Probe]
}

/// Structured JSON payload for `--cli-usage`.
public struct CLIUsagePayload: Codable, Sendable, Equatable {
    public struct ModelEntry: Codable, Sendable, Equatable {
        public let modelID: String
        public let displayName: String
        public let requests: Int
        public let totalTokens: Int64
        public let costUSD: Double
    }

    public let range: String
    public let totalRequests: Int
    public let pricedRequests: Int
    public let totalTokens: Int64
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheHitRate: Double?
    public let totalCostUSD: Double
    public let topModels: [ModelEntry]
}

/// Read-only, zero-side-effect headless CLI command runners (`--cli-env`, `--cli-doctor`, `--cli-usage`).
/// Follows `CLIStatusRunner`'s non-blocking `RunLoop.main` + `CFRunLoopStop` + monotonic watchdog pattern.
public enum CLICommandsRunner {
    private static let logger = Logger(subsystem: "dev.himalaya.macos", category: "CLICommandsRunner")
    public static let defaultDoctorTimeoutSeconds: TimeInterval = 15.0
    public static let defaultUsageTimeoutSeconds: TimeInterval = 20.0

    private static let orderedProxyEnvKeys: [String] = [
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "no_proxy",
        "NODE_USE_ENV_PROXY"
    ]

    private static let orderedHTTPOnlyProxyEnvKeys: [String] = [
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "http_proxy",
        "https_proxy",
        "NODE_USE_ENV_PROXY"
    ]

    private struct ErrorPayload: Codable, Sendable {
        let app: String
        let status: String
        let error: String
    }

    enum ArgumentError: Error, LocalizedError, Sendable {
        case missingValue(String)
        case invalidValue(flag: String, value: String, allowed: String)
        case unknownFlag(String)

        var errorDescription: String? {
            switch self {
            case .missingValue(let flag):
                return "Missing non-empty value for \(flag)"
            case .invalidValue(let flag, let value, let allowed):
                return "Invalid value '\(value)' for \(flag) (allowed: \(allowed))"
            case .unknownFlag(let flag):
                return "Unknown flag: \(flag)"
            }
        }
    }

    struct EnvOptions: Sendable, Equatable {
        var shell: CLIEnvShell = .sh
        var appSupportDirectory: URL?

        static func parse(arguments: [String]) throws -> EnvOptions {
            var options = EnvOptions()
            var index = 1
            while index < arguments.count {
                let arg = arguments[index]
                if arg == "--cli-env" {
                    index += 1
                    continue
                }
                if let rawShell = try consumeFlagValue("--shell", arguments: arguments, index: &index) {
                    guard let parsed = CLIEnvShell(rawValue: rawShell.lowercased()) else {
                        throw ArgumentError.invalidValue(flag: "--shell", value: rawShell, allowed: "sh, fish")
                    }
                    options.shell = parsed
                    continue
                }
                if let rawPath = try consumeFlagValue("--app-support-dir", arguments: arguments, index: &index) {
                    options.appSupportDirectory = URL(fileURLWithPath: rawPath, isDirectory: true)
                    continue
                }
                throw ArgumentError.unknownFlag(arg)
            }
            return options
        }
    }

    struct DoctorOptions: Sendable, Equatable {
        var json: Bool = false
        var appSupportDirectory: URL?
        var skipAppDiscovery: Bool = false

        static func parse(arguments: [String]) throws -> DoctorOptions {
            var options = DoctorOptions()
            var index = 1
            while index < arguments.count {
                let arg = arguments[index]
                if arg == "--cli-doctor" {
                    index += 1
                    continue
                }
                if arg == "--json" {
                    options.json = true
                    index += 1
                    continue
                }
                if arg == "--skip-app-discovery" {
                    options.skipAppDiscovery = true
                    index += 1
                    continue
                }
                if let rawPath = try consumeFlagValue("--app-support-dir", arguments: arguments, index: &index) {
                    options.appSupportDirectory = URL(fileURLWithPath: rawPath, isDirectory: true)
                    continue
                }
                throw ArgumentError.unknownFlag(arg)
            }
            return options
        }
    }

    struct UsageOptions: Sendable, Equatable {
        var range: CLIUsageRange = .days7
        var appSupportDirectory: URL?
        var usageRoots: [URL]?

        static func parse(arguments: [String]) throws -> UsageOptions {
            var options = UsageOptions()
            var index = 1
            while index < arguments.count {
                let arg = arguments[index]
                if arg == "--cli-usage" {
                    index += 1
                    continue
                }
                if let rawRange = try consumeFlagValue("--range", arguments: arguments, index: &index) {
                    guard let parsed = CLIUsageRange(rawValue: rawRange.lowercased()) else {
                        throw ArgumentError.invalidValue(flag: "--range", value: rawRange, allowed: "24h, 7d, 14d, 30d, all")
                    }
                    options.range = parsed
                    continue
                }
                if let rawPath = try consumeFlagValue("--app-support-dir", arguments: arguments, index: &index) {
                    options.appSupportDirectory = URL(fileURLWithPath: rawPath, isDirectory: true)
                    continue
                }
                if let rawRoots = try consumeFlagValue("--usage-roots", arguments: arguments, index: &index) {
                    let parsedRoots = rawRoots
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .map { URL(fileURLWithPath: $0, isDirectory: true) }
                    guard !parsedRoots.isEmpty else {
                        throw ArgumentError.missingValue("--usage-roots")
                    }
                    options.usageRoots = parsedRoots
                    continue
                }
                throw ArgumentError.unknownFlag(arg)
            }
            return options
        }
    }

    // MARK: - 1. --cli-env

    /// Formats shell-safe proxy export/unset commands using `DirectOriginalEngine.buildProxyEnvironment(config:)`.
    public static func formatProxyEnvironmentScript(
        config: ProxyConfig,
        shell: CLIEnvShell
    ) throws -> String {
        let env = try DirectOriginalEngine.buildProxyEnvironment(config: config)

        switch config.routingMode {
        case .direct:
            return formatUnsetLine(keys: orderedProxyEnvKeys, shell: shell)
        case .externalProxy:
            var lines: [String] = []
            lines.reserveCapacity(orderedProxyEnvKeys.count + 1)
            for key in orderedProxyEnvKeys {
                if let value = env[key] {
                    lines.append(formatExportLine(key: key, value: value, shell: shell))
                }
            }
            if !config.supportsHTTPProxy {
                lines.append(formatUnsetLine(keys: orderedHTTPOnlyProxyEnvKeys, shell: shell))
            }
            return lines.joined(separator: "\n")
        }
    }

    @MainActor
    public static func runEnvSynchronously(
        arguments: [String] = CommandLine.arguments
    ) -> Int32 {
        let options: EnvOptions
        do {
            options = try EnvOptions.parse(arguments: arguments)
        } catch {
            writeStderr("CLI env argument error: \(error.localizedDescription)")
            return 2
        }

        do {
            let paths = AppSupportPaths(rootURL: options.appSupportDirectory)
            let config = try loadStrictProxyConfig(from: paths.configURL)
            let script = try formatProxyEnvironmentScript(config: config, shell: options.shell)
            print(script)
            fflush(stdout)
            return 0
        } catch {
            let message = error.localizedDescription
            Self.logger.error("CLI env failed: \(message, privacy: .private)")
            writeStderr("CLI env error: \(message)")
            return 1
        }
    }

    // MARK: - 2. --cli-doctor

    @MainActor
    public static func runDoctorSynchronously(
        arguments: [String] = CommandLine.arguments,
        timeoutSeconds: TimeInterval = defaultDoctorTimeoutSeconds
    ) -> Int32 {
        let options: DoctorOptions
        do {
            options = try DoctorOptions.parse(arguments: arguments)
        } catch {
            let message = error.localizedDescription
            if arguments.contains("--json") {
                emitErrorJSON(status: "invalid_arguments", message: message)
            }
            writeStderr("CLI doctor argument error: \(message)")
            return 2
        }

        return CLIStatusRunner.runWithWatchdog(
            timeoutSeconds: timeoutSeconds,
            label: "CLI doctor",
            onTimeout: { timeoutMessage in
                if options.json {
                    emitErrorJSON(status: "timeout", message: timeoutMessage)
                }
                writeStderr("CLI doctor error: \(timeoutMessage)")
            },
            work: {
                await runDoctorAsync(options: options)
            }
        )
    }

    nonisolated static func runDoctorAsync(options: DoctorOptions) async -> Int32 {
        do {
            let paths = AppSupportPaths(rootURL: options.appSupportDirectory)
            let config = try loadStrictJSONOrDefault(ProxyConfig.self, from: paths.configURL, defaultValue: ProxyConfig())

            let service: NetworkDiagnosticsService
            let context: NetworkDiagnosticsContext
            if options.skipAppDiscovery {
                let isolatedLockURL = paths.rootURL
                    .appendingPathComponent("isolated-no-singleton-lock", isDirectory: false)
                let isolatedDetector = OriginalAppConflictDetector(
                    singletonLockURL: isolatedLockURL,
                    runningAppsProvider: { [] },
                    isPIDAlive: { _ in false }
                )
                service = NetworkDiagnosticsService(
                    conflictDetector: isolatedDetector,
                    proxyProbe: NetworkDiagnosticsService.defaultProxyProbe,
                    httpTransport: NetworkDiagnosticsService.defaultHTTPTransport,
                    directBaselineProvider: nil,
                    systemProxyProvider: { nil },
                    appBundleValidator: { _ in true },
                    cliReadinessProvider: { ctx in
                        AgyCLIReadinessReport(
                            executablePath: nil,
                            executableFound: false,
                            isExecutable: false,
                            terminalPreference: ctx.config.launchOverrides.agyTerminalApp,
                            resolvedTerminalURL: nil
                        )
                    },
                    logCenter: .shared
                )
                context = NetworkDiagnosticsContext(
                    config: config,
                    target: .app,
                    sourceAppURL: nil,
                    requireAppBundlePresence: false
                )
            } else {
                service = NetworkDiagnosticsService.live(logCenter: .shared)
                let sourceURL = config.selectedSourceAppPath
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
                context = NetworkDiagnosticsContext(
                    config: config,
                    target: .app,
                    sourceAppURL: sourceURL,
                    requireAppBundlePresence: false
                )
            }

            let output = try await service.runDiagnostics(context: context)
            let verdict = NetworkDiagnosticsMachine.reduceVerdict(from: output.rows, for: .app)

            let verdictName: String
            let blockReason: String?
            switch verdict {
            case .ready:
                verdictName = "ready"
                blockReason = nil
            case .restricted:
                verdictName = "restricted"
                blockReason = nil
            case .blocked(let reason):
                verdictName = "blocked"
                blockReason = reason.rawValue
            }

            let payload = CLIDoctorPayload(
                app: "Himalaya",
                verdict: verdictName,
                passed: verdict.isLaunchPermitted,
                blockReason: blockReason,
                endpointSummary: output.endpointSummary,
                elapsedMs: output.elapsedMs,
                probes: output.rows.map { row in
                    CLIDoctorPayload.Probe(
                        id: row.probe.rawValue,
                        name: probeName(row.probe),
                        severity: row.severity.rawValue,
                        summary: row.summary,
                        latencyMs: row.latencyMs,
                        egressCountryCode: row.egressCountryCode,
                        blockReason: row.blockReason?.rawValue,
                        detailLines: row.detailLines
                    )
                }
            )

            if options.json {
                try emitJSON(payload)
            } else {
                print(formatDoctorPlainText(payload))
                fflush(stdout)
            }
            return payload.passed ? 0 : 1
        } catch {
            let message = error.localizedDescription
            Self.logger.error("CLI doctor failed: \(message, privacy: .private)")
            if options.json {
                emitErrorJSON(status: "error", message: message)
            }
            writeStderr("CLI doctor error: \(message)")
            return 1
        }
    }

    // MARK: - 3. --cli-usage

    @MainActor
    public static func runUsageSynchronously(
        arguments: [String] = CommandLine.arguments,
        timeoutSeconds: TimeInterval = defaultUsageTimeoutSeconds
    ) -> Int32 {
        let options: UsageOptions
        do {
            options = try UsageOptions.parse(arguments: arguments)
        } catch {
            let message = error.localizedDescription
            emitErrorJSON(status: "invalid_arguments", message: message)
            writeStderr("CLI usage argument error: \(message)")
            return 2
        }

        return CLIStatusRunner.runWithWatchdog(
            timeoutSeconds: timeoutSeconds,
            label: "CLI usage",
            onTimeout: { timeoutMessage in
                emitErrorJSON(status: "timeout", message: timeoutMessage)
                writeStderr("CLI usage error: \(timeoutMessage)")
            },
            work: {
                await runUsageAsync(options: options)
            }
        )
    }

    nonisolated static func runUsageAsync(options: UsageOptions, now: Date = Date()) async -> Int32 {
        do {
            // `cacheFileURL: nil` guarantees 100% read-only execution with zero disk writes.
            let roots = options.usageRoots ?? AntigravityUsageCollector.defaultRoots()
            let collector = AntigravityUsageCollector(roots: roots, cacheFileURL: nil)
            let collected = try await collector.collect(now: now, scope: .full)

            let index = UsageAggregator.prepareIndex(
                turns: collected.turns,
                catalog: BundledPricingSnapshot.defaultCatalog,
                assumeDeduplicated: true,
                conversationMetadata: collected.conversationMetadata
            )
            let snapshot = index.aggregate(preset: options.range.preset, now: now)
            let topModels = snapshot.sortedModels(by: .costDescending).prefix(5).map { model in
                CLIUsagePayload.ModelEntry(
                    modelID: model.canonicalFamilyID,
                    displayName: model.displayName,
                    requests: model.requestCount,
                    totalTokens: model.totalTokens,
                    costUSD: decimalToFiniteDouble(model.totalCostUSD ?? .zero)
                )
            }

            let payload = CLIUsagePayload(
                range: options.range.rawValue,
                totalRequests: snapshot.totalRequests,
                pricedRequests: snapshot.pricedRequests,
                totalTokens: snapshot.totalTokens,
                inputTokens: snapshot.totalInputTokens,
                outputTokens: snapshot.totalOutputTokens,
                cacheReadTokens: snapshot.totalCacheReadTokens,
                cacheHitRate: snapshot.overallCacheHitRate,
                totalCostUSD: decimalToFiniteDouble(snapshot.totalCostUSD),
                topModels: topModels
            )
            try emitJSON(payload)
            return 0
        } catch {
            let message = error.localizedDescription
            Self.logger.error("CLI usage failed: \(message, privacy: .private)")
            emitErrorJSON(status: "error", message: message)
            writeStderr("CLI usage error: \(message)")
            return 1
        }
    }

    // MARK: - Formatting & Shared Utilities

    private static func consumeFlagValue(
        _ flag: String,
        arguments: [String],
        index: inout Int
    ) throws -> String? {
        let arg = arguments[index]
        if arg == flag {
            guard index + 1 < arguments.count else {
                throw ArgumentError.missingValue(flag)
            }
            let raw = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, !raw.hasPrefix("--") else {
                throw ArgumentError.missingValue(flag)
            }
            index += 2
            return raw
        }
        let prefix = flag + "="
        if arg.hasPrefix(prefix) {
            let raw = String(arg.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                throw ArgumentError.missingValue(flag)
            }
            index += 1
            return raw
        }
        return nil
    }

    private static func formatExportLine(key: String, value: String, shell: CLIEnvShell) -> String {
        switch shell {
        case .sh:
            return "export \(key)=\(singleQuotePOSIX(value))"
        case .fish:
            return "set -gx \(key) \(singleQuoteFish(value))"
        }
    }

    private static func formatUnsetLine(keys: [String], shell: CLIEnvShell) -> String {
        let joined = keys.joined(separator: " ")
        switch shell {
        case .sh:
            return "unset \(joined)"
        case .fish:
            return "set -e \(joined)"
        }
    }

    private static func singleQuotePOSIX(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func singleQuoteFish(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    private static func probeName(_ probe: DiagnosticProbeID) -> String {
        switch probe {
        case .localProxyHandshake: return "localProxyHandshake"
        case .egressGeo: return "egressGeo"
        case .upstreamTLS: return "upstreamTLS"
        case .dnsAndProtocolPolicy: return "dnsAndProtocolPolicy"
        case .singleInstance: return "singleInstance"
        }
    }

    private static func formatDoctorPlainText(_ payload: CLIDoctorPayload) -> String {
        var lines: [String] = []
        let headerStatus = payload.verdict.uppercased()
        lines.append("Himalaya Doctor - \(headerStatus) (\(payload.elapsedMs) ms)")
        lines.append("Endpoint: \(payload.endpointSummary)")
        if let blockReason = payload.blockReason {
            lines.append("Blocking reason: \(blockReason)")
        }
        for probe in payload.probes {
            let badge: String
            switch probe.severity {
            case "pass": badge = "PASS"
            case "warn": badge = "WARN"
            case "fail": badge = "FAIL"
            case "skipped": badge = "SKIP"
            default: badge = probe.severity.uppercased()
            }
            let latencySuffix = probe.latencyMs.map { " (\($0) ms)" } ?? ""
            lines.append("[\(badge)] \(probe.name): \(probe.summary)\(latencySuffix)")
        }
        return lines.joined(separator: "\n")
    }

    private static func decimalToFiniteDouble(_ value: Decimal) -> Double {
        let raw = NSDecimalNumber(decimal: value).doubleValue
        return raw.isFinite ? raw : 0.0
    }

    private struct RawProxyEndpointFields: Decodable {
        let host: String?
        let mixedPort: Int?
        let socksPort: Int?
        let httpPort: Int?
        let httpsPort: Int?
    }

    /// Loads `config.json` preserving explicit raw `host`/port values in `.externalProxy` mode
    /// so `ProxyConfig.init(from:)` self-healing cannot mask invalid explicit CLI configurations.
    nonisolated private static func loadStrictProxyConfig(from url: URL) throws -> ProxyConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ProxyConfig()
        }
        let data = try AtomicFileStore.readData(at: url)
        let decoder = JSONDecoder()
        var config = try decoder.decode(ProxyConfig.self, from: data)
        if config.routingMode == .externalProxy {
            let raw = try decoder.decode(RawProxyEndpointFields.self, from: data)
            if let host = raw.host { config.host = host }
            if let mixedPort = raw.mixedPort { config.mixedPort = mixedPort }
            if let socksPort = raw.socksPort { config.socksPort = socksPort }
            if let httpPort = raw.httpPort { config.httpPort = httpPort }
            if let httpsPort = raw.httpsPort { config.httpsPort = httpsPort }
        }
        return config
    }

    nonisolated private static func loadStrictJSONOrDefault<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        defaultValue: T
    ) throws -> T {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return defaultValue
        }
        return try AtomicFileStore.readJSON(type, from: url)
    }

    nonisolated private static func emitJSON<T: Encodable>(_ payload: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        if let json = String(data: data, encoding: .utf8) {
            print(json)
            fflush(stdout)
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

    nonisolated private static func writeStderr(_ line: String) {
        fputs("\(line)\n", stderr)
        fflush(stderr)
    }
}
