public import Foundation
public import HimalayaCore
import Darwin
import os

public struct ColabToolchainSnapshot: Sendable, Equatable {
    public let colabExecutableURL: URL?
    public let cliPythonURL: URL?
    public let pySocksAvailable: Bool
    public let cloudflaredURL: URL?
    public let certifiBundlePath: String?
    public let colabCLIVersion: String?
    /// `module:symbol` entries of `ColabToolchainPolicy.requiredPrivateSymbols` that the CLI's Python could not import.
    public let missingSymbols: [String]
    public let installSource: ColabToolchainInstallSource
    public let uvExecutableURL: URL?
    public let uvVersion: String?
    public let uvIsHomebrewManaged: Bool

    /// `cloudflaredURL` is retained only so existing call sites compile; the resolver never probes it (always `nil`).
    public init(
        colabExecutableURL: URL?, cliPythonURL: URL?, pySocksAvailable: Bool, cloudflaredURL: URL? = nil,
        certifiBundlePath: String? = nil, colabCLIVersion: String? = nil,
        missingSymbols: [String] = [], installSource: ColabToolchainInstallSource = .unknown,
        uvExecutableURL: URL? = nil, uvVersion: String? = nil, uvIsHomebrewManaged: Bool = false
    ) {
        self.colabExecutableURL = colabExecutableURL
        self.cliPythonURL = cliPythonURL
        self.pySocksAvailable = pySocksAvailable
        self.cloudflaredURL = cloudflaredURL
        self.certifiBundlePath = certifiBundlePath
        self.colabCLIVersion = colabCLIVersion
        self.missingSymbols = missingSymbols
        self.installSource = installSource
        self.uvExecutableURL = uvExecutableURL
        self.uvVersion = uvVersion
        self.uvIsHomebrewManaged = uvIsHomebrewManaged
    }

    public var isColabReady: Bool { colabExecutableURL != nil && cliPythonURL != nil }
}

public enum ColabToolchainValidationError: LocalizedError, Sendable, Equatable {
    case missingColabCLI
    case missingCLIPython(colabPath: String)
    case missingPySocksForSocks5Only(pythonPath: String)

    public var errorDescription: String? {
        switch self {
        case .missingColabCLI: return "google-colab-cli (`colab`) executable was not found"
        case .missingCLIPython(let p): return "Unable to resolve Python interpreter for colab CLI at \(URL(fileURLWithPath: p).lastPathComponent)"
        case .missingPySocksForSocks5Only(let p): return "PySocks (`import socks`) is missing in \(URL(fileURLWithPath: p).lastPathComponent); required for SOCKS5-only proxy routing"
        }
    }
}

public actor ColabToolchainResolver {
    public typealias ProcessRunner = @Sendable (URL, [String], [String: String]?, Duration?) async -> SubprocessOutput

    private struct CacheKey: Hashable, Sendable {
        let customColabPath: String?
        let explicitSearchPaths: [String]?
        let pathEnv: String
    }

    private struct FileStatIdentity: Equatable, Sendable {
        let path: String; let dev: Int32; let ino: UInt64; let size: Int64; let mtimeSec: Int; let mtimeNsec: Int
    }

    private struct CacheEntry: Sendable {
        let colabStat: FileStatIdentity?
        let cliPythonStat: FileStatIdentity?
        let uvStat: FileStatIdentity?
        let searchDirStats: [FileStatIdentity?]
        let snapshot: ColabToolchainSnapshot
        var verifiedAt: ContinuousClock.Instant
    }

    private struct CombinedProbePayload: Decodable, Sendable { let socks: Bool?; let certifi: String?; let version: String?; let missingSymbols: [String]? }
    private struct PythonProbe: Sendable { let pySocksAvailable: Bool; let certifiBundlePath: String?; let colabCLIVersion: String?; let missingSymbols: [String]; let timedOut: Bool }
    private struct UVProbe: Sendable { let url: URL?; let version: String?; let isHomebrewManaged: Bool }
    private struct ProbeResult: Sendable { let snapshot: ColabToolchainSnapshot; let entry: CacheEntry; let timedOut: Bool }

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabToolchainResolver")
    private static let statCheckTTL: Duration = .seconds(2)

    /// One Python invocation answers PySocks, certifi, CLI version and the private-symbol audit (no extra subprocess).
    private static let combinedPythonProbeScript: String = {
        let specs = (try? JSONEncoder().encode(ColabToolchainPolicy.requiredPrivateSymbols)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return """
        import json, importlib
        s, c, v, ms = False, None, None, []
        try:
            import socks; s = True
        except Exception: pass
        try:
            import certifi; p = certifi.where()
            if isinstance(p, str): c = p
        except Exception: pass
        try:
            import importlib.metadata as m; raw = m.version("google-colab-cli")
            if isinstance(raw, str) and raw.strip(): v = raw.strip()
        except Exception: pass
        for spec in \(specs):
            mod, _, attr = spec.partition(":")
            try:
                o = importlib.import_module(mod)
                for part in attr.split("."): o = getattr(o, part)
            except BaseException: ms.append(spec)
        print(json.dumps({"socks": s, "certifi": c, "version": v, "missingSymbols": ms}))
        """
    }()

    private let processRunner: ProcessRunner
    private let probeTimeout: Duration
    private var cache: [CacheKey: CacheEntry] = [:]
    private var inFlightProbes: [CacheKey: Task<ProbeResult, Never>] = [:]
    private var cacheEpoch: UInt64 = 0

    public init(
        processRunner: @escaping ProcessRunner = { exe, args, env, timeout in
            await AsyncProcessRunner.run(executable: exe, arguments: args, environment: env, timeout: timeout)
        },
        probeTimeout: Duration = .seconds(5)
    ) {
        self.processRunner = processRunner
        self.probeTimeout = probeTimeout
    }

    public func invalidateCache() {
        cacheEpoch &+= 1
        cache.removeAll()
        inFlightProbes.removeAll()
    }

    public func resolve(
        customColabPath: String? = nil,
        customCloudflaredPath _: String? = nil,
        searchPaths: [URL]? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> ColabToolchainSnapshot {
        let dirs = searchPaths ?? Self.defaultSearchDirectories(environment: environment)
        let key = CacheKey(
            customColabPath: Self.normalizedExplicitPath(customColabPath),
            explicitSearchPaths: searchPaths?.map { $0.standardizedFileURL.path },
            pathEnv: environment["PATH"] ?? ""
        )
        if var cached = cache[key] {
            let now = ContinuousClock.now
            if now - cached.verifiedAt < Self.statCheckTTL { return cached.snapshot }
            if Self.isCacheEntryValid(cached, searchDirectories: dirs) {
                cached.verifiedAt = now; cache[key] = cached; return cached.snapshot
            }
        }
        let startEpoch = cacheEpoch
        if let existing = inFlightProbes[key] { return (await existing.value).snapshot }

        let runner = processRunner, timeout = probeTimeout
        let explicitCustom = Self.normalizedExplicitPath(customColabPath) != nil
        let task = Task<ProbeResult, Never> {
            let colabURL = Self.resolveExecutable(named: "colab", explicitPath: customColabPath, searchDirectories: dirs)
            let cliPythonURL = colabURL.flatMap { Self.resolveCLIPython(for: $0, searchDirectories: dirs) }
            async let uvProbeTask = Self.probeUV(searchDirectories: dirs, environment: environment, processRunner: runner, probeTimeout: timeout)
            let probe = if let cliPythonURL {
                await Self.runCombinedPythonProbe(cliPythonURL: cliPythonURL, environment: environment, processRunner: runner, probeTimeout: timeout)
            } else {
                PythonProbe(pySocksAvailable: false, certifiBundlePath: nil, colabCLIVersion: nil, missingSymbols: [], timedOut: false)
            }
            let uv = await uvProbeTask
            let snapshot = ColabToolchainSnapshot(
                colabExecutableURL: colabURL, cliPythonURL: cliPythonURL, pySocksAvailable: probe.pySocksAvailable,
                certifiBundlePath: probe.certifiBundlePath, colabCLIVersion: probe.colabCLIVersion,
                missingSymbols: probe.missingSymbols,
                installSource: Self.detectInstallSource(colabExecutableURL: colabURL, cliPythonURL: cliPythonURL, hasExplicitCustomPath: explicitCustom),
                uvExecutableURL: uv.url, uvVersion: uv.version, uvIsHomebrewManaged: uv.isHomebrewManaged
            )
            let entry = CacheEntry(
                colabStat: colabURL.flatMap { Self.statIdentity(at: $0) },
                cliPythonStat: cliPythonURL.flatMap { Self.statIdentity(at: $0) },
                uvStat: uv.url.flatMap { Self.statIdentity(at: $0) },
                searchDirStats: dirs.map { Self.statIdentity(at: $0) },
                snapshot: snapshot, verifiedAt: ContinuousClock.now
            )
            return ProbeResult(snapshot: snapshot, entry: entry, timedOut: probe.timedOut)
        }
        inFlightProbes[key] = task
        let result = await task.value
        if cacheEpoch == startEpoch {
            inFlightProbes.removeValue(forKey: key)
            if !result.timedOut { cache[key] = result.entry }
        }
        return result.snapshot
    }

    public static func validate(snapshot: ColabToolchainSnapshot, for proxyConfig: ProxyConfig) throws {
        guard let colabURL = snapshot.colabExecutableURL else { throw ColabToolchainValidationError.missingColabCLI }
        guard let cliPythonURL = snapshot.cliPythonURL else { throw ColabToolchainValidationError.missingCLIPython(colabPath: colabURL.path) }
        if proxyConfig.usesExternalProxy && !proxyConfig.supportsHTTPProxy && !snapshot.pySocksAvailable {
            throw ColabToolchainValidationError.missingPySocksForSocks5Only(pythonPath: cliPythonURL.path)
        }
    }

    public static func resolveCLIPython(for colabExecutableURL: URL, searchDirectories: [URL]) -> URL? {
        let resolved = colabExecutableURL.resolvingSymlinksInPath().standardizedFileURL
        guard let header = readScriptHeader(at: resolved) else { return nil }
        let lines = header.components(separatedBy: .newlines)
        guard let first = lines.first, first.hasPrefix("#!") else { return nil }
        let body = String(first.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        if body == "/bin/sh" || body.hasPrefix("/bin/sh ") {
            return lines.dropFirst().prefix(4).compactMap { parseExecWrapperPython(line: $0) }.first(where: isExecutableFile)?.standardizedFileURL
        }
        let tokens = body.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let firstTok = tokens.first, !firstTok.isEmpty else { return nil }
        if firstTok == "/usr/bin/env" || firstTok.hasSuffix("/env") {
            guard let name = tokens.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return nil }
            if name.hasPrefix("/") {
                let u = URL(fileURLWithPath: name).standardizedFileURL
                return isExecutableFile(u) ? u : nil
            }
            return resolveExecutable(named: name, explicitPath: nil, searchDirectories: searchDirectories)
        }
        return [body, firstTok].map { URL(fileURLWithPath: $0).standardizedFileURL }.first(where: isExecutableFile)
    }

    private static func runCombinedPythonProbe(
        cliPythonURL: URL, environment: [String: String], processRunner: ProcessRunner, probeTimeout: Duration
    ) async -> PythonProbe {
        let out = await processRunner(cliPythonURL, ["-c", combinedPythonProbeScript], environment, probeTimeout)
        if out.timedOut {
            logger.warning("Combined Python toolchain probe timed out for \(cliPythonURL.lastPathComponent, privacy: .public)")
            return PythonProbe(pySocksAvailable: false, certifiBundlePath: nil, colabCLIVersion: nil, missingSymbols: [], timedOut: true)
        }
        guard out.exitCode == 0,
              let line = out.stdout.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).last(where: { $0.hasPrefix("{") && $0.hasSuffix("}") }),
              let data = line.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(CombinedProbePayload.self, from: data)
        else {
            // Fail-closed: an interpreter that cannot answer the probe has not proven the bridge symbols exist.
            return PythonProbe(pySocksAvailable: false, certifiBundlePath: nil, colabCLIVersion: nil, missingSymbols: ColabToolchainPolicy.requiredPrivateSymbols, timedOut: false)
        }
        let ver = decoded.version?.trimmingCharacters(in: .whitespacesAndNewlines)
        return PythonProbe(
            pySocksAvailable: decoded.socks ?? false, certifiBundlePath: decoded.certifi.flatMap { validateCertifiBundlePath($0) },
            colabCLIVersion: (ver?.isEmpty == false ? ver : nil), missingSymbols: decoded.missingSymbols ?? [], timedOut: false
        )
    }

    private static func probeUV(searchDirectories: [URL], environment: [String: String], processRunner: ProcessRunner, probeTimeout: Duration) async -> UVProbe {
        guard let uvURL = resolveExecutable(named: "uv", explicitPath: nil, searchDirectories: searchDirectories) else {
            return UVProbe(url: nil, version: nil, isHomebrewManaged: false)
        }
        let out = await processRunner(uvURL, ["--version"], environment, probeTimeout)
        let version: String? = out.timedOut || out.exitCode != 0 ? nil : parseUVVersion(out.stdout)
        return UVProbe(url: uvURL, version: version, isHomebrewManaged: isHomebrewManagedPath(uvURL))
    }

    /// `uv 0.5.11 (abc 2024-12-18)` → `0.5.11`.
    static func parseUVVersion(_ stdout: String) -> String? {
        let tokens = stdout.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, tokens[0] == "uv", ColabToolchainVersion(String(tokens[1])) != nil else { return nil }
        return String(tokens[1])
    }

    public static func isHomebrewManagedPath(_ url: URL) -> Bool {
        [url.standardizedFileURL.path, url.resolvingSymlinksInPath().path].contains {
            $0.hasPrefix("/opt/homebrew/") || $0.hasPrefix("/usr/local/Cellar/") || $0.contains("/Cellar/") || $0.hasPrefix("/home/linuxbrew/")
        }
    }

    /// Classifies who manages the CLI from its resolved location. An explicit user-chosen path always wins (`.customPath`).
    static func detectInstallSource(colabExecutableURL: URL?, cliPythonURL: URL?, hasExplicitCustomPath: Bool) -> ColabToolchainInstallSource {
        guard let colabExecutableURL else { return .unknown }
        if hasExplicitCustomPath { return .customPath }
        let candidates = [colabExecutableURL.resolvingSymlinksInPath().standardizedFileURL, cliPythonURL?.standardizedFileURL].compactMap { $0 }
        func contains(_ parent: String, _ child: String) -> Bool {
            candidates.contains { url in
                let parts = url.pathComponents
                return zip(parts, parts.dropFirst()).contains { $0 == parent && $1 == child }
            }
        }
        if contains("uv", "tools") { return .uvManaged }
        if contains("pipx", "venvs") { return .pipx }
        return .externalManaged
    }

    private static func normalizedExplicitPath(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return URL(fileURLWithPath: (t as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    private static func statIdentity(at url: URL) -> FileStatIdentity? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileStatIdentity(path: url.path, dev: st.st_dev, ino: st.st_ino, size: st.st_size, mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec)
    }

    private static func isCacheEntryValid(_ e: CacheEntry, searchDirectories: [URL]) -> Bool {
        guard e.searchDirStats.count == searchDirectories.count else { return false }
        for (dir, exp) in zip(searchDirectories, e.searchDirStats) where statIdentity(at: dir) != exp { return false }
        for (url, exp) in [(e.snapshot.colabExecutableURL, e.colabStat), (e.snapshot.cliPythonURL, e.cliPythonStat), (e.snapshot.uvExecutableURL, e.uvStat)] {
            if let url { guard statIdentity(at: url) == exp else { return false } }
            else if exp != nil { return false }
        }
        return true
    }

    public static func validateCertifiBundlePath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }), !trimmed.split(separator: "/").contains("..") else { return nil }
        let url = URL(fileURLWithPath: trimmed, isDirectory: false).standardizedFileURL
        let uid = getuid()
        guard hasTrustedAncestorSymlinksOnly(for: url, currentUID: uid) else { return nil }
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0,
              (st.st_uid == 0 || st.st_uid == uid), (st.st_mode & S_IWOTH) == 0, FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url.path
    }

    private static func hasTrustedAncestorSymlinksOnly(for fileURL: URL, currentUID: uid_t) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        var cur = fileURL.deletingLastPathComponent().standardizedFileURL
        while true {
            var st = stat()
            if lstat(cur.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK, !(st.st_uid == 0 || st.st_uid == currentUID) { return false }
            if cur.path == "/" || cur.path == home || cur.path.isEmpty { break }
            let parent = cur.deletingLastPathComponent().standardizedFileURL
            if parent.path == cur.path { break }
            cur = parent
        }
        return true
    }

    /// User-level tool dirs (where `uv tool install` / the uv installer place binaries) come first so a freshly installed
    /// Himalaya-managed CLI always wins over an older one found later in `PATH`; `environment["HOME"]` overrides the account home.
    public static func defaultSearchDirectories(environment: [String: String]) -> [URL] {
        var dirs: [URL] = [], seen = Set<String>()
        func add(_ u: URL) { let s = u.standardizedFileURL; if seen.insert(s.path).inserted { dirs.append(s) } }
        let envHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = (envHome?.hasPrefix("/") == true) ? URL(fileURLWithPath: envHome ?? "", isDirectory: true) : FileManager.default.homeDirectoryForCurrentUser
        add(home.appendingPathComponent(".local/bin", isDirectory: true))
        add(home.appendingPathComponent(".cargo/bin", isDirectory: true))
        for c in (environment["PATH"] ?? "").split(separator: ":") {
            let r = String(c).trimmingCharacters(in: .whitespacesAndNewlines)
            if !r.isEmpty { add(URL(fileURLWithPath: r, isDirectory: true)) }
        }
        for u in [URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true), URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
                  URL(fileURLWithPath: "/usr/bin", isDirectory: true)] { add(u) }
        return dirs
    }

    private static func resolveExecutable(named name: String, explicitPath: String?, searchDirectories: [URL]) -> URL? {
        if let raw = explicitPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let u = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL
            return isExecutableFile(u) ? u : nil
        }
        return searchDirectories.map { $0.appendingPathComponent(name, isDirectory: false).standardizedFileURL }.first(where: isExecutableFile)
    }

    private static func isExecutableFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue && FileManager.default.isExecutableFile(atPath: url.path)
    }

    private static func readScriptHeader(at url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let data = try? h.read(upToCount: 4096), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func parseExecWrapperPython(line: String) -> URL? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("'''exec'") else { return nil }
        let after = trimmed.dropFirst("'''exec'".count)
        guard let fc = after.first, fc == " " || fc == "\t" else { return nil }
        let rest = String(after).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }
        if rest.hasPrefix("'"), let end = rest.dropFirst().firstIndex(of: "'") {
            let p = String(rest.dropFirst()[..<end]); return p.isEmpty ? nil : URL(fileURLWithPath: p)
        }
        if rest.hasPrefix("\"") {
            var p = "", esc = false
            for ch in rest.dropFirst() {
                if esc { p.append(ch); esc = false }
                else if ch == "\\" { esc = true }
                else if ch == "\"" { return p.isEmpty ? nil : URL(fileURLWithPath: p) }
                else { p.append(ch) }
            }
            return nil
        }
        let p = rest.firstIndex(where: { $0 == " " || $0 == "\t" }).map { String(rest[..<$0]) } ?? rest
        return p.isEmpty ? nil : URL(fileURLWithPath: p)
    }
}
