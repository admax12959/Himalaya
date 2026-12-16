public import Foundation
public import HimalayaCore
import CryptoKit
import Darwin
import os

public enum CodingAgentConfigError: Error, Sendable, Equatable {
    case symlinkRejected, invalidJSONRoot, invalidJSONSection(String), corruptedManagedFence
    case conflictingUnmanagedTOML(String), readOnlyProtected, corruptedLedger, untrackedManagedResidue, modifiedExternally, ioFailed
}

public actor CodingAgentConfigManager: CodingAgentBindingManaging {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "CodingAgentConfigManager")

    public static let managedFenceBegin = "# BEGIN HIMALAYA-COLAB MANAGED"
    public static let managedFenceEnd = "# END HIMALAYA-COLAB MANAGED"

    private static let opencodeDefaultSchemaURL = "https://opencode.ai/config.json"
    private static let claudeManagedEnvKeys = [
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_MODEL",
        "ANTHROPIC_SMALL_FAST_MODEL",
        "ANTHROPIC_DEFAULT_HAIKU_MODEL",
        "ANTHROPIC_DEFAULT_SONNET_MODEL",
        "ANTHROPIC_DEFAULT_OPUS_MODEL"
    ]
    private static let claudeManagedModelEnvKeys = [
        "ANTHROPIC_MODEL",
        "ANTHROPIC_SMALL_FAST_MODEL",
        "ANTHROPIC_DEFAULT_HAIKU_MODEL",
        "ANTHROPIC_DEFAULT_SONNET_MODEL",
        "ANTHROPIC_DEFAULT_OPUS_MODEL"
    ]

    private enum EnvValueSnapshot: Codable, Sendable, Equatable { case absent, present(String), presentNonStringJSON(String) }
    private struct ClaudeEnvSnapshot: Codable, Sendable, Equatable {
        var envObjectExistedBefore: Bool
        var originalValues: [String: EnvValueSnapshot]
        var writtenValues: [String: String]
    }
    private struct AgentLedgerEntry: Codable, Sendable, Equatable {
        var agent: CodingAgentKind; var endpointID: String; var modelAlias: String
        var baseURLRoot: String; var openAIBaseURL: String; var updatedAt: Date
        var claudeEnvSnapshot: ClaudeEnvSnapshot?; var configFileExistedBefore: Bool?; var secondaryFileExistedBefore: Bool?
    }
    private struct BindingLedger: Codable, Sendable, Equatable {
        static let currentSchemaVersion = 1
        var schemaVersion: Int = BindingLedger.currentSchemaVersion
        var bindings: [String: AgentLedgerEntry] = [:]
    }

    private enum LedgerState { case unloaded, loaded(BindingLedger), corrupted(String) }
    private struct FileFingerprint: Equatable, Sendable {
        let existed: Bool
        let mtimeSec: Int
        let mtimeNsec: Int
        let sha256: Data?
    }
    private struct BackupWriteSpec: Sendable {
        let backupURL: URL
        let rawData: Data
        let permissions: mode_t
    }
    private struct PreparedFileMutation {
        let resolvedURL: URL
        let data: Data
        let permissions: mode_t
        let expectedFingerprint: FileFingerprint
        let backupOriginalBeforeWrite: BackupWriteSpec?
    }
    private struct PreparedAgentImport { let agent: CodingAgentKind; let ledgerEntry: AgentLedgerEntry; let mutations: [PreparedFileMutation] }
    private enum ClaudeCleanupOutcome { case restoredCleanly, preservedUserEdits }
    private enum ResolvedLedgerOutcome { case loaded(BindingLedger), corrupted(String) }

    public nonisolated let appSupportPaths: AppSupportPaths
    public nonisolated let homeDirectoryURL: URL

    private let explicitCLISearchPaths: [String]?
    private let cliDetectionCacheTTL: Duration
    private var resolvedCLISearchPathsCache: [String]?
    private var cachedInstalledAgents: (map: [CodingAgentKind: String], expiresAt: ContinuousClock.Instant)?
    private var ledgerState: LedgerState = .unloaded
    private let operationGate = CancellableAsyncMutex()
    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.compute.agent-bindings")
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory
    private var beforeCommitHookForTesting: (@Sendable () async -> Void)?

    internal func setBeforeCommitHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeCommitHookForTesting = hook
    }

    public init(
        appSupportPaths: AppSupportPaths = AppSupportPaths(),
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        cliSearchPaths: [String]? = nil,
        cliDetectionCacheTTL: Duration = .seconds(5),
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .compute
    ) {
        self.appSupportPaths = appSupportPaths
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
        self.explicitCLISearchPaths = cliSearchPaths
        self.cliDetectionCacheTTL = cliDetectionCacheTTL
        self.logCenter = logCenter
        self.logCategory = logCategory
    }

    public nonisolated var corruptedLedgerBackupURL: URL {
        appSupportPaths.computeDirectoryURL.appendingPathComponent("agent-bindings.corrupt.json", isDirectory: false)
    }

    public static func defaultCLISearchPaths(
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var ordered: [String] = [], seen = Set<String>()
        func add(_ raw: String) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            let exp = t.hasPrefix("~/") ? homeDirectoryURL.appendingPathComponent(String(t.dropFirst(2))).standardizedFileURL.path : t
            if seen.insert(exp).inserted { ordered.append(exp) }
        }
        if let p = environment["PATH"] { for c in p.split(separator: ":") { add(String(c)) } }
        let h = homeDirectoryURL.standardizedFileURL.path
        for d in [
            "/opt/homebrew/bin", "/usr/local/bin",
            "\(h)/Library/Application Support/fnm/aliases/default/bin", "\(h)/.local/share/fnm/aliases/default/bin", "\(h)/.fnm/aliases/default/bin",
            "\(h)/Library/pnpm", "\(h)/.local/share/pnpm", "\(h)/.local/share/mise/shims", "\(h)/.asdf/shims",
            "\(h)/.local/bin", "\(h)/.opencode/bin", "\(h)/.npm-global/bin", "\(h)/.volta/bin", "\(h)/.bun/bin", "\(h)/.cargo/bin"
        ] { add(d) }
        let fm = FileManager.default
        let versionRoots: [(URL, [String])] = [
            (homeDirectoryURL.appendingPathComponent("Library/Application Support/fnm/node-versions", isDirectory: true), ["installation", "bin"]),
            (homeDirectoryURL.appendingPathComponent(".local/share/fnm/node-versions", isDirectory: true), ["installation", "bin"]),
            (homeDirectoryURL.appendingPathComponent(".fnm/node-versions", isDirectory: true), ["installation", "bin"]),
            (homeDirectoryURL.appendingPathComponent(".nvm/versions/node", isDirectory: true), ["bin"])
        ]
        for (root, tail) in versionRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for ver in entries.sorted(by: { $0.localizedStandardCompare($1) == .orderedDescending }) {
                let bin = tail.reduce(root.appendingPathComponent(ver, isDirectory: true)) { $0.appendingPathComponent($1, isDirectory: true) }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: bin.path, isDirectory: &isDir), isDir.boolValue { add(bin.path) }
            }
        }
        add("/usr/bin"); add("/bin")
        return ordered
    }

    // MARK: - CodingAgentBindingManaging

    public func detectInstalledAgents() async -> [CodingAgentKind: String] { detectInstalledAgentsCached() }

    public func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState] {
        await operationGate.withLockIgnoringCancellation {
            let installed = detectInstalledAgentsCached()
            switch ensureLedgerLoaded() {
            case .corrupted(let code):
                let ov = Dictionary(uniqueKeysWithValues: CodingAgentKind.allCases.map { ($0, (CodingAgentBindingPhase.failed, Optional(code))) })
                return buildStatusMap(installed: installed, ledger: BindingLedger(), activeEndpointID: activeEndpointID, overrides: ov)
            case .loaded(let ledger):
                return buildStatusMap(installed: installed, ledger: ledger, activeEndpointID: activeEndpointID, overrides: [:])
            }
        }
    }

    public func importBindings(agents: Set<CodingAgentKind>, descriptor: CodingAgentEndpointDescriptor) async -> [CodingAgentKind: CodingAgentBindingState] {
        await operationGate.withLockIgnoringCancellation {
            let installed = detectInstalledAgentsCached()
            let initialLedger: BindingLedger
            switch ensureLedgerLoaded() {
            case .corrupted(let code):
                let ov = Dictionary(uniqueKeysWithValues: CodingAgentKind.allCases.filter { agents.contains($0) }.map { ($0, (CodingAgentBindingPhase.failed, Optional(code))) })
                logWarning("Refused coding agent import because agent-bindings.json is corrupted (fail-closed)")
                return buildStatusMap(installed: installed, ledger: BindingLedger(), activeEndpointID: descriptor.endpointID, overrides: ov)
            case .loaded(let loaded): initialLedger = loaded
            }
            if Task.isCancelled { return buildStatusMap(installed: installed, ledger: initialLedger, activeEndpointID: descriptor.endpointID, overrides: [:]) }

            var working = initialLedger
            var overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
            var prepared: [PreparedAgentImport] = []
            for agent in CodingAgentKind.allCases where agents.contains(agent) {
                if Task.isCancelled { break }
                do {
                    let p = try prepareAgentImport(agent: agent, descriptor: descriptor, previousEntry: working.bindings[agent.rawValue])
                    working.bindings[agent.rawValue] = p.ledgerEntry
                    prepared.append(p)
                } catch {
                    let code = errorCode(for: error)
                    overrides[agent] = (.failed, code)
                    logWarning("Failed to prepare coding agent \(agent.rawValue) (reason=\(code))")
                }
            }
            if Task.isCancelled || prepared.isEmpty {
                return buildStatusMap(installed: installed, ledger: initialLedger, activeEndpointID: descriptor.endpointID, overrides: overrides)
            }
            do {
                try await saveLedger(working); ledgerState = .loaded(working)
            } catch {
                let code = errorCode(for: error)
                for item in prepared { overrides[item.agent] = (.failed, code) }
                logWarning("Failed persisting coding agent WAL ledger before import (reason=\(code))")
                return buildStatusMap(installed: installed, ledger: initialLedger, activeEndpointID: descriptor.endpointID, overrides: overrides)
            }

            var imported: [String] = [], rolledBack: [CodingAgentKind] = [], needRollbackFlush = false
            for (idx, item) in prepared.enumerated() {
                if Task.isCancelled {
                    for rem in prepared[idx...] {
                        working.bindings[rem.agent.rawValue] = initialLedger.bindings[rem.agent.rawValue]
                        rolledBack.append(rem.agent)
                    }
                    needRollbackFlush = true; break
                }
                if item.mutations.isEmpty {
                    imported.append(item.agent.rawValue)
                    continue
                }
                if let hook = beforeCommitHookForTesting {
                    await hook()
                }
                do { try commitPreparedMutations(item.mutations); imported.append(item.agent.rawValue) }
                catch CodingAgentConfigError.modifiedExternally {
                    working.bindings[item.agent.rawValue] = initialLedger.bindings[item.agent.rawValue]
                    rolledBack.append(item.agent); needRollbackFlush = true
                    overrides[item.agent] = (.modifiedByUser, "modified_by_user")
                    logWarning("Aborted writing coding agent \(item.agent.rawValue) config due to concurrent external modification (TOCTOU guard)")
                }
                catch {
                    working.bindings[item.agent.rawValue] = initialLedger.bindings[item.agent.rawValue]
                    rolledBack.append(item.agent); needRollbackFlush = true
                    let code = errorCode(for: error)
                    overrides[item.agent] = (.failed, code)
                    logWarning("Failed writing coding agent \(item.agent.rawValue) config (reason=\(code))")
                }
            }
            if needRollbackFlush {
                do { try await saveLedger(working); ledgerState = .loaded(working) }
                catch {
                    let code = errorCode(for: error)
                    ledgerState = .unloaded
                    for a in rolledBack where overrides[a] == nil { overrides[a] = (.failed, code) }
                    logWarning("Failed persisting coding agent rollback WAL ledger (reason=\(code))")
                }
            } else { ledgerState = .loaded(working) }
            if !imported.isEmpty { logInfo("Imported Colab provider into \(imported.count) coding agent(s): \(imported.joined(separator: ", "))") }
            return buildStatusMap(installed: installed, ledger: working, activeEndpointID: descriptor.endpointID, overrides: overrides)
        }
    }

    public func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState] {
        await operationGate.withLockIgnoringCancellation {
            let installed = detectInstalledAgentsCached()
            var ledger: BindingLedger
            switch ensureLedgerLoaded() {
            case .corrupted(let code):
                let targets = agents ?? Set(CodingAgentKind.allCases)
                let ov = Dictionary(uniqueKeysWithValues: CodingAgentKind.allCases.filter { targets.contains($0) }.map { ($0, (CodingAgentBindingPhase.failed, Optional(code))) })
                logWarning("Refused coding agent cleanup because agent-bindings.json is corrupted (fail-closed)")
                return buildStatusMap(installed: installed, ledger: BindingLedger(), activeEndpointID: nil, overrides: ov)
            case .loaded(let loaded): ledger = loaded
            }

            let targets = CodingAgentKind.allCases.filter { agents?.contains($0) ?? (ledger.bindings[$0.rawValue] != nil) }
            var overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
            var cleaned: [String] = [], userModified: [String] = [], mutated = false
            for agent in targets {
                if Task.isCancelled { break }
                let entry = ledger.bindings[agent.rawValue]
                do {
                    switch agent {
                    case .pi:
                        try cleanupJSONProvider(url: piModelsURL(), sectionKey: "providers", allowJSONC: false, fileExistedBefore: entry?.configFileExistedBefore, isSyntheticEmpty: { $0.isEmpty })
                        if ledger.bindings.removeValue(forKey: agent.rawValue) != nil { mutated = true }
                        cleaned.append(agent.rawValue)
                    case .opencode:
                        try cleanupJSONProvider(url: opencodeConfigURL(), sectionKey: "provider", allowJSONC: true, fileExistedBefore: entry?.configFileExistedBefore, isSyntheticEmpty: Self.isSyntheticEmptyOpenCodeRoot)
                        if ledger.bindings.removeValue(forKey: agent.rawValue) != nil { mutated = true }
                        cleaned.append(agent.rawValue)
                    case .codex:
                        try cleanupCodex(configExistedBefore: entry?.configFileExistedBefore, profileExistedBefore: entry?.secondaryFileExistedBefore)
                        if ledger.bindings.removeValue(forKey: agent.rawValue) != nil { mutated = true }
                        cleaned.append(agent.rawValue)
                    case .claudeCode:
                        let out = try cleanupClaude(snapshot: entry?.claudeEnvSnapshot, fileExistedBefore: entry?.configFileExistedBefore)
                        if ledger.bindings.removeValue(forKey: agent.rawValue) != nil { mutated = true }
                        if out == .preservedUserEdits { userModified.append(agent.rawValue); overrides[agent] = (.modifiedByUser, "user_modified") }
                        else { cleaned.append(agent.rawValue) }
                    }
                } catch {
                    let code = errorCode(for: error)
                    overrides[agent] = (.failed, code)
                    logWarning("Failed to clean up coding agent \(agent.rawValue) (reason=\(code))")
                }
            }
            if mutated {
                do { try await saveLedger(ledger); ledgerState = .loaded(ledger) }
                catch { ledgerState = .unloaded; logWarning("Failed persisting coding agent ledger after cleanup (reason=\(errorCode(for: error)))") }
            }
            if !cleaned.isEmpty { logInfo("Cleaned up Colab provider from \(cleaned.count) coding agent(s): \(cleaned.joined(separator: ", "))") }
            if !userModified.isEmpty { logInfo("Preserved user-modified coding agent config without overwrite: \(userModified.joined(separator: ", "))") }
            return buildStatusMap(installed: installed, ledger: ledger, activeEndpointID: nil, overrides: overrides)
        }
    }

    // MARK: - Cached CLI Detection & Staging Helpers

    private func resolvedCLISearchPaths() -> [String] {
        if let e = explicitCLISearchPaths { return e }
        if let c = resolvedCLISearchPathsCache { return c }
        let d = Self.defaultCLISearchPaths(homeDirectoryURL: homeDirectoryURL)
        resolvedCLISearchPathsCache = d; return d
    }

    private func detectInstalledAgentsCached() -> [CodingAgentKind: String] {
        if let c = cachedInstalledAgents, ContinuousClock.now < c.expiresAt { return c.map }
        let dirs = resolvedCLISearchPaths(), fm = FileManager.default
        var found: [CodingAgentKind: String] = [:]
        for agent in CodingAgentKind.allCases {
            for dir in dirs {
                let p = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(agent.cliExecutableName, isDirectory: false).path
                if fm.isExecutableFile(atPath: p) { found[agent] = p; break }
            }
        }
        cachedInstalledAgents = (found, ContinuousClock.now.advanced(by: cliDetectionCacheTTL))
        return found
    }

    private func prepareAgentImport(agent: CodingAgentKind, descriptor d: CodingAgentEndpointDescriptor, previousEntry prev: AgentLedgerEntry?) throws -> PreparedAgentImport {
        switch agent {
        case .pi:
            let compat: [String: Any] = [
                "supportsStore": false,
                "supportsDeveloperRole": false,
                "supportsReasoningEffort": false,
                "maxTokensField": "max_tokens"
            ]
            let model: [String: Any] = ["id": d.modelAlias, "name": "\(d.modelDisplayName) (Himalaya Colab)", "reasoning": d.supportsReasoning, "input": ["text"], "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0], "contextWindow": d.contextWindow, "maxTokens": d.maxTokens, "compat": compat]
            return try prepareJSONProviderImport(agent: .pi, url: piModelsURL(), sectionKey: "providers", allowJSONC: false, descriptor: d, previousEntry: prev, providerEntry: ["baseUrl": d.openAIBaseURL, "api": "openai-completions", "apiKey": CodingAgentEndpointDescriptor.localPlaceholderAPIKey, "models": [model]])
        case .opencode:
            let prov: [String: Any] = ["npm": "@ai-sdk/openai-compatible", "name": "Himalaya Colab", "options": ["baseURL": d.openAIBaseURL, "apiKey": CodingAgentEndpointDescriptor.localPlaceholderAPIKey], "models": [d.modelAlias: ["name": "\(d.modelDisplayName) (Himalaya Colab)", "limit": ["context": d.contextWindow, "output": d.maxTokens]]]]
            return try prepareJSONProviderImport(agent: .opencode, url: opencodeConfigURL(), sectionKey: "provider", allowJSONC: true, descriptor: d, previousEntry: prev, providerEntry: prov, defaultSchemaURL: Self.opencodeDefaultSchemaURL)
        case .codex: return try prepareCodexImport(descriptor: d, previousEntry: prev)
        case .claudeCode: return try prepareClaudeImport(descriptor: d, previousEntry: prev)
        }
    }

    private func commitPreparedMutations(_ mutations: [PreparedFileMutation]) throws {
        // Phase 2 TOCTOU Guard: verify every target file's mtime + SHA-256 matches its `prepare` snapshot before writing any file.
        for m in mutations {
            let currentFP = try captureFileFingerprint(at: m.resolvedURL)
            guard currentFP == m.expectedFingerprint else {
                throw CodingAgentConfigError.modifiedExternally
            }
        }
        var backups: [(url: URL, existed: Bool, data: Data?, perms: mode_t)] = []
        backups.reserveCapacity(mutations.count)
        do {
            for m in mutations {
                var st = stat()
                let ex = (lstat(m.resolvedURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG)
                let origData = ex ? (try? AtomicFileStore.readData(at: m.resolvedURL)) : nil
                let origPerms: mode_t = ex ? (st.st_mode & 0o777) : 0o600
                backups.append((m.resolvedURL, ex, origData, origPerms))
                if let bak = m.backupOriginalBeforeWrite, !FileManager.default.fileExists(atPath: bak.backupURL.path) {
                    try writeRawAtomically(bak.rawData, to: bak.backupURL, permissions: bak.permissions)
                }
                try writeRawAtomically(m.data, to: m.resolvedURL, permissions: m.permissions)
            }
        } catch {
            for b in backups.reversed() {
                if b.existed, let d = b.data { try? AtomicFileStore.writeAtomically(d, to: b.url, permissions: b.perms) }
                else if !b.existed { try? FileManager.default.removeItem(at: b.url) }
            }
            throw error
        }
    }

    private func captureFileFingerprint(at resolvedURL: URL) throws -> FileFingerprint {
        var st = stat()
        if lstat(resolvedURL.path, &st) != 0 {
            if errno == ENOENT { return FileFingerprint(existed: false, mtimeSec: 0, mtimeNsec: 0, sha256: nil) }
            throw CodingAgentConfigError.ioFailed
        }
        let fmt = st.st_mode & S_IFMT
        if fmt == S_IFLNK { throw CodingAgentConfigError.symlinkRejected }
        guard fmt == S_IFREG else { throw CodingAgentConfigError.ioFailed }
        let raw = try readAtomicData(at: resolvedURL)
        let digest = Data(SHA256.hash(data: raw))
        return FileFingerprint(existed: true, mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, sha256: digest)
    }

    // MARK: - Target Config File URLs

    public nonisolated func piModelsURL() -> URL { homeDirectoryURL.appendingPathComponent(".pi/agent/models.json", isDirectory: false) }
    public nonisolated func opencodeConfigURL() -> URL { homeDirectoryURL.appendingPathComponent(".config/opencode/opencode.json", isDirectory: false) }
    public nonisolated func codexConfigURL() -> URL { homeDirectoryURL.appendingPathComponent(".codex/config.toml", isDirectory: false) }
    public nonisolated func codexProfileURL() -> URL { homeDirectoryURL.appendingPathComponent(".codex/\(CodingAgentEndpointDescriptor.codexProfileName).config.toml", isDirectory: false) }
    public nonisolated func claudeSettingsURL() -> URL { homeDirectoryURL.appendingPathComponent(".claude/settings.json", isDirectory: false) }

    // MARK: - 1 & 2. Pi & OpenCode Shared JSON Provider Helper

    private func prepareJSONProviderImport(
        agent: CodingAgentKind, url: URL, sectionKey: String, allowJSONC: Bool,
        descriptor: CodingAgentEndpointDescriptor, previousEntry: AgentLedgerEntry?, providerEntry: [String: Any], defaultSchemaURL: String? = nil
    ) throws -> PreparedAgentImport {
        let resolvedURL = try resolveConfigTargetURL(url, createMissingParents: true)
        let fp = try captureFileFingerprint(at: resolvedURL)
        let originalRawData: Data? = fp.existed ? (try readAtomicData(at: resolvedURL)) : nil
        var (root, perms, existedNow) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: allowJSONC)
        let existedBefore = previousEntry?.configFileExistedBefore ?? existedNow
        let originalCanonical = existedNow ? (try? encodeJSONObject(root)) : nil
        if let schemaURL = defaultSchemaURL, !existedBefore, root["$schema"] == nil { root["$schema"] = schemaURL }
        var section: [String: Any]
        if let raw = root[sectionKey] {
            guard let dict = raw as? [String: Any] else { throw CodingAgentConfigError.invalidJSONSection(sectionKey) }
            section = dict
        } else { section = [:] }
        section[CodingAgentEndpointDescriptor.providerID] = providerEntry
        root[sectionKey] = section
        let encoded = try encodeJSONObject(root)
        let entry = makeLedgerEntry(agent: agent, descriptor: descriptor, configExistedBefore: existedBefore)
        // Idempotent zero-perturbation skip: if alias & baseURL are unchanged and semantic JSON already matches (or raw bytes match), skip disk write.
        let aliasAndURLUnchanged = previousEntry?.modelAlias == descriptor.modelAlias
            && previousEntry?.openAIBaseURL == descriptor.openAIBaseURL
            && previousEntry?.baseURLRoot == descriptor.baseURLRoot
        if existedNow && ((originalRawData == encoded) || (aliasAndURLUnchanged && originalCanonical == encoded)) {
            return PreparedAgentImport(agent: agent, ledgerEntry: entry, mutations: [])
        }
        let backupSpec: BackupWriteSpec? = (allowJSONC && existedNow && originalRawData != nil)
            ? BackupWriteSpec(backupURL: resolvedURL.appendingPathExtension("himalaya.bak"), rawData: originalRawData!, permissions: perms)
            : nil
        return PreparedAgentImport(agent: agent, ledgerEntry: entry, mutations: [
            PreparedFileMutation(resolvedURL: resolvedURL, data: encoded, permissions: perms, expectedFingerprint: fp, backupOriginalBeforeWrite: backupSpec)
        ])
    }

    private func cleanupJSONProvider(url: URL, sectionKey: String, allowJSONC: Bool, fileExistedBefore: Bool?, isSyntheticEmpty: ([String: Any]) -> Bool) throws {
        guard let resolvedURL = try resolveExistingConfigTargetURLIfPresent(url) else { return }
        var (root, perms, _) = try readJSONObjectForWrite(at: resolvedURL, allowJSONC: allowJSONC)
        guard let rawSection = root[sectionKey] else {
            if isSyntheticEmpty(root) && fileExistedBefore == false { try FileManager.default.removeItem(at: resolvedURL) }
            return
        }
        guard var section = rawSection as? [String: Any] else { throw CodingAgentConfigError.invalidJSONSection(sectionKey) }
        let removed = (section.removeValue(forKey: CodingAgentEndpointDescriptor.providerID) != nil)
        if section.isEmpty && fileExistedBefore == false {
            var chk = root
            if sectionKey == "providers" { chk.removeValue(forKey: sectionKey) } else { chk[sectionKey] = section }
            if isSyntheticEmpty(chk) { try FileManager.default.removeItem(at: resolvedURL); return }
        }
        guard removed else { return }
        root[sectionKey] = section
        try writeRawAtomically(try encodeJSONObject(root), to: resolvedURL, permissions: perms)
    }

    private static func isSyntheticEmptyOpenCodeRoot(_ root: [String: Any]) -> Bool {
        root.allSatisfy { k, v in
            if k == "provider" { return (v as? [String: Any])?.isEmpty == true }
            if k == "$schema" { return (v as? String) == opencodeDefaultSchemaURL }
            return false
        }
    }

    // MARK: - 3. Codex CLI (`~/.codex/config.toml` + `~/.codex/himalaya.config.toml`)

    private func prepareCodexImport(descriptor: CodingAgentEndpointDescriptor, previousEntry: AgentLedgerEntry?) throws -> PreparedAgentImport {
        let cfgURL = try resolveConfigTargetURL(codexConfigURL(), createMissingParents: true)
        let profURL = try resolveConfigTargetURL(codexProfileURL(), createMissingParents: true)
        let cfgFP = try captureFileFingerprint(at: cfgURL)
        let profFP = try captureFileFingerprint(at: profURL)
        let (cfgText, cfgPerms, cfgExisted) = try readUTF8ForWrite(at: cfgURL)
        let (profText, profPerms, profExisted) = try readUTF8ForWrite(at: profURL)
        try Self.validateNoUnmanagedCodexProviderConflict(in: cfgText)
        try Self.validateNoUnmanagedCodexProfileRootConflict(in: profText)
        let autoCompactLimit = CodingAgentEndpointDescriptor.recommendedCodexAutoCompactTokenLimit(contextWindow: descriptor.contextWindow, maxTokens: descriptor.maxTokens)
        let provBlock = [Self.managedFenceBegin, "[model_providers.\(CodingAgentEndpointDescriptor.codexProviderID)]", #"name = "Himalaya Colab""#, #"base_url = "\#(Self.escapeTOMLBasicString(descriptor.openAIBaseURL))""#, #"wire_api = "responses""#, "requires_openai_auth = false", "supports_websockets = false", "stream_idle_timeout_ms = 300000", Self.managedFenceEnd].joined(separator: "\n")
        let profBlock = [Self.managedFenceBegin, #"model_provider = "\#(CodingAgentEndpointDescriptor.codexProviderID)""#, #"model = "\#(Self.escapeTOMLBasicString(descriptor.modelAlias))""#, "model_context_window = \(descriptor.contextWindow)", "model_auto_compact_token_limit = \(autoCompactLimit)", Self.managedFenceEnd].joined(separator: "\n")
        let newCfgText = try Self.upsertManagedTOMLBlock(in: cfgText, block: provBlock)
        let newProfText = try Self.upsertManagedTOMLBlock(in: profText, block: profBlock, prependTopLevel: true)
        let entry = makeLedgerEntry(agent: .codex, descriptor: descriptor, configExistedBefore: previousEntry?.configFileExistedBefore ?? cfgExisted, secondaryExistedBefore: previousEntry?.secondaryFileExistedBefore ?? profExisted)
        var mutations: [PreparedFileMutation] = []
        if !cfgExisted || newCfgText != cfgText {
            mutations.append(PreparedFileMutation(resolvedURL: cfgURL, data: Data(newCfgText.utf8), permissions: cfgPerms, expectedFingerprint: cfgFP, backupOriginalBeforeWrite: nil))
        }
        if !profExisted || newProfText != profText {
            mutations.append(PreparedFileMutation(resolvedURL: profURL, data: Data(newProfText.utf8), permissions: profPerms, expectedFingerprint: profFP, backupOriginalBeforeWrite: nil))
        }
        return PreparedAgentImport(agent: .codex, ledgerEntry: entry, mutations: mutations)
    }

    private func cleanupCodex(configExistedBefore: Bool?, profileExistedBefore: Bool?) throws {
        if let u = try resolveExistingConfigTargetURLIfPresent(codexConfigURL()) {
            let (existing, perms, _) = try readUTF8ForWrite(at: u)
            let stripped = try Self.removeManagedTOMLBlock(from: existing)
            if stripped.removed {
                if stripped.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && configExistedBefore == false { try FileManager.default.removeItem(at: u) }
                else { try writeRawAtomically(Data(stripped.content.utf8), to: u, permissions: perms) }
            } else if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && configExistedBefore == false {
                try FileManager.default.removeItem(at: u)
            }
        }
        if let u = try resolveExistingConfigTargetURLIfPresent(codexProfileURL()) {
            let (existing, perms, _) = try readUTF8ForWrite(at: u)
            let stripped = try Self.removeManagedTOMLBlock(from: existing)
            if stripped.removed {
                if stripped.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && profileExistedBefore != true { try FileManager.default.removeItem(at: u) }
                else { try writeRawAtomically(Data(stripped.content.utf8), to: u, permissions: perms) }
            }
        }
    }

    static func validateNoUnmanagedCodexProviderConflict(in existing: String) throws {
        let outside = try removeManagedTOMLBlock(from: existing).content
        let pid = CodingAgentEndpointDescriptor.codexProviderID
        let forbidden = ["model_providers.\(pid)", "model_providers.\"\(pid)\"", "model_providers.'\(pid)'"]
        for raw in outside.components(separatedBy: .newlines) {
            let s = stripTOMLInlineComment(raw).trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { continue }
            let key: String
            if s.hasPrefix("[") && s.hasSuffix("]") { key = s.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "") }
            else if let eq = s.firstIndex(of: "=") { key = s[..<eq].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "") }
            else { continue }
            for pfx in forbidden where key == pfx || key.hasPrefix("\(pfx).") { throw CodingAgentConfigError.conflictingUnmanagedTOML(pfx) }
        }
    }

    static func validateNoUnmanagedCodexProfileRootConflict(in existing: String) throws {
        for raw in try removeManagedTOMLBlock(from: existing).content.components(separatedBy: .newlines) {
            let s = stripTOMLInlineComment(raw).trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { continue }
            if s.hasPrefix("[") { break }
            if let eq = s.firstIndex(of: "=") {
                let k = s[..<eq].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if k == "model_provider" || k == "model" || k == "model_context_window" || k == "model_auto_compact_token_limit" { throw CodingAgentConfigError.conflictingUnmanagedTOML("himalaya.config.toml:\(k)") }
            }
        }
    }

    private static func stripTOMLInlineComment(_ line: String) -> String {
        var out = "", inBasic = false, inLit = false, esc = false
        for ch in line {
            if inBasic { out.append(ch); if esc { esc = false } else if ch == "\\" { esc = true } else if ch == "\"" { inBasic = false } }
            else if inLit { out.append(ch); if ch == "'" { inLit = false } }
            else { if ch == "#" { break }; if ch == "\"" { inBasic = true } else if ch == "'" { inLit = true }; out.append(ch) }
        }
        return out
    }

    static func escapeTOMLBasicString(_ raw: String) -> String {
        var out = ""; out.reserveCapacity(raw.count)
        for s in raw.unicodeScalars {
            switch s {
            case "\\": out.append("\\\\")
            case "\"": out.append("\\\"")
            case "\n", "\r", "\t": continue
            default: if s.value >= 0x20 { out.append(Character(s)) }
            }
        }
        return out
    }

    static func upsertManagedTOMLBlock(in existing: String, block: String, prependTopLevel: Bool = false) throws -> String {
        let lines = normalizedTOMLLines(existing)
        let bIdx = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceBegin }
        let eIdx = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceEnd }
        let bLines = block.components(separatedBy: "\n")
        if bIdx.isEmpty && eIdx.isEmpty {
            if lines.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) { return block + "\n" }
            var merged = prependTopLevel ? bLines : lines
            if prependTopLevel {
                if let f = lines.first, !f.trimmingCharacters(in: .whitespaces).isEmpty { merged.append("") }
                merged.append(contentsOf: lines)
            } else {
                if let l = merged.last, !l.trimmingCharacters(in: .whitespaces).isEmpty { merged.append("") }
                merged.append(contentsOf: bLines)
            }
            return merged.joined(separator: "\n") + "\n"
        }
        guard bIdx.count == 1, eIdx.count == 1, bIdx[0] < eIdx[0] else { throw CodingAgentConfigError.corruptedManagedFence }
        return (Array(lines[..<bIdx[0]]) + bLines + Array(lines[(eIdx[0] + 1)...])).joined(separator: "\n") + "\n"
    }

    static func removeManagedTOMLBlock(from existing: String) throws -> (content: String, removed: Bool) {
        let lines = normalizedTOMLLines(existing)
        let bIdx = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceBegin }
        let eIdx = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == managedFenceEnd }
        if bIdx.isEmpty && eIdx.isEmpty { return (existing, false) }
        guard bIdx.count == 1, eIdx.count == 1, bIdx[0] < eIdx[0] else { throw CodingAgentConfigError.corruptedManagedFence }
        var before = Array(lines[..<bIdx[0]]), after = Array(lines[(eIdx[0] + 1)...])
        if after.isEmpty { if before.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { before.removeLast() } }
        else if before.isEmpty { if after.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { after.removeFirst() } }
        else if before.last?.trimmingCharacters(in: .whitespaces).isEmpty == true, after.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { before.removeLast() }
        let combined = before + after
        return combined.isEmpty ? ("", true) : (combined.joined(separator: "\n") + "\n", true)
    }

    private static func normalizedTOMLLines(_ existing: String) -> [String] {
        let norm = existing.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = norm.components(separatedBy: "\n")
        if norm.hasSuffix("\n") && lines.last == "" { lines.removeLast() }
        return lines
    }

    // MARK: - 4. Claude Code (`~/.claude/settings.json`)

    private func prepareClaudeImport(descriptor: CodingAgentEndpointDescriptor, previousEntry: AgentLedgerEntry?) throws -> PreparedAgentImport {
        let url = try resolveConfigTargetURL(claudeSettingsURL(), createMissingParents: true)
        let fp = try captureFileFingerprint(at: url)
        let originalRawData: Data? = fp.existed ? (try readAtomicData(at: url)) : nil
        var (root, perms, existedNow) = try readJSONObjectForWrite(at: url, allowJSONC: false)
        let originalCanonical = existedNow ? (try? encodeJSONObject(root)) : nil
        let envExisted = (root["env"] != nil)
        var envDict: [String: Any]
        if let raw = root["env"] {
            guard let d = raw as? [String: Any] else { throw CodingAgentConfigError.invalidJSONSection("env") }
            envDict = d
        } else { envDict = [:] }
        let written = [
            "ANTHROPIC_BASE_URL": descriptor.baseURLRoot,
            "ANTHROPIC_AUTH_TOKEN": CodingAgentEndpointDescriptor.localPlaceholderAPIKey,
            "ANTHROPIC_MODEL": descriptor.modelAlias,
            "ANTHROPIC_SMALL_FAST_MODEL": descriptor.modelAlias,
            "ANTHROPIC_DEFAULT_HAIKU_MODEL": descriptor.modelAlias,
            "ANTHROPIC_DEFAULT_SONNET_MODEL": descriptor.modelAlias,
            "ANTHROPIC_DEFAULT_OPUS_MODEL": descriptor.modelAlias
        ]
        let snap: ClaudeEnvSnapshot
        if var prev = previousEntry?.claudeEnvSnapshot {
            for k in Self.claudeManagedEnvKeys where (envDict[k] as? String) != prev.writtenValues[k] {
                let cap = try Self.captureEnvValueSnapshot(envDict[k])
                prev.originalValues[k] = cap
                if cap != .absent { prev.envObjectExistedBefore = true }
            }
            prev.writtenValues = written; snap = prev
        } else {
            if Self.containsUntrackedHimalayaClaudeResidue(in: envDict) { throw CodingAgentConfigError.untrackedManagedResidue }
            var orig: [String: EnvValueSnapshot] = [:]
            for k in Self.claudeManagedEnvKeys { orig[k] = try Self.captureEnvValueSnapshot(envDict[k]) }
            snap = ClaudeEnvSnapshot(envObjectExistedBefore: envExisted, originalValues: orig, writtenValues: written)
        }
        for (k, v) in written { envDict[k] = v }
        root["env"] = envDict
        let encoded = try encodeJSONObject(root)
        let entry = makeLedgerEntry(agent: .claudeCode, descriptor: descriptor, claudeEnvSnapshot: snap, configExistedBefore: previousEntry?.configFileExistedBefore ?? existedNow)
        let aliasAndURLUnchanged = previousEntry?.modelAlias == descriptor.modelAlias
            && previousEntry?.openAIBaseURL == descriptor.openAIBaseURL
            && previousEntry?.baseURLRoot == descriptor.baseURLRoot
        if existedNow && ((originalRawData == encoded) || (aliasAndURLUnchanged && originalCanonical == encoded)) {
            return PreparedAgentImport(agent: .claudeCode, ledgerEntry: entry, mutations: [])
        }
        return PreparedAgentImport(agent: .claudeCode, ledgerEntry: entry, mutations: [
            PreparedFileMutation(resolvedURL: url, data: encoded, permissions: perms, expectedFingerprint: fp, backupOriginalBeforeWrite: nil)
        ])
    }

    private func cleanupClaude(snapshot: ClaudeEnvSnapshot?, fileExistedBefore: Bool?) throws -> ClaudeCleanupOutcome {
        guard let url = try resolveExistingConfigTargetURLIfPresent(claudeSettingsURL()), let snapshot else { return .restoredCleanly }
        var (root, perms, _) = try readJSONObjectForWrite(at: url, allowJSONC: false)
        var envDict: [String: Any]
        if let raw = root["env"] {
            guard let d = raw as? [String: Any] else { throw CodingAgentConfigError.invalidJSONSection("env") }
            envDict = d
        } else { envDict = [:] }
        var userModified = false
        for k in Self.claudeManagedEnvKeys where snapshot.writtenValues[k] != nil {
            let orig = snapshot.originalValues[k] ?? .absent
            if let cur = envDict[k] as? String, cur == snapshot.writtenValues[k] {
                switch orig {
                case .absent: envDict.removeValue(forKey: k)
                case .present(let v): envDict[k] = v
                case .presentNonStringJSON(let w): envDict[k] = try Self.restoreNonStringJSONValue(from: w)
                }
            } else if envDict[k] == nil, orig == .absent { continue }
            else { userModified = true }
        }
        if envDict.isEmpty && !snapshot.envObjectExistedBefore { root.removeValue(forKey: "env") }
        else if root["env"] != nil || !envDict.isEmpty { root["env"] = envDict }
        if root.isEmpty && fileExistedBefore == false && !userModified { try FileManager.default.removeItem(at: url); return .restoredCleanly }
        try writeRawAtomically(try encodeJSONObject(root), to: url, permissions: perms)
        return userModified ? .preservedUserEdits : .restoredCleanly
    }

    private static func containsUntrackedHimalayaClaudeResidue(in envDict: [String: Any]) -> Bool {
        if let t = envDict["ANTHROPIC_AUTH_TOKEN"] as? String, t.trimmingCharacters(in: .whitespacesAndNewlines) == CodingAgentEndpointDescriptor.localPlaceholderAPIKey { return true }
        for k in Self.claudeManagedModelEnvKeys {
            if let m = envDict[k] as? String, m.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("himalaya-") { return true }
        }
        return false
    }

    private static func captureEnvValueSnapshot(_ raw: Any?) throws -> EnvValueSnapshot {
        guard let raw else { return .absent }
        if let s = raw as? String { return .present(s) }
        guard JSONSerialization.isValidJSONObject([raw]), let d = try? JSONSerialization.data(withJSONObject: [raw]), let w = String(data: d, encoding: .utf8) else { throw CodingAgentConfigError.invalidJSONSection("env") }
        return .presentNonStringJSON(w)
    }

    private static func restoreNonStringJSONValue(from wrapper: String) throws -> Any {
        guard let arr = try? JSONSerialization.jsonObject(with: Data(wrapper.utf8)) as? [Any], let first = arr.first else { throw CodingAgentConfigError.ioFailed }
        return first
    }

    // MARK: - Hardened File I/O & Single-Pass UTF-8 JSONC Lexer

    private func resolveConfigTargetURL(_ url: URL, createMissingParents: Bool) throws -> URL {
        do {
            guard let r = try SafeUserPathResolver.resolveFile(url, createMissingParents: createMissingParents, requireExistingLeaf: false) else { throw CodingAgentConfigError.ioFailed }
            return r
        } catch SafeUserPathError.symlinkRejected { throw CodingAgentConfigError.symlinkRejected }
        catch { throw CodingAgentConfigError.ioFailed }
    }

    private func resolveExistingConfigTargetURLIfPresent(_ url: URL) throws -> URL? {
        do { return try SafeUserPathResolver.resolveFile(url, createMissingParents: false, requireExistingLeaf: true) }
        catch SafeUserPathError.symlinkRejected { throw CodingAgentConfigError.symlinkRejected }
        catch { throw CodingAgentConfigError.ioFailed }
    }

    private func inspectWritableFileState(at resolvedURL: URL) throws -> (exists: Bool, permissions: mode_t) {
        var st = stat()
        if lstat(resolvedURL.path, &st) != 0 {
            if errno == ENOENT { return (false, 0o600) }
            throw CodingAgentConfigError.ioFailed
        }
        let fmt = st.st_mode & S_IFMT
        if fmt == S_IFLNK { throw CodingAgentConfigError.symlinkRejected }
        guard fmt == S_IFREG else { throw CodingAgentConfigError.ioFailed }
        if (st.st_mode & S_IWUSR) == 0 || (st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE)) != 0 || access(resolvedURL.path, W_OK) != 0 {
            throw CodingAgentConfigError.readOnlyProtected
        }
        let perms = st.st_mode & 0o777
        return (true, ((perms & S_IRUSR) != 0 && (perms & S_IWUSR) != 0) ? perms : 0o600)
    }

    private func readJSONObjectForWrite(at resolvedURL: URL, allowJSONC: Bool) throws -> (root: [String: Any], permissions: mode_t, existed: Bool) {
        let st = try inspectWritableFileState(at: resolvedURL)
        guard st.exists else { return ([:], 0o600, false) }
        let data = try readAtomicData(at: resolvedURL)
        guard let raw = String(data: data, encoding: .utf8) else { throw CodingAgentConfigError.invalidJSONRoot }
        let parseData: Data
        if allowJSONC {
            let stripped = try Self.stripJSONCCommentsAndTrailingCommas(raw)
            if stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ([:], st.permissions, true) }
            parseData = Data(stripped.utf8)
        } else {
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ([:], st.permissions, true) }
            parseData = data
        }
        guard let dict = (try? JSONSerialization.jsonObject(with: parseData)) as? [String: Any] else { throw CodingAgentConfigError.invalidJSONRoot }
        return (dict, st.permissions, true)
    }

    static func stripJSONCCommentsAndTrailingCommas(_ input: String) throws -> String {
        let bytes = Array(input.utf8), n = bytes.count
        var out: [UInt8] = []; out.reserveCapacity(n)
        var i = 0, inStr = false, esc = false, pendingComma: Int?
        while i < n {
            let b = bytes[i]
            if inStr {
                out.append(b)
                if esc { esc = false } else if b == 0x5C { esc = true } else if b == 0x22 { inStr = false }
                i += 1; continue
            }
            if b == 0x22 { pendingComma = nil; inStr = true; out.append(b); i += 1; continue }
            if b == 0x2F, i + 1 < n {
                if bytes[i + 1] == 0x2F { i += 2; while i < n && bytes[i] != 0x0A { i += 1 }; continue }
                if bytes[i + 1] == 0x2A {
                    i += 2; var closed = false
                    while i + 1 < n {
                        if bytes[i] == 0x2A && bytes[i + 1] == 0x2F { i += 2; closed = true; break }
                        if bytes[i] == 0x0A { out.append(0x0A) }
                        i += 1
                    }
                    guard closed else { throw CodingAgentConfigError.invalidJSONRoot }
                    out.append(0x20)
                    continue
                }
            }
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { out.append(b); i += 1; continue }
            if b == 0x2C { pendingComma = out.count; out.append(b); i += 1; continue }
            if b == 0x7D || b == 0x5D {
                if let ci = pendingComma { out.remove(at: ci); pendingComma = nil }
                out.append(b); i += 1; continue
            }
            pendingComma = nil; out.append(b); i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func encodeJSONObject(_ object: [String: Any]) throws -> Data {
        do { var d = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]); d.append(0x0A); return d }
        catch { throw CodingAgentConfigError.ioFailed }
    }

    private func readUTF8ForWrite(at resolvedURL: URL) throws -> (text: String, permissions: mode_t, existed: Bool) {
        let st = try inspectWritableFileState(at: resolvedURL)
        guard st.exists else { return ("", 0o600, false) }
        guard let txt = String(data: try readAtomicData(at: resolvedURL), encoding: .utf8) else { throw CodingAgentConfigError.ioFailed }
        return (txt, st.permissions, true)
    }

    private func readAtomicData(at url: URL) throws -> Data {
        do { return try AtomicFileStore.readData(at: url) }
        catch AtomicFileStoreError.symlinkRejected { throw CodingAgentConfigError.symlinkRejected }
        catch { throw CodingAgentConfigError.ioFailed }
    }

    private func writeRawAtomically(_ data: Data, to url: URL, permissions: mode_t) throws {
        do { try AtomicFileStore.writeAtomically(data, to: url, permissions: permissions) }
        catch AtomicFileStoreError.symlinkRejected { throw CodingAgentConfigError.symlinkRejected }
        catch { throw CodingAgentConfigError.ioFailed }
    }

    // MARK: - Fail-Closed Ledger Persistence

    private func ensureLedgerLoaded() -> ResolvedLedgerOutcome {
        switch ledgerState {
        case .loaded(let l): return .loaded(l)
        case .corrupted(let r): return .corrupted(r)
        case .unloaded: break
        }
        let url = appSupportPaths.computeAgentBindingsFileURL
        do { try AtomicFileStore.rejectIfSymlink(at: url) } catch {
            ledgerState = .corrupted("corrupted_ledger"); logWarning("Rejected symlinked coding agent bindings ledger at \(url.lastPathComponent)"); return .corrupted("corrupted_ledger")
        }
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { let fresh = BindingLedger(); ledgerState = .loaded(fresh); return .loaded(fresh) }
            ledgerState = .corrupted("corrupted_ledger"); return .corrupted("corrupted_ledger")
        }
        do {
            let raw = try AtomicFileStore.readData(at: url)
            let decoded = try JSONDecoder().decode(BindingLedger.self, from: raw)
            guard decoded.schemaVersion == BindingLedger.currentSchemaVersion else {
                backupCorruptedLedgerBytes(raw); ledgerState = .corrupted("corrupted_ledger"); return .corrupted("corrupted_ledger")
            }
            ledgerState = .loaded(decoded); return .loaded(decoded)
        } catch {
            if let raw = try? AtomicFileStore.readData(at: url) { backupCorruptedLedgerBytes(raw) }
            ledgerState = .corrupted("corrupted_ledger")
            logWarning("Corrupted coding agent ledger detected; backed up to \(corruptedLedgerBackupURL.lastPathComponent) and failed closed")
            return .corrupted("corrupted_ledger")
        }
    }

    private func backupCorruptedLedgerBytes(_ rawData: Data) {
        try? appSupportPaths.ensureComputeDirectories()
        try? AtomicFileStore.writeAtomically(rawData, to: corruptedLedgerBackupURL, permissions: 0o600)
    }

    private func saveLedger(_ ledger: BindingLedger) async throws {
        let paths = appSupportPaths, target = appSupportPaths.computeAgentBindingsFileURL
        let errBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        persistenceQueue.enqueue {
            do { try paths.ensureComputeDirectories(); try AtomicFileStore.writeJSON(ledger, to: target, permissions: 0o600) }
            catch { errBox.withLock { $0 = error } }
        }
        await persistenceQueue.flush()
        if let err = errBox.withLock({ $0 }) {
            if case AtomicFileStoreError.symlinkRejected = err { throw CodingAgentConfigError.symlinkRejected }
            throw CodingAgentConfigError.ioFailed
        }
    }

    // MARK: - Status Projection & Logging

    private func makeLedgerEntry(agent: CodingAgentKind, descriptor d: CodingAgentEndpointDescriptor, claudeEnvSnapshot: ClaudeEnvSnapshot? = nil, configExistedBefore: Bool, secondaryExistedBefore: Bool? = nil) -> AgentLedgerEntry {
        AgentLedgerEntry(agent: agent, endpointID: d.endpointID, modelAlias: d.modelAlias, baseURLRoot: d.baseURLRoot, openAIBaseURL: d.openAIBaseURL, updatedAt: Date(), claudeEnvSnapshot: claudeEnvSnapshot, configFileExistedBefore: configExistedBefore, secondaryFileExistedBefore: secondaryExistedBefore)
    }

    private func buildStatusMap(installed: [CodingAgentKind: String], ledger: BindingLedger, activeEndpointID: String?, overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)]) -> [CodingAgentKind: CodingAgentBindingState] {
        var result: [CodingAgentKind: CodingAgentBindingState] = [:]
        for agent in CodingAgentKind.allCases {
            let exec = installed[agent], isInst = (exec != nil), entry = ledger.bindings[agent.rawValue]
            if let ov = overrides[agent] {
                result[agent] = CodingAgentBindingState(agent: agent, isInstalled: isInst, executablePath: exec, phase: ov.phase, activeEndpointID: entry?.endpointID, modelAlias: entry?.modelAlias, detailMessage: ov.detail)
            } else if let entry {
                result[agent] = CodingAgentBindingState(agent: agent, isInstalled: isInst, executablePath: exec, phase: (activeEndpointID != nil && entry.endpointID == activeEndpointID) ? .imported : .staleNeedsCleanup, activeEndpointID: entry.endpointID, modelAlias: entry.modelAlias)
            } else {
                result[agent] = CodingAgentBindingState(agent: agent, isInstalled: isInst, executablePath: exec, phase: isInst ? .readyToImport : .notInstalled)
            }
        }
        return result
    }

    private func errorCode(for error: any Error) -> String {
        guard let e = error as? CodingAgentConfigError else { return "unexpected_error" }
        switch e {
        case .symlinkRejected: return "symlink_rejected"
        case .invalidJSONRoot: return "invalid_json"
        case .invalidJSONSection(let n): return "invalid_section_\(n)"
        case .corruptedManagedFence: return "corrupted_toml_fence"
        case .conflictingUnmanagedTOML: return "conflicting_unmanaged_toml"
        case .readOnlyProtected: return "readonly_protected"
        case .corruptedLedger: return "corrupted_ledger"
        case .untrackedManagedResidue: return "untracked_managed_residue"
        case .modifiedExternally: return "modified_by_user"
        case .ioFailed: return "io_failed"
        }
    }

    private func logInfo(_ m: String) { Self.logger.info("\(m, privacy: .public)"); logCenter?.info(category: logCategory, source: "Compute", m) }
    private func logWarning(_ m: String) { Self.logger.warning("\(m, privacy: .public)"); logCenter?.warning(category: logCategory, source: "Compute", m) }
}
