import Foundation
public import HimalayaCore

extension ManagedSingBoxController {
    /// Imports an existing local sing-box binary in read-only fashion into Himalaya's isolated bin directory.
    /// Never modifies or deletes the source binary.
    public func importLocalBinary(from sourcePath: String? = nil) async throws -> SingBoxVersion {
        try paths.ensureBaseDirectories()
        guard let candidate = sourcePath ?? findLocalSingBoxCandidate() else {
            throw ManagedSingBoxError.localBinaryNotFound
        }
        let sourceURL = URL(fileURLWithPath: candidate)
        let data = try Data(contentsOf: sourceURL)
        try AtomicFileStore.writeAtomically(data, to: paths.singBoxBinaryURL, permissions: 0o755)

        guard let version = await probeBinaryVersion(at: paths.singBoxBinaryURL) else {
            try? FileManager.default.removeItem(at: paths.singBoxBinaryURL)
            throw ManagedSingBoxError.invalidBinary("sing-box version check failed")
        }
        return version
    }

    /// Downloads the latest official SagerNet/sing-box macOS release for the current CPU architecture.
    public func installLatestOfficialRelease() async throws -> SingBoxVersion {
        try paths.ensureBaseDirectories()
        let releaseAPI = URL(string: "https://api.github.com/repos/SagerNet/sing-box/releases/latest")!
        var req = URLRequest(url: releaseAPI)
        req.timeoutInterval = 20
        req.setValue("Himalaya/0.5.1", forHTTPHeaderField: "User-Agent")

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
        dlReq.setValue("Himalaya/0.5.1", forHTTPHeaderField: "User-Agent")

        let (archiveData, dlResp) = try await URLSession.shared.data(for: dlReq)
        if let http = dlResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ManagedSingBoxError.downloadFailed("Download HTTP \(http.statusCode)")
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-sb-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let tarURL = tempDir.appendingPathComponent(asset.name)
        try archiveData.write(to: tarURL, options: .atomic)

        let untar = runSubprocessSync(
            executable: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xzf", tarURL.path, "-C", tempDir.path]
        )
        guard untar.exitCode == 0 else {
            throw ManagedSingBoxError.downloadFailed("Failed to extract archive: \(untar.stderr)")
        }

        guard let binarySource = Self.findExtractedSingBoxBinary(in: tempDir) else {
            throw ManagedSingBoxError.downloadFailed("sing-box executable not found in archive")
        }

        let binData = try Data(contentsOf: binarySource)
        try AtomicFileStore.writeAtomically(binData, to: paths.singBoxBinaryURL, permissions: 0o755)

        guard let version = await probeBinaryVersion(at: paths.singBoxBinaryURL) else {
            try? FileManager.default.removeItem(at: paths.singBoxBinaryURL)
            throw ManagedSingBoxError.invalidBinary("Downloaded binary failed `sing-box version`")
        }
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
        if let proxyConfig, (try? proxyConfig.validate()) != nil {
            if let text = try? await performSubscriptionRequest(url: url, proxyConfig: proxyConfig, maxBytes: maxBytes) {
                return text
            }
        }

        // 2. Fallback to direct request
        do {
            return try await performSubscriptionRequest(url: url, proxyConfig: nil, maxBytes: maxBytes)
        } catch let err as ManagedSingBoxError {
            throw err
        } catch {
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
        req.setValue("sing-box/1.14 Himalaya/0.5.1", forHTTPHeaderField: "User-Agent")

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
