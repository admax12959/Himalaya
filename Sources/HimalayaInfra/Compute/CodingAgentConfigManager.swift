public import Foundation
public import HimalayaCore
import Darwin
import os

/// Errors encountered while reading, validating, or atomically updating local coding agent configs.
public enum CodingAgentConfigError: Error, Sendable, Equatable {
    case symlinkRejected
    case invalidJSONRoot
    case invalidJSONSection(String)
    case corruptedManagedFence
    case conflictingUnmanagedTOML(String)
    case readOnlyProtected
    case corruptedLedger
    case untrackedManagedResidue
    case ioFailed
}

/// Thread-safe actor managing zero-loss provider import and guaranteed shutdown cleanup
/// for Pi, OpenCode, Codex CLI, and Claude Code.
///
/// Safety contracts:
/// - Rejects leaf file symlinks and cross-UID symlinks while resolving user-owned (`getuid()`) dotfiles directory symlinks.
/// - Respects user read-only file protection (`0o400` / `0o444` / immutable flags) fail-closed without escalating permissions.
/// - Serializes operations behind an actor-level async mutex gate so `importBindings` and `cleanupBindings` never interleave across `await`.
/// - Persists `compute/agent-bindings.json` (`0o600`) in a single batch WAL `fsync` before mutating target files, and fails closed if the ledger is corrupted.
public actor CodingAgentConfigManager: CodingAgentBindingManaging {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "CodingAgentConfigManager")

    public static let managedFenceBegin = "# BEGIN HIMALAYA-COLAB MANAGED"
    public static let managedFenceEnd = "# END HIMALAYA-COLAB MANAGED"

    private static let opencodeDefaultSchemaURL = "https://opencode.ai/config.json"

    private static let claudeManagedEnvKeys = [
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_MODEL"
    ]

    // MARK: - Persisted Ledger Schema (`compute/agent-bindings.json`, `0o600`)

    private enum EnvValueSnapshot: Codable, Sendable, Equatable {
        case absent
        case present(String)
        /// Single-element JSON array wrapper (`"[null]"`, `"[123]"`, `"[true]"`) preserving non-string user JSON values.
        case presentNonStringJSON(String)
    }

    private struct ClaudeEnvSnapshot: Codable, Sendable, Equatable {
        var envObjectExistedBefore: Bool
        var originalValues: [String: EnvValueSnapshot]
        var writtenValues: [String: String]
    }

    private struct AgentLedgerEntry: Codable, Sendable, Equatable {
        var agent: CodingAgentKind
        var endpointID: String
        var modelAlias: String
        var baseURLRoot: String
        var openAIBaseURL: String
        var updatedAt: Date
        var claudeEnvSnapshot: ClaudeEnvSnapshot?
        var configFileExistedBefore: Bool?
        var secondaryFileExistedBefore: Bool?
    }

    private struct BindingLedger: Codable, Sendable, Equatable {
        static let currentSchemaVersion = 1
        var schemaVersion: Int = BindingLedger.currentSchemaVersion
        var bindings: [String: AgentLedgerEntry] = [:]
    }

    private enum LedgerState {
        case unloaded
        case loaded(BindingLedger)
        case corrupted(String)
    }

    private struct PreparedFileMutation {
        let resolvedURL: URL
        let data: Data
        let permissions: mode_t
    }

    private struct PreparedAgentImport {
        let agent: CodingAgentKind
        let ledgerEntry: AgentLedgerEntry
        let mutations: [PreparedFileMutation]
    }

    // MARK: - Dependencies & Actor-Isolated State

    public nonisolated let appSupportPaths: AppSupportPaths
    public nonisolated let homeDirectoryURL: URL

    private let explicitCLISearchPaths: [String]?
    private let cliDetectionCacheTTL: Duration
    private var resolvedCLISearchPathsCache: [String]?
    private var cachedInstalledAgents: (map: [CodingAgentKind: String], expiresAt: ContinuousClock.Instant)?

    private var ledgerState: LedgerState = .unloaded
    private var isOperationRunning = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.compute.agent-bindings")
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory

    public init(
        appSupportPaths: AppSupportPaths = AppSupportPaths(),
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        cliSearchPaths: [String]? = nil,
        cliDetectionCacheTTL: Duration = .seconds(5),
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .app
    ) {
        self.appSupportPaths = appSupportPaths
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
        // Zero synchronous filesystem scanning on `@MainActor` cold start: `defaultCLISearchPaths`
        // is evaluated lazily inside the actor on first CLI probe.
        self.explicitCLISearchPaths = cliSearchPaths
        self.cliDetectionCacheTTL = cliDetectionCacheTTL
        self.logCenter = logCenter
        self.logCategory = logCategory
    }

    /// Backup path written (`0o600`) whenever a corrupted `agent-bindings.json` is detected fail-closed.
    public nonisolated var corruptedLedgerBackupURL: URL {
        appSupportPaths.computeDirectoryURL
            .appendingPathComponent("agent-bindings.corrupt.json", isDirectory: false)
    }

    /// Invalidates cached CLI executable detection and lazily discovered `fnm`/`nvm` search paths.
    public func invalidateDetectionCache() {
        cachedInstalledAgents = nil
        if explicitCLISearchPaths == nil {
            resolvedCLISearchPathsCache = nil
        }
    }

    public static func defaultCLISearchPaths(
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()

        func appendDir(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let expanded: String
            if trimmed.hasPrefix("~/") {
                expanded = homeDirectoryURL.appendingPathComponent(String(trimmed.dropFirst(2))).standardizedFileURL.path
            } else {
                expanded = trimmed
            }
            if !seen.contains(expanded) {
                seen.insert(expanded)
                ordered.append(expanded)
            }
        }

        if let pathEnv = environment["PATH"] {
            for component in pathEnv.split(separator: ":") {
                appendDir(String(component))
            }
        }

        let homePath = homeDirectoryURL.standardizedFileURL.path
        let fixedDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(homePath)/Library/Application Support/fnm/aliases/default/bin",
            "\(homePath)/.local/share/fnm/aliases/default/bin",
            "\(homePath)/.fnm/aliases/default/bin",
            "\(homePath)/Library/pnpm",
            "\(homePath)/.local/share/pnpm",
            "\(homePath)/.local/share/mise/shims",
            "\(homePath)/.asdf/shims",
            "\(homePath)/.local/bin",
            "\(homePath)/.opencode/bin",
            "\(homePath)/.npm-global/bin",
            "\(homePath)/.volta/bin",
            "\(homePath)/.bun/bin",
            "\(homePath)/.cargo/bin"
        ]
        for dir in fixedDirs {
            appendDir(dir)
        }

        let fm = FileManager.default
        let fnmVersionRoots = [
            homeDirectoryURL.appendingPathComponent("Library/Application Support/fnm/node-versions", isDirectory: true),
            homeDirectoryURL.appendingPathComponent(".local/share/fnm/node-versions", isDirectory: true),
            homeDirectoryURL.appendingPathComponent(".fnm/node-versions", isDirectory: true)
        ]
        for root in fnmVersionRoots {
            if let entries = try? fm.contentsOfDirectory(atPath: root.path) {
                let sorted = entries.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
                for version in sorted {
                    let binURL = root
                        .appendingPathComponent(version, isDirectory: true)
                        .appendingPathComponent("installation", isDirectory: true)
                        .appendingPathComponent("bin", isDirectory: true)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: binURL.path, isDirectory: &isDir), isDir.boolValue {
                        appendDir(binURL.path)
                    }
                }
            }
        }

        let nvmRoot = homeDirectoryURL.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(atPath: nvmRoot.path) {
            let sorted = entries.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            for version in sorted {
                let binURL = nvmRoot
                    .appendingPathComponent(version, isDirectory: true)
                    .appendingPathComponent("bin", isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: binURL.path, isDirectory: &isDir), isDir.boolValue {
                    appendDir(binURL.path)
                }
            }
        }

        for dir in ["/usr/bin", "/bin"] {
            appendDir(dir)
        }
        return ordered
    }

    // MARK: - CodingAgentBindingManaging

    public func detectInstalledAgents() async -> [CodingAgentKind: String] {
        detectInstalledAgentsCached()
    }

    public func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState] {
        await acquireOperationGate()
        defer { releaseOperationGate() }

        let installed = detectInstalledAgentsCached()
        switch ensureLedgerLoaded() {
        case .corrupted(let code):
            var corruptedOverrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
            for agent in CodingAgentKind.allCases {
                corruptedOverrides[agent] = (.failed, code)
            }
            return buildStatusMap(
                installed: installed,
                ledger: BindingLedger(),
                activeEndpointID: activeEndpointID,
                overrides: corruptedOverrides
            )

        case .loaded(let ledger):
            return buildStatusMap(
                installed: installed,
                ledger: ledger,
                activeEndpointID: activeEndpointID,
                overrides: [:]
            )
        }
    }

    public func importBindings(
        agents: Set<CodingAgentKind>,
        descriptor: CodingAgentEndpointDescriptor
    ) async -> [CodingAgentKind: CodingAgentBindingState] {
        await acquireOperationGate()
        defer { releaseOperationGate() }

        let installed = detectInstalledAgentsCached()
        defer { cachedInstalledAgents = nil }

        let initialLedger: BindingLedger
        switch ensureLedgerLoaded() {
        case .corrupted(let code):
            var corruptedOverrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
            for agent in CodingAgentKind.allCases where agents.contains(agent) {
                corruptedOverrides[agent] = (.failed, code)
            }
            logWarning("Refused coding agent import because agent-bindings.json is corrupted (fail-closed)")
            return buildStatusMap(
                installed: installed,
                ledger: BindingLedger(),
                activeEndpointID: descriptor.endpointID,
                overrides: corruptedOverrides
            )

        case .loaded(let loaded):
            initialLedger = loaded
        }

        // If cancelled while queued behind an earlier operation, exit cleanly without touching configs!
        if Task.isCancelled {
            return buildStatusMap(
                installed: installed,
                ledger: initialLedger,
                activeEndpointID: descriptor.endpointID,
                overrides: [:]
            )
        }

        var workingLedger = initialLedger
        var overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
        var preparedImports: [PreparedAgentImport] = []

        // Phase 1: Synchronous validation & snapshot staging (zero `await`s -> zero torn reads!).
        for agent in CodingAgentKind.allCases where agents.contains(agent) {
            if Task.isCancelled {
                break
            }
            let previousEntry = workingLedger.bindings[agent.rawValue]
            do {
                let prepared = try prepareAgentImport(
                    agent: agent,
                    descriptor: descriptor,
                    previousEntry: previousEntry
                )
                workingLedger.bindings[agent.rawValue] = prepared.ledgerEntry
                preparedImports.append(prepared)
            } catch {
                let code = errorCode(for: error)
                overrides[agent] = (.failed, code)
                logWarning("Failed to prepare coding agent \(agent.rawValue) (reason=\(code))")
            }
        }

        if Task.isCancelled || preparedImports.isEmpty {
            return buildStatusMap(
                installed: installed,
                ledger: initialLedger,
                activeEndpointID: descriptor.endpointID,
                overrides: overrides
            )
        }

        // Phase 2: Single batched pre-write WAL flush (1 `fsync` total across all staged agents).
        do {
            try await saveLedger(workingLedger)
            ledgerState = .loaded(workingLedger)
        } catch {
            let code = errorCode(for: error)
            for item in preparedImports {
                overrides[item.agent] = (.failed, code)
            }
            logWarning("Failed persisting coding agent WAL ledger before import (reason=\(code))")
            return buildStatusMap(
                installed: installed,
                ledger: initialLedger,
                activeEndpointID: descriptor.endpointID,
                overrides: overrides
            )
        }

        // Phase 3: Commit validated file mutations atomically; roll back unwritten ledger entries on error or cancellation.
        var importedAgents: [String] = []
        var needsLedgerRollbackFlush = false

        for (index, item) in preparedImports.enumerated() {
            if Task.isCancelled {
                for remaining in preparedImports[index...] {
                    restoreLedgerEntry(
                        for: remaining.agent,
                        from: initialLedger,
                        into: &workingLedger
                    )
                }
                needsLedgerRollbackFlush = true
                break
            }

            do {
                try commitPreparedMutations(item.mutations)
                importedAgents.append(item.agent.rawValue)
            } catch {
                restoreLedgerEntry(
                    for: item.agent,
                    from: initialLedger,
                    into: &workingLedger
                )
                needsLedgerRollbackFlush = true
                let code = errorCode(for: error)
                overrides[item.agent] = (.failed, code)
                logWarning("Failed writing coding agent \(item.agent.rawValue) config (reason=\(code))")
            }
        }

        if needsLedgerRollbackFlush {
            try? await saveLedger(workingLedger)
        }
        ledgerState = .loaded(workingLedger)

        if !importedAgents.isEmpty {
            logInfo("Imported Colab provider into \(importedAgents.count) coding agent(s): \(importedAgents.joined(separator: ", "))")
        }

        return buildStatusMap(
            installed: installed,
            ledger: workingLedger,
            activeEndpointID: descriptor.endpointID,
            overrides: overrides
        )
    }

    public func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState] {
        await acquireOperationGate()
        defer { releaseOperationGate() }

        let installed = detectInstalledAgentsCached()
        defer { cachedInstalledAgents = nil }

        var ledger: BindingLedger
        switch ensureLedgerLoaded() {
        case .corrupted(let code):
            let targets = agents ?? Set(CodingAgentKind.allCases)
            var corruptedOverrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
            for agent in CodingAgentKind.allCases where targets.contains(agent) {
                corruptedOverrides[agent] = (.failed, code)
            }
            logWarning("Refused coding agent cleanup because agent-bindings.json is corrupted (fail-closed)")
            return buildStatusMap(
                installed: installed,
                ledger: BindingLedger(),
                activeEndpointID: nil,
                overrides: corruptedOverrides
            )

        case .loaded(let loaded):
            ledger = loaded
        }

        let targets: [CodingAgentKind] = if let agents {
            CodingAgentKind.allCases.filter { agents.contains($0) }
        } else {
            CodingAgentKind.allCases.filter { ledger.bindings[$0.rawValue] != nil }
        }

        var overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
        var cleanedAgents: [String] = []
        var modifiedByUserAgents: [String] = []
        var ledgerMutated = false

        for agent in targets {
            if Task.isCancelled {
                break
            }
            let entry = ledger.bindings[agent.rawValue]
            do {
                switch agent {
                case .pi:
                    try cleanupPi(fileExistedBefore: entry?.configFileExistedBefore)
                    if ledger.bindings.removeValue(forKey: agent.rawValue) != nil {
                        ledgerMutated = true
                    }
                    cleanedAgents.append(agent.rawValue)

                case .opencode:
                    try cleanupOpenCode(fileExistedBefore: entry?.configFileExistedBefore)
                    if ledger.bindings.removeValue(forKey: agent.rawValue) != nil {
                        ledgerMutated = true
                    }
                    cleanedAgents.append(agent.rawValue)

                case .codex:
                    try cleanupCodex(
                        configExistedBefore: entry?.configFileExistedBefore,
                        profileExistedBefore: entry?.secondaryFileExistedBefore
                    )
                    if ledger.bindings.removeValue(forKey: agent.rawValue) != nil {
                        ledgerMutated = true
                    }
                    cleanedAgents.append(agent.rawValue)

                case .claudeCode:
                    let outcome = try cleanupClaude(
                        snapshot: entry?.claudeEnvSnapshot,
                        fileExistedBefore: entry?.configFileExistedBefore
                    )
                    if ledger.bindings.removeValue(forKey: agent.rawValue) != nil {
                        ledgerMutated = true
                    }
                    switch outcome {
                    case .restoredCleanly:
                        cleanedAgents.append(agent.rawValue)
                    case .preservedUserEdits:
                        modifiedByUserAgents.append(agent.rawValue)
                        overrides[agent] = (.modifiedByUser, "user_modified")
                    }
                }
            } catch {
                let code = errorCode(for: error)
                overrides[agent] = (.failed, code)
                logWarning("Failed to clean up coding agent \(agent.rawValue) (reason=\(code))")
            }
        }

        if ledgerMutated {
            do {
                try await saveLedger(ledger)
                ledgerState = .loaded(ledger)
            } catch {
                let code = errorCode(for: error)
                logWarning("Failed persisting coding agent ledger after cleanup (reason=\(code))")
            }
        }

        if !cleanedAgents.isEmpty {
            logInfo("Cleaned up Colab provider from \(cleanedAgents.count) coding agent(s): \(cleanedAgents.joined(separator: ", "))")
        }
        if !modifiedByUserAgents.isEmpty {
            logInfo("Preserved user-modified coding agent config without overwrite: \(modifiedByUserAgents.joined(separator: ", "))")
        }

        return buildStatusMap(
            installed: installed,
            ledger: ledger,
            activeEndpointID: nil,
            overrides: overrides
        )
    }

    // MARK: - Operation Gate & Cached CLI Detection

    private func acquireOperationGate() async {
        if !isOperationRunning {
            isOperationRunning = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    private func releaseOperationGate() {
        if !operationWaiters.isEmpty {
            let next = operationWaiters.removeFirst()
            next.resume()
        } else {
            isOperationRunning = false
        }
    }

    private func resolvedCLISearchPaths() -> [String] {
        if let explicit = explicitCLISearchPaths {
            return explicit
        }
        if let cached = resolvedCLISearchPathsCache {
            return cached
        }
        let discovered = Self.defaultCLISearchPaths(homeDirectoryURL: homeDirectoryURL)
        resolvedCLISearchPathsCache = discovered
        return discovered
    }

    private func detectInstalledAgentsCached() -> [CodingAgentKind: String] {
        if let cached = cachedInstalledAgents, ContinuousClock.now < cached.expiresAt {
            return cached.map
        }
        let searchDirs = resolvedCLISearchPaths()
        var found: [CodingAgentKind: String] = [:]
        let fm = FileManager.default
        for agent in CodingAgentKind.allCases {
            let binName = agent.cliExecutableName
            for dir in searchDirs {
                let candidate = URL(fileURLWithPath: dir, isDirectory: true)
                    .appendingPathComponent(binName, isDirectory: false)
                    .path
                if fm.isExecutableFile(atPath: candidate) {
                    found[agent] = candidate
                    break
                }
            }
        }
        cachedInstalledAgents = (found, ContinuousClock.now.advanced(by: cliDetectionCacheTTL))
        return found
    }

    private func restoreLedgerEntry(
        for agent: CodingAgentKind,
        from initial: BindingLedger,
        into current: inout BindingLedger
    ) {
        if let prev = initial.bindings[agent.rawValue] {
            current.bindings[agent.rawValue] = prev
        } else {
            current.bindings.removeValue(forKey: agent.rawValue)
        }
    }

    private func prepareAgentImport(
        agent: CodingAgentKind,
        descriptor: CodingAgentEndpointDescriptor,
        previousEntry: AgentLedgerEntry?
    ) throws -> PreparedAgentImport {
        switch agent {
        case .pi:
            return try preparePiImport(descriptor: descriptor, previousEntry: previousEntry)
        case .opencode:
            return try prepareOpenCodeImport(descriptor: descriptor, previousEntry: previousEntry)
        case .codex:
            return try prepareCodexImport(descriptor: descriptor, previousEntry: previousEntry)
        case .claudeCode:
            return try prepareClaudeImport(descriptor: descriptor, previousEntry: previousEntry)
        }
    }

    private func commitPreparedMutations(_ mutations: [PreparedFileMutation]) throws {
        var previousBackups: [(url: URL, existed: Bool, data: Data?, perms: mode_t)] = []
        previousBackups.reserveCapacity(mutations.count)

        do {
            for mutation in mutations {
                var st = stat()
                let existed = (lstat(mutation.resolvedURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG)
                let priorData = existed ? (try? AtomicFileStore.readData(at: mutation.resolvedURL)) : nil
                let priorPerms = existed ? (st.st_mode & 0o777) : 0o600
                previousBackups.append((mutation.resolvedURL, existed, priorData, priorPerms))

                try writeRawAtomically(mutation.data, to: mutation.resolvedURL, permissions: mutation.permissions)
            }
        } catch {
            // Best-effort rollback of earlier files in a multi-file agent mutation (e.g. Codex config + profile).
            for backup in previousBackups.reversed() {
                if backup.existed, let data = backup.data {
                    try? AtomicFileStore.writeAtomically(data, to: backup.url, permissions: backup.perms)
                } else if !backup.existed {
                    try? FileManager.default.removeItem(at: backup.url)
                }
            }
            throw error
        }
    }

    // MARK: - Target Config File URLs

    public nonisolated func piModelsURL() -> URL {
        homeDirectoryURL
            .appendingPathComponent(".pi", isDirectory: true)
            .appendingPathComponent("agent", isDirectory: true)
            .appendingPathComponent("models.json", isDirectory: false)
    }

    public nonisolated func opencodeConfigURL() -> URL {
        homeDirectoryURL
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("opencode", isDirectory: true)
            .appendingPathComponent("opencode.json", isDirectory: false)
    }

    public nonisolated func codexConfigURL() -> URL {
        homeDirectoryURL
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("config.toml", isDirectory: false)
    }

    public nonisolated func codexProfileURL() -> URL {
        homeDirectoryURL
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("\(CodingAgentEndpointDescriptor.codexProfileName).config.toml", isDirectory: false)
    }

    public nonisolated func claudeSettingsURL() -> URL {
        homeDirectoryURL
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
    }

    // MARK: - 1. Pi (`~/.pi/agent/models.json`)

    private func preparePiImport(
        descriptor: CodingAgentEndpointDescriptor,
        previousEntry: AgentLedgerEntry?
    ) throws -> PreparedAgentImport {
        let resolvedURL = try resolveConfigTargetURL(piModelsURL(), createParentCalculations: true)
        let (rootIn, perms, existedNow) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: false)
        var root = rootIn

        var providers: [String: Any]
        if let rawProviders = root["providers"] {
            guard let dict = rawProviders as? [String: Any] else {
                throw CodingAgentConfigError.invalidJSONSection("providers")
            }
            providers = dict
        } else {
            providers = [:]
        }

        let modelEntry: [String: Any] = [
            "id": descriptor.modelAlias,
            "name": "\(descriptor.modelDisplayName) (Himalaya Colab)",
            "reasoning": descriptor.supportsReasoning,
            "input": ["text"],
            "cost": [
                "input": 0,
                "output": 0,
                "cacheRead": 0,
                "cacheWrite": 0
            ],
            "contextWindow": descriptor.contextWindow,
            "maxTokens": descriptor.maxTokens
        ]

        providers[CodingAgentEndpointDescriptor.providerID] = [
            "baseUrl": descriptor.openAIBaseURL,
            "api": "openai-completions",
            "apiKey": CodingAgentEndpointDescriptor.localPlaceholderAPIKey,
            "models": [modelEntry]
        ]
        root["providers"] = providers

        let encoded = try encodeJSONObject(root)
        let existedBefore = previousEntry?.configFileExistedBefore ?? existedNow
        let entry = AgentLedgerEntry(
            agent: .pi,
            endpointID: descriptor.endpointID,
            modelAlias: descriptor.modelAlias,
            baseURLRoot: descriptor.baseURLRoot,
            openAIBaseURL: descriptor.openAIBaseURL,
            updatedAt: Date(),
            claudeEnvSnapshot: nil,
            configFileExistedBefore: existedBefore,
            secondaryFileExistedBefore: nil
        )
        return PreparedAgentImport(
            agent: .pi,
            ledgerEntry: entry,
            mutations: [PreparedFileMutation(resolvedURL: resolvedURL, data: encoded, permissions: perms)]
        )
    }

    private func cleanupPi(fileExistedBefore: Bool?) throws {
        guard let resolvedURL = try resolveExistingConfigTargetURLIfPresent(piModelsURL()) else {
            return
        }
        var (root, permissions, _) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: false)
        guard let rawProviders = root["providers"] else {
            if root.isEmpty && fileExistedBefore == false {
                try FileManager.default.removeItem(at: resolvedURL)
            }
            return
        }
        guard var providers = rawProviders as? [String: Any] else {
            throw CodingAgentConfigError.invalidJSONSection("providers")
        }
        let didRemove = (providers.removeValue(forKey: CodingAgentEndpointDescriptor.providerID) != nil)
        if providers.isEmpty && fileExistedBefore == false {
            var remaining = root
            remaining.removeValue(forKey: "providers")
            if remaining.isEmpty {
                try FileManager.default.removeItem(at: resolvedURL)
                return
            }
        }
        guard didRemove else {
            return
        }
        root["providers"] = providers
        let encoded = try encodeJSONObject(root)
        try writeRawAtomically(encoded, to: resolvedURL, permissions: permissions)
    }

    // MARK: - 2. OpenCode (`~/.config/opencode/opencode.json`, JSONC-compatible)

    private func prepareOpenCodeImport(
        descriptor: CodingAgentEndpointDescriptor,
        previousEntry: AgentLedgerEntry?
    ) throws -> PreparedAgentImport {
        let resolvedURL = try resolveConfigTargetURL(opencodeConfigURL(), createParentCalculations: true)
        let (rootIn, perms, existedNow) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: true)
        var root = rootIn
        let existedBefore = previousEntry?.configFileExistedBefore ?? existedNow

        if !existedBefore && root["$schema"] == nil {
            root["$schema"] = Self.opencodeDefaultSchemaURL
        }

        var providerMap: [String: Any]
        if let rawProvider = root["provider"] {
            guard let dict = rawProvider as? [String: Any] else {
                throw CodingAgentConfigError.invalidJSONSection("provider")
            }
            providerMap = dict
        } else {
            providerMap = [:]
        }

        // Never touch top-level `model` so user's default OpenCode model remains intact.
        providerMap[CodingAgentEndpointDescriptor.providerID] = [
            "npm": "@ai-sdk/openai-compatible",
            "name": "Himalaya Colab",
            "options": [
                "baseURL": descriptor.openAIBaseURL,
                "apiKey": CodingAgentEndpointDescriptor.localPlaceholderAPIKey
            ],
            "models": [
                descriptor.modelAlias: [
                    "name": "\(descriptor.modelDisplayName) (Himalaya Colab)",
                    "limit": [
                        "context": descriptor.contextWindow,
                        "output": descriptor.maxTokens
                    ]
                ]
            ]
        ]
        root["provider"] = providerMap

        let encoded = try encodeJSONObject(root)
        let entry = AgentLedgerEntry(
            agent: .opencode,
            endpointID: descriptor.endpointID,
            modelAlias: descriptor.modelAlias,
            baseURLRoot: descriptor.baseURLRoot,
            openAIBaseURL: descriptor.openAIBaseURL,
            updatedAt: Date(),
            claudeEnvSnapshot: nil,
            configFileExistedBefore: existedBefore,
            secondaryFileExistedBefore: nil
        )
        return PreparedAgentImport(
            agent: .opencode,
            ledgerEntry: entry,
            mutations: [PreparedFileMutation(resolvedURL: resolvedURL, data: encoded, permissions: perms)]
        )
    }

    private func cleanupOpenCode(fileExistedBefore: Bool?) throws {
        guard let resolvedURL = try resolveExistingConfigTargetURLIfPresent(opencodeConfigURL()) else {
            return
        }
        var (root, permissions, _) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: true)
        guard let rawProvider = root["provider"] else {
            if Self.isSyntheticEmptyOpenCodeRoot(root) && fileExistedBefore == false {
                try FileManager.default.removeItem(at: resolvedURL)
            }
            return
        }
        guard var providerMap = rawProvider as? [String: Any] else {
            throw CodingAgentConfigError.invalidJSONSection("provider")
        }
        let didRemove = (providerMap.removeValue(forKey: CodingAgentEndpointDescriptor.providerID) != nil)
        root["provider"] = providerMap

        if providerMap.isEmpty && fileExistedBefore == false && Self.isSyntheticEmptyOpenCodeRoot(root) {
            try FileManager.default.removeItem(at: resolvedURL)
            return
        }
        guard didRemove else {
            return
        }
        let encoded = try encodeJSONObject(root)
        try writeRawAtomically(encoded, to: resolvedURL, permissions: permissions)
    }

    private static func isSyntheticEmptyOpenCodeRoot(_ root: [String: Any]) -> Bool {
        for (key, value) in root {
            if key == "provider" {
                guard let dict = value as? [String: Any], dict.isEmpty else { return false }
            } else if key == "$schema" {
                guard (value as? String) == opencodeDefaultSchemaURL else { return false }
            } else {
                return false
            }
        }
        return true
    }

    // MARK: - 3. Codex CLI (`~/.codex/config.toml` + `~/.codex/himalaya.config.toml`)

    private func prepareCodexImport(
        descriptor: CodingAgentEndpointDescriptor,
        previousEntry: AgentLedgerEntry?
    ) throws -> PreparedAgentImport {
        let resolvedConfigURL = try resolveConfigTargetURL(codexConfigURL(), createParentCalculations: true)
        let resolvedProfileURL = try resolveConfigTargetURL(codexProfileURL(), createParentCalculations: true)

        let (existingConfigText, configPerms, configExistedNow) = try readUTF8ForWrite(at: resolvedConfigURL)
        let (existingProfileText, profilePerms, profileExistedNow) = try readUTF8ForWrite(at: resolvedProfileURL)

        try Self.validateNoUnmanagedCodexProviderConflict(in: existingConfigText)
        try Self.validateNoUnmanagedCodexProfileRootConflict(in: existingProfileText)

        let escapedBaseURL = Self.escapeTOMLBasicString(descriptor.openAIBaseURL)
        let escapedAlias = Self.escapeTOMLBasicString(descriptor.modelAlias)

        let providerBlock = [
            Self.managedFenceBegin,
            "[model_providers.\(CodingAgentEndpointDescriptor.codexProviderID)]",
            #"name = "Himalaya Colab""#,
            #"base_url = "\#(escapedBaseURL)""#,
            #"wire_api = "responses""#,
            "requires_openai_auth = false",
            "supports_websockets = false",
            Self.managedFenceEnd
        ].joined(separator: "\n")

        let updatedConfigText = try Self.upsertManagedTOMLBlock(in: existingConfigText, block: providerBlock)

        let profileBlock = [
            Self.managedFenceBegin,
            #"model_provider = "\#(CodingAgentEndpointDescriptor.codexProviderID)""#,
            #"model = "\#(escapedAlias)""#,
            Self.managedFenceEnd
        ].joined(separator: "\n")

        let updatedProfileText = try Self.upsertManagedTOMLBlock(
            in: existingProfileText,
            block: profileBlock,
            prependTopLevel: true
        )

        let configExistedBefore = previousEntry?.configFileExistedBefore ?? configExistedNow
        let profileExistedBefore = previousEntry?.secondaryFileExistedBefore ?? profileExistedNow

        let entry = AgentLedgerEntry(
            agent: .codex,
            endpointID: descriptor.endpointID,
            modelAlias: descriptor.modelAlias,
            baseURLRoot: descriptor.baseURLRoot,
            openAIBaseURL: descriptor.openAIBaseURL,
            updatedAt: Date(),
            claudeEnvSnapshot: nil,
            configFileExistedBefore: configExistedBefore,
            secondaryFileExistedBefore: profileExistedBefore
        )

        return PreparedAgentImport(
            agent: .codex,
            ledgerEntry: entry,
            mutations: [
                PreparedFileMutation(resolvedURL: resolvedConfigURL, data: Data(updatedConfigText.utf8), permissions: configPerms),
                PreparedFileMutation(resolvedURL: resolvedProfileURL, data: Data(updatedProfileText.utf8), permissions: profilePerms)
            ]
        )
    }

    private func cleanupCodex(
        configExistedBefore: Bool?,
        profileExistedBefore: Bool?
    ) throws {
        if let resolvedConfigURL = try resolveExistingConfigTargetURLIfPresent(codexConfigURL()) {
            let (existingConfigText, configPerms, _) = try readUTF8ForWrite(at: resolvedConfigURL)
            let stripped = try Self.removeManagedTOMLBlock(from: existingConfigText)
            if stripped.removed {
                if stripped.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && configExistedBefore == false {
                    try FileManager.default.removeItem(at: resolvedConfigURL)
                } else {
                    try writeRawAtomically(Data(stripped.content.utf8), to: resolvedConfigURL, permissions: configPerms)
                }
            } else if existingConfigText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && configExistedBefore == false {
                try FileManager.default.removeItem(at: resolvedConfigURL)
            }
        }

        if let resolvedProfileURL = try resolveExistingConfigTargetURLIfPresent(codexProfileURL()) {
            let (existingProfileText, profilePerms, _) = try readUTF8ForWrite(at: resolvedProfileURL)
            let stripped = try Self.removeManagedTOMLBlock(from: existingProfileText)
            if stripped.removed {
                if stripped.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && profileExistedBefore != true {
                    try FileManager.default.removeItem(at: resolvedProfileURL)
                } else if stripped.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try FileManager.default.removeItem(at: resolvedProfileURL)
                } else {
                    try writeRawAtomically(Data(stripped.content.utf8), to: resolvedProfileURL, permissions: profilePerms)
                }
            }
        }
    }

    /// Rejects unmanaged `[model_providers.himalaya_colab]` tables or dotted assignments outside our fence
    /// so Himalaya never writes duplicate TOML tables that crash `codex` CLI.
    static func validateNoUnmanagedCodexProviderConflict(in existing: String) throws {
        let outsideFence = try removeManagedTOMLBlock(from: existing).content
        let providerID = CodingAgentEndpointDescriptor.codexProviderID
        let forbiddenTablePrefixes = [
            "model_providers.\(providerID)",
            "model_providers.\"\(providerID)\"",
            "model_providers.'\(providerID)'"
        ]

        for rawLine in outsideFence.components(separatedBy: .newlines) {
            let stripped = stripTOMLInlineComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { continue }

            if stripped.hasPrefix("[") && stripped.hasSuffix("]") {
                let inner = stripped
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: " ", with: "")
                for prefix in forbiddenTablePrefixes {
                    if inner == prefix || inner.hasPrefix("\(prefix).") {
                        throw CodingAgentConfigError.conflictingUnmanagedTOML(prefix)
                    }
                }
            } else if let eqIdx = stripped.firstIndex(of: "=") {
                let lhs = stripped[..<eqIdx]
                    .trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: " ", with: "")
                for prefix in forbiddenTablePrefixes {
                    if lhs == prefix || lhs.hasPrefix("\(prefix).") {
                        throw CodingAgentConfigError.conflictingUnmanagedTOML(prefix)
                    }
                }
            }
        }
    }

    /// Rejects unmanaged root-scope `model_provider` or `model` keys in `~/.codex/himalaya.config.toml`
    /// so prepending managed root keys never produces duplicate keys in the TOML root table.
    static func validateNoUnmanagedCodexProfileRootConflict(in existing: String) throws {
        let outsideFence = try removeManagedTOMLBlock(from: existing).content
        for rawLine in outsideFence.components(separatedBy: .newlines) {
            let stripped = stripTOMLInlineComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { continue }
            if stripped.hasPrefix("[") {
                // Subsequent keys belong to a `[table]` section, not the root scope.
                break
            }
            if let eqIdx = stripped.firstIndex(of: "=") {
                let key = stripped[..<eqIdx]
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if key == "model_provider" || key == "model" {
                    throw CodingAgentConfigError.conflictingUnmanagedTOML("himalaya.config.toml:\(key)")
                }
            }
        }
    }

    private static func stripTOMLInlineComment(_ line: String) -> String {
        var out = ""
        var inBasicQuote = false
        var inLiteralQuote = false
        var escaped = false

        for ch in line {
            if inBasicQuote {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inBasicQuote = false
                }
            } else if inLiteralQuote {
                out.append(ch)
                if ch == "'" {
                    inLiteralQuote = false
                }
            } else {
                if ch == "#" {
                    break
                } else if ch == "\"" {
                    inBasicQuote = true
                    out.append(ch)
                } else if ch == "'" {
                    inLiteralQuote = true
                    out.append(ch)
                } else {
                    out.append(ch)
                }
            }
        }
        return out
    }

    static func escapeTOMLBasicString(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\\":
                out.append("\\\\")
            case "\"":
                out.append("\\\"")
            case "\n", "\r", "\t":
                continue
            default:
                if scalar.value >= 0x20 {
                    out.append(Character(scalar))
                }
            }
        }
        return out
    }

    static func upsertManagedTOMLBlock(
        in existing: String,
        block: String,
        prependTopLevel: Bool = false
    ) throws -> String {
        let normalized = existing.replacingOccurrences(of: "\r\n", with: "\n")
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.components(separatedBy: "\n")
        if hadTrailingNewline && lines.last == "" {
            lines.removeLast()
        }

        let beginIndices = lines.indices.filter {
            lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceBegin
        }
        let endIndices = lines.indices.filter {
            lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceEnd
        }

        let blockLines = block.components(separatedBy: "\n")

        if beginIndices.isEmpty && endIndices.isEmpty {
            if lines.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return block + "\n"
            }
            if prependTopLevel {
                var merged = blockLines
                if let first = lines.first, !first.trimmingCharacters(in: .whitespaces).isEmpty {
                    merged.append("")
                }
                merged.append(contentsOf: lines)
                return merged.joined(separator: "\n") + "\n"
            }
            var merged = lines
            if let last = merged.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                merged.append("")
            }
            merged.append(contentsOf: blockLines)
            return merged.joined(separator: "\n") + "\n"
        }

        guard beginIndices.count == 1,
              endIndices.count == 1,
              beginIndices[0] < endIndices[0]
        else {
            throw CodingAgentConfigError.corruptedManagedFence
        }

        var replaced = Array(lines[..<beginIndices[0]])
        replaced.append(contentsOf: blockLines)
        replaced.append(contentsOf: lines[(endIndices[0] + 1)...])
        return replaced.joined(separator: "\n") + "\n"
    }

    static func removeManagedTOMLBlock(from existing: String) throws -> (content: String, removed: Bool) {
        let normalized = existing.replacingOccurrences(of: "\r\n", with: "\n")
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.components(separatedBy: "\n")
        if hadTrailingNewline && lines.last == "" {
            lines.removeLast()
        }

        let beginIndices = lines.indices.filter {
            lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceBegin
        }
        let endIndices = lines.indices.filter {
            lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceEnd
        }

        if beginIndices.isEmpty && endIndices.isEmpty {
            return (existing, false)
        }

        guard beginIndices.count == 1,
              endIndices.count == 1,
              beginIndices[0] < endIndices[0]
        else {
            throw CodingAgentConfigError.corruptedManagedFence
        }

        var before = Array(lines[..<beginIndices[0]])
        var after = Array(lines[(endIndices[0] + 1)...])

        if after.isEmpty {
            if let last = before.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                before.removeLast()
            }
        } else if before.isEmpty {
            if let first = after.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
                after.removeFirst()
            }
        } else if let last = before.last,
                  let first = after.first,
                  last.trimmingCharacters(in: .whitespaces).isEmpty,
                  first.trimmingCharacters(in: .whitespaces).isEmpty
        {
            before.removeLast()
        }

        let combined = before + after
        if combined.isEmpty {
            return ("", true)
        }
        return (combined.joined(separator: "\n") + "\n", true)
    }

    // MARK: - 4. Claude Code (`~/.claude/settings.json`, Single-Read Atomic Snapshot + Mutation)

    private enum ClaudeCleanupOutcome {
        case restoredCleanly
        case preservedUserEdits
    }

    private func prepareClaudeImport(
        descriptor: CodingAgentEndpointDescriptor,
        previousEntry: AgentLedgerEntry?
    ) throws -> PreparedAgentImport {
        let resolvedURL = try resolveConfigTargetURL(claudeSettingsURL(), createParentCalculations: true)
        let (rootIn, perms, existedNow) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: false)
        var root = rootIn

        let envObjectExisted = (root["env"] != nil)
        var envDict: [String: Any]
        if let rawEnv = root["env"] {
            guard let dict = rawEnv as? [String: Any] else {
                throw CodingAgentConfigError.invalidJSONSection("env")
            }
            envDict = dict
        } else {
            envDict = [:]
        }

        let writtenValues: [String: String] = [
            "ANTHROPIC_BASE_URL": descriptor.baseURLRoot,
            "ANTHROPIC_AUTH_TOKEN": CodingAgentEndpointDescriptor.localPlaceholderAPIKey,
            "ANTHROPIC_MODEL": descriptor.modelAlias
        ]

        let nextSnapshot: ClaudeEnvSnapshot
        if var preserved = previousEntry?.claudeEnvSnapshot {
            for key in Self.claudeManagedEnvKeys {
                let rawCurrent = envDict[key]
                let prevWritten = preserved.writtenValues[key]
                if let currentStr = rawCurrent as? String, currentStr == prevWritten {
                    continue
                }
                // User manually edited, replaced with non-string, or deleted `key` while managed:
                // capture their latest value into `originalValues[key]` (even if equal to `nextWritten`!).
                let captured = try Self.captureEnvValueSnapshot(rawCurrent)
                preserved.originalValues[key] = captured
                if captured != .absent {
                    preserved.envObjectExistedBefore = true
                }
            }
            preserved.writtenValues = writtenValues
            nextSnapshot = preserved
        } else {
            // Fail-closed guard: if there is NO prior ledger entry, refuse to adopt leftover Himalaya
            // `"himalaya-local"` / `127.0.0.1` residue as the user's "original" Anthropic credentials!
            if Self.containsUntrackedHimalayaClaudeResidue(in: envDict) {
                throw CodingAgentConfigError.untrackedManagedResidue
            }
            var originals: [String: EnvValueSnapshot] = [:]
            for key in Self.claudeManagedEnvKeys {
                originals[key] = try Self.captureEnvValueSnapshot(envDict[key])
            }
            nextSnapshot = ClaudeEnvSnapshot(
                envObjectExistedBefore: envObjectExisted,
                originalValues: originals,
                writtenValues: writtenValues
            )
        }

        // Strict contract: ANTHROPIC_BASE_URL MUST NOT include `/v1`.
        for (k, v) in writtenValues {
            envDict[k] = v
        }
        root["env"] = envDict

        let encoded = try encodeJSONObject(root)
        let existedBefore = previousEntry?.configFileExistedBefore ?? existedNow
        let entry = AgentLedgerEntry(
            agent: .claudeCode,
            endpointID: descriptor.endpointID,
            modelAlias: descriptor.modelAlias,
            baseURLRoot: descriptor.baseURLRoot,
            openAIBaseURL: descriptor.openAIBaseURL,
            updatedAt: Date(),
            claudeEnvSnapshot: nextSnapshot,
            configFileExistedBefore: existedBefore,
            secondaryFileExistedBefore: nil
        )
        return PreparedAgentImport(
            agent: .claudeCode,
            ledgerEntry: entry,
            mutations: [PreparedFileMutation(resolvedURL: resolvedURL, data: encoded, permissions: perms)]
        )
    }

    private func cleanupClaude(
        snapshot: ClaudeEnvSnapshot?,
        fileExistedBefore: Bool?
    ) throws -> ClaudeCleanupOutcome {
        guard let resolvedURL = try resolveExistingConfigTargetURLIfPresent(claudeSettingsURL()) else {
            return .restoredCleanly
        }
        guard let snapshot else {
            return .restoredCleanly
        }

        var (root, permissions, _) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: false)
        var envDict: [String: Any]
        if let rawEnv = root["env"] {
            guard let dict = rawEnv as? [String: Any] else {
                throw CodingAgentConfigError.invalidJSONSection("env")
            }
            envDict = dict
        } else {
            envDict = [:]
        }

        var anyUserModified = false
        for key in Self.claudeManagedEnvKeys {
            let expectedWritten = snapshot.writtenValues[key]
            let original = snapshot.originalValues[key] ?? .absent
            let rawCurrent = envDict[key]

            if let currentString = rawCurrent as? String, currentString == expectedWritten {
                switch original {
                case .absent:
                    envDict.removeValue(forKey: key)
                case .present(let origValue):
                    envDict[key] = origValue
                case .presentNonStringJSON(let wrapper):
                    envDict[key] = try Self.restoreNonStringJSONValue(from: wrapper)
                }
            } else if rawCurrent == nil, original == .absent {
                continue
            } else {
                // User manually edited or deleted an originally present key: NEVER overwrite.
                anyUserModified = true
            }
        }

        if envDict.isEmpty && !snapshot.envObjectExistedBefore {
            root.removeValue(forKey: "env")
        } else if root["env"] != nil || !envDict.isEmpty {
            root["env"] = envDict
        }

        if root.isEmpty && fileExistedBefore == false && !anyUserModified {
            try FileManager.default.removeItem(at: resolvedURL)
            return .restoredCleanly
        }

        let encoded = try encodeJSONObject(root)
        try writeRawAtomically(encoded, to: resolvedURL, permissions: permissions)
        return anyUserModified ? .preservedUserEdits : .restoredCleanly
    }

    private static func containsUntrackedHimalayaClaudeResidue(in envDict: [String: Any]) -> Bool {
        if let token = envDict["ANTHROPIC_AUTH_TOKEN"] as? String,
           token.trimmingCharacters(in: .whitespacesAndNewlines) == CodingAgentEndpointDescriptor.localPlaceholderAPIKey
        {
            return true
        }
        if let baseURL = envDict["ANTHROPIC_BASE_URL"] as? String {
            let lower = baseURL.lowercased()
            if lower.contains("127.0.0.1") || lower.contains("://localhost") {
                return true
            }
        }
        if let model = envDict["ANTHROPIC_MODEL"] as? String,
           model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("himalaya-")
        {
            return true
        }
        return false
    }

    private static func captureEnvValueSnapshot(_ rawValue: Any?) throws -> EnvValueSnapshot {
        guard let rawValue else {
            return .absent
        }
        if let str = rawValue as? String {
            return .present(str)
        }
        guard JSONSerialization.isValidJSONObject([rawValue]),
              let data = try? JSONSerialization.data(withJSONObject: [rawValue]),
              let wrapper = String(data: data, encoding: .utf8)
        else {
            throw CodingAgentConfigError.invalidJSONSection("env")
        }
        return .presentNonStringJSON(wrapper)
    }

    private static func restoreNonStringJSONValue(from wrapper: String) throws -> Any {
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(wrapper.utf8)) as? [Any],
              let first = parsed.first
        else {
            throw CodingAgentConfigError.ioFailed
        }
        return first
    }

    // MARK: - Hardened File I/O, Dotfiles Directory Symlink Support, Read-Only Guard & JSONC Lexer

    /// Resolves user-owned (`getuid()`) ancestor directory symlinks (Stow / Chezmoi / Nix Home-Manager dotfiles)
    /// while strictly rejecting cross-UID directory symlinks and leaf file symlinks.
    private func resolveConfigTargetURL(_ url: URL, createParentCalculations: Bool) throws -> URL {
        let currentUID = getuid()
        let standardized = url.standardizedFileURL
        let parentComponents = standardized.deletingLastPathComponent().pathComponents
        guard !parentComponents.isEmpty else {
            throw CodingAgentConfigError.ioFailed
        }

        var currentDirURL = URL(fileURLWithPath: "/", isDirectory: true)
        var index = 0
        while index < parentComponents.count {
            let comp = parentComponents[index]
            if comp == "/" {
                index += 1
                continue
            }
            let nextDirURL = currentDirURL.appendingPathComponent(comp, isDirectory: true)
            var st = stat()
            if lstat(nextDirURL.path, &st) != 0 {
                if errno == ENOENT, createParentCalculations {
                    // Append remaining not-yet-created subdirectories onto the verified real ancestor.
                    var tailURL = currentDirURL
                    for restIdx in index..<parentComponents.count where parentComponents[restIdx] != "/" {
                        tailURL = tailURL.appendingPathComponent(parentComponents[restIdx], isDirectory: true)
                    }
                    currentDirURL = tailURL
                    break
                }
                throw CodingAgentConfigError.ioFailed
            }

            let fmt = st.st_mode & S_IFMT
            if fmt == S_IFLNK {
                if Self.isAllowedSystemRootSymlink(path: nextDirURL.path, statInfo: st) {
                    guard let realSys = Self.resolveRealPath(nextDirURL.path) else {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    currentDirURL = URL(fileURLWithPath: realSys, isDirectory: true)
                } else {
                    guard st.st_uid == currentUID,
                          let realTarget = Self.resolveRealPath(nextDirURL.path)
                    else {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    var targetSt = stat()
                    guard lstat(realTarget, &targetSt) == 0,
                          (targetSt.st_mode & S_IFMT) == S_IFDIR,
                          targetSt.st_uid == currentUID
                    else {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    let resolvedTargetURL = URL(fileURLWithPath: realTarget, isDirectory: true)
                    do {
                        try AtomicFileStore.rejectIfSymlink(at: resolvedTargetURL)
                    } catch {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    currentDirURL = resolvedTargetURL
                }
            } else if fmt == S_IFDIR {
                currentDirURL = nextDirURL
            } else {
                throw CodingAgentConfigError.ioFailed
            }
            index += 1
        }

        let resolvedLeafURL = currentDirURL.appendingPathComponent(standardized.lastPathComponent, isDirectory: false)
        var leafStat = stat()
        if lstat(resolvedLeafURL.path, &leafStat) == 0 {
            let leafFmt = leafStat.st_mode & S_IFMT
            if leafFmt == S_IFLNK {
                throw CodingAgentConfigError.symlinkRejected
            }
            if leafFmt != S_IFREG {
                throw CodingAgentConfigError.ioFailed
            }
        }
        return resolvedLeafURL
    }

    private func resolveExistingConfigTargetURLIfPresent(_ url: URL) throws -> URL? {
        let currentUID = getuid()
        let standardized = url.standardizedFileURL
        let parentComponents = standardized.deletingLastPathComponent().pathComponents
        guard !parentComponents.isEmpty else { return nil }

        var currentDirURL = URL(fileURLWithPath: "/", isDirectory: true)
        for comp in parentComponents where comp != "/" {
            let nextDirURL = currentDirURL.appendingPathComponent(comp, isDirectory: true)
            var st = stat()
            if lstat(nextDirURL.path, &st) != 0 {
                if errno == ENOENT {
                    return nil
                }
                throw CodingAgentConfigError.ioFailed
            }
            let fmt = st.st_mode & S_IFMT
            if fmt == S_IFLNK {
                if Self.isAllowedSystemRootSymlink(path: nextDirURL.path, statInfo: st) {
                    guard let realSys = Self.resolveRealPath(nextDirURL.path) else {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    currentDirURL = URL(fileURLWithPath: realSys, isDirectory: true)
                } else {
                    guard st.st_uid == currentUID,
                          let realTarget = Self.resolveRealPath(nextDirURL.path)
                    else {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    var targetSt = stat()
                    guard lstat(realTarget, &targetSt) == 0,
                          (targetSt.st_mode & S_IFMT) == S_IFDIR,
                          targetSt.st_uid == currentUID
                    else {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    let resolvedTargetURL = URL(fileURLWithPath: realTarget, isDirectory: true)
                    do {
                        try AtomicFileStore.rejectIfSymlink(at: resolvedTargetURL)
                    } catch {
                        throw CodingAgentConfigError.symlinkRejected
                    }
                    currentDirURL = resolvedTargetURL
                }
            } else if fmt == S_IFDIR {
                currentDirURL = nextDirURL
            } else {
                throw CodingAgentConfigError.ioFailed
            }
        }

        let resolvedLeafURL = currentDirURL.appendingPathComponent(standardized.lastPathComponent, isDirectory: false)
        var leafStat = stat()
        if lstat(resolvedLeafURL.path, &leafStat) != 0 {
            if errno == ENOENT {
                return nil
            }
            throw CodingAgentConfigError.ioFailed
        }
        let leafFmt = leafStat.st_mode & S_IFMT
        if leafFmt == S_IFLNK {
            throw CodingAgentConfigError.symlinkRejected
        }
        guard leafFmt == S_IFREG else {
            throw CodingAgentConfigError.ioFailed
        }
        return resolvedLeafURL
    }

    private static func isAllowedSystemRootSymlink(path: String, statInfo: stat) -> Bool {
        guard statInfo.st_uid == 0 else { return false }
        return path == "/var" || path == "/tmp" || path == "/etc"
    }

    private static func resolveRealPath(_ path: String) -> String? {
        guard let ptr = realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    /// Inspects an existing config file for POSIX permissions and enforces fail-closed protection
    /// whenever the user marked the file read-only (`0o400` / `0o444` / immutable flags).
    private func inspectWritableFileState(at resolvedURL: URL) throws -> (exists: Bool, permissions: mode_t) {
        var st = stat()
        if lstat(resolvedURL.path, &st) != 0 {
            if errno == ENOENT {
                return (false, 0o600)
            }
            throw CodingAgentConfigError.ioFailed
        }
        let fmt = st.st_mode & S_IFMT
        if fmt == S_IFLNK {
            throw CodingAgentConfigError.symlinkRejected
        }
        guard fmt == S_IFREG else {
            throw CodingAgentConfigError.ioFailed
        }

        let immutableMask = UInt32(UF_IMMUTABLE | SF_IMMUTABLE)
        if (st.st_mode & S_IWUSR) == 0
            || (st.st_flags & immutableMask) != 0
            || access(resolvedURL.path, W_OK) != 0
        {
            throw CodingAgentConfigError.readOnlyProtected
        }

        let perms = st.st_mode & 0o777
        let safePerms = ((perms & S_IRUSR) != 0 && (perms & S_IWUSR) != 0) ? perms : 0o600
        return (true, safePerms)
    }

    private func readJSONObjectForWrite(
        at resolvedURL: URL,
        allowJSONC: Bool
    ) throws -> (root: [String: Any], permissions: mode_t, existed: Bool) {
        let state = try inspectWritableFileState(at: resolvedURL)
        guard state.exists else {
            return ([:], 0o600, false)
        }

        let data: Data
        do {
            data = try AtomicFileStore.readData(at: resolvedURL)
        } catch AtomicFileStoreError.symlinkRejected {
            throw CodingAgentConfigError.symlinkRejected
        } catch {
            throw CodingAgentConfigError.ioFailed
        }

        guard let rawText = String(data: data, encoding: .utf8) else {
            throw CodingAgentConfigError.invalidJSONRoot
        }
        let parseData: Data
        if allowJSONC {
            let stripped = try Self.stripJSONCCommentsAndTrailingCommas(rawText)
            if stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ([:], state.permissions, true)
            }
            parseData = Data(stripped.utf8)
        } else {
            if rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ([:], state.permissions, true)
            }
            parseData = data
        }

        guard let parsed = try? JSONSerialization.jsonObject(with: parseData),
              let dict = parsed as? [String: Any]
        else {
            throw CodingAgentConfigError.invalidJSONRoot
        }
        return (dict, state.permissions, true)
    }

    /// Strips `//` line comments, `/* ... */` block comments, and trailing commas before `}` or `]`
    /// outside JSON string literals, failing closed on unclosed block comments.
    static func stripJSONCCommentsAndTrailingCommas(_ input: String) throws -> String {
        let chars = Array(input)
        let count = chars.count
        var withoutComments: [Character] = []
        withoutComments.reserveCapacity(count)

        var i = 0
        var inString = false
        var escaped = false

        while i < count {
            let ch = chars[i]
            if inString {
                withoutComments.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if ch == "\"" {
                inString = true
                withoutComments.append(ch)
                i += 1
                continue
            }

            if ch == "/", i + 1 < count {
                let next = chars[i + 1]
                if next == "/" {
                    i += 2
                    while i < count && chars[i] != "\n" {
                        i += 1
                    }
                    continue
                }
                if next == "*" {
                    i += 2
                    var closed = false
                    while i + 1 < count {
                        if chars[i] == "*" && chars[i + 1] == "/" {
                            i += 2
                            closed = true
                            break
                        }
                        if chars[i] == "\n" {
                            withoutComments.append("\n")
                        }
                        i += 1
                    }
                    guard closed else {
                        throw CodingAgentConfigError.invalidJSONRoot
                    }
                    continue
                }
            }

            withoutComments.append(ch)
            i += 1
        }

        // Second pass: drop trailing commas outside strings when followed only by whitespace and `}` or `]`.
        var clean: [Character] = []
        clean.reserveCapacity(withoutComments.count)
        let m = withoutComments.count
        var j = 0
        inString = false
        escaped = false

        while j < m {
            let ch = withoutComments[j]
            if inString {
                clean.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                j += 1
                continue
            }

            if ch == "\"" {
                inString = true
                clean.append(ch)
                j += 1
                continue
            }

            if ch == "," {
                var lookahead = j + 1
                while lookahead < m {
                    let ws = withoutComments[lookahead]
                    if ws == " " || ws == "\t" || ws == "\n" || ws == "\r" {
                        lookahead += 1
                    } else {
                        break
                    }
                }
                if lookahead < m && (withoutComments[lookahead] == "}" || withoutComments[lookahead] == "]") {
                    j += 1
                    continue
                }
            }

            clean.append(ch)
            j += 1
        }

        return String(clean)
    }

    private func encodeJSONObject(_ object: [String: Any]) throws -> Data {
        do {
            var encoded = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encoded.append(0x0A)
            return encoded
        } catch {
            throw CodingAgentConfigError.ioFailed
        }
    }

    private func readUTF8ForWrite(
        at resolvedURL: URL
    ) throws -> (text: String, permissions: mode_t, existed: Bool) {
        let state = try inspectWritableFileState(at: resolvedURL)
        guard state.exists else {
            return ("", 0o600, false)
        }
        let data: Data
        do {
            data = try AtomicFileStore.readData(at: resolvedURL)
        } catch AtomicFileStoreError.symlinkRejected {
            throw CodingAgentConfigError.symlinkRejected
        } catch {
            throw CodingAgentConfigError.ioFailed
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CodingAgentConfigError.ioFailed
        }
        return (text, state.permissions, true)
    }

    private func writeRawAtomically(_ data: Data, to resolvedURL: URL, permissions: mode_t) throws {
        do {
            try AtomicFileStore.writeAtomically(data, to: resolvedURL, permissions: permissions)
        } catch AtomicFileStoreError.symlinkRejected {
            throw CodingAgentConfigError.symlinkRejected
        } catch {
            throw CodingAgentConfigError.ioFailed
        }
    }

    // MARK: - Fail-Closed Ledger Persistence (`0o600` + `FIFOPersistenceQueue`)

    private enum ResolvedLedgerOutcome {
        case loaded(BindingLedger)
        case corrupted(String)
    }

    private func ensureLedgerLoaded() -> ResolvedLedgerOutcome {
        switch ledgerState {
        case .loaded(let ledger):
            return .loaded(ledger)
        case .corrupted(let reason):
            return .corrupted(reason)
        case .unloaded:
            break
        }

        let url = appSupportPaths.computeAgentBindingsFileURL
        do {
            try AtomicFileStore.rejectIfSymlink(at: url)
        } catch {
            ledgerState = .corrupted("corrupted_ledger")
            logWarning("Rejected symlinked coding agent bindings ledger at \(url.lastPathComponent)")
            return .corrupted("corrupted_ledger")
        }

        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT {
                let fresh = BindingLedger()
                ledgerState = .loaded(fresh)
                return .loaded(fresh)
            }
            ledgerState = .corrupted("corrupted_ledger")
            logWarning("Unable to stat coding agent bindings ledger (errno=\(errno))")
            return .corrupted("corrupted_ledger")
        }

        do {
            let rawData = try AtomicFileStore.readData(at: url)
            let decoded = try JSONDecoder().decode(BindingLedger.self, from: rawData)
            guard decoded.schemaVersion == BindingLedger.currentSchemaVersion else {
                backupCorruptedLedgerBytes(rawData)
                ledgerState = .corrupted("corrupted_ledger")
                logWarning("Unsupported coding agent ledger schemaVersion=\(decoded.schemaVersion); backed up and failed closed")
                return .corrupted("corrupted_ledger")
            }
            ledgerState = .loaded(decoded)
            return .loaded(decoded)
        } catch {
            if let rawData = try? AtomicFileStore.readData(at: url) {
                backupCorruptedLedgerBytes(rawData)
            }
            ledgerState = .corrupted("corrupted_ledger")
            logWarning("Corrupted coding agent ledger detected; backed up to \(corruptedLedgerBackupURL.lastPathComponent) and failed closed")
            return .corrupted("corrupted_ledger")
        }
    }

    private func backupCorruptedLedgerBytes(_ rawData: Data) {
        let backupURL = corruptedLedgerBackupURL
        try? appSupportPaths.ensureComputeDirectories()
        try? AtomicFileStore.writeAtomically(rawData, to: backupURL, permissions: 0o600)
    }

    private func saveLedger(_ ledger: BindingLedger) async throws {
        let paths = appSupportPaths
        let targetURL = appSupportPaths.computeAgentBindingsFileURL
        let resultBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        persistenceQueue.enqueue {
            do {
                try paths.ensureComputeDirectories()
                try AtomicFileStore.writeJSON(ledger, to: targetURL, permissions: 0o600)
            } catch {
                resultBox.withLock { $0 = error }
            }
        }
        await persistenceQueue.flush()
        if let err = resultBox.withLock({ $0 }) {
            if case AtomicFileStoreError.symlinkRejected = err {
                throw CodingAgentConfigError.symlinkRejected
            }
            throw CodingAgentConfigError.ioFailed
        }
    }

    // MARK: - Status Projection & Desensitized Logging

    private func buildStatusMap(
        installed: [CodingAgentKind: String],
        ledger: BindingLedger,
        activeEndpointID: String?,
        overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)]
    ) -> [CodingAgentKind: CodingAgentBindingState] {
        var result: [CodingAgentKind: CodingAgentBindingState] = [:]
        for agent in CodingAgentKind.allCases {
            let execPath = installed[agent]
            let isInstalled = (execPath != nil)
            if let override = overrides[agent] {
                let entry = ledger.bindings[agent.rawValue]
                result[agent] = CodingAgentBindingState(
                    agent: agent,
                    isInstalled: isInstalled,
                    executablePath: execPath,
                    phase: override.phase,
                    activeEndpointID: entry?.endpointID,
                    modelAlias: entry?.modelAlias,
                    detailMessage: override.detail
                )
                continue
            }
            if let entry = ledger.bindings[agent.rawValue] {
                let matchesActive = (activeEndpointID != nil && entry.endpointID == activeEndpointID)
                result[agent] = CodingAgentBindingState(
                    agent: agent,
                    isInstalled: isInstalled,
                    executablePath: execPath,
                    phase: matchesActive ? .imported : .staleNeedsCleanup,
                    activeEndpointID: entry.endpointID,
                    modelAlias: entry.modelAlias
                )
            } else {
                result[agent] = CodingAgentBindingState(
                    agent: agent,
                    isInstalled: isInstalled,
                    executablePath: execPath,
                    phase: isInstalled ? .readyToImport : .notInstalled
                )
            }
        }
        return result
    }

    private func errorCode(for error: any Error) -> String {
        if let cfgErr = error as? CodingAgentConfigError {
            switch cfgErr {
            case .symlinkRejected: return "symlink_rejected"
            case .invalidJSONRoot: return "invalid_json"
            case .invalidJSONSection(let name): return "invalid_section_\(name)"
            case .corruptedManagedFence: return "corrupted_toml_fence"
            case .conflictingUnmanagedTOML: return "conflicting_unmanaged_toml"
            case .readOnlyProtected: return "readonly_protected"
            case .corruptedLedger: return "corrupted_ledger"
            case .untrackedManagedResidue: return "untracked_managed_residue"
            case .ioFailed: return "io_failed"
            }
        }
        return "unexpected_error"
    }

    private func logInfo(_ message: String) {
        Self.logger.info("\(message, privacy: .public)")
        logCenter?.info(category: logCategory, source: "Compute", message)
    }

    private func logWarning(_ message: String) {
        Self.logger.warning("\(message, privacy: .public)")
        logCenter?.warning(category: logCategory, source: "Compute", message)
    }
}
