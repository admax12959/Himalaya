public import Foundation
public import HimalayaCore

extension GitHubReleaseUpdater {
    // MARK: - Release Parsing (Pure & Testable)

    private struct GitHubReleaseAssetDTO: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int64
    }

    private struct GitHubReleaseDTO: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: String
        let published_at: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [GitHubReleaseAssetDTO]
    }

    /// Parses a GitHub Releases API JSON payload and selects the best matching DMG and `.sha256` asset
    /// for `architecture` (`arm64` / `x86_64`).
    public static func parseLatestRelease(
        from jsonData: Data,
        architecture: String = currentArchitecture
    ) throws -> GitHubReleaseInfo {
        let dto: GitHubReleaseDTO
        do {
            dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: jsonData)
        } catch {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(error.localizedDescription)
        }

        guard let version = AppSemanticVersion(parsing: dto.tag_name) else {
            throw GitHubReleaseUpdaterError.invalidVersion(dto.tag_name)
        }
        guard let htmlURL = validatedGitHubHTTPSURL(dto.html_url) else {
            throw GitHubReleaseUpdaterError.invalidReleasePayload("Invalid HTTPS GitHub html_url")
        }

        let normalizedArch = architecture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dmgCandidates = dto.assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        guard let selectedDMGDTO = selectBestDMGAsset(from: dmgCandidates, architecture: normalizedArch) else {
            throw GitHubReleaseUpdaterError.noMatchingAsset(architecture: normalizedArch)
        }

        let dmgAsset = try validatedAsset(from: selectedDMGDTO)
        let sha256Asset = try selectMatchingChecksumAsset(from: dto.assets, forDMGName: selectedDMGDTO.name)
            .map(validatedAsset(from:))

        let trimmedTitle = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return GitHubReleaseInfo(
            tagName: dto.tag_name,
            version: version,
            title: trimmedTitle.isEmpty ? dto.tag_name : trimmedTitle,
            notes: dto.body ?? "",
            htmlURL: htmlURL,
            dmgAsset: dmgAsset,
            sha256Asset: sha256Asset,
            publishedAt: dto.published_at
        )
    }

    private static func selectBestDMGAsset(
        from dmgAssets: [GitHubReleaseAssetDTO],
        architecture: String
    ) -> GitHubReleaseAssetDTO? {
        guard !dmgAssets.isEmpty else { return nil }

        let exactSuffix = "macos-\(architecture).dmg"
        if let exact = dmgAssets.first(where: { $0.name.lowercased().hasSuffix(exactSuffix) }) {
            return exact
        }

        let archTokens = architectureAliases(for: architecture)
        if let archMatched = dmgAssets.first(where: { asset in
            let lower = asset.name.lowercased()
            return archTokens.contains { token in
                lower.hasSuffix("-\(token).dmg")
                    || lower.hasSuffix("_\(token).dmg")
                    || lower.contains("-\(token)-")
                    || lower.contains("_\(token)_")
            }
        }) {
            return archMatched
        }

        if let universal = dmgAssets.first(where: { asset in
            let lower = asset.name.lowercased()
            return lower.hasSuffix("universal.dmg")
                || lower.contains("-universal")
                || lower.contains("_universal")
        }) {
            return universal
        }

        // Generic fallback DMG (exclude assets explicitly tagged for a different CPU architecture)
        let incompatibleTokens = incompatibleArchitectureTokens(for: architecture)
        return dmgAssets.first { asset in
            let lower = asset.name.lowercased()
            return !incompatibleTokens.contains { token in
                lower.contains("-\(token)") || lower.contains("_\(token)") || lower.hasSuffix("\(token).dmg")
            }
        }
    }

    private static func architectureAliases(for architecture: String) -> [String] {
        switch architecture {
        case "arm64", "aarch64": return ["arm64", "aarch64"]
        case "x86_64", "amd64": return ["x86_64", "amd64", "x64"]
        default: return [architecture]
        }
    }

    private static func incompatibleArchitectureTokens(for architecture: String) -> [String] {
        switch architecture {
        case "arm64", "aarch64": return ["x86_64", "amd64", "x64", "intel"]
        case "x86_64", "amd64": return ["arm64", "aarch64"]
        default: return []
        }
    }

    private static func selectMatchingChecksumAsset(
        from assets: [GitHubReleaseAssetDTO],
        forDMGName dmgName: String
    ) -> GitHubReleaseAssetDTO? {
        let lowerDMG = dmgName.lowercased()

        // 1. Exact `<dmg>.sha256` or `<dmg>.sha256sum`
        if let exact = assets.first(where: {
            let lower = $0.name.lowercased()
            return lower == "\(lowerDMG).sha256" || lower == "\(lowerDMG).sha256sum"
        }) {
            return exact
        }

        // 2. Stem match `<stem>.sha256` or `<stem>.sha256sum`
        if lowerDMG.hasSuffix(".dmg") {
            let stem = String(lowerDMG.dropLast(4))
            if let stemMatch = assets.first(where: {
                let lower = $0.name.lowercased()
                return lower == "\(stem).sha256" || lower == "\(stem).sha256sum"
            }) {
                return stemMatch
            }
        }

        // 3. Combined release checksum manifests (e.g. SHA256SUMS, checksums.txt)
        let manifestNames: Set<String> = ["sha256sums", "sha256sums.txt", "checksums.sha256", "checksums.txt"]
        return assets.first { manifestNames.contains($0.name.lowercased()) }
    }

    private static func validatedAsset(from dto: GitHubReleaseAssetDTO) throws -> GitHubReleaseAsset {
        guard let url = validatedGitHubHTTPSURL(dto.browser_download_url) else {
            throw GitHubReleaseUpdaterError.insecureDownloadURL(dto.browser_download_url)
        }
        return GitHubReleaseAsset(name: dto.name, downloadURL: url, size: max(0, dto.size))
    }

    public static func validateRepository(_ repository: String) throws -> String {
        let trimmed = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts.allSatisfy({ part in
                  !part.isEmpty && part != "." && part != ".."
                      && part.unicodeScalars.allSatisfy(isSafePathScalar)
              })
        else {
            throw GitHubReleaseUpdaterError.invalidRepository(repository)
        }
        return trimmed
    }

    // MARK: - Release Notes History (Pure Parser + Network Fetch)

    /// Parses a GitHub `/releases` JSON array into sorted, non-draft `ReleaseNoteEntry` items.
    /// Rejects untrusted non-HTTPS / non-GitHub `html_url` values and malformed SemVer tags fail-closed.
    public static func parseReleaseNotesList(from jsonData: Data) throws -> [ReleaseNoteEntry] {
        let dtos: [GitHubReleaseDTO]
        do {
            dtos = try JSONDecoder().decode([GitHubReleaseDTO].self, from: jsonData)
        } catch {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(error.localizedDescription)
        }

        var entries: [ReleaseNoteEntry] = []
        entries.reserveCapacity(dtos.count)
        for dto in dtos {
            if dto.draft == true { continue }
            guard let version = AppSemanticVersion(parsing: dto.tag_name),
                  let htmlURL = validatedGitHubHTTPSURL(dto.html_url)
            else { continue }
            let trimmedTitle = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            entries.append(
                ReleaseNoteEntry(
                    tagName: dto.tag_name,
                    version: version,
                    title: trimmedTitle.isEmpty ? dto.tag_name : trimmedTitle,
                    notes: dto.body ?? "",
                    htmlURL: htmlURL,
                    publishedAt: dto.published_at,
                    isPrerelease: (dto.prerelease == true) || (version.prerelease != nil)
                )
            )
        }

        return entries.sorted { lhs, rhs in
            lhs.version != rhs.version ? lhs.version > rhs.version : lhs.tagName > rhs.tagName
        }
    }

    public static func fetchReleaseNotes(
        repository: String = defaultRepository,
        route: HTTPProxyRoute,
        limit: Int = 12
    ) async throws -> [ReleaseNoteEntry] {
        let normalizedRepo = try validateRepository(repository)
        let clampedLimit = max(1, min(30, limit))
        guard let apiURL = URL(string: "https://api.github.com/repos/\(normalizedRepo)/releases?per_page=\(clampedLimit)") else {
            throw GitHubReleaseUpdaterError.invalidRepository(repository)
        }

        var request = makeUpdaterRequest(url: apiURL, timeout: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        let response: HTTPByteResponse
        do {
            response = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: request,
                route: route,
                allowedHosts: allowedGitHubHosts,
                maxBytes: maxAPIResponseBytes * 2,
                requestTimeout: 20,
                resourceTimeout: 30
            )
        } catch let error as HTTPClientError {
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }

        if response.statusCode == 403 || response.statusCode == 429 {
            throw GitHubReleaseUpdaterError.rateLimited(
                retryAfterSeconds: computeRetryAfterSeconds(from: response, now: Date())
            )
        }
        guard (200...299).contains(response.statusCode) else {
            throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
        }

        return try parseReleaseNotesList(from: response.data)
    }

    public static func computeRetryAfterSeconds(from response: HTTPByteResponse, now: Date) -> TimeInterval? {
        if let retryAfter = response.retryAfterSeconds, retryAfter > 0 {
            return min(retryAfter, 24 * 60 * 60)
        }
        if let resetEpoch = response.rateLimitResetEpoch {
            let delta = resetEpoch - now.timeIntervalSince1970
            if delta > 0 {
                return min(delta, 24 * 60 * 60)
            }
        }
        return nil
    }

    /// Parses the first mounted volume path from `hdiutil attach -plist` stdout.
    public static func parseMountPoint(fromHdiutilPlist stdout: String) -> URL? {
        let xmlSlice: String
        if let range = stdout.range(of: "<?xml") {
            xmlSlice = String(stdout[range.lowerBound...])
        } else if let range = stdout.range(of: "<plist") {
            xmlSlice = String(stdout[range.lowerBound...])
        } else {
            xmlSlice = stdout
        }

        guard let data = xmlSlice.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]]
        else {
            return nil
        }

        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                return URL(fileURLWithPath: mountPoint, isDirectory: true)
            }
        }
        return nil
    }
}
