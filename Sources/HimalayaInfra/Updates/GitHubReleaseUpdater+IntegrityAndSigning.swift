import CryptoKit
import Darwin
public import Foundation
public import HimalayaCore
import os
import Security

extension GitHubReleaseUpdater {
    // MARK: - Final Pre-Swap Verification

    /// Re-verifies the staged bundle immediately before replacing the live app:
    /// checks symlink absence, verifies every critical-file SHA-256 against the persisted manifest
    /// (defeating Ad-Hoc re-sign TOCTOU), and runs `codesign --verify --deep --strict` + signing identity parity.
    public static func verifyStagedBundleBeforeApply(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        currentBundleURL: URL
    ) async throws {
        try AtomicFileStore.rejectIfSymlink(at: stagedAppURL)
        try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: stagedAppURL)
        try await verifyCodeSignature(of: stagedAppURL, currentBundleURL: currentBundleURL)
    }

    // MARK: - Integrity Verification Helpers (Public & Testable)

    private static func hexString(from digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes lowercase hex SHA-256 digest of a regular file using TOCTOU-hardened
    /// `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` + `fstat(S_IFREG)` chunked streaming.
    public static func sha256Hex(ofFileAt fileURL: URL) throws -> String {
        let standardized = fileURL.standardizedFileURL
        do {
            try AtomicFileStore.rejectIfSymlink(at: standardized)
        } catch {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused symbolic link during hashing: \(error.localizedDescription)"
            )
        }

        let fd = Darwin.open(standardized.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            let msg = err == ELOOP
                ? "Refused symbolic link while opening file for hashing: \(standardized.lastPathComponent)"
                : "Unable to open file for hashing (errno \(err)): \(standardized.lastPathComponent)"
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(msg)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Unable to stat file during hashing (errno \(errno)): \(standardized.lastPathComponent)"
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused non-regular file during hashing: \(standardized.lastPathComponent)"
            )
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: streamChunkSize)
        while true {
            let bytesRead = Darwin.read(fd, &buffer, buffer.count)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                    "Unable to read file during hashing (errno \(errno)): \(standardized.lastPathComponent)"
                )
            }
            if bytesRead == 0 { break }
            buffer.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytesRead))
                }
            }
        }

        return hexString(from: hasher.finalize())
    }

    /// Computes a deterministic SHA-256 manifest covering the entire `Contents/` directory tree
    /// (every regular file except `.DS_Store`, plus validated internal relative symlinks strictly
    /// inside `Contents/Frameworks/*.framework/`).
    ///
    /// Fails closed on any FIFO/socket/device node, escaping or unexpected symbolic link, or
    /// missing `Contents/Info.plist` / `Contents/MacOS` executable.
    public static func computeBundleIntegrityManifest(at appURL: URL) throws -> [String: String] {
        let standardizedApp = appURL.standardizedFileURL
        try AtomicFileStore.rejectIfSymlink(at: standardizedApp)

        let fm = FileManager.default
        let contentsURL = standardizedApp.appendingPathComponent("Contents", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: contentsURL)
        guard isNonSymlinkDirectory(at: contentsURL) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle is missing Contents directory")
        }

        let rootPrefix = standardizedApp.path + "/"
        var hashes: [String: String] = [:]
        var dirStack: [URL] = [contentsURL]

        while let currentDir = dirStack.popLast() {
            let children: [URL]
            do {
                // Do NOT pass `.skipsHiddenFiles` so hidden dotfiles/executables/symlinks cannot bypass auditing.
                children = try fm.contentsOfDirectory(at: currentDir, includingPropertiesForKeys: nil, options: [])
            } catch {
                throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                    "Unable to enumerate staged bundle directory \(currentDir.lastPathComponent): \(error.localizedDescription)"
                )
            }

            for child in children.sorted(by: { $0.path < $1.path }) {
                let standardizedChild = child.standardizedFileURL
                guard standardizedChild.path.hasPrefix(rootPrefix) else {
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged file path escaped bundle root")
                }
                let relPath = String(standardizedChild.path.dropFirst(rootPrefix.count))

                var st = stat()
                guard Darwin.lstat(standardizedChild.path, &st) == 0 else {
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                        "Unable to lstat staged bundle entry \(relPath) (errno \(errno))"
                    )
                }

                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    dirStack.append(standardizedChild)
                case S_IFREG:
                    if standardizedChild.lastPathComponent == ".DS_Store" { continue }
                    hashes[relPath] = try sha256Hex(ofFileAt: standardizedChild)
                case S_IFLNK:
                    hashes[relPath] = try validateAndHashFrameworkSymlink(
                        at: standardizedChild,
                        relativePath: relPath,
                        bundleRoot: standardizedApp
                    )
                default:
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                        "Refused special non-regular file inside staged bundle: \(relPath)"
                    )
                }
            }
        }

        guard let infoHash = hashes["Contents/Info.plist"], !infoHash.hasPrefix("symlink:") else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Missing required bundle file: Contents/Info.plist")
        }
        guard isNonSymlinkDirectory(at: contentsURL.appendingPathComponent("MacOS", isDirectory: true)) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle is missing Contents/MacOS")
        }
        guard hashes.contains(where: { $0.key.hasPrefix("Contents/MacOS/") && !$0.value.hasPrefix("symlink:") }) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle contains no executable in Contents/MacOS")
        }

        return hashes
    }

    /// Recomputes and verifies the full-bundle SHA-256 manifest of a staged bundle fail-closed.
    /// Detects modified bytes, tampered framework symlinks, and newly injected files anywhere under `Contents/`.
    public static func verifyBundleIntegrityManifest(
        _ expectedHashes: [String: String],
        at appURL: URL
    ) throws {
        guard !expectedHashes.isEmpty else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Empty staged integrity manifest")
        }
        guard try computeBundleIntegrityManifest(at: appURL) == expectedHashes else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Staged app bundle integrity manifest mismatch (possible local tampering)"
            )
        }
    }

    /// Validates that a symbolic link is strictly inside `Contents/Frameworks/*.framework/` and
    /// uses a relative target resolving strictly within its enclosing `.framework` directory.
    /// Returns a domain-separated `"symlink:<sha256>"` digest binding the link target into the manifest.
    private static func validateAndHashFrameworkSymlink(
        at symlinkURL: URL,
        relativePath: String,
        bundleRoot: URL
    ) throws -> String {
        let frameworksPrefix = "Contents/Frameworks/"
        guard relativePath.hasPrefix(frameworksPrefix) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused unexpected symbolic link inside staged bundle: \(relativePath)"
            )
        }

        let components = String(relativePath.dropFirst(frameworksPrefix.count))
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        // Must have at least `<Name>.framework/<entry>` — a `.framework` itself or top-level dylib symlink is refused.
        guard components.count >= 2 else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused symbolic link outside framework directory: \(relativePath)"
            )
        }

        // Locate the innermost enclosing `.framework` ancestor component (before the symlink itself).
        guard let frameworkIdx = (0..<(components.count - 1)).last(where: {
            components[$0].lowercased().hasSuffix(".framework")
        }) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused symbolic link not enclosed by a .framework bundle: \(relativePath)"
            )
        }

        let frameworkRelComponents = components[0...frameworkIdx].joined(separator: "/")
        let frameworkRootURL = bundleRoot
            .appendingPathComponent(frameworksPrefix + frameworkRelComponents, isDirectory: true)
            .standardizedFileURL
        let frameworkRootPrefix = frameworkRootURL.path + "/"

        var linkBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let linkLen = Darwin.readlink(symlinkURL.path, &linkBuf, linkBuf.count - 1)
        guard linkLen > 0 else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Unable to read symbolic link target at \(relativePath) (errno \(errno))"
            )
        }
        let linkBytes = linkBuf.prefix(linkLen).map { UInt8(bitPattern: $0) }
        guard let linkTarget = String(bytes: linkBytes, encoding: .utf8), !linkTarget.isEmpty else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Invalid UTF-8 symbolic link target at \(relativePath)"
            )
        }

        // Only relative targets are permitted inside framework bundles.
        guard !linkTarget.hasPrefix("/") else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused absolute symbolic link inside framework: \(relativePath) -> \(linkTarget)"
            )
        }

        // Lexical containment check relative to symlink's parent directory.
        let lexicalResolved = URL(
            fileURLWithPath: linkTarget,
            relativeTo: symlinkURL.deletingLastPathComponent()
        ).standardizedFileURL
        guard lexicalResolved.path.hasPrefix(frameworkRootPrefix) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused escaping framework symbolic link: \(relativePath) -> \(linkTarget)"
            )
        }

        // Real-path containment check to defeat multi-hop symlink escapes.
        let frameworkRealRoot = frameworkRootURL.resolvingSymlinksInPath().path + "/"
        guard symlinkURL.resolvingSymlinksInPath().path.hasPrefix(frameworkRealRoot) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused framework symbolic link resolving outside framework boundary: \(relativePath)"
            )
        }

        return "symlink:\(hexString(from: SHA256.hash(data: Data("symlink:\(linkTarget)".utf8))))"
    }

    /// Verifies a file's SHA-256 digest against a `.sha256` / `.sha256sum` file text.
    /// Throws `GitHubReleaseUpdaterError.checksumVerificationFailed` on any mismatch or malformed input.
    public static func verifySHA256(
        fileURL: URL,
        checksumFileText: String,
        expectedFilename: String
    ) throws {
        let actualHex = try sha256Hex(ofFileAt: fileURL)
        guard verifySHA256Digest(
            actualHex: actualHex,
            checksumFileText: checksumFileText,
            expectedFilename: expectedFilename
        ) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Digest mismatch for \(expectedFilename)"
            )
        }
    }

    /// Pure digest verification helper supporting `<hex>  <filename>`, `<hex> *<filename>`,
    /// `<hex>  ./path/<filename>`, and single-line `<hex>` formats.
    public static func verifySHA256Digest(
        actualHex: String,
        checksumFileText: String,
        expectedFilename: String
    ) -> Bool {
        let normalizedActual = actualHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidSHA256Hex(normalizedActual) else { return false }

        let lines = checksumFileText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !lines.isEmpty else { return false }

        if lines.count == 1 {
            let tokens = lines[0].split(whereSeparator: { $0.isWhitespace })
            if tokens.count == 1 {
                let candidate = String(tokens[0]).lowercased()
                return isValidSHA256Hex(candidate) && candidate == normalizedActual
            }
        }

        let expectedBase = URL(fileURLWithPath: expectedFilename).lastPathComponent
        for line in lines {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard isValidSHA256Hex(hash) else { continue }

            var filename = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if filename.hasPrefix("*") { filename.removeFirst() }
            if filename.hasPrefix("./") { filename.removeFirst(2) }
            if filename == expectedFilename || URL(fileURLWithPath: filename).lastPathComponent == expectedBase {
                return hash == normalizedActual
            }
        }
        return false
    }

    private static func isValidSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9")
                || (scalar >= "a" && scalar <= "f")
                || (scalar >= "A" && scalar <= "F")
        }
    }

    // MARK: - Code Signature & Signing-Origin Identity Verification

    /// Validates that a candidate update bundle matches the running app's signing origin.
    public static func validateUpdateSigningIdentity(
        currentBundleIdentifier: String?,
        candidateBundleIdentifier: String?,
        currentTeamIdentifier: String?,
        candidateTeamIdentifier: String?,
        currentSigningAuthority: String? = nil,
        candidateSigningAuthority: String? = nil,
        currentIsAdHoc: Bool? = nil,
        candidateIsAdHoc: Bool? = nil
    ) throws {
        guard let normalizedCandidateBundleID = normalizedIdentifier(candidateBundleIdentifier) else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Candidate app bundle is missing CFBundleIdentifier"
            )
        }

        if let normalizedCurrentBundleID = normalizedIdentifier(currentBundleIdentifier),
           normalizedCandidateBundleID != normalizedCurrentBundleID
        {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Bundle identifier mismatch: expected \(normalizedCurrentBundleID), got \(normalizedCandidateBundleID)"
            )
        }

        if let expectedTeam = normalizedTeamIdentifier(currentTeamIdentifier) {
            guard let actualTeam = normalizedTeamIdentifier(candidateTeamIdentifier),
                  actualTeam == expectedTeam
            else {
                let actualDescription = normalizedTeamIdentifier(candidateTeamIdentifier) ?? "not set"
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Team identifier mismatch: expected \(expectedTeam), got \(actualDescription)"
                )
            }
            if candidateIsAdHoc == true {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Signing mode mismatch: cannot downgrade Team-signed app to ad-hoc signature"
                )
            }
            return
        }

        // When the running app is certificate-signed without a TeamIdentifier (e.g., custom/local CA
        // or Apple Software Signing), refuse downgrade to ad-hoc and require matching Authority.
        if let expectedAuthority = normalizedIdentifier(currentSigningAuthority) {
            if candidateIsAdHoc == true {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Signing mode mismatch: cannot downgrade certificate-signed app (\(expectedAuthority)) to ad-hoc signature"
                )
            }
            guard let actualAuthority = normalizedIdentifier(candidateSigningAuthority),
                  actualAuthority == expectedAuthority
            else {
                let actualDescription = normalizedIdentifier(candidateSigningAuthority) ?? "none"
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Signing authority mismatch: expected \(expectedAuthority), got \(actualDescription)"
                )
            }
            return
        }

        if currentIsAdHoc == false && candidateIsAdHoc == true {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Signing mode mismatch: cannot downgrade non-ad-hoc signed app to ad-hoc signature"
            )
        }
    }

    private struct SigningIdentityMetadata: Sendable, Equatable {
        let bundleIdentifier: String?
        let teamIdentifier: String?
        let signingAuthority: String?
        let isAdHoc: Bool
    }

    private static func validateSigningParity(
        current: SigningIdentityMetadata,
        candidate: SigningIdentityMetadata
    ) throws {
        try validateUpdateSigningIdentity(
            currentBundleIdentifier: current.bundleIdentifier,
            candidateBundleIdentifier: candidate.bundleIdentifier,
            currentTeamIdentifier: current.teamIdentifier,
            candidateTeamIdentifier: candidate.teamIdentifier,
            currentSigningAuthority: current.signingAuthority,
            candidateSigningAuthority: candidate.signingAuthority,
            currentIsAdHoc: current.isAdHoc,
            candidateIsAdHoc: candidate.isAdHoc
        )
    }

    private static func extractLeafAuthorityName(from certificates: [SecCertificate]) -> String? {
        guard let leaf = certificates.first else { return nil }
        var commonNameCF: CFString?
        if SecCertificateCopyCommonName(leaf, &commonNameCF) == errSecSuccess,
           let name = normalizedIdentifier(commonNameCF as String?)
        {
            return name
        }
        return normalizedIdentifier(SecCertificateCopySubjectSummary(leaf) as String?)
    }

    private static func createStaticCode(at standardizedURL: URL) throws -> SecStaticCode {
        var staticCode: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(standardizedURL as CFURL, SecCSFlags(), &staticCode)
        guard status == errSecSuccess, let staticCode else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "SecStaticCodeCreateWithPath failed (OSStatus \(status)) for \(standardizedURL.lastPathComponent)"
            )
        }
        return staticCode
    }

    private static func extractSigningMetadata(
        from staticCode: SecStaticCode,
        standardizedURL: URL?
    ) throws -> SigningIdentityMetadata {
        let label = standardizedURL?.lastPathComponent ?? "current process"
        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard infoStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "SecCodeCopySigningInformation failed (OSStatus \(infoStatus)) for \(label)"
            )
        }

        let sealedIdentifier = normalizedIdentifier(info[kSecCodeInfoIdentifier as String] as? String)
        let teamIdentifier = normalizedTeamIdentifier(info[kSecCodeInfoTeamIdentifier as String] as? String)
        let rawFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdHoc = (rawFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let isLinkerSigned = (rawFlags & SecCodeSignatureFlags.linkerSigned.rawValue) != 0
        let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        let signingAuthority = extractLeafAuthorityName(from: certificates)

        func makeMetadata(bundleID: String?) -> SigningIdentityMetadata {
            SigningIdentityMetadata(
                bundleIdentifier: bundleID,
                teamIdentifier: teamIdentifier,
                signingAuthority: signingAuthority,
                isAdHoc: isAdHoc
            )
        }

        guard let standardizedURL else {
            return makeMetadata(bundleID: sealedIdentifier)
        }

        let plistBundleIdentifier = try readBundleIdentifierFromInfoPlist(of: standardizedURL)

        if standardizedURL.pathExtension.lowercased() == "app" {
            guard !isLinkerSigned else {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "App bundle only carries a linker-generated signature (not bundle-signed): \(label)"
                )
            }
            guard let sealedIdentifier else {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Missing sealed Identifier in code signature metadata for \(label)"
                )
            }
            guard let plistBundleIdentifier else {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Missing CFBundleIdentifier in Info.plist for \(label)"
                )
            }
            guard sealedIdentifier == plistBundleIdentifier else {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Sealed codesign Identifier (\(sealedIdentifier)) does not match Info.plist CFBundleIdentifier (\(plistBundleIdentifier))"
                )
            }
            return makeMetadata(bundleID: sealedIdentifier)
        }

        guard let sealedIdentifier else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Code object is not signed: \(label)"
            )
        }
        if let plistBundleIdentifier, sealedIdentifier != plistBundleIdentifier {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Sealed codesign Identifier (\(sealedIdentifier)) does not match Info.plist CFBundleIdentifier (\(plistBundleIdentifier))"
            )
        }
        return makeMetadata(bundleID: sealedIdentifier)
    }

    private static func extractCurrentProcessSigningMetadata() -> SigningIdentityMetadata? {
        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let selfCode else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        guard let metadata = try? extractSigningMetadata(from: staticCode, standardizedURL: nil),
              metadata.bundleIdentifier != nil
        else {
            return nil
        }
        return metadata
    }

    private static func readBundleIdentifierFromInfoPlist(of bundleURL: URL) throws -> String? {
        let infoPlistURL = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard FileManager.default.fileExists(atPath: infoPlistURL.path) else {
            return nil
        }
        let data: Data
        do {
            data = try AtomicFileStore.readData(at: infoPlistURL)
        } catch {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Unable to read Info.plist for \(bundleURL.lastPathComponent): \(error.localizedDescription)"
            )
        }
        let parsedPlist: Any
        do {
            parsedPlist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Malformed Info.plist for \(bundleURL.lastPathComponent): \(error.localizedDescription)"
            )
        }
        guard let plist = parsedPlist as? [String: Any] else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Malformed Info.plist root dictionary for \(bundleURL.lastPathComponent)"
            )
        }
        return normalizedIdentifier(plist["CFBundleIdentifier"] as? String)
    }

    private static func extractSigningMetadataInProcess(of bundleURL: URL) throws -> SigningIdentityMetadata {
        let standardizedURL = bundleURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardizedURL.path) else {
            if standardizedURL == Bundle.main.bundleURL.standardizedFileURL,
               let selfMetadata = extractCurrentProcessSigningMetadata()
            {
                return selfMetadata
            }
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Bundle not found for signing inspection: \(standardizedURL.lastPathComponent)"
            )
        }
        let staticCode = try createStaticCode(at: standardizedURL)
        return try extractSigningMetadata(from: staticCode, standardizedURL: standardizedURL)
    }

    private static func createAndValidateStaticCodeInProcess(
        at appURL: URL,
        noNetworkAccess: Bool
    ) throws -> SecStaticCode {
        let staticCode = try createStaticCode(at: appURL.standardizedFileURL)
        var rawFlags: UInt32 = kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate
        if noNetworkAccess {
            rawFlags |= SecCSFlags.noNetworkAccess.rawValue
        }
        var cfError: Unmanaged<CFError>?
        let validStatus = SecStaticCodeCheckValidityWithErrors(
            staticCode,
            SecCSFlags(rawValue: rawFlags),
            nil,
            &cfError
        )
        guard validStatus == errSecSuccess else {
            let suffix = cfError.map { ": \($0.takeRetainedValue().localizedDescription)" } ?? ""
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "SecStaticCodeCheckValidity failed (OSStatus \(validStatus))\(suffix)"
            )
        }
        return staticCode
    }

    private static func normalizedIdentifier(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private static func normalizedTeamIdentifier(_ raw: String?) -> String? {
        guard let trimmed = normalizedIdentifier(raw),
              trimmed.lowercased() != "not set"
        else {
            return nil
        }
        return trimmed
    }

    internal static func verifyCodeSignature(
        of appURL: URL,
        currentBundleURL: URL
    ) async throws {
        let result = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--deep", "--strict", appURL.path],
            timeout: .seconds(60)
        )
        guard result.exitCode == 0 else {
            let detail = formatSubprocessFailure(result, command: "codesign verify")
            AppLogCenter.shared.error(category: .app, source: logSource, "Code signature verification failed: \(detail)")
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
        }

        let standardizedCurrentURL = currentBundleURL.standardizedFileURL
        let standardizedCandidateURL = appURL.standardizedFileURL
        let (currentMetadata, candidateMetadata) = try await Task.detached(priority: .userInitiated) {
            (
                try extractSigningMetadataInProcess(of: standardizedCurrentURL),
                try extractSigningMetadataInProcess(of: standardizedCandidateURL)
            )
        }.value

        do {
            try validateSigningParity(current: currentMetadata, candidate: candidateMetadata)
        } catch let error as GitHubReleaseUpdaterError {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Update signing identity verification failed: \(error.localizedDescription)"
            )
            throw error
        }
    }

    /// Synchronously validates `appURL`'s strict deep code signature and signing-origin parity
    /// against `currentBundleURL` in-process using macOS `Security.framework` (zero subprocess
    /// spawns), enforcing a hard wall-clock ceiling of `syncCodeSignatureVerificationTimeoutSeconds`
    /// (`<= 3.0s`) and failing closed on timeout or any integrity/identity mismatch.
    public static func verifyCodeSignatureSync(
        of appURL: URL,
        currentBundleURL: URL
    ) throws {
        let boundedTimeout = syncCodeSignatureVerificationTimeoutSeconds
        let standardizedAppURL = appURL.standardizedFileURL
        let standardizedCurrentURL = currentBundleURL.standardizedFileURL

        let resultBox = OSAllocatedUnfairLock<Result<Void, any Error>?>(initialState: nil)
        let doneSemaphore = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<Void, any Error>
            do {
                let candidateStaticCode = try createAndValidateStaticCodeInProcess(
                    at: standardizedAppURL,
                    noNetworkAccess: true
                )
                let currentMetadata = try extractSigningMetadataInProcess(of: standardizedCurrentURL)
                let candidateMetadata = try extractSigningMetadata(
                    from: candidateStaticCode,
                    standardizedURL: standardizedAppURL
                )
                try validateSigningParity(current: currentMetadata, candidate: candidateMetadata)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            resultBox.withLock { $0 = outcome }
            doneSemaphore.signal()
        }

        let waitResult = doneSemaphore.wait(timeout: .now() + boundedTimeout)
        guard waitResult == .success, let outcome = resultBox.withLock({ $0 }) else {
            let detail = String(
                format: "Sync code signature verification timed out after %.1fs",
                boundedTimeout
            )
            AppLogCenter.shared.error(category: .app, source: logSource, detail)
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
        }

        do {
            try outcome.get()
        } catch let error as GitHubReleaseUpdaterError {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Sync code signature verification failed: \(error.localizedDescription)"
            )
            throw error
        }
    }
}
