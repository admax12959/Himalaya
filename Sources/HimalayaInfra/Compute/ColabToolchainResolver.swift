public import Foundation
public import HimalayaCore
import Darwin
import os

/// Snapshot of local Colab CLI toolchain availability (strictly read-only, zero billing subcommands).
public struct ColabToolchainSnapshot: Sendable, Equatable {
    public let colabExecutableURL: URL?
    public let cliPythonURL: URL?
    public let pySocksAvailable: Bool
    public let cloudflaredURL: URL?
    public let certifiBundlePath: String?

    public init(
        colabExecutableURL: URL?,
        cliPythonURL: URL?,
        pySocksAvailable: Bool,
        cloudflaredURL: URL?,
        certifiBundlePath: String? = nil
    ) {
        self.colabExecutableURL = colabExecutableURL
        self.cliPythonURL = cliPythonURL
        self.pySocksAvailable = pySocksAvailable
        self.cloudflaredURL = cloudflaredURL
        self.certifiBundlePath = certifiBundlePath
    }

    public var isColabReady: Bool {
        colabExecutableURL != nil && cliPythonURL != nil
    }
}

/// Fail-closed validation failure when matching a resolved toolchain against an active `ProxyConfig`.
public enum ColabToolchainValidationError: LocalizedError, Sendable, Equatable {
    case missingColabCLI
    case missingCLIPython(colabPath: String)
    case missingPySocksForSocks5Only(pythonPath: String)

    public var errorDescription: String? {
        switch self {
        case .missingColabCLI:
            return "google-colab-cli (`colab`) executable was not found"
        case .missingCLIPython(let colabPath):
            return "Unable to resolve Python interpreter for colab CLI at \(URL(fileURLWithPath: colabPath).lastPathComponent)"
        case .missingPySocksForSocks5Only(let pythonPath):
            return "PySocks (`import socks`) is missing in \(URL(fileURLWithPath: pythonPath).lastPathComponent); required for SOCKS5-only proxy routing"
        }
    }
}

/// Strictly non-billing toolchain resolver for `colab`, its owning Python interpreter,
/// `PySocks` + `certifi` (merged single Python JSON probe), and optional `cloudflared`.
/// Caches resolved snapshots in-memory keyed by `(customPaths, PATH, binary stats)` with
/// explicit `invalidateCache()` support for manual refreshes and testing.
public actor ColabToolchainResolver {
    public typealias ProcessRunner = @Sendable (URL, [String], [String: String]?, Duration?) async -> SubprocessOutput

    private struct CacheKey: Hashable, Sendable {
        let customColabPath: String?
        let customCloudflaredPath: String?
        let explicitSearchPaths: [String]?
        let pathEnv: String
    }

    private struct FileStatIdentity: Equatable, Sendable {
        let path: String
        let dev: Int32
        let ino: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct CacheEntry: Sendable {
        let colabStat: FileStatIdentity?
        let cliPythonStat: FileStatIdentity?
        let cloudflaredStat: FileStatIdentity?
        let searchDirStats: [FileStatIdentity?]
        let snapshot: ColabToolchainSnapshot
    }

    private struct CombinedProbePayload: Decodable, Sendable {
        let socks: Bool?
        let certifi: String?
    }

    private struct ProbeResult: Sendable {
        let snapshot: ColabToolchainSnapshot
        let entry: CacheEntry
        let timedOut: Bool
    }

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabToolchainResolver")

    private static let combinedPythonProbeScript = """
    import json
    socks_ok = False
    certifi_path = None
    try:
        import socks
        socks_ok = True
    except Exception:
        pass
    try:
        import certifi
        p = certifi.where()
        if isinstance(p, str):
            certifi_path = p
    except Exception:
        pass
    print(json.dumps({"socks": socks_ok, "certifi": certifi_path}))
    """

    private let processRunner: ProcessRunner
    private let probeTimeout: Duration
    private var cache: [CacheKey: CacheEntry] = [:]
    private var inFlightProbes: [CacheKey: Task<ProbeResult, Never>] = [:]
    private var cacheEpoch: UInt64 = 0

    public init(
        processRunner: @escaping ProcessRunner = { executable, arguments, environment, timeout in
            await AsyncProcessRunner.run(
                executable: executable,
                arguments: arguments,
                environment: environment,
                timeout: timeout
            )
        },
        probeTimeout: Duration = .seconds(5)
    ) {
        self.processRunner = processRunner
        self.probeTimeout = probeTimeout
    }

    /// Invalidates all cached toolchain snapshots and detaches any in-flight probes so
    /// subsequent `resolve(...)` calls re-probe from disk and Python cleanly.
    public func invalidateCache() {
        cacheEpoch &+= 1
        cache.removeAll()
        inFlightProbes.removeAll()
    }

    /// Probes the local toolchain without executing any `colab` subcommands.
    public func resolve(
        customColabPath: String? = nil,
        customCloudflaredPath: String? = nil,
        searchPaths: [URL]? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> ColabToolchainSnapshot {
        let effectiveSearchPaths = searchPaths ?? Self.defaultSearchDirectories(environment: environment)
        let key = CacheKey(
            customColabPath: Self.normalizedExplicitPath(customColabPath),
            customCloudflaredPath: Self.normalizedExplicitPath(customCloudflaredPath),
            explicitSearchPaths: searchPaths?.map { $0.standardizedFileURL.path },
            pathEnv: environment["PATH"] ?? ""
        )

        if let cached = cache[key],
           Self.isCacheEntryValid(cached, searchDirectories: effectiveSearchPaths)
        {
            return cached.snapshot
        }

        let startEpoch = cacheEpoch
        if let existingTask = inFlightProbes[key] {
            let result = await existingTask.value
            return result.snapshot
        }

        let runner = processRunner
        let timeout = probeTimeout
        let task = Task<ProbeResult, Never> {
            let colabURL = Self.resolveExecutable(
                named: "colab",
                explicitPath: customColabPath,
                searchDirectories: effectiveSearchPaths
            )

            let cliPythonURL: URL? = if let colabURL {
                Self.resolveCLIPython(for: colabURL, searchDirectories: effectiveSearchPaths)
            } else {
                nil
            }

            let pySocksAvailable: Bool
            let certifiBundlePath: String?
            let timedOut: Bool
            if let cliPythonURL {
                let probe = await Self.runCombinedPythonProbe(
                    cliPythonURL: cliPythonURL,
                    environment: environment,
                    processRunner: runner,
                    probeTimeout: timeout
                )
                pySocksAvailable = probe.pySocksAvailable
                certifiBundlePath = probe.certifiBundlePath
                timedOut = probe.timedOut
            } else {
                pySocksAvailable = false
                certifiBundlePath = nil
                timedOut = false
            }

            let cloudflaredURL = Self.resolveExecutable(
                named: "cloudflared",
                explicitPath: customCloudflaredPath,
                searchDirectories: effectiveSearchPaths
            )

            let snapshot = ColabToolchainSnapshot(
                colabExecutableURL: colabURL,
                cliPythonURL: cliPythonURL,
                pySocksAvailable: pySocksAvailable,
                cloudflaredURL: cloudflaredURL,
                certifiBundlePath: certifiBundlePath
            )
            let entry = CacheEntry(
                colabStat: colabURL.flatMap { Self.statIdentity(at: $0) },
                cliPythonStat: cliPythonURL.flatMap { Self.statIdentity(at: $0) },
                cloudflaredStat: cloudflaredURL.flatMap { Self.statIdentity(at: $0) },
                searchDirStats: effectiveSearchPaths.map { Self.statIdentity(at: $0) },
                snapshot: snapshot
            )
            return ProbeResult(snapshot: snapshot, entry: entry, timedOut: timedOut)
        }

        inFlightProbes[key] = task
        let result = await task.value
        if cacheEpoch == startEpoch {
            inFlightProbes.removeValue(forKey: key)
            if !result.timedOut {
                cache[key] = result.entry
            }
        }
        return result.snapshot
    }

    /// Fail-closed validation pairing `snapshot` with the active `ProxyConfig`.
    /// When routing via `.externalProxy` + `.socks5Only` (`!proxyConfig.supportsHTTPProxy`),
    /// missing `PySocks` is strictly rejected.
    public static func validate(
        snapshot: ColabToolchainSnapshot,
        for proxyConfig: ProxyConfig
    ) throws {
        guard let colabURL = snapshot.colabExecutableURL else {
            throw ColabToolchainValidationError.missingColabCLI
        }
        guard let cliPythonURL = snapshot.cliPythonURL else {
            throw ColabToolchainValidationError.missingCLIPython(colabPath: colabURL.path)
        }
        if proxyConfig.usesExternalProxy && !proxyConfig.supportsHTTPProxy && !snapshot.pySocksAvailable {
            throw ColabToolchainValidationError.missingPySocksForSocks5Only(pythonPath: cliPythonURL.path)
        }
    }

    /// Parses the shebang (or pip/uv `'''exec'` wrapper) of a `colab` script to locate its owning Python binary.
    public static func resolveCLIPython(
        for colabExecutableURL: URL,
        searchDirectories: [URL]
    ) -> URL? {
        let resolvedBinary = colabExecutableURL.resolvingSymlinksInPath().standardizedFileURL
        guard let headerText = readScriptHeader(at: resolvedBinary) else {
            return nil
        }

        let lines = headerText.components(separatedBy: .newlines)
        guard let firstLine = lines.first, firstLine.hasPrefix("#!") else {
            return nil
        }

        let shebangBody = String(firstLine.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shebangBody.isEmpty else { return nil }

        // Handle pip/uv sh-wrapper form: `#!/bin/sh` followed by `'''exec' /path/to/python "$0" "$@"`
        if shebangBody == "/bin/sh" || shebangBody.hasPrefix("/bin/sh ") {
            for line in lines.dropFirst().prefix(4) {
                if let wrappedPython = parseExecWrapperPython(line: line) {
                    if isExecutableFile(wrappedPython) {
                        return wrappedPython.standardizedFileURL
                    }
                }
            }
            return nil
        }

        let tokens = shebangBody.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let firstToken = tokens.first, !firstToken.isEmpty else { return nil }

        if firstToken == "/usr/bin/env" || firstToken.hasSuffix("/env") {
            let candidates = tokens.dropFirst().filter { !$0.hasPrefix("-") }
            guard let interpreterName = candidates.first else { return nil }
            if interpreterName.hasPrefix("/") {
                let directURL = URL(fileURLWithPath: interpreterName).standardizedFileURL
                return isExecutableFile(directURL) ? directURL : nil
            }
            return resolveExecutable(
                named: interpreterName,
                explicitPath: nil,
                searchDirectories: searchDirectories
            )
        }

        // Direct path shebang (including paths with spaces if the full shebangBody is executable)
        let fullPathURL = URL(fileURLWithPath: shebangBody).standardizedFileURL
        if isExecutableFile(fullPathURL) {
            return fullPathURL
        }
        let tokenURL = URL(fileURLWithPath: firstToken).standardizedFileURL
        if isExecutableFile(tokenURL) {
            return tokenURL
        }
        return nil
    }

    /// Probes `<cli_python> -c "import socks"` without running any `colab` subcommands.
    public func probePySocks(
        cliPythonURL: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Bool {
        let output = await processRunner(
            cliPythonURL,
            ["-c", "import socks"],
            environment,
            probeTimeout
        )
        if output.timedOut {
            Self.logger.warning("PySocks probe timed out for \(cliPythonURL.lastPathComponent, privacy: .public)")
            return false
        }
        return output.exitCode == 0
    }

    /// Probes `<cli_python> -c "import certifi; print(certifi.where())"` (strictly read-only)
    /// and validates that the returned CA bundle is a readable regular file free of symlink escape.
    public func probeCertifiBundlePath(
        cliPythonURL: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> String? {
        let output = await processRunner(
            cliPythonURL,
            ["-c", "import certifi; print(certifi.where())"],
            environment,
            probeTimeout
        )
        if output.timedOut {
            Self.logger.warning("certifi probe timed out for \(cliPythonURL.lastPathComponent, privacy: .public)")
            return nil
        }
        guard output.exitCode == 0 else {
            return nil
        }
        let candidateLine = output.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { $0.hasPrefix("/") })
        guard let rawPath = candidateLine else {
            return nil
        }
        return Self.validateCertifiBundlePath(rawPath)
    }

    private static func runCombinedPythonProbe(
        cliPythonURL: URL,
        environment: [String: String],
        processRunner: ProcessRunner,
        probeTimeout: Duration
    ) async -> (pySocksAvailable: Bool, certifiBundlePath: String?, timedOut: Bool) {
        let output = await processRunner(
            cliPythonURL,
            ["-c", combinedPythonProbeScript],
            environment,
            probeTimeout
        )
        if output.timedOut {
            logger.warning("Combined Python toolchain probe timed out for \(cliPythonURL.lastPathComponent, privacy: .public)")
            return (false, nil, true)
        }
        guard output.exitCode == 0 else {
            return (false, nil, false)
        }
        let lines = output.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let jsonLine = lines.last(where: { $0.hasPrefix("{") && $0.hasSuffix("}") }),
              let data = jsonLine.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(CombinedProbePayload.self, from: data)
        else {
            return (false, nil, false)
        }
        let socksOK = decoded.socks ?? false
        let certifiPath = decoded.certifi.flatMap { validateCertifiBundlePath($0) }
        return (socksOK, certifiPath, false)
    }

    private static func normalizedExplicitPath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    private static func statIdentity(at url: URL) -> FileStatIdentity? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileStatIdentity(
            path: url.path,
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    private static func isCacheEntryValid(_ entry: CacheEntry, searchDirectories: [URL]) -> Bool {
        guard entry.searchDirStats.count == searchDirectories.count else {
            return false
        }
        for (dirURL, expectedStat) in zip(searchDirectories, entry.searchDirStats) {
            if statIdentity(at: dirURL) != expectedStat {
                return false
            }
        }
        if let colabURL = entry.snapshot.colabExecutableURL {
            guard statIdentity(at: colabURL) == entry.colabStat else { return false }
        } else if entry.colabStat != nil {
            return false
        }
        if let pyURL = entry.snapshot.cliPythonURL {
            guard statIdentity(at: pyURL) == entry.cliPythonStat else { return false }
        } else if entry.cliPythonStat != nil {
            return false
        }
        if let cfURL = entry.snapshot.cloudflaredURL {
            guard statIdentity(at: cfURL) == entry.cloudflaredStat else { return false }
        } else if entry.cloudflaredStat != nil {
            return false
        }
        return true
    }

    /// Validates a `certifi.where()` CA bundle path: absolute, control-char-free,
    /// traversal-free, non-symlink leaf regular file (allowing legitimate root/self-owned
    /// ancestor symlinks such as Homebrew, macOS Frameworks, or pyenv), non-empty, and readable.
    public static func validateCertifiBundlePath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            return nil
        }
        if trimmed.split(separator: "/").contains("..") {
            return nil
        }
        let url = URL(fileURLWithPath: trimmed, isDirectory: false).standardizedFileURL
        let currentUID = getuid()
        guard hasTrustedAncestorSymlinksOnly(for: url, currentUID: currentUID) else {
            return nil
        }
        var st = stat()
        guard lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              (st.st_uid == 0 || st.st_uid == currentUID),
              (st.st_mode & S_IWOTH) == 0,
              FileManager.default.isReadableFile(atPath: url.path)
        else {
            return nil
        }
        return url.path
    }

    private static func hasTrustedAncestorSymlinksOnly(for fileURL: URL, currentUID: uid_t) -> Bool {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        var current = fileURL.deletingLastPathComponent().standardizedFileURL
        while true {
            let path = current.path
            var st = stat()
            if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                // Allow root-owned system/Homebrew/Framework symlinks and current-user symlinks (e.g. pyenv/venv),
                // rejecting symlinks planted by foreign non-root UIDs.
                guard st.st_uid == 0 || st.st_uid == currentUID else {
                    return false
                }
            }
            if path == "/" || path == homePath || path.isEmpty {
                break
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == path {
                break
            }
            current = parent
        }
        return true
    }

    /// Default executable search directories derived from `PATH`, current user home, and Homebrew.
    public static func defaultSearchDirectories(environment: [String: String]) -> [URL] {
        var dirs: [URL] = []
        var seen = Set<String>()

        func appendDir(_ url: URL) {
            let standardized = url.standardizedFileURL
            if seen.insert(standardized.path).inserted {
                dirs.append(standardized)
            }
        }

        if let pathEnv = environment["PATH"], !pathEnv.isEmpty {
            for component in pathEnv.split(separator: ":") {
                let raw = String(component).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    appendDir(URL(fileURLWithPath: raw, isDirectory: true))
                }
            }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser
        appendDir(home.appendingPathComponent(".local/bin", isDirectory: true))
        appendDir(home.appendingPathComponent(".cargo/bin", isDirectory: true))
        appendDir(URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true))
        appendDir(URL(fileURLWithPath: "/usr/local/bin", isDirectory: true))
        appendDir(URL(fileURLWithPath: "/usr/bin", isDirectory: true))
        return dirs
    }

    private static func resolveExecutable(
        named name: String,
        explicitPath: String?,
        searchDirectories: [URL]
    ) -> URL? {
        if let rawExplicit = explicitPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawExplicit.isEmpty
        {
            let expanded = (rawExplicit as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            return isExecutableFile(url) ? url : nil
        }

        for dir in searchDirectories {
            let candidate = dir.appendingPathComponent(name, isDirectory: false).standardizedFileURL
            if isExecutableFile(candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func isExecutableFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              !isDir.boolValue
        else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    private static func readScriptHeader(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096), !data.isEmpty else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func parseExecWrapperPython(line: String) -> URL? {
        // Matches: '''exec' '/path/to/python' "$0" "$@", '''exec' "/path/to/python" "$0" "$@", or '''exec' /path/to/python "$0" "$@"
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("'''exec'") else { return nil }
        let afterExec = trimmed.dropFirst("'''exec'".count)
        guard let firstChar = afterExec.first, firstChar == " " || firstChar == "\t" else {
            return nil
        }
        let rest = String(afterExec).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }
        if rest.hasPrefix("'") {
            let afterQuote = rest.dropFirst()
            if let endQuote = afterQuote.firstIndex(of: "'") {
                let path = String(afterQuote[..<endQuote])
                return path.isEmpty ? nil : URL(fileURLWithPath: path)
            }
        } else if rest.hasPrefix("\"") {
            var path = ""
            var escaping = false
            for ch in rest.dropFirst() {
                if escaping {
                    path.append(ch)
                    escaping = false
                    continue
                }
                if ch == "\\" {
                    escaping = true
                    continue
                }
                if ch == "\"" {
                    return path.isEmpty ? nil : URL(fileURLWithPath: path)
                }
                path.append(ch)
            }
        } else if let spaceIdx = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            let path = String(rest[..<spaceIdx])
            return path.isEmpty ? nil : URL(fileURLWithPath: path)
        } else {
            return URL(fileURLWithPath: rest)
        }
        return nil
    }
}
