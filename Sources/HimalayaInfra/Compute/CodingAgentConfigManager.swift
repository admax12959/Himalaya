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
    case ioFailed
}

/// Thread-safe actor managing zero-loss provider import and guaranteed shutdown cleanup
/// for Pi, OpenCode, Codex CLI, and Claude Code.
///
/// Safety contracts:
/// - Rejects symlinks across every target file and ancestor directory (`AtomicFileStore.rejectIfSymlink`).
/// - Writes all config files atomically via `AtomicFileStore.writeAtomically`, preserving original POSIX permissions (or `0o600`).
/// - Serializes `compute/agent-bindings.json` (`0o600`) via `FIFOPersistenceQueue` and flushes BEFORE mutating Claude Code's `settings.json`.
/// - Preserves every unrelated provider, user TOML comment/indentation, and pre-existing default model.
/// - For Claude Code, records first-write `.absent` vs `.present(String)` snapshot once (never overwritten by repeated imports)
///   and verifies written-value fingerprints on cleanup so user manual edits are preserved and surfaced as `.modifiedByUser`.
public actor CodingAgentConfigManager: CodingAgentBindingManaging {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "CodingAgentConfigManager")

    public static let managedFenceBegin = "# BEGIN HIMALAYA-COLAB MANAGED"
    public static let managedFenceEnd = "# END HIMALAYA-COLAB MANAGED"

    private static let claudeManagedEnvKeys = [
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_MODEL"
    ]

    // MARK: - Persisted Ledger Schema (`compute/agent-bindings.json`, `0o600`)

    private enum EnvValueSnapshot: Codable, Sendable, Equatable {
        case absent
        case present(String)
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
    }

    private struct BindingLedger: Codable, Sendable, Equatable {
        var schemaVersion: Int = 1
        var bindings: [String: AgentLedgerEntry] = [:]
    }

    // MARK: - Dependencies

    public nonisolated let appSupportPaths: AppSupportPaths
    public nonisolated let homeDirectoryURL: URL
    private let cliSearchPaths: [String]
    private let persistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.compute.agent-bindings")
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory

    public init(
        appSupportPaths: AppSupportPaths = AppSupportPaths(),
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        cliSearchPaths: [String]? = nil,
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .app
    ) {
        self.appSupportPaths = appSupportPaths
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
        self.cliSearchPaths = cliSearchPaths ?? Self.defaultCLISearchPaths(homeDirectoryURL: homeDirectoryURL)
        self.logCenter = logCenter
        self.logCategory = logCategory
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

        // Dynamically discover fnm & nvm installed node versions in descending version order
        // so Finder/Dock launches (which have a stripped launchd PATH) still detect CLIs.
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
        var found: [CodingAgentKind: String] = [:]
        let fm = FileManager.default
        for agent in CodingAgentKind.allCases {
            let binName = agent.cliExecutableName
            for dir in cliSearchPaths {
                let candidate = URL(fileURLWithPath: dir, isDirectory: true)
                    .appendingPathComponent(binName, isDirectory: false)
                    .path
                if fm.isExecutableFile(atPath: candidate) {
                    found[agent] = candidate
                    break
                }
            }
        }
        return found
    }

    public func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState] {
        let installed = await detectInstalledAgents()
        let ledger = loadLedger()
        var result: [CodingAgentKind: CodingAgentBindingState] = [:]

        for agent in CodingAgentKind.allCases {
            let execPath = installed[agent]
            let isInstalled = (execPath != nil)
            if let entry = ledger.bindings[agent.rawValue] {
                if let activeEndpointID, entry.endpointID == activeEndpointID {
                    result[agent] = CodingAgentBindingState(
                        agent: agent,
                        isInstalled: isInstalled,
                        executablePath: execPath,
                        phase: .imported,
                        activeEndpointID: entry.endpointID,
                        modelAlias: entry.modelAlias
                    )
                } else {
                    result[agent] = CodingAgentBindingState(
                        agent: agent,
                        isInstalled: isInstalled,
                        executablePath: execPath,
                        phase: .staleNeedsCleanup,
                        activeEndpointID: entry.endpointID,
                        modelAlias: entry.modelAlias
                    )
                }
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

    public func importBindings(
        agents: Set<CodingAgentKind>,
        descriptor: CodingAgentEndpointDescriptor
    ) async -> [CodingAgentKind: CodingAgentBindingState] {
        let installed = await detectInstalledAgents()
        var ledger = loadLedger()
        var overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
        var importedAgents: [String] = []

        for agent in CodingAgentKind.allCases where agents.contains(agent) {
            let previousEntry = ledger.bindings[agent.rawValue]
            var didPersistWALEntry = false
            do {
                let nextEntry: AgentLedgerEntry
                switch agent {
                case .pi, .opencode, .codex:
                    nextEntry = AgentLedgerEntry(
                        agent: agent,
                        endpointID: descriptor.endpointID,
                        modelAlias: descriptor.modelAlias,
                        baseURLRoot: descriptor.baseURLRoot,
                        openAIBaseURL: descriptor.openAIBaseURL,
                        updatedAt: Date(),
                        claudeEnvSnapshot: nil
                    )

                case .claudeCode:
                    let existingSnapshot = previousEntry?.claudeEnvSnapshot
                    let nextSnapshot = try prepareClaudeSnapshotAndValidate(
                        descriptor: descriptor,
                        existingSnapshot: existingSnapshot
                    )
                    nextEntry = AgentLedgerEntry(
                        agent: agent,
                        endpointID: descriptor.endpointID,
                        modelAlias: descriptor.modelAlias,
                        baseURLRoot: descriptor.baseURLRoot,
                        openAIBaseURL: descriptor.openAIBaseURL,
                        updatedAt: Date(),
                        claudeEnvSnapshot: nextSnapshot
                    )
                }

                // Unified WAL ordering across all 4 agents: persist ledger BEFORE mutating target file,
                // and roll back ledger immediately if writing the target file throws.
                ledger.bindings[agent.rawValue] = nextEntry
                try await saveLedger(ledger)
                didPersistWALEntry = true

                switch agent {
                case .pi:
                    try importPi(descriptor: descriptor)
                case .opencode:
                    try importOpenCode(descriptor: descriptor)
                case .codex:
                    try importCodex(descriptor: descriptor)
                case .claudeCode:
                    try writeClaudeSettings(descriptor: descriptor)
                }

                importedAgents.append(agent.rawValue)
            } catch {
                if didPersistWALEntry {
                    if let previousEntry {
                        ledger.bindings[agent.rawValue] = previousEntry
                    } else {
                        ledger.bindings.removeValue(forKey: agent.rawValue)
                    }
                    try? await saveLedger(ledger)
                }
                let code = errorCode(for: error)
                overrides[agent] = (.failed, code)
                logWarning("Failed to import coding agent \(agent.rawValue) (reason=\(code))")
            }
        }

        if !importedAgents.isEmpty {
            logInfo("Imported Colab provider into \(importedAgents.count) coding agent(s): \(importedAgents.joined(separator: ", "))")
        }

        return buildStatusMap(
            installed: installed,
            ledger: ledger,
            activeEndpointID: descriptor.endpointID,
            overrides: overrides
        )
    }

    public func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState] {
        let installed = await detectInstalledAgents()
        var ledger = loadLedger()
        let targets: [CodingAgentKind] = if let agents {
            CodingAgentKind.allCases.filter { agents.contains($0) }
        } else {
            CodingAgentKind.allCases.filter { ledger.bindings[$0.rawValue] != nil }
        }

        var overrides: [CodingAgentKind: (phase: CodingAgentBindingPhase, detail: String?)] = [:]
        var cleanedAgents: [String] = []
        var modifiedByUserAgents: [String] = []

        for agent in targets {
            let entry = ledger.bindings[agent.rawValue]
            do {
                switch agent {
                case .pi:
                    try cleanupPi()
                    ledger.bindings.removeValue(forKey: agent.rawValue)
                    try await saveLedger(ledger)
                    cleanedAgents.append(agent.rawValue)

                case .opencode:
                    try cleanupOpenCode()
                    ledger.bindings.removeValue(forKey: agent.rawValue)
                    try await saveLedger(ledger)
                    cleanedAgents.append(agent.rawValue)

                case .codex:
                    try cleanupCodex()
                    ledger.bindings.removeValue(forKey: agent.rawValue)
                    try await saveLedger(ledger)
                    cleanedAgents.append(agent.rawValue)

                case .claudeCode:
                    let outcome = try cleanupClaude(snapshot: entry?.claudeEnvSnapshot)
                    ledger.bindings.removeValue(forKey: agent.rawValue)
                    try await saveLedger(ledger)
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

    private func importPi(descriptor: CodingAgentEndpointDescriptor) throws {
        let url = piModelsURL()
        var (root, permissions) = try readJSONObjectOrEmpty(at: url)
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

        try writeJSONObjectAtomically(root, to: url, permissions: permissions)
    }

    private func cleanupPi() throws {
        let url = piModelsURL()
        try rejectSymlink(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        var (root, permissions) = try readJSONObjectOrEmpty(at: url)
        guard let rawProviders = root["providers"] else {
            return
        }
        guard var providers = rawProviders as? [String: Any] else {
            throw CodingAgentConfigError.invalidJSONSection("providers")
        }
        guard providers.removeValue(forKey: CodingAgentEndpointDescriptor.providerID) != nil else {
            return
        }
        root["providers"] = providers
        try writeJSONObjectAtomically(root, to: url, permissions: permissions)
    }

    // MARK: - 2. OpenCode (`~/.config/opencode/opencode.json`)

    private func importOpenCode(descriptor: CodingAgentEndpointDescriptor) throws {
        let url = opencodeConfigURL()
        let existedBefore = FileManager.default.fileExists(atPath: url.path)
        var (root, permissions) = try readJSONObjectOrEmpty(at: url)
        if !existedBefore && root["$schema"] == nil {
            root["$schema"] = "https://opencode.ai/config.json"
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

        try writeJSONObjectAtomically(root, to: url, permissions: permissions)
    }

    private func cleanupOpenCode() throws {
        let url = opencodeConfigURL()
        try rejectSymlink(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        var (root, permissions) = try readJSONObjectOrEmpty(at: url)
        guard let rawProvider = root["provider"] else {
            return
        }
        guard var providerMap = rawProvider as? [String: Any] else {
            throw CodingAgentConfigError.invalidJSONSection("provider")
        }
        guard providerMap.removeValue(forKey: CodingAgentEndpointDescriptor.providerID) != nil else {
            return
        }
        root["provider"] = providerMap
        try writeJSONObjectAtomically(root, to: url, permissions: permissions)
    }

    // MARK: - 3. Codex CLI (`~/.codex/config.toml` + `~/.codex/himalaya.config.toml`)

    private func importCodex(descriptor: CodingAgentEndpointDescriptor) throws {
        let configURL = codexConfigURL()
        let profileURL = codexProfileURL()
        try rejectSymlink(at: configURL)
        try rejectSymlink(at: profileURL)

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

        let (existingConfigText, configPerms) = try readUTF8OrEmpty(at: configURL)
        let updatedConfigText = try Self.upsertManagedTOMLBlock(in: existingConfigText, block: providerBlock)
        try AtomicFileStore.writeAtomically(Data(updatedConfigText.utf8), to: configURL, permissions: configPerms)

        // Codex CLI 0.166+ (CONFIG_PROFILE_V2) loads `-p himalaya` from `~/.codex/himalaya.config.toml`
        // and rejects legacy `[profiles.himalaya]` inside `config.toml`.
        let profileBlock = [
            Self.managedFenceBegin,
            #"model_provider = "\#(CodingAgentEndpointDescriptor.codexProviderID)""#,
            #"model = "\#(escapedAlias)""#,
            Self.managedFenceEnd
        ].joined(separator: "\n")

        let (existingProfileText, profilePerms) = try readUTF8OrEmpty(at: profileURL)
        // Top-level keys in `himalaya.config.toml` MUST be placed before any `[table]` header
        // so TOML table scoping never hijacks `model_provider` / `model`.
        let updatedProfileText = try Self.upsertManagedTOMLBlock(
            in: existingProfileText,
            block: profileBlock,
            prependTopLevel: true
        )
        try AtomicFileStore.writeAtomically(Data(updatedProfileText.utf8), to: profileURL, permissions: profilePerms)
    }

    private func cleanupCodex() throws {
        let configURL = codexConfigURL()
        let profileURL = codexProfileURL()
        try rejectSymlink(at: configURL)
        try rejectSymlink(at: profileURL)

        if FileManager.default.fileExists(atPath: configURL.path) {
            let (existingConfigText, configPerms) = try readUTF8OrEmpty(at: configURL)
            let stripped = try Self.removeManagedTOMLBlock(from: existingConfigText)
            if stripped.removed {
                try AtomicFileStore.writeAtomically(Data(stripped.content.utf8), to: configURL, permissions: configPerms)
            }
        }

        if FileManager.default.fileExists(atPath: profileURL.path) {
            let (existingProfileText, profilePerms) = try readUTF8OrEmpty(at: profileURL)
            let stripped = try Self.removeManagedTOMLBlock(from: existingProfileText)
            if stripped.removed {
                if stripped.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try FileManager.default.removeItem(at: profileURL)
                } else {
                    try AtomicFileStore.writeAtomically(Data(stripped.content.utf8), to: profileURL, permissions: profilePerms)
                }
            }
        }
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

        // Trim at most one synthetic separator blank line adjacent to the removed managed block.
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

    // MARK: - 4. Claude Code (`~/.claude/settings.json`)

    private enum ClaudeCleanupOutcome {
        case restoredCleanly
        case preservedUserEdits
    }

    private func prepareClaudeSnapshotAndValidate(
        descriptor: CodingAgentEndpointDescriptor,
        existingSnapshot: ClaudeEnvSnapshot?
    ) throws -> ClaudeEnvSnapshot {
        let url = claudeSettingsURL()
        let (root, _) = try readJSONObjectOrEmpty(at: url)
        let envObjectExisted = (root["env"] != nil)
        let existingEnv: [String: Any]
        if let rawEnv = root["env"] {
            guard let dict = rawEnv as? [String: Any] else {
                throw CodingAgentConfigError.invalidJSONSection("env")
            }
            existingEnv = dict
        } else {
            existingEnv = [:]
        }

        let writtenValues: [String: String] = [
            "ANTHROPIC_BASE_URL": descriptor.baseURLRoot,
            "ANTHROPIC_AUTH_TOKEN": CodingAgentEndpointDescriptor.localPlaceholderAPIKey,
            "ANTHROPIC_MODEL": descriptor.modelAlias
        ]

        // Critical invariant:
        // - If a key on disk still equals Himalaya's previously written value, NEVER overwrite
        //   the first-time pre-Himalaya original snapshot.
        // - If the user manually edited or deleted a key while managed, capture their latest
        //   user value into `originalValues[key]` before re-importing so cleanup restores it.
        if var preserved = existingSnapshot {
            for key in Self.claudeManagedEnvKeys {
                let currentVal = existingEnv[key] as? String
                let prevWritten = preserved.writtenValues[key]
                let nextWritten = writtenValues[key]
                if currentVal == prevWritten {
                    continue
                }
                if currentVal != nextWritten {
                    if let userVal = currentVal {
                        preserved.originalValues[key] = .present(userVal)
                        preserved.envObjectExistedBefore = true
                    } else if existingEnv[key] == nil {
                        preserved.originalValues[key] = .absent
                    }
                }
            }
            preserved.writtenValues = writtenValues
            return preserved
        }

        var originals: [String: EnvValueSnapshot] = [:]
        for key in Self.claudeManagedEnvKeys {
            if let val = existingEnv[key] as? String {
                originals[key] = .present(val)
            } else {
                originals[key] = .absent
            }
        }
        return ClaudeEnvSnapshot(
            envObjectExistedBefore: envObjectExisted,
            originalValues: originals,
            writtenValues: writtenValues
        )
    }

    private func writeClaudeSettings(descriptor: CodingAgentEndpointDescriptor) throws {
        let url = claudeSettingsURL()
        var (root, permissions) = try readJSONObjectOrEmpty(at: url)
        var envDict: [String: Any]
        if let rawEnv = root["env"] {
            guard let dict = rawEnv as? [String: Any] else {
                throw CodingAgentConfigError.invalidJSONSection("env")
            }
            envDict = dict
        } else {
            envDict = [:]
        }

        // Strict contract: ANTHROPIC_BASE_URL MUST NOT include `/v1`.
        envDict["ANTHROPIC_BASE_URL"] = descriptor.baseURLRoot
        envDict["ANTHROPIC_AUTH_TOKEN"] = CodingAgentEndpointDescriptor.localPlaceholderAPIKey
        envDict["ANTHROPIC_MODEL"] = descriptor.modelAlias
        root["env"] = envDict

        try writeJSONObjectAtomically(root, to: url, permissions: permissions)
    }

    private func cleanupClaude(snapshot: ClaudeEnvSnapshot?) throws -> ClaudeCleanupOutcome {
        let url = claudeSettingsURL()
        try rejectSymlink(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .restoredCleanly
        }
        guard let snapshot else {
            return .restoredCleanly
        }

        var (root, permissions) = try readJSONObjectOrEmpty(at: url)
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
                }
            } else if rawCurrent == nil, original == .absent {
                // Already removed and originally absent: clean no-op.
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

        try writeJSONObjectAtomically(root, to: url, permissions: permissions)
        return anyUserModified ? .preservedUserEdits : .restoredCleanly
    }

    // MARK: - Hardened File I/O Helpers

    private func rejectSymlink(at url: URL) throws {
        do {
            try AtomicFileStore.rejectIfSymlink(at: url)
        } catch {
            throw CodingAgentConfigError.symlinkRejected
        }
    }

    private func existingFilePermissionsOrDefault(at url: URL) -> mode_t {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return 0o600
        }
        let perms = st.st_mode & 0o777
        return (perms & 0o600) == 0o600 ? perms : 0o600
    }

    private func readJSONObjectOrEmpty(at url: URL) throws -> ([String: Any], mode_t) {
        try rejectSymlink(at: url)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return ([:], 0o600)
        }
        let perms = existingFilePermissionsOrDefault(at: url)
        let data: Data
        do {
            data = try AtomicFileStore.readData(at: url)
        } catch AtomicFileStoreError.symlinkRejected {
            throw CodingAgentConfigError.symlinkRejected
        } catch {
            throw CodingAgentConfigError.ioFailed
        }
        if data.isEmpty || String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ([:], perms)
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: data),
              let dict = parsed as? [String: Any]
        else {
            throw CodingAgentConfigError.invalidJSONRoot
        }
        return (dict, perms)
    }

    private func writeJSONObjectAtomically(_ object: [String: Any], to url: URL, permissions: mode_t) throws {
        let data: Data
        do {
            var encoded = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encoded.append(0x0A) // trailing newline
            data = encoded
        } catch {
            throw CodingAgentConfigError.ioFailed
        }
        do {
            try AtomicFileStore.writeAtomically(data, to: url, permissions: permissions)
        } catch AtomicFileStoreError.symlinkRejected {
            throw CodingAgentConfigError.symlinkRejected
        } catch {
            throw CodingAgentConfigError.ioFailed
        }
    }

    private func readUTF8OrEmpty(at url: URL) throws -> (String, mode_t) {
        try rejectSymlink(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ("", 0o600)
        }
        let perms = existingFilePermissionsOrDefault(at: url)
        let data: Data
        do {
            data = try AtomicFileStore.readData(at: url)
        } catch AtomicFileStoreError.symlinkRejected {
            throw CodingAgentConfigError.symlinkRejected
        } catch {
            throw CodingAgentConfigError.ioFailed
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CodingAgentConfigError.ioFailed
        }
        return (text, perms)
    }

    // MARK: - Ledger Persistence (`0o600` + `FIFOPersistenceQueue`)

    private func loadLedger() -> BindingLedger {
        let url = appSupportPaths.computeAgentBindingsFileURL
        guard (try? AtomicFileStore.rejectIfSymlink(at: url)) != nil,
              FileManager.default.fileExists(atPath: url.path),
              let loaded = try? AtomicFileStore.readJSON(BindingLedger.self, from: url)
        else {
            return BindingLedger()
        }
        return loaded
    }

    private func saveLedger(_ ledger: BindingLedger) async throws {
        let paths = appSupportPaths
        let targetURL = appSupportPaths.computeAgentBindingsFileURL
        let resultBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        persistenceQueue.enqueue {
            do {
                try paths.ensureBaseDirectories()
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
