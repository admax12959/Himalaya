public import Foundation
public import HimalayaCore

// MARK: - Public value types

public enum ColabToolchainInstallerError: LocalizedError, Sendable, Equatable {
    case invalidProxyConfiguration(String)
    case invalidRunID(String)
    case invalidVersion(String)
    case unsafePath(String)
    case unsupportedUninstallSource(ColabToolchainInstallSource)
    case stepCountMismatch(operation: String, expected: Int, actual: Int)
    case terminalLaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProxyConfiguration(let detail): "Invalid proxy configuration for toolchain installer: \(detail)"
        case .invalidRunID(let id): "Invalid toolchain run identifier: \(id)"
        case .invalidVersion(let v): "Invalid google-colab-cli version: \(v)"
        case .unsafePath(let p): "Unsafe toolchain path: \(p)"
        case .unsupportedUninstallSource(let s): "Himalaya cannot uninstall a CLI managed by \(s.rawValue); remove it with its own installer"
        case .stepCountMismatch(let op, let expected, let actual): "Toolchain script for \(op) has \(actual) steps but the state machine expects \(expected)"
        case .terminalLaunchFailed(let detail): "Failed to open Terminal for the toolchain script: \(detail)"
        }
    }
}

/// Proxy variables injected into the terminal script. Built ONLY from the validated `ProxyConfig` host + port.
public struct InstallerProxyEnvPlan: Sendable, Equatable {
    public let environment: [String: String]
    /// Managed proxy keys that must stay unset for this run (everything not present in `environment`).
    public let unsetKeys: [String]

    public init(environment: [String: String], unsetKeys: [String]) {
        self.environment = environment
        self.unsetKeys = unsetKeys
    }
}

public struct ColabToolchainScriptPlan: Sendable, Equatable {
    public let runID: String
    public let operation: ColabToolchainOperationKind
    public let scriptContents: String
    public let windowTitle: String
    public let progressURL: URL
    public let provenanceURL: URL
    public let logURL: URL
    public let proxyEnvironment: InstallerProxyEnvPlan

    public var logPath: String { logURL.path }
}

// MARK: - Service

/// Builds, launches and observes the interactive terminal scripts that install / upgrade / repair / uninstall
/// `google-colab-cli` (zero bundled binaries). All inputs are validated; no shell string ever contains an unquoted
/// external value, the host environment and `customEnvironment` are never read, and the script deletes itself.
public enum ColabToolchainInstallerService {
    public typealias HeadProbe = @Sendable (URL, HTTPProxyRoute, TimeInterval) async -> Bool

    public static let progressFileName = "toolchain-progress.json"
    public static let provenanceFileName = "toolchain-install.json"
    public static let setupLogFileName = "colab-setup.log"

    public static let preflightEndpoints: [URL] = [
        URL(string: "https://astral.sh")!,
        URL(string: "https://github.com")!,
        URL(string: "https://pypi.org/simple/")!,
    ]
    public static let preflightTimeoutSeconds: TimeInterval = 6

    static let uvInstallerURL = "https://astral.sh/uv/install.sh"
    static let loopbackNoProxy = "localhost,127.0.0.1,::1"
    /// Third-party mirrors, used only after the user explicitly confirmed them.
    static let mirrorPyPIIndexURL = "https://pypi.tuna.tsinghua.edu.cn/simple"
    static let mirrorPythonInstallURL = "https://mirror.nju.edu.cn/github-release/astral-sh/python-build-standalone"
    static let mirrorUVInstallerGitHubBaseURL = "https://mirror.nju.edu.cn/github-release"

    public static func progressFileURL(paths: AppSupportPaths) -> URL { paths.computeDirectoryURL.appendingPathComponent(progressFileName, isDirectory: false) }
    public static func provenanceFileURL(paths: AppSupportPaths) -> URL { paths.computeDirectoryURL.appendingPathComponent(provenanceFileName, isDirectory: false) }
    public static func setupLogURL(paths: AppSupportPaths) -> URL { paths.computeDirectoryURL.appendingPathComponent(setupLogFileName, isDirectory: false) }

    // MARK: Proxy environment (credential isolation boundary)

    public static func buildInstallerProxyEnvironment(config: ProxyConfig) throws -> InstallerProxyEnvPlan {
        let managed = DirectOriginalEngine.managedProxyEnvironmentKeys
        guard config.usesExternalProxy else { return InstallerProxyEnvPlan(environment: [:], unsetKeys: managed) }

        let host = config.normalizedHost
        guard isSafeProxyHost(host) else { throw ColabToolchainInstallerError.invalidProxyConfiguration("host") }
        let socksPort = config.effectiveSocksPort
        guard isValidPort(socksPort) else { throw ColabToolchainInstallerError.invalidProxyConfiguration("port \(socksPort)") }

        let urlHost = host.contains(":") ? "[\(host)]" : host
        var env: [String: String] = [:]
        if config.supportsHTTPProxy {
            let httpPort = config.effectiveHttpPort, httpsPort = config.effectiveHttpsPort
            guard isValidPort(httpPort) else { throw ColabToolchainInstallerError.invalidProxyConfiguration("port \(httpPort)") }
            guard isValidPort(httpsPort) else { throw ColabToolchainInstallerError.invalidProxyConfiguration("port \(httpsPort)") }
            let httpURL = "http://\(urlHost):\(httpPort)", httpsURL = "http://\(urlHost):\(httpsPort)"
            env["HTTP_PROXY"] = httpURL; env["http_proxy"] = httpURL
            env["HTTPS_PROXY"] = httpsURL; env["https_proxy"] = httpsURL
            env["ALL_PROXY"] = httpsURL; env["all_proxy"] = httpsURL
        } else {
            let socksURL = "socks5h://\(urlHost):\(socksPort)"
            env["ALL_PROXY"] = socksURL; env["all_proxy"] = socksURL
        }
        env["NO_PROXY"] = loopbackNoProxy; env["no_proxy"] = loopbackNoProxy
        return InstallerProxyEnvPlan(environment: env, unsetKeys: managed.filter { env[$0] == nil })
    }

    /// Strict allow-list: DNS labels, IPv4, or IPv6 literals. Rejects `@`, whitespace, control characters, quotes, `%`, `/` ….
    static func isSafeProxyHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        return host.unicodeScalars.allSatisfy { s in
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "." || s == "-" || s == "_" || s == ":"
        }
    }

    static func isValidPort(_ port: Int) -> Bool { (1...65_535).contains(port) }

    // MARK: Network pre-flight (real HEAD, fail-closed)

    public static let defaultHeadProbe: HeadProbe = { url, route, timeout in
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout
        request.setValue("Himalaya-Toolchain-Preflight", forHTTPHeaderField: "User-Agent")
        do {
            // Any HTTP response (including 3xx/4xx) proves the route reaches the host.
            _ = try await ProxyAwareHTTPClient.probeHeadersOnly(request: request, route: route, requestTimeout: timeout)
            return true
        } catch { return false }
    }

    /// Never trusts `ProxyHealthProbe`'s empty-truth `.direct` and never probes an unconfirmed default port:
    /// `!hasExplicitConfig` is `.unconfigured`; every other verdict comes from real HEAD requests to
    /// astral.sh, github.com and pypi.org/simple (all three must answer within the bounded timeout).
    public static func preflightNetworkRoute(
        proxyConfig: ProxyConfig,
        hasExplicitConfig: Bool,
        mirrorConfirmed: Bool,
        headProbe: @escaping HeadProbe = defaultHeadProbe,
        timeoutSeconds: TimeInterval = preflightTimeoutSeconds
    ) async -> ColabToolchainPreflightRoute {
        guard hasExplicitConfig else { return .unconfigured }

        let route: HTTPProxyRoute
        let endpoint: String
        let isSocks5Only: Bool
        if proxyConfig.usesExternalProxy {
            isSocks5Only = !proxyConfig.supportsHTTPProxy
            let port = isSocks5Only ? proxyConfig.effectiveSocksPort : proxyConfig.effectiveHttpsPort
            endpoint = "\(proxyConfig.formattedHostForURL):\(port)"
            do { try proxyConfig.validate() } catch { return isSocks5Only ? .socks5Only(endpoint: endpoint, verified: false) : .proxyUnreachable(endpoint: endpoint) }
            guard isSafeProxyHost(proxyConfig.normalizedHost), isValidPort(port) else {
                return isSocks5Only ? .socks5Only(endpoint: endpoint, verified: false) : .proxyUnreachable(endpoint: endpoint)
            }
            route = .appProxy(proxyConfig, transport: isSocks5Only ? .socks5 : .httpConnect)
        } else {
            isSocks5Only = false
            endpoint = ""
            route = .direct
        }

        let allReachable = await probeAll(route: route, headProbe: headProbe, timeoutSeconds: timeoutSeconds)
        if Task.isCancelled { return .checking }
        if proxyConfig.usesExternalProxy {
            if isSocks5Only { return .socks5Only(endpoint: endpoint, verified: allReachable) }
            return allReachable ? .proxyReady(endpoint: endpoint) : .proxyUnreachable(endpoint: endpoint)
        }
        return allReachable ? .directReady : .directBlocked(mirrorConfirmed: mirrorConfirmed)
    }

    private static func probeAll(route: HTTPProxyRoute, headProbe: @escaping HeadProbe, timeoutSeconds: TimeInterval) async -> Bool {
        let endpoints = preflightEndpoints
        return await withTaskGroup(of: Bool?.self) { group in
            for url in endpoints { group.addTask { await headProbe(url, route, timeoutSeconds) } }
            // Bounded: a hung probe can never outlive the deadline.
            group.addTask { try? await Task.sleep(for: .seconds(timeoutSeconds + 0.5)); return nil }
            var passed = 0
            while let result = await group.next() {
                guard let ok = result else { break }
                if !ok { break }
                passed += 1
                if passed == endpoints.count { break }
            }
            group.cancelAll()
            return passed == endpoints.count && !Task.isCancelled
        }
    }

    // MARK: Observation (script → App)

    public static func readProgressSnapshot(paths: AppSupportPaths) -> ColabToolchainProgressSnapshot? {
        readBoundedJSON(ColabToolchainProgressSnapshot.self, at: progressFileURL(paths: paths))
    }

    public static func readInstallProvenance(paths: AppSupportPaths) -> ColabToolchainInstallProvenance? {
        readBoundedJSON(ColabToolchainInstallProvenance.self, at: provenanceFileURL(paths: paths))
    }

    private static func readBoundedJSON<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? AtomicFileStore.readData(at: url), data.count <= 64 * 1024 else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    // MARK: Script builder

    public static func buildTerminalScript(
        operation: ColabToolchainOperationKind,
        runID: String,
        proxyConfig: ProxyConfig,
        hasExplicitProxyConfig: Bool = true,
        useChinaMirror: Bool,
        installSource: ColabToolchainInstallSource,
        paths: AppSupportPaths
    ) throws -> ColabToolchainScriptPlan {
        guard isSafeRunID(runID) else { throw ColabToolchainInstallerError.invalidRunID(runID) }
        let computeDir = paths.computeDirectoryURL.standardizedFileURL.path
        guard isSafeAbsolutePath(computeDir) else { throw ColabToolchainInstallerError.unsafePath(computeDir) }

        let layout = try stepLayout(for: operation, installSource: installSource)
        guard layout.labels.count == operation.totalSteps else {
            throw ColabToolchainInstallerError.stepCountMismatch(operation: operation.tag, expected: operation.totalSteps, actual: layout.labels.count)
        }
        let version = try cliVersion(for: operation)
        // An unconfirmed (never explicitly saved) proxy is never injected, so the default 127.0.0.1:7897 cannot leak in.
        let proxyPlan = (operation.requiresNetwork && hasExplicitProxyConfig)
            ? try buildInstallerProxyEnvironment(config: proxyConfig)
            : InstallerProxyEnvPlan(environment: [:], unsetKeys: DirectOriginalEngine.managedProxyEnvironmentKeys)
        let mirror = useChinaMirror && operation.requiresNetwork
        let title = "Himalaya · \(layout.verb) Colab 工具"
        let q = AgyCLILauncher.shellQuote

        var lines: [String] = []
        lines.append(scriptPrologue(unsetKeys: DirectOriginalEngine.managedProxyEnvironmentKeys, title: title))
        for key in proxyPlan.environment.keys.sorted() { lines.append("export \(key)=\(q(proxyPlan.environment[key] ?? ""))") }
        if mirror { lines.append("export UV_PYTHON_INSTALL_MIRROR=\(q(mirrorPythonInstallURL))") }
        lines.append(#"""
        export UV_NO_MODIFY_PATH=1
        export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        umask 077
        """#)
        if mirror { lines.append("export UV_INSTALLER_GITHUB_BASE_URL=\(q(mirrorUVInstallerGitHubBaseURL))") }

        let states = Array(repeating: "pending", count: operation.totalSteps).joined(separator: " ")
        lines.append("""
        RUN_ID=\(q(runID))
        OP=\(q(operation.tag))
        TOTAL=\(operation.totalSteps)
        COMPUTE_DIR=\(q(computeDir))
        CLI_VERSION=\(q(version))
        MIN_UV=\(q(ColabToolchainPolicy.minimumUVVersion))
        INSTALL_METHOD=\(q(mirror ? "uv-tool-mirror" : "uv-tool"))
        PROXY_ON=\(proxyPlan.environment.isEmpty ? 0 : 1)
        UV_INSTALL_URL=\(q(uvInstallerURL))
        INDEX_ARGS=(\(mirror ? "--index-url \(q(mirrorPyPIIndexURL))" : ""))
        STATES=(\(states))
        """)
        lines.append(commonHelpers)
        lines.append(banner(title: title, hint: layout.hint))
        lines.append(layout.body)

        let plan = ColabToolchainScriptPlan(
            runID: runID, operation: operation, scriptContents: lines.joined(separator: "\n") + "\n", windowTitle: title,
            progressURL: progressFileURL(paths: paths), provenanceURL: provenanceFileURL(paths: paths), logURL: setupLogURL(paths: paths),
            proxyEnvironment: proxyPlan
        )
        return plan
    }

    /// Single-line command for "▸ 自己动手安装" (user pastes it into their own terminal). Never contains credentials:
    /// only the validated proxy host/port and public mirror URLs.
    public static func buildManualCopyCommand(
        operation: ColabToolchainOperationKind,
        proxyConfig: ProxyConfig,
        hasExplicitProxyConfig: Bool = true,
        useChinaMirror: Bool,
        installSource: ColabToolchainInstallSource = .uvManaged
    ) throws -> String {
        let q = AgyCLILauncher.shellQuote
        let pathExport = #"export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin""#
        switch operation {
        case .uninstall:
            switch installSource {
            case .uvManaged: return "\(pathExport); uv tool uninstall google-colab-cli"
            case .pipx: return "\(pathExport); pipx uninstall google-colab-cli"
            default: throw ColabToolchainInstallerError.unsupportedUninstallSource(installSource)
            }
        default:
            let version = try cliVersion(for: operation)
            var parts: [String] = []
            if hasExplicitProxyConfig {
                // Both cases: macOS libcurl only reads lowercase `http(s)_proxy`, uv/Python tooling reads uppercase.
                for (key, value) in try buildInstallerProxyEnvironment(config: proxyConfig).environment.sorted(by: { $0.key < $1.key }) {
                    parts.append("export \(key)=\(q(value))")
                }
            }
            if useChinaMirror { parts.append("export UV_PYTHON_INSTALL_MIRROR=\(q(mirrorPythonInstallURL))") }
            parts.append(pathExport)
            // Every network operation bootstraps uv when it is missing (mirrors the terminal script).
            let mirrorEnv = useChinaMirror ? "UV_INSTALLER_GITHUB_BASE_URL=\(q(mirrorUVInstallerGitHubBaseURL)) " : ""
            parts.append("command -v uv >/dev/null 2>&1 || curl -LsSf \(uvInstallerURL) | \(mirrorEnv)UV_NO_MODIFY_PATH=1 sh")
            let reinstall = operation == .repair ? " --reinstall" : ""
            let index = useChinaMirror ? " --index-url \(q(mirrorPyPIIndexURL))" : ""
            parts.append("uv tool install --managed-python --force\(reinstall) --with PySocks\(index) \(q("google-colab-cli==\(version)"))")
            return parts.joined(separator: "; ")
        }
    }

    // MARK: Launch

    /// Opens the plan's script in the preferred terminal (zero-TCC `.command`). Tests inject `terminalOpener`.
    @MainActor
    @discardableResult
    public static func launchScript(
        plan: ColabToolchainScriptPlan,
        paths: AppSupportPaths,
        terminalPreference: AgyTerminalPreference = .systemDefault,
        scriptDirectory: URL? = nil,
        terminalAppURL: URL? = nil,
        terminalAppResolver: TerminalScriptLauncher.TerminalAppResolver? = nil,
        terminalOpener: TerminalScriptLauncher.TerminalOpener? = nil
    ) async throws -> URL {
        do {
            try paths.ensureComputeDirectories()
            return try await TerminalScriptLauncher.open(
                contents: plan.scriptContents,
                filePrefix: "colab-toolchain",
                scriptDirectory: scriptDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-toolchain-launch", isDirectory: true),
                terminalPreference: terminalPreference,
                terminalAppURL: terminalAppURL,
                terminalAppResolver: terminalAppResolver,
                terminalOpener: terminalOpener
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ColabToolchainInstallerError.terminalLaunchFailed(error.localizedDescription)
        }
    }

    // MARK: Validation helpers

    static func isSafeRunID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.unicodeScalars.allSatisfy { ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "-" }
    }

    static func isSafeAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F } && !path.split(separator: "/").contains("..")
    }

    static func isSafeVersion(_ v: String) -> Bool {
        let parts = v.split(separator: ".", omittingEmptySubsequences: false)
        return (2...4).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.utf8.count <= 6 && $0.unicodeScalars.allSatisfy { $0 >= "0" && $0 <= "9" } }
    }

    private static func cliVersion(for operation: ColabToolchainOperationKind) throws -> String {
        let version: String
        switch operation {
        case .upgrade(let v), .switchToCompatible(let v): version = v
        default: version = ColabToolchainPolicy.testedCLIVersion
        }
        guard isSafeVersion(version) else { throw ColabToolchainInstallerError.invalidVersion(version) }
        return version
    }

    // MARK: Script fragments

    private struct StepLayout {
        let verb: String
        let hint: String
        let labels: [String]
        let body: String
    }

    private static func stepLayout(for operation: ColabToolchainOperationKind, installSource: ColabToolchainInstallSource) throws -> StepLayout {
        switch operation {
        case .install, .reinstallAfterUninstall:
            return StepLayout(verb: "安装", hint: "首次下载约 1–3 分钟，请保持网络连接。", labels: ["准备安装工具", "下载 Colab 工具及所需 Python", "检查能否正常运行"], body: installBody())
        case .upgrade, .switchToCompatible:
            return StepLayout(verb: "更新", hint: "通常不超过 1 分钟，请保持网络连接。", labels: ["安装目标版本", "检查能否正常运行"], body: installOnlyBody(reinstall: false))
        case .repair:
            return StepLayout(verb: "修复", hint: "会重新下载并重建 Colab 工具，请保持网络连接。", labels: ["重建 Colab 工具", "检查能否正常运行"], body: installOnlyBody(reinstall: true))
        case .uninstall:
            switch installSource {
            case .uvManaged: return StepLayout(verb: "卸载", hint: "仅移除 Colab 工具，不会删除其他程序。", labels: ["卸载 Colab 工具", "验证移除完成"], body: uninstallBody(uv: true))
            case .pipx: return StepLayout(verb: "卸载", hint: "仅移除 Colab 工具，不会删除其他程序。", labels: ["卸载 Colab 工具", "验证移除完成"], body: uninstallBody(uv: false))
            default: throw ColabToolchainInstallerError.unsupportedUninstallSource(installSource)
            }
        }
    }

    private static func scriptPrologue(unsetKeys: [String], title: String) -> String {
        """
        #!/bin/bash
        # Ephemeral Himalaya Colab toolchain script. Deletes itself on exit; never reads or prints credentials.
        trap 'rm -f -- "$0" 2>/dev/null || true' EXIT INT TERM
        unset BASH_ENV ENV \(unsetKeys.joined(separator: " "))
        clear
        printf '\\033]0;%s\\007' \(AgyCLILauncher.shellQuote(title))
        """
    }

    private static func banner(title: String, hint: String) -> String {
        "printf '\\n  %s\\n  %s\\n\\n' \(AgyCLILauncher.shellQuote(title)) \(AgyCLILauncher.shellQuote(hint))"
    }

    /// Helpers shared by every operation. No `set -x`, no shell tracing; command output goes only to the log file.
    private static let commonHelpers = #"""
    if [ ! -d "$COMPUTE_DIR" ] || [ -L "$COMPUTE_DIR" ]; then
      printf '  ✗ 无法写入 Himalaya 数据目录，请回到 Himalaya 重试。\n'
      exit 1
    fi
    PROGRESS="$COMPUTE_DIR/toolchain-progress.json"
    PROVENANCE="$COMPUTE_DIR/toolchain-install.json"
    LOG="$COMPUTE_DIR/colab-setup.log"
    INSTALLER=""

    # Terminal-state cleanup: the script itself, the downloaded uv installer and half-written JSON temp files.
    cleanup_ephemeral() { rm -f -- "$0" ${INSTALLER:+"$INSTALLER"} "$PROGRESS.tmp.$$" "$PROVENANCE.tmp.$$" 2>/dev/null || true; }
    trap cleanup_ephemeral EXIT

    [ -L "$LOG" ] && rm -f -- "$LOG"
    if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 1048576 ]; then rm -f -- "$LOG"; fi
    printf '\n===== %s %s run=%s =====\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$OP" "$RUN_ID" >>"$LOG"

    CUR=1
    UV_SKIPPED=false
    UV_REMAINING=null
    UV_BIN=""
    UV_BY_HIM=false
    if [ -f "$PROVENANCE" ] && [ ! -L "$PROVENANCE" ] && grep -q '"uvInstalledByHimalaya":true' "$PROVENANCE" 2>/dev/null; then UV_BY_HIM=true; fi

    write_json_atomic() {
      local target=$1 tmp="$1.tmp.$$"
      [ -L "$target" ] && rm -f -- "$target"
      rm -f -- "$tmp"
      printf '%s\n' "$2" >"$tmp" && mv -f "$tmp" "$target"
    }

    write_progress() {
      local states="" s json
      for s in "${STATES[@]}"; do states="${states:+$states,}\"$s\""; done
      json=$(printf '{"runID":"%s","operation":"%s","step":%s,"totalSteps":%s,"stepStates":[%s],"exitCode":%s,"failureCode":%s,"uvWasSkipped":%s,"uvToolsRemainingCount":%s,"updatedAt":"%s"}' \
        "$RUN_ID" "$OP" "$CUR" "$TOTAL" "$states" "$1" "$2" "$UV_SKIPPED" "$UV_REMAINING" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
      write_json_atomic "$PROGRESS" "$json"
    }

    write_provenance() {
      local json
      json=$(printf '{"uvInstalledByHimalaya":%s,"installedVersion":%s,"updatedAt":"%s","installMethod":"%s"}' \
        "$UV_BY_HIM" "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$INSTALL_METHOD")
      write_json_atomic "$PROVENANCE" "$json"
    }

    begin_step() {
      CUR=$1
      STATES[$(($1 - 1))]=active
      write_progress null null
      printf '  [%s/%s] %s … ' "$1" "$TOTAL" "$2"
    }

    end_step() {
      STATES[$((CUR - 1))]=$1
      if [ "$1" = skipped ]; then printf '✓ %s\n' "$2"; else printf '✓\n'; fi
      write_progress null null
    }

    reason_for() {
      case "$1" in
        networkUnreachable) printf '无法连接下载服务器，请检查网络或代理设置后重试。' ;;
        proxyAuthOrRefused) printf '代理拒绝了连接，请确认代理软件已运行且端口正确。' ;;
        uvInstallFailed) printf '准备安装工具失败，请重试。' ;;
        uvVersionTooOld) printf '已有的 uv 版本过旧，请先升级 uv 后重试。' ;;
        cliInstallFailed) printf '下载或安装 Colab 工具失败，请重试。' ;;
        uninstallFailed) printf '卸载未能完成，请重试。' ;;
        verificationFailed) printf '安装已结束，但检查未通过，请重试或使用「修复」。' ;;
        *) printf '操作未能完成，请重试。' ;;
      esac
    }

    classify_failure() {
      local t
      t=$(tail -n 80 "$LOG" 2>/dev/null)
      if printf '%s' "$t" | grep -qiE 'proxy authentication|407 proxy|proxy (error|refused|denied)|socks.*(fail|refus)|unsuccessful tunnel'; then echo proxyAuthOrRefused
      elif [ "$PROXY_ON" = 1 ] && printf '%s' "$t" | grep -qiE 'connection refused'; then echo proxyAuthOrRefused
      elif printf '%s' "$t" | grep -qiE 'dns error|could not resolve|timed out|timeout|network is unreachable|error sending request|connection (reset|refused|closed)|failed to (connect|fetch)|tls handshake|ssl'; then echo networkUnreachable
      else echo "$1"; fi
    }

    # Terminal states lock the signal handlers first so closing the window can never rewrite the final snapshot.
    fail() {
      trap '' INT TERM HUP
      local code=$1 reason=$2
      [ -n "$reason" ] || reason=$(reason_for "$code")
      [ "$CUR" -le "$TOTAL" ] && STATES[$((CUR - 1))]=failed
      write_progress 1 "\"$code\""
      printf '✗\n\n  %s\n  详细记录：%s\n\n  按任意键关闭此窗口…' "$reason" "$LOG"
      { read -r -n 1 -s </dev/tty; } 2>/dev/null || true
      printf '\n'
      exit 1
    }

    on_cancel() {
      trap '' INT TERM HUP
      [ "$CUR" -le "$TOTAL" ] && STATES[$((CUR - 1))]=failed
      write_progress 130 '"cancelled"'
      printf '\n  已取消。\n'
      exit 130
    }
    trap on_cancel INT TERM HUP

    finish_ok() {
      trap '' INT TERM HUP
      CUR=$((TOTAL + 1))
      write_progress 0 null
      printf '\n  完成，可以关闭此窗口并回到 Himalaya。\n\n'
      sleep 1
      exit 0
    }

    run_logged() { "$@" >>"$LOG" 2>&1; }

    find_uv() {
      hash -r 2>/dev/null
      UV_BIN=$(command -v uv 2>/dev/null) || UV_BIN=""
      [ -n "$UV_BIN" ]
    }
    uv_version() { "$UV_BIN" --version 2>/dev/null | awk '{ print $2; exit }'; }
    ver_num() { printf '%s\n' "$1" | awk -F'[^0-9]+' 'NR == 1 { printf "%d%06d%06d", $1 + 0, $2 + 0, $3 + 0 }'; }
    ver_ge() {
      [[ "$1" =~ ^[0-9]+\.[0-9]+ ]] || return 1
      [ "$(ver_num "$1")" -ge "$(ver_num "$2")" ]
    }
    uv_tool_dir() { "$UV_BIN" tool dir 2>>"$LOG"; }

    # Every network operation can bootstrap uv (also from repair/upgrade, where a broken pip/brew CLI may exist without uv).
    ensure_uv() {
      local v
      if find_uv; then
        UV_SKIPPED=true
        v=$(uv_version)
        [ -n "$v" ] || fail uvInstallFailed "已有的 uv 无法运行，请重新安装 uv 后重试。"
        ver_ge "$v" "$MIN_UV" || fail uvVersionTooOld "已有的 uv 版本过旧（$v），请先升级 uv（至少 $MIN_UV）后重试。"
        return 0
      fi
      UV_SKIPPED=false
      INSTALLER=$(mktemp "${TMPDIR:-/tmp}/himalaya-uv-installer.XXXXXX") || fail uvInstallFailed ""
      if ! run_logged curl -sS --fail --location --retry 2 --connect-timeout 15 --max-time 300 "$UV_INSTALL_URL" -o "$INSTALLER"; then
        fail "$(classify_failure uvInstallFailed)" ""
      fi
      if ! run_logged sh "$INSTALLER"; then
        fail "$(classify_failure uvInstallFailed)" ""
      fi
      rm -f -- "$INSTALLER"; INSTALLER=""
      UV_BY_HIM=true
      write_provenance null
      find_uv || fail uvInstallFailed ""
      v=$(uv_version)
      ver_ge "$v" "$MIN_UV" || fail uvVersionTooOld "安装的 uv 版本过旧（${v:-未知}），请先升级 uv（至少 $MIN_UV）后重试。"
    }
    """#

    private static func installBody() -> String {
        verifyFunction + "\n" + installSteps
    }

    private static let installSteps = #"""
    # Step 1: uv
    begin_step 1 '准备安装工具'
    ensure_uv
    if [ "$UV_SKIPPED" = true ]; then end_step skipped '已有 uv，跳过'; else end_step done; fi

    # Step 2: google-colab-cli (+ PySocks) on a Himalaya-isolated managed Python
    begin_step 2 '下载 Colab 工具及所需 Python'
    if ! run_logged "$UV_BIN" tool install --managed-python --force --with PySocks "${INDEX_ARGS[@]}" "google-colab-cli==$CLI_VERSION"; then
      fail "$(classify_failure cliInstallFailed)" ""
    fi
    end_step done

    # Step 3: verify
    begin_step 3 '检查能否正常运行'
    verify_cli "$CLI_VERSION" || fail verificationFailed ""
    end_step done
    write_provenance "\"$CLI_VERSION\""
    finish_ok
    """#

    private static func installOnlyBody(reinstall: Bool) -> String {
        let flag = reinstall ? " --reinstall" : ""
        return verifyFunction + "\n" + #"""
        begin_step 1 '\#(reinstall ? "重建 Colab 工具" : "安装目标版本")'
        ensure_uv
        if ! run_logged "$UV_BIN" tool install --managed-python --force\#(flag) --with PySocks "${INDEX_ARGS[@]}" "google-colab-cli==$CLI_VERSION"; then
          fail "$(classify_failure cliInstallFailed)" ""
        fi
        end_step done

        begin_step 2 '检查能否正常运行'
        verify_cli "$CLI_VERSION" || fail verificationFailed ""
        end_step done
        write_provenance "\"$CLI_VERSION\""
        finish_ok
        """#
    }

    /// Verifies the managed install end-to-end: entry point exists, exact version, PySocks and every private symbol the
    /// bridge scripts import (single source of truth: `ColabToolchainPolicy.requiredPrivateSymbols`).
    private static var verifyFunction: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let specs = (try? encoder.encode(ColabToolchainPolicy.requiredPrivateSymbols)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return #"""
        verify_cli() {
          local tool_dir bin_dir py
          tool_dir=$(uv_tool_dir) || return 1
          bin_dir=$("$UV_BIN" tool dir --bin 2>>"$LOG") || return 1
          py="$tool_dir/google-colab-cli/bin/python"
          { [ -x "$py" ] && [ -x "$bin_dir/colab" ]; } || return 1
          run_logged "$py" -c '
        import sys, importlib, importlib.metadata as m
        import socks
        if m.version("google-colab-cli") != sys.argv[1]: sys.exit(3)
        for spec in \#(specs):
            mod, _, attr = spec.partition(":")
            obj = importlib.import_module(mod)
            for part in attr.split("."): obj = getattr(obj, part)
        ' "$1"
        }
        """#
    }

    private static func uninstallBody(uv: Bool) -> String {
        let removal: String
        let verification: String
        if uv {
            removal = #"""
            find_uv || fail uninstallFailed "未找到 uv，无法卸载由它安装的 Colab 工具。"
            if ! run_logged "$UV_BIN" tool uninstall google-colab-cli; then
              tool_dir=$(uv_tool_dir) || fail uninstallFailed ""
              [ ! -d "$tool_dir/google-colab-cli" ] || fail uninstallFailed ""
            fi
            UV_REMAINING=$("$UV_BIN" tool list 2>/dev/null | awk 'NF && $1 !~ /^-/ { n++ } END { print n + 0 }')
            """#
            verification = #"""
            tool_dir=$(uv_tool_dir) || fail verificationFailed ""
            bin_dir=$("$UV_BIN" tool dir --bin 2>>"$LOG") || bin_dir="$HOME/.local/bin"
            [ ! -d "$tool_dir/google-colab-cli" ] || fail verificationFailed ""
            if [ -L "$bin_dir/colab" ]; then
              case "$(readlink "$bin_dir/colab")" in */uv/tools/*) fail verificationFailed "" ;; esac
            fi
            """#
        } else {
            removal = #"""
            PIPX_BIN=$(command -v pipx 2>/dev/null) || fail uninstallFailed "未找到 pipx，无法卸载由它安装的 Colab 工具。"
            if ! run_logged "$PIPX_BIN" uninstall google-colab-cli; then
              if "$PIPX_BIN" list --short 2>/dev/null | grep -q '^google-colab-cli'; then fail uninstallFailed ""; fi
            fi
            """#
            verification = #"""
            if "$PIPX_BIN" list --short 2>/dev/null | grep -q '^google-colab-cli'; then fail verificationFailed ""; fi
            """#
        }
        return #"""
        begin_step 1 '卸载 Colab 工具'
        \#(removal)
        end_step done

        begin_step 2 '验证移除完成'
        \#(verification)
        end_step done
        # Another colab (Homebrew, system pip …) is not ours to remove: only mention it.
        hash -r 2>/dev/null
        OTHER_COLAB=$(command -v colab 2>/dev/null)
        [ -z "$OTHER_COLAB" ] || printf '  提示：系统中另有一份 colab（%s），Himalaya 不会改动它。\n' "$OTHER_COLAB"
        finish_ok
        """#
    }
}
