import CryptoKit
import Foundation
import Testing
import HimalayaCore
import HimalayaInfra

@Suite("UpdaterContractTests")
struct UpdaterContractTests {

    // MARK: - AppSemanticVersion

    @Test("AppSemanticVersion parses valid SemVer strings and rejects malformed inputs")
    func semanticVersionParsing() throws {
        let v1 = try #require(AppSemanticVersion(parsing: "0.5.1"))
        #expect(v1 == AppSemanticVersion(major: 0, minor: 5, patch: 1))
        #expect(v1.prerelease == nil)
        #expect(v1.description == "0.5.1")
        #expect(v1.tagString == "v0.5.1")

        let v2 = try #require(AppSemanticVersion(parsing: "v0.5.2"))
        #expect(v2 == AppSemanticVersion(major: 0, minor: 5, patch: 2))

        let v3 = try #require(AppSemanticVersion(parsing: "  V1.2.3-beta.1  "))
        #expect(v3.major == 1)
        #expect(v3.minor == 2)
        #expect(v3.patch == 3)
        #expect(v3.prerelease == "beta.1")
        #expect(v3.description == "1.2.3-beta.1")

        let vWithBuild = try #require(AppSemanticVersion(parsing: "v2.0.0-rc.1+20261201.abc"))
        #expect(vWithBuild == AppSemanticVersion(major: 2, minor: 0, patch: 0, prerelease: "rc.1"))

        // Codable round-trip
        let encoded = try JSONEncoder().encode(v3)
        let decoded = try JSONDecoder().decode(AppSemanticVersion.self, from: encoded)
        #expect(decoded == v3)

        // Malformed strings must fail-closed to nil
        let invalidInputs = [
            "",
            "   ",
            "v",
            "vv0.5.2",
            "0.5",
            "0.5.1.2",
            "01.2.3",
            "1.02.3",
            "1.2.03",
            "-1.0.0",
            "1.2.3-",
            "1.2.3-beta..1",
            "1.2.3-01",
            "1.2.3-beta!",
            "1.2.3+",
            "1.2.3+build..1",
            "not-a-version"
        ]
        for invalid in invalidInputs {
            #expect(AppSemanticVersion(parsing: invalid) == nil, "Expected nil for invalid version '\(invalid)'")
        }
    }

    @Test("AppSemanticVersion strictly follows SemVer 2.0.0 precedence rules")
    func semanticVersionComparison() throws {
        // Official SemVer 2.0.0 §11 precedence chain
        let orderedRaw = [
            "0.5.1",
            "0.5.2-alpha",
            "0.5.2-alpha.1",
            "0.5.2-alpha.beta",
            "0.5.2-beta",
            "0.5.2-beta.2",
            "0.5.2-beta.11",
            "0.5.2-rc.1",
            "0.5.2",
            "0.6.0-1",
            "0.6.0-alpha",
            "0.6.0",
            "1.0.0-alpha",
            "1.0.0"
        ]
        let versions = try orderedRaw.map { try #require(AppSemanticVersion(parsing: $0)) }
        for i in 0..<versions.count {
            #expect(!(versions[i] < versions[i]))
            for j in (i + 1)..<versions.count {
                #expect(versions[i] < versions[j], "Expected \(versions[i]) < \(versions[j])")
                #expect(!(versions[j] < versions[i]), "Expected !(\(versions[j]) < \(versions[i]))")
            }
        }

        // Property-based strict weak ordering check (250 deterministic triples)
        var rng = SplitMix64(seed: 0x09DA_7E01)
        let prereleases: [String?] = [nil, "alpha", "alpha.1", "beta.2", "beta.10", "rc.1", "1"]
        for _ in 0..<250 {
            func randomVersion() -> AppSemanticVersion {
                AppSemanticVersion(
                    major: rng.nextInt(in: 0...3),
                    minor: rng.nextInt(in: 0...3),
                    patch: rng.nextInt(in: 0...3),
                    prerelease: rng.pick(from: prereleases)
                )
            }
            let a = randomVersion()
            let b = randomVersion()
            let c = randomVersion()
            if a == b {
                #expect(!(a < b) && !(b < a))
            } else {
                #expect((a < b) != (b < a))
            }
            if a < b && b < c {
                #expect(a < c)
            }
        }
    }

    // MARK: - AppUpdateMachine

    @Test("AppUpdateMachine enforces explicit legal state transitions and rejects invalid jumps")
    func updateMachineTransitions() throws {
        let release = makeSampleRelease(tag: "v0.5.2")
        let current = try #require(AppSemanticVersion(parsing: "0.5.1"))
        var machine = AppUpdateMachine()
        #expect(machine.state == .idle)
        #expect(!machine.isBusy)

        // Illegal events from idle are ignored
        #expect(machine.transition(event: .beginInstall) == .idle)
        #expect(machine.transition(event: .checkFoundUpdate(release)) == .idle)
        #expect(machine.transition(event: .installScheduledRelaunch) == .idle)

        // Check -> upToDate -> re-check -> updateAvailable
        #expect(machine.transition(event: .beginCheck) == .checking)
        #expect(machine.isBusy)
        // Duplicate check while checking is a no-op
        #expect(machine.transition(event: .beginCheck) == .checking)
        #expect(machine.transition(event: .checkUpToDate(current: current, latestTag: "v0.5.1"))
            == .upToDate(current: current, latestTag: "v0.5.1"))
        #expect(!machine.isBusy)

        #expect(machine.transition(event: .beginCheck) == .checking)
        #expect(machine.transition(event: .checkFoundUpdate(release)) == .updateAvailable(release))

        // Begin install & walk all stages monotonically
        #expect(machine.transition(event: .beginInstall)
            == .installing(release: release, stage: .downloading, progress: 0.0))
        #expect(machine.isBusy)

        // Cannot start another check while installing
        #expect(machine.transition(event: .beginCheck)
            == .installing(release: release, stage: .downloading, progress: 0.0))

        // Clamping & monotonicity within stage
        #expect(machine.transition(event: .installProgressed(stage: .downloading, progress: 0.45))
            == .installing(release: release, stage: .downloading, progress: 0.45))
        #expect(machine.transition(event: .installProgressed(stage: .downloading, progress: 0.20))
            == .installing(release: release, stage: .downloading, progress: 0.45))
        #expect(machine.transition(event: .installProgressed(stage: .downloading, progress: .nan))
            == .installing(release: release, stage: .downloading, progress: 0.45))
        #expect(machine.transition(event: .installProgressed(stage: .downloading, progress: 1.5))
            == .installing(release: release, stage: .downloading, progress: 1.0))

        // Advance through remaining stages and verify backward stage jump is blocked
        #expect(machine.transition(event: .installProgressed(stage: .verifyingChecksum, progress: 0.0))
            == .installing(release: release, stage: .verifyingChecksum, progress: 0.0))
        #expect(machine.transition(event: .installProgressed(stage: .downloading, progress: 0.5))
            == .installing(release: release, stage: .verifyingChecksum, progress: 0.0))
        #expect(machine.transition(event: .installProgressed(stage: .mountingDMG, progress: 1.0))
            == .installing(release: release, stage: .mountingDMG, progress: 1.0))
        #expect(machine.transition(event: .installProgressed(stage: .verifyingSignature, progress: 1.0))
            == .installing(release: release, stage: .verifyingSignature, progress: 1.0))
        #expect(machine.transition(event: .installProgressed(stage: .stagingApp, progress: 1.0))
            == .installing(release: release, stage: .stagingApp, progress: 1.0))
        #expect(machine.transition(event: .installProgressed(stage: .schedulingSwap, progress: 1.0))
            == .installing(release: release, stage: .schedulingSwap, progress: 1.0))

        // Complete with scheduled relaunch; check cannot override readyToRelaunch
        #expect(machine.transition(event: .installScheduledRelaunch) == .readyToRelaunch(release))
        #expect(machine.transition(event: .beginCheck) == .readyToRelaunch(release))
        #expect(machine.transition(event: .reset) == .idle)

        // Opened installer fallback & failure recovery paths
        let installerURL = URL(fileURLWithPath: "/Users/test/Downloads/Himalaya-v0.5.2-macos-arm64.dmg")
        _ = machine.transition(event: .beginCheck)
        _ = machine.transition(event: .checkFoundUpdate(release))
        _ = machine.transition(event: .beginInstall)
        #expect(machine.transition(event: .installOpenedInstaller(installerURL: installerURL))
            == .openedInstaller(release, installerURL: installerURL))
        #expect(machine.transition(event: .beginCheck) == .checking)
        #expect(machine.transition(event: .checkFailed("HTTP 503")) == .failed("HTTP 503"))
        #expect(machine.transition(event: .beginCheck) == .checking)
        _ = machine.transition(event: .checkFoundUpdate(release))
        _ = machine.transition(event: .beginInstall)
        #expect(machine.transition(event: .installFailed("SHA-256 mismatch")) == .failed("SHA-256 mismatch"))
        #expect(machine.transition(event: .reset) == .idle)
    }

    // MARK: - GitHub Release JSON Parsing & Architecture Matching

    @Test("parseLatestRelease matches arm64 and x86_64 DMG + sha256 assets accurately")
    func parseReleaseArchitectureMatching() throws {
        let json = """
        {
          "tag_name": "v0.5.2",
          "name": "Himalaya v0.5.2",
          "body": "Bug fixes and updater engine.",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.5.2",
          "published_at": "2026-12-01T00:00:00Z",
          "assets": [
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg",
              "size": 18432000
            },
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "size": 102
            },
            {
              "name": "Himalaya-v0.5.2-macos-x86_64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-x86_64.dmg",
              "size": 19123456
            },
            {
              "name": "Himalaya-v0.5.2-macos-x86_64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-x86_64.dmg.sha256",
              "size": 103
            }
          ]
        }
        """
        let data = Data(json.utf8)

        let armRelease = try GitHubReleaseUpdater.parseLatestRelease(from: data, architecture: "arm64")
        #expect(armRelease.tagName == "v0.5.2")
        #expect(armRelease.version == AppSemanticVersion(major: 0, minor: 5, patch: 2))
        #expect(armRelease.title == "Himalaya v0.5.2")
        #expect(armRelease.dmgAsset.name == "Himalaya-v0.5.2-macos-arm64.dmg")
        #expect(armRelease.dmgAsset.size == 18_432_000)
        #expect(armRelease.sha256Asset?.name == "Himalaya-v0.5.2-macos-arm64.dmg.sha256")
        #expect(armRelease.publishedAt == "2026-12-01T00:00:00Z")

        let x86Release = try GitHubReleaseUpdater.parseLatestRelease(from: data, architecture: "x86_64")
        #expect(x86Release.dmgAsset.name == "Himalaya-v0.5.2-macos-x86_64.dmg")
        #expect(x86Release.sha256Asset?.name == "Himalaya-v0.5.2-macos-x86_64.dmg.sha256")
    }

    @Test("parseLatestRelease handles universal, generic fallback, cross-arch rejection, and HTTPS enforcement")
    func parseReleaseFallbacksAndSecurity() throws {
        // Universal DMG matches both arm64 and x86_64
        let universalJSON = """
        {
          "tag_name": "v0.6.0",
          "name": "",
          "body": null,
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.0",
          "assets": [
            {
              "name": "Himalaya-v0.6.0-universal.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.0/Himalaya-v0.6.0-universal.dmg",
              "size": 30000000
            },
            {
              "name": "SHA256SUMS",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.0/SHA256SUMS",
              "size": 128
            }
          ]
        }
        """
        let uniArm = try GitHubReleaseUpdater.parseLatestRelease(from: Data(universalJSON.utf8), architecture: "arm64")
        let uniX86 = try GitHubReleaseUpdater.parseLatestRelease(from: Data(universalJSON.utf8), architecture: "x86_64")
        #expect(uniArm.title == "v0.6.0")
        #expect(uniArm.dmgAsset.name == "Himalaya-v0.6.0-universal.dmg")
        #expect(uniArm.sha256Asset?.name == "SHA256SUMS")
        #expect(uniX86.dmgAsset.name == "Himalaya-v0.6.0-universal.dmg")

        // Generic Himalaya.dmg fallback works on either architecture
        let genericJSON = """
        {
          "tag_name": "v0.6.1",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.1",
          "assets": [
            {
              "name": "Himalaya.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.1/Himalaya.dmg",
              "size": 12000000
            }
          ]
        }
        """
        let genericArm = try GitHubReleaseUpdater.parseLatestRelease(from: Data(genericJSON.utf8), architecture: "arm64")
        #expect(genericArm.dmgAsset.name == "Himalaya.dmg")
        #expect(genericArm.sha256Asset == nil)

        // Arm64-only release must NOT match x86_64
        let armOnlyJSON = """
        {
          "tag_name": "v0.6.2",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.2",
          "assets": [
            {
              "name": "Himalaya-v0.6.2-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.6.2/Himalaya-v0.6.2-macos-arm64.dmg",
              "size": 12000000
            }
          ]
        }
        """
        #expect(throws: GitHubReleaseUpdaterError.noMatchingAsset(architecture: "x86_64")) {
            _ = try GitHubReleaseUpdater.parseLatestRelease(from: Data(armOnlyJSON.utf8), architecture: "x86_64")
        }

        // Non-HTTPS asset download URL must be rejected fail-closed
        let insecureJSON = """
        {
          "tag_name": "v0.6.3",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.6.3",
          "assets": [
            {
              "name": "Himalaya-v0.6.3-macos-arm64.dmg",
              "browser_download_url": "http://example.com/Himalaya-v0.6.3-macos-arm64.dmg",
              "size": 12000000
            }
          ]
        }
        """
        #expect(throws: GitHubReleaseUpdaterError.insecureDownloadURL("http://example.com/Himalaya-v0.6.3-macos-arm64.dmg")) {
            _ = try GitHubReleaseUpdater.parseLatestRelease(from: Data(insecureJSON.utf8), architecture: "arm64")
        }

        // Invalid tag_name rejected
        let badTagJSON = """
        {
          "tag_name": "nightly-build",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/nightly-build",
          "assets": []
        }
        """
        #expect(throws: GitHubReleaseUpdaterError.invalidVersion("nightly-build")) {
            _ = try GitHubReleaseUpdater.parseLatestRelease(from: Data(badTagJSON.utf8), architecture: "arm64")
        }
    }

    // MARK: - SHA-256 Integrity Verification

    @Test("SHA-256 verification accepts valid digests and rejects tampered payloads fail-closed")
    func sha256VerificationAndTamperRejection() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-updater-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let filename = "Himalaya-v0.5.2-macos-arm64.dmg"
        let fileURL = tempDir.appendingPathComponent(filename)
        // Payload larger than 64 KB to exercise multi-chunk streaming hasher
        let payload = Data((0..<150_000).map { UInt8($0 & 0xFF) })
        try payload.write(to: fileURL)

        let expectedHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let computedHex = try GitHubReleaseUpdater.sha256Hex(ofFileAt: fileURL)
        #expect(computedHex == expectedHex)

        // Format 1: standard `shasum -a 256` two-space format
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: "\(expectedHex)  \(filename)\n",
            expectedFilename: filename
        )

        // Format 2: uppercase hex with binary `*` prefix and relative path
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: "\(expectedHex.uppercased()) *./build/release/\(filename)\n",
            expectedFilename: filename
        )

        // Format 3: single raw hex digest
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: "  \(expectedHex)  \n",
            expectedFilename: filename
        )

        // Format 4: multi-line manifest with comment and other arch entry
        let manifest = """
        # Himalaya Release Checksums
        0000000000000000000000000000000000000000000000000000000000000000  Himalaya-v0.5.2-macos-x86_64.dmg
        \(expectedHex)  \(filename)
        """
        try GitHubReleaseUpdater.verifySHA256(
            fileURL: fileURL,
            checksumFileText: manifest,
            expectedFilename: filename
        )

        // Tamper a single byte in the DMG file -> must fail-closed
        var tampered = payload
        tampered[75_000] ^= 0x01
        try tampered.write(to: fileURL)

        #expect(throws: GitHubReleaseUpdaterError.checksumVerificationFailed("Digest mismatch for \(filename)")) {
            try GitHubReleaseUpdater.verifySHA256(
                fileURL: fileURL,
                checksumFileText: "\(expectedHex)  \(filename)\n",
                expectedFilename: filename
            )
        }

        // Wrong filename or empty/corrupt checksum file rejected
        #expect(!GitHubReleaseUpdater.verifySHA256Digest(
            actualHex: expectedHex,
            checksumFileText: "\(expectedHex)  Himalaya-v0.5.2-macos-x86_64.dmg\n",
            expectedFilename: filename
        ))
        #expect(!GitHubReleaseUpdater.verifySHA256Digest(
            actualHex: expectedHex,
            checksumFileText: "   \n# comment only\n",
            expectedFilename: filename
        ))
        #expect(!GitHubReleaseUpdater.verifySHA256Digest(
            actualHex: expectedHex,
            checksumFileText: "not-hex  \(filename)\n",
            expectedFilename: filename
        ))
    }

    // MARK: - Same-Origin Code Signing Identity Verification

    @Test("validateUpdateSigningIdentity enforces BundleID and TeamID origin parity while preserving ad-hoc compatibility")
    func signingIdentityValidationContracts() throws {
        // 1. Matching BundleID + matching TeamID passes (including trimmed whitespace)
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: "TEAM123456",
            candidateTeamIdentifier: "TEAM123456"
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: " dev.himalaya.app ",
            candidateBundleIdentifier: "dev.himalaya.app\n",
            currentTeamIdentifier: " TEAM123456 ",
            candidateTeamIdentifier: "TEAM123456"
        )

        // 2. Different TeamID is rejected fail-closed (blocks third-party signed replacement)
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Team identifier mismatch: expected TEAM123456, got EVIL999999"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "dev.himalaya.app",
                currentTeamIdentifier: "TEAM123456",
                candidateTeamIdentifier: "EVIL999999"
            )
        }

        // 3. Downgrade from Team-signed app to ad-hoc / unsigned candidate is rejected fail-closed
        for adHocTeam in [nil, "", "   ", "not set", "NOT SET"] as [String?] {
            #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Team identifier mismatch: expected TEAM123456, got not set"
            )) {
                try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                    currentBundleIdentifier: "dev.himalaya.app",
                    candidateBundleIdentifier: "dev.himalaya.app",
                    currentTeamIdentifier: "TEAM123456",
                    candidateTeamIdentifier: adHocTeam
                )
            }
        }

        // 4. BundleID mismatch or missing candidate BundleID is rejected fail-closed
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Bundle identifier mismatch: expected dev.himalaya.app, got com.attacker.app"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "com.attacker.app",
                currentTeamIdentifier: "TEAM123456",
                candidateTeamIdentifier: "TEAM123456"
            )
        }
        #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
            "Bundle identifier mismatch: expected dev.himalaya.app, got com.attacker.app"
        )) {
            try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                currentBundleIdentifier: "dev.himalaya.app",
                candidateBundleIdentifier: "com.attacker.app",
                currentTeamIdentifier: "not set",
                candidateTeamIdentifier: "not set"
            )
        }
        for missingBundleID in [nil, "", "   "] as [String?] {
            #expect(throws: GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Candidate app bundle is missing CFBundleIdentifier"
            )) {
                try GitHubReleaseUpdater.validateUpdateSigningIdentity(
                    currentBundleIdentifier: "dev.himalaya.app",
                    candidateBundleIdentifier: missingBundleID,
                    currentTeamIdentifier: "not set",
                    candidateTeamIdentifier: "not set"
                )
            }
        }

        // 5. Ad-hoc local/CI builds with matching BundleID remain compatible (paired with .sha256)
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: "not set",
            candidateTeamIdentifier: "not set"
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: nil,
            candidateTeamIdentifier: nil
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: "dev.himalaya.app",
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: "not set",
            candidateTeamIdentifier: "TEAM123456"
        )
        try GitHubReleaseUpdater.validateUpdateSigningIdentity(
            currentBundleIdentifier: nil,
            candidateBundleIdentifier: "dev.himalaya.app",
            currentTeamIdentifier: nil,
            candidateTeamIdentifier: "not set"
        )
    }

    // MARK: - DMG Plist Parsing & Atomic Swap Script Contract

    @Test("hdiutil plist parser, swap eligibility, and POSIX rollback script syntax")
    func dmgPlistAndSwapScriptContracts() async throws {
        let samplePlist = """
        Checksumming Protective Master Boot Record (MBR : 0)...
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>system-entities</key>
            <array>
                <dict>
                    <key>content-hint</key>
                    <string>GUID_partition_scheme</string>
                    <key>dev-entry</key>
                    <string>/dev/disk9</string>
                </dict>
                <dict>
                    <key>content-hint</key>
                    <string>Apple_HFS</string>
                    <key>dev-entry</key>
                    <string>/dev/disk9s1</string>
                    <key>mount-point</key>
                    <string>/Volumes/Himalaya 1</string>
                </dict>
            </array>
        </dict>
        </plist>
        """
        let parsedMount = try #require(GitHubReleaseUpdater.parseMountPoint(fromHdiutilPlist: samplePlist))
        #expect(parsedMount.path == "/Volumes/Himalaya 1")
        #expect(GitHubReleaseUpdater.parseMountPoint(fromHdiutilPlist: "not a plist") == nil)

        // In-place swap eligibility
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-swap-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let writableApp = tempDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        #expect(GitHubReleaseUpdater.canPerformInPlaceSwap(for: writableApp))
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(for: URL(fileURLWithPath: "/Volumes/Himalaya/Himalaya.app")))
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(for: tempDir.appendingPathComponent("Himalaya")))

        // Swap script with spaces and single quotes in paths must pass `sh -n` and contain rollback logic
        let trickyTarget = tempDir.appendingPathComponent("Max's Apps/Himalaya App.app", isDirectory: true)
        let trickyStaged = tempDir.appendingPathComponent("work dir/staged/Himalaya.app", isDirectory: true)
        let trickyWorkDir = tempDir.appendingPathComponent("work dir", isDirectory: true)
        let script = GitHubReleaseUpdater.buildSwapScript(
            pid: 999_999,
            targetAppURL: trickyTarget,
            stagedAppURL: trickyStaged,
            workDirURL: trickyWorkDir
        )
        #expect(script.contains("mv \"$BACKUP\" \"$APP\""))
        #expect(script.contains("/usr/bin/xattr -dr com.apple.quarantine \"$APP\""))
        #expect(script.contains("touch \"$APP\""))
        #expect(script.contains("/usr/bin/open -n \"$APP\""))
        if let moveRange = script.range(of: "mv \"$STAGED\" \"$APP\""),
           let touchRange = script.range(of: "touch \"$APP\""),
           let openRange = script.range(of: "/usr/bin/open -n \"$APP\"")
        {
            #expect(moveRange.upperBound < touchRange.lowerBound)
            #expect(touchRange.upperBound < openRange.lowerBound)
        } else {
            Issue.record("Expected mv, touch, and open commands in swap script")
        }
        #expect(script.contains("Max'\\''s Apps"))
        #expect(script.contains("if kill -0 \"$PID\" 2>/dev/null; then\n    rm -rf \"$WORKDIR\" 2>/dev/null || true\n    exit 1\nfi"))

        let scriptURL = tempDir.appendingPathComponent("check-swap.sh")
        try Data(script.utf8).write(to: scriptURL)
        let syntaxCheck = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-n", scriptURL.path],
            timeout: .seconds(10)
        )
        #expect(syntaxCheck.exitCode == 0, "Swap script failed /bin/sh -n: \(syntaxCheck.stderr)")

        // Missing .sha256 asset must fail-closed before downloading
        let releaseWithoutSHA = GitHubReleaseInfo(
            tagName: "v0.6.1",
            version: AppSemanticVersion(major: 0, minor: 6, patch: 1),
            title: "Himalaya v0.6.1",
            notes: "",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/v0.6.1")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-v0.6.1-macos-arm64.dmg",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/v0.6.1/Himalaya-v0.6.1-macos-arm64.dmg")!,
                size: 12_000_000
            ),
            sha256Asset: nil,
            publishedAt: nil
        )
        await #expect(throws: GitHubReleaseUpdaterError.checksumVerificationFailed("Missing .sha256 checksum asset for v0.6.1")) {
            _ = try await GitHubReleaseUpdater.downloadAndInstall(
                release: releaseWithoutSHA,
                currentBundleURL: writableApp
            ) { _, _ in }
        }
    }

    // MARK: - Helpers

    private func makeSampleRelease(tag: String) -> GitHubReleaseInfo {
        GitHubReleaseInfo(
            tagName: tag,
            version: AppSemanticVersion(parsing: tag)!,
            title: "Himalaya \(tag)",
            notes: "Release notes",
            htmlURL: URL(string: "https://github.com/admax12959/Himalaya/releases/tag/\(tag)")!,
            dmgAsset: GitHubReleaseAsset(
                name: "Himalaya-\(tag)-macos-arm64.dmg",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/\(tag)/Himalaya-\(tag)-macos-arm64.dmg")!,
                size: 16_000_000
            ),
            sha256Asset: GitHubReleaseAsset(
                name: "Himalaya-\(tag)-macos-arm64.dmg.sha256",
                downloadURL: URL(string: "https://github.com/admax12959/Himalaya/releases/download/\(tag)/Himalaya-\(tag)-macos-arm64.dmg.sha256")!,
                size: 100
            ),
            publishedAt: "2026-12-01T00:00:00Z"
        )
    }
}
