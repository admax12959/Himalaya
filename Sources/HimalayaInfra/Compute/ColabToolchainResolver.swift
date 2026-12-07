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
/// `PySocks` (`<cli_python> -c "import socks"`), and optional `cloudflared`.
public struct ColabToolchainResolver: Sendable {
    public typealias ProcessRunner = @Sendable (URL, [String], [String: String]?, Duration?) async -> SubprocessOutput

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabToolchainResolver")

    private let processRunner: ProcessRunner
    private let probeTimeout: Duration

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

    /// Probes the local toolchain without executing any `colab` subcommands.
    public func resolve(
        customColabPath: String? = nil,
        customCloudflaredPath: String? = nil,
        searchPaths: [URL]? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> ColabToolchainSnapshot {
        let effectiveSearchPaths = searchPaths ?? Self.defaultSearchDirectories(environment: environment)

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
        if let cliPythonURL {
            async let pySocksProbe = probePySocks(cliPythonURL: cliPythonURL, environment: environment)
            async let certifiProbe = probeCertifiBundlePath(cliPythonURL: cliPythonURL, environment: environment)
            pySocksAvailable = await pySocksProbe
            certifiBundlePath = await certifiProbe
        } else {
            pySocksAvailable = false
            certifiBundlePath = nil
        }

        let cloudflaredURL = Self.resolveExecutable(
            named: "cloudflared",
            explicitPath: customCloudflaredPath,
            searchDirectories: effectiveSearchPaths
        )

        return ColabToolchainSnapshot(
            colabExecutableURL: colabURL,
            cliPythonURL: cliPythonURL,
            pySocksAvailable: pySocksAvailable,
            cloudflaredURL: cloudflaredURL,
            certifiBundlePath: certifiBundlePath
        )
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

    /// Validates a `certifi.where()` CA bundle path: absolute, control-char-free,
    /// traversal-free, non-symlink regular file, non-empty, and readable.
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
        do {
            try AtomicFileStore.rejectIfSymlink(at: url)
        } catch {
            return nil
        }
        var st = stat()
        guard lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              FileManager.default.isReadableFile(atPath: url.path)
        else {
            return nil
        }
        return url.path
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
        // Matches: '''exec' '/path/to/python' "$0" "$@" or '''exec' /path/to/python "$0" "$@"
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("'''exec' ") else { return nil }
        let rest = String(trimmed.dropFirst("'''exec' ".count)).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }
        if rest.hasPrefix("'") {
            let afterQuote = rest.dropFirst()
            if let endQuote = afterQuote.firstIndex(of: "'") {
                let path = String(afterQuote[..<endQuote])
                return path.isEmpty ? nil : URL(fileURLWithPath: path)
            }
        } else if let spaceIdx = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            let path = String(rest[..<spaceIdx])
            return path.isEmpty ? nil : URL(fileURLWithPath: path)
        }
        return nil
    }
}
