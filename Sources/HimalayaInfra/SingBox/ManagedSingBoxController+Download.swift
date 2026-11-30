import Foundation
public import HimalayaCore
import os

extension ManagedSingBoxController {
    private static var appMarketingVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "0.5.1"
    }

    private static var himalayaUserAgent: String {
        "Himalaya/\(appMarketingVersion)"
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
    public func installLatestOfficialRelease() async throws -> SingBoxVersion {
        try paths.ensureBaseDirectories()
        let hadExistingBinary = FileManager.default.isExecutableFile(atPath: paths.singBoxBinaryURL.path)
        beginInstallTransition()

        do {
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Downloading latest official sing-box release from GitHub"
            )
            let releaseAPI = URL(string: "https://api.github.com/repos/SagerNet/sing-box/releases/latest")!
            var req = URLRequest(url: releaseAPI)
            req.timeoutInterval = 20
            req.setValue(Self.himalayaUserAgent, forHTTPHeaderField: "User-Agent")

            let (metaData, metaResp) = try await URLSession.shared.data(for: req)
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
                  let downloadURL = URL(string: asset.browser_download_url)
            else {
                throw ManagedSingBoxError.downloadFailed("No matching \(archSuffix) asset in latest release")
            }

            var dlReq = URLRequest(url: downloadURL)
            dlReq.timeoutInterval = 60
            dlReq.setValue(Self.himalayaUserAgent, forHTTPHeaderField: "User-Agent")

            let (archiveData, dlResp) = try await URLSession.shared.data(for: dlReq)
            if let http = dlResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw ManagedSingBoxError.downloadFailed("Download HTTP \(http.statusCode)")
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

    /// Fetches a remote HTTP(S) subscription (proxy-first, then direct fallback, 15s timeout, 2MB cap).
    public func fetchRemoteSubscription(
        urlString: String,
        proxyConfig: ProxyConfig?
    ) async throws -> String {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw ManagedSingBoxError.subscriptionFetchFailed("Invalid subscription URL")
        }

        let maxBytes = 2 * 1024 * 1024

        // 1. Try via current proxy first if available
        if let proxyConfig {
            do {
                try proxyConfig.validate()
                let text = try await performSubscriptionRequest(url: url, proxyConfig: proxyConfig, maxBytes: maxBytes)
                AppLogCenter.shared.info(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "Fetched remote subscription via proxy (\(text.utf8.count) bytes)"
                )
                return text
            } catch {
                Self.logger.info("Proxy-routed subscription fetch failed (\(error.localizedDescription, privacy: .public)); falling back to direct request")
                AppLogCenter.shared.warning(
                    category: .singBox,
                    source: "ManagedSingBoxController",
                    "Proxy-routed subscription fetch failed (\(error.localizedDescription)); falling back to direct request"
                )
            }
        }

        // 2. Fallback to direct request
        do {
            let text = try await performSubscriptionRequest(url: url, proxyConfig: nil, maxBytes: maxBytes)
            AppLogCenter.shared.info(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Fetched remote subscription directly (\(text.utf8.count) bytes)"
            )
            return text
        } catch let err as ManagedSingBoxError {
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Remote subscription fetch failed: \(err.localizedDescription)"
            )
            throw err
        } catch {
            AppLogCenter.shared.error(
                category: .singBox,
                source: "ManagedSingBoxController",
                "Remote subscription fetch failed: \(error.localizedDescription)"
            )
            throw ManagedSingBoxError.subscriptionFetchFailed(error.localizedDescription)
        }
    }

    private func performSubscriptionRequest(
        url: URL,
        proxyConfig: ProxyConfig?,
        maxBytes: Int
    ) async throws -> String {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 15
        sessionConfig.timeoutIntervalForResource = 15
        if let proxyConfig {
            sessionConfig.connectionProxyDictionary = [
                kCFNetworkProxiesSOCKSEnable as String: 1,
                kCFNetworkProxiesSOCKSProxy as String: proxyConfig.normalizedHost,
                kCFNetworkProxiesSOCKSPort as String: proxyConfig.effectiveSocksPort
            ]
        }

        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("sing-box/1.14 \(Self.himalayaUserAgent)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ManagedSingBoxError.subscriptionFetchFailed("HTTP \(http.statusCode)")
        }
        guard data.count <= maxBytes else {
            throw ManagedSingBoxError.subscriptionFetchFailed("Response exceeds 2 MB limit")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ManagedSingBoxError.subscriptionFetchFailed("Non-UTF-8 subscription response")
        }
        return text
    }
}
