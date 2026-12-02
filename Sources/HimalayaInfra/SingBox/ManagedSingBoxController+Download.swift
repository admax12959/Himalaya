import CryptoKit
public import Foundation
public import HimalayaCore
import Network
import os

extension ManagedSingBoxController {
    public static let maxSubscriptionBytes = 2 * 1024 * 1024

    private static var appMarketingVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "0.6.0"
    }

    private static var himalayaUserAgent: String {
        "Himalaya/\(appMarketingVersion)"
    }

    /// Validates that remote subscriptions use `https://`, permitting `http://` strictly for loopback hosts
    /// (`localhost`, `127.0.0.1`, `::1`).
    public static func validateSubscriptionURL(_ urlString: String) throws -> URL {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty
        else {
            throw ManagedSingBoxError.subscriptionFetchFailed("Invalid subscription URL")
        }

        if scheme == "https" {
            return url
        }
        if scheme == "http" && isLoopbackHost(host) {
            return url
        }
        throw ManagedSingBoxError.subscriptionFetchFailed(
            "Only HTTPS subscription URLs are allowed (HTTP is permitted for localhost only)"
        )
    }

    fileprivate static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return normalized == "localhost" || normalized == "127.0.0.1" || normalized == "::1"
    }

    /// Verifies `data` against a standard `.sha256sum` file (`<hex>  <filename>` or single `<hex>`).
    public static func verifySHA256Checksum(
        data: Data,
        checksumFileText: String,
        expectedFilename: String
    ) -> Bool {
        let actualHex = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()

        let lines = checksumFileText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        guard !lines.isEmpty else { return false }

        if lines.count == 1 {
            let tokens = lines[0].split(whereSeparator: { $0.isWhitespace })
            if tokens.count == 1 && isValidSHA256Hex(String(tokens[0])) {
                return String(tokens[0]).lowercased() == actualHex
            }
        }

        for line in lines {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard isValidSHA256Hex(hash) else { continue }

            var filename = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if filename.hasPrefix("*") {
                filename.removeFirst()
            }
            if filename.hasPrefix("./") {
                filename.removeFirst(2)
            }
            let basename = URL(fileURLWithPath: filename).lastPathComponent
            if filename == expectedFilename || basename == expectedFilename {
                return hash == actualHex
            }
        }

        return false
    }

    private static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9")
                || (scalar >= "a" && scalar <= "f")
                || (scalar >= "A" && scalar <= "F")
        }
    }

    private static func makeEphemeralSession(
        proxyConfig: ProxyConfig?,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) throws -> URLSession {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = requestTimeout
        sessionConfig.timeoutIntervalForResource = resourceTimeout
        sessionConfig.connectionProxyDictionary = [:]
        if let proxyConfig {
            try proxyConfig.validate()
            guard let port = NWEndpoint.Port(rawValue: UInt16(proxyConfig.effectiveSocksPort)) else {
                throw ManagedSingBoxError.subscriptionFetchFailed("Invalid SOCKS5 proxy port \(proxyConfig.effectiveSocksPort)")
            }
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(proxyConfig.normalizedHost),
                port: port
            )
            var proxy = ProxyConfiguration(socksv5Proxy: endpoint)
            proxy.excludedDomains = []
            proxy.allowFailover = false
            sessionConfig.proxyConfigurations = [proxy]
        }
        return URLSession(
            configuration: sessionConfig,
            delegate: HTTPSOnlySubscriptionRedirectDelegate(),
            delegateQueue: nil
        )
    }

    /// Imports an existing local sing-box binary in read-only fashion into Himalaya's isolated bin directory.
    /// Never modifies or deletes the source binary.
    public func importLocalBinary(from sourcePath: String? = nil) async throws -> SingBoxVersion {
        try paths.ensureBaseDirectories()
        let hadExistingBinary = FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path)
        beginInstallTransition()

        do {
            guard let candidate = sourcePath ?? findLocalSingBoxCandidate() else {
                throw ManagedSingBoxError.localBinaryNotFound
            }
            let sourceURL = URL(fileURLWithPath: candidate)
            let data = try Data(contentsOf: sourceURL)
            let version = try await stageVerifyAndInstallBinary(data: data)

            let hasConfig = FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path)
            _ = machine.transition(event: .installSucceeded(hasExistingConfig: hasConfig))
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Imported local sing-box binary v\(version.displayString) from \(candidate)"
            )
            return version
        } catch {
            await handleInstallFailure(hadExistingBinary: hadExistingBinary)
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Failed importing local sing-box binary: \(error.localizedDescription)"
            )
            throw error
        }
    }

    /// Downloads the latest official SagerNet/sing-box macOS release for the current CPU architecture.
    /// Optionally routes through `proxyConfig` (fail-closed if configured) and verifies `.sha256sum`
    /// whenever the release publishes checksum assets.
    public func installLatestOfficialRelease(proxyConfig: ProxyConfig? = nil) async throws -> SingBoxVersion {
        try paths.ensureBaseDirectories()
        let hadExistingBinary = FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path)
        beginInstallTransition()

        do {
            let session = try Self.makeEphemeralSession(
                proxyConfig: proxyConfig,
                requestTimeout: 30,
                resourceTimeout: 120
            )
            defer { session.finishTasksAndInvalidate() }

            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Downloading latest official sing-box release from GitHub\(proxyConfig != nil ? " via proxy" : "")"
            )
            let releaseAPI = URL(string: "https://api.github.com/repos/SagerNet/sing-box/releases/latest")!
            var req = URLRequest(url: releaseAPI)
            req.timeoutInterval = 20
            req.setValue(Self.himalayaUserAgent, forHTTPHeaderField: "User-Agent")

            let (metaData, metaResp) = try await session.data(for: req)
            if let http = metaResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw ManagedSingBoxError.downloadFailed("GitHub API HTTP \(http.statusCode)")
            }

            struct ReleaseAsset: Decodable {
                let name: String
                let browser_download_url: String
            }
            struct ReleaseMeta: Decodable {
                let assets: [ReleaseAsset]
            }

            let meta = try JSONDecoder().decode(ReleaseMeta.self, from: metaData)
            #if arch(arm64)
            let archSuffix = "darwin-arm64.tar.gz"
            #else
            let archSuffix = "darwin-amd64.tar.gz"
            #endif

            guard let asset = meta.assets.first(where: { $0.name.hasSuffix(archSuffix) }),
                  let downloadURL = URL(string: asset.browser_download_url),
                  downloadURL.scheme?.lowercased() == "https"
            else {
                throw ManagedSingBoxError.downloadFailed("No matching HTTPS \(archSuffix) asset in latest release")
            }

            var dlReq = URLRequest(url: downloadURL)
            dlReq.timeoutInterval = 60
            dlReq.setValue(Self.himalayaUserAgent, forHTTPHeaderField: "User-Agent")

            let (archiveData, dlResp) = try await session.data(for: dlReq)
            if let http = dlResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw ManagedSingBoxError.downloadFailed("Download HTTP \(http.statusCode)")
            }

            // Verify SHA-256 whenever the GitHub release publishes a matching .sha256sum asset
            let checksumAsset = meta.assets.first(where: { $0.name == "\(asset.name).sha256sum" })
                ?? meta.assets.first(where: { $0.name.lowercased().hasSuffix(".sha256sum") })
            if let checksumAsset {
                guard let checksumURL = URL(string: checksumAsset.browser_download_url),
                      checksumURL.scheme?.lowercased() == "https"
                else {
                    throw ManagedSingBoxError.downloadFailed("Invalid checksum asset URL")
                }
                var sumReq = URLRequest(url: checksumURL)
                sumReq.timeoutInterval = 20
                sumReq.setValue(Self.himalayaUserAgent, forHTTPHeaderField: "User-Agent")

                let (sumData, sumResp) = try await session.data(for: sumReq)
                if let http = sumResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw ManagedSingBoxError.downloadFailed("Checksum download HTTP \(http.statusCode)")
                }
                guard let sumText = String(data: sumData, encoding: .utf8),
                      Self.verifySHA256Checksum(
                          data: archiveData,
                          checksumFileText: sumText,
                          expectedFilename: asset.name
                      )
                else {
                    throw ManagedSingBoxError.downloadFailed("SHA-256 checksum verification failed for \(asset.name)")
                }
                AppLogCenter.shared.info(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "Verified SHA-256 checksum for \(asset.name)"
                )
            }

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-sb-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer {
                Self.removeItemIfExists(at: tempDir, label: "sing-box download temp directory")
            }

            let tarURL = tempDir.appendingPathComponent(asset.name)
            try archiveData.write(to: tarURL, options: .atomic)

            let untar = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xzf", tarURL.path, "-C", tempDir.path],
                timeout: .seconds(30)
            )
            guard untar.exitCode == 0 else {
                let detail = untar.timedOut ? "tar timed out" : untar.stderr
                throw ManagedSingBoxError.downloadFailed("Failed to extract archive: \(detail)")
            }

            guard let binarySource = Self.findExtractedSingBoxBinary(in: tempDir) else {
                throw ManagedSingBoxError.downloadFailed("sing-box executable not found in archive")
            }

            let binData = try Data(contentsOf: binarySource)
            let version = try await stageVerifyAndInstallBinary(data: binData)

            let hasConfig = FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path)
            _ = machine.transition(event: .installSucceeded(hasExistingConfig: hasConfig))
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Installed official sing-box binary v\(version.displayString) (\(asset.name))"
            )
            return version
        } catch {
            await handleInstallFailure(hadExistingBinary: hadExistingBinary)
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Failed downloading official sing-box release: \(error.localizedDescription)"
            )
            throw error
        }
    }

    private func beginInstallTransition() {
        switch machine.state {
        case .notInstalled, .failed(_, .installFailed):
            break
        default:
            _ = machine.transition(event: .binaryRemoved)
        }
        _ = machine.transition(event: .beginInstall)
    }

    private func handleInstallFailure(hadExistingBinary: Bool) async {
        _ = machine.transition(event: .installFailed)
        if hadExistingBinary {
            let stillInstalled = FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path)
            if stillInstalled {
                let hasConfig = FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path)
                let paused = FileManager.default.fileExists(atPath: paths.singBoxAutostartPausedURL.path)
                let pid = await verifiedRunningPID()
                _ = machine.transition(event: .beginInstall)
                _ = machine.transition(event: .installSucceeded(hasExistingConfig: hasConfig))
                reconcileMachineState(
                    isInstalled: true,
                    hasConfig: hasConfig,
                    isPaused: paused,
                    runningPID: pid
                )
            }
        }
    }

    /// Writes binary to a staged file first, verifies `sing-box version`, then atomically promotes it.
    private func stageVerifyAndInstallBinary(data: Data) async throws -> SingBoxVersion {
        let stagedURL = paths.singBoxBinDirectoryURL
            .appendingPathComponent(".sing-box.staged.\(UUID().uuidString)", isDirectory: false)
        defer {
            Self.removeItemIfExists(at: stagedURL, label: "staged sing-box binary")
        }

        try AtomicFileStore.writeAtomically(data, to: stagedURL, permissions: 0o755)
        guard let version = await probeBinaryVersion(at: stagedURL) else {
            throw ManagedSingBoxError.invalidBinary("sing-box version check failed")
        }

        try AtomicFileStore.writeAtomically(data, to: paths.singBoxBinaryURL, permissions: 0o755)
        return version
    }

    private static func findExtractedSingBoxBinary(in dir: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == "sing-box" {
                return fileURL
            }
        }
        return nil
    }

    /// Fetches a remote subscription (HTTPS-only, HTTP permitted for localhost only), streaming with a strict
    /// 2 MB cap. When `proxyConfig` is supplied, operates strictly Fail-Closed and NEVER falls back to direct.
    public func fetchRemoteSubscription(
        urlString: String,
        proxyConfig: ProxyConfig?
    ) async throws -> String {
        let url = try Self.validateSubscriptionURL(urlString)
        let maxBytes = Self.maxSubscriptionBytes

        if let proxyConfig {
            try proxyConfig.validate()
            let probe = await ProxyHealthProbe.probe(config: proxyConfig, timeoutMs: 2_000)
            guard probe.isHealthy else {
                let reason = "Configured proxy \(proxyConfig.normalizedHost):\(proxyConfig.effectiveSocksPort) is unreachable (fail-closed)"
                AppLogCenter.shared.error(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "Remote subscription fetch aborted: \(reason)"
                )
                throw ManagedSingBoxError.subscriptionFetchFailed(reason)
            }
        }

        do {
            let text = try await performSubscriptionRequest(
                url: url,
                proxyConfig: proxyConfig,
                maxBytes: maxBytes
            )
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Fetched remote subscription \(proxyConfig != nil ? "via proxy" : "directly") (\(text.utf8.count) bytes)"
            )
            return text
        } catch let err as ManagedSingBoxError {
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Remote subscription fetch failed\(proxyConfig != nil ? " (fail-closed, no direct fallback)" : ""): \(err.localizedDescription)"
            )
            throw err
        } catch {
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Remote subscription fetch failed\(proxyConfig != nil ? " (fail-closed, no direct fallback)" : ""): \(error.localizedDescription)"
            )
            throw ManagedSingBoxError.subscriptionFetchFailed(error.localizedDescription)
        }
    }

    private func performSubscriptionRequest(
        url: URL,
        proxyConfig: ProxyConfig?,
        maxBytes: Int
    ) async throws -> String {
        let session = try Self.makeEphemeralSession(
            proxyConfig: proxyConfig,
            requestTimeout: 15,
            resourceTimeout: 15
        )
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("sing-box/1.14 \(Self.himalayaUserAgent)", forHTTPHeaderField: "User-Agent")

        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ManagedSingBoxError.subscriptionFetchFailed("HTTP \(http.statusCode)")
        }
        if response.expectedContentLength > Int64(maxBytes) {
            throw ManagedSingBoxError.subscriptionFetchFailed("Response exceeds 2 MB limit")
        }

        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(response.expectedContentLength), maxBytes))
        }

        for try await byte in bytes {
            if data.count >= maxBytes {
                throw ManagedSingBoxError.subscriptionFetchFailed("Response exceeds 2 MB limit")
            }
            data.append(byte)
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw ManagedSingBoxError.subscriptionFetchFailed("Non-UTF-8 subscription response")
        }
        return text
    }
}

private final class HTTPSOnlySubscriptionRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty
        else {
            completionHandler(nil)
            return
        }

        if scheme == "https" {
            completionHandler(request)
            return
        }

        let previousScheme = response.url?.scheme?.lowercased()
            ?? task.originalRequest?.url?.scheme?.lowercased()
        if scheme == "http",
           previousScheme != "https",
           ManagedSingBoxController.isLoopbackHost(host) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}
