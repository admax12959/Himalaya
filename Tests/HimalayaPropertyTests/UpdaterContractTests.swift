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

    @Test("AppUpdateMachine enforces explicit legal transitions, staged non-degradation, and zero double-swap")
    func updateMachineTransitions() throws {
        var machine = AppUpdateMachine()
        #expect(machine.state == .idle(baseline: .none))
        #expect(!machine.isBusy)

        // Illegal events from idle are pure no-ops
        #expect(machine.transition(event: .manualInstallRequested) == .none)
        #expect(machine.state == .idle(baseline: .none))
        #expect(machine.transition(event: .checkFoundUpdate(autoDownloadEnabled: true)) == .none)
        #expect(machine.transition(event: .relaunchStagedRequested) == .none)
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .none)

        // Manual check -> upToDate -> auto check -> auto download -> stagedReady
        #expect(machine.transition(event: .manualCheckRequested) == .performCheck(origin: .manual))
        #expect(machine.isBusy)
        #expect(machine.transition(event: .manualCheckRequested) == .none)
        #expect(machine.transition(event: .checkUpToDate) == .none)
        #expect(machine.state == .upToDate)

        // Background auto check finds update with autoDownloadEnabled -> starts background staging
        #expect(machine.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(machine.transition(event: .checkFoundUpdate(autoDownloadEnabled: true)) == .performStageDownload(origin: .automatic))
        #expect(machine.state == .downloading(origin: .automatic, baseline: .available, stage: .downloading))

        // Monotonic stage advancement blocks backward jumps
        #expect(machine.transition(event: .stageAdvanced(.verifyingChecksum)) == .none)
        #expect(machine.state == .downloading(origin: .automatic, baseline: .available, stage: .verifyingChecksum))
        #expect(machine.transition(event: .stageAdvanced(.downloading)) == .none)
        #expect(machine.state == .downloading(origin: .automatic, baseline: .available, stage: .verifyingChecksum))
        #expect(machine.transition(event: .stageAdvanced(.stagingApp)) == .none)

        // Background staging completes -> idle(.stagedReady), NEVER forcibly relaunches
        #expect(machine.transition(event: .downloadStagedReady(relaunchImmediately: true)) == .none)
        #expect(machine.state == .idle(baseline: .stagedReady))

        // Automatic check failure while stagedReady goes to silent backoff WITHOUT losing stagedReady
        #expect(machine.transition(event: .autoCheckRequested) == .performCheck(origin: .automatic))
        #expect(machine.transition(event: .checkFailed(reason: .networkError)) == .none)
        #expect(machine.state == .backoff(baseline: .stagedReady, reason: .networkError))
        // Auto check in backoff is no-op
        #expect(machine.transition(event: .autoCheckRequested) == .none)
        // Power-off termination NEVER triggers sync swap
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: true)) == .none)
        #expect(machine.state == .backoff(baseline: .stagedReady, reason: .networkError))

        // Explicit relaunch locks terminal state and blocks secondary termination swap
        #expect(machine.transition(event: .relaunchStagedRequested) == .launchRelaunchSwap)
        #expect(machine.state == .relaunchScheduled)
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .none)
        #expect(machine.state == .relaunchScheduled)
        #expect(machine.transition(event: .reset) == .none)
        #expect(machine.state == .idle(baseline: .none))

        // Clean quit (non-poweroff) with stagedReady emits sync-on-quit swap exactly once
        #expect(machine.transition(event: .hydrateStagedReady) == .none)
        #expect(machine.state == .idle(baseline: .stagedReady))
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .performSyncSwapOnQuit)
        #expect(machine.state == .installOnQuitCompleted)
        #expect(machine.transition(event: .appWillTerminate(isPoweringOff: false)) == .none)
        #expect(machine.transition(event: .relaunchStagedRequested) == .none)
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

        // Verify relaunch=false swap script omits `/usr/bin/open` and includes symlink guards
        let noRelaunchScript = GitHubReleaseUpdater.buildSwapScript(
            pid: 999_999,
            targetAppURL: trickyTarget,
            stagedAppURL: trickyStaged,
            workDirURL: trickyWorkDir,
            relaunch: false
        )
        #expect(!noRelaunchScript.contains("/usr/bin/open"))
        #expect(noRelaunchScript.contains("[ -L \"$APP\" ]"))
        let noRelaunchURL = tempDir.appendingPathComponent("check-swap-norelaunch.sh")
        try Data(noRelaunchScript.utf8).write(to: noRelaunchURL)
        let noRelaunchCheck = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-n", noRelaunchURL.path],
            timeout: .seconds(10)
        )
        #expect(noRelaunchCheck.exitCode == 0)

        // AppTranslocation & .build paths must be rejected for in-place swap
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(
            for: URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/ABC/d/Himalaya.app")
        ))
        #expect(!GitHubReleaseUpdater.canPerformInPlaceSwap(
            for: tempDir.appendingPathComponent(".build/debug/Himalaya.app")
        ))
    }

    // MARK: - Anti-TOCTOU Integrity Manifest & Sync-On-Quit Atomic Swap

    @Test("Bundle integrity manifest detects 1-byte tampering, injected dylibs, and symlinks; sync-on-quit swaps atomically")
    func bundleIntegrityManifestAndSyncSwapOnQuit() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-manifest-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        func makeMockApp(at url: URL, version: String, binaryPayload: Data) throws {
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
            let resources = contents.appendingPathComponent("Resources", isDirectory: true)
            try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            try Data("<plist><dict><key>CFBundleShortVersionString</key><string>\(version)</string></dict></plist>".utf8)
                .write(to: contents.appendingPathComponent("Info.plist"))
            try binaryPayload.write(to: macOS.appendingPathComponent("Himalaya"))
            try Data("dylib-v\(version)".utf8).write(to: resources.appendingPathComponent("libhimalaya_proxy.dylib"))
        }

        let liveApp = tempDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("staged", isDirectory: true)
        let stagedApp = stagingDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try makeMockApp(at: liveApp, version: "0.5.1", binaryPayload: Data("old-bin".utf8))
        try makeMockApp(at: stagedApp, version: "0.5.2", binaryPayload: Data("new-bin-052".utf8))

        let manifestHashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedApp)
        #expect(manifestHashes["Contents/Info.plist"] != nil)
        #expect(manifestHashes["Contents/MacOS/Himalaya"] != nil)
        #expect(manifestHashes["Contents/Resources/libhimalaya_proxy.dylib"] != nil)
        try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: stagedApp)

        // 1. Tampering 1 byte in Mach-O must fail-closed
        let binURL = stagedApp.appendingPathComponent("Contents/MacOS/Himalaya")
        try Data("new-bin-053".utf8).write(to: binURL)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: stagedApp)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try Data("new-bin-052".utf8).write(to: binURL)
        try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: stagedApp)

        // 2. Injecting an extra dylib must fail-closed
        let evilDylib = stagedApp.appendingPathComponent("Contents/Resources/evil.dylib")
        try Data("evil".utf8).write(to: evilDylib)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: stagedApp)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: evilDylib)

        // 2b. Injecting a hidden executable in Contents/MacOS must fail-closed
        let hiddenEvil = stagedApp.appendingPathComponent("Contents/MacOS/.hidden-payload")
        try Data("hidden".utf8).write(to: hiddenEvil)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: stagedApp)
        } throws: { error in
            if case GitHubReleaseUpdaterError.checksumVerificationFailed = error { return true }
            return false
        }
        try fm.removeItem(at: hiddenEvil)

        // 2c. Injecting a symbolic link for Contents/Frameworks must fail-closed (defeats symlink bypass)
        let evilTarget = tempDir.appendingPathComponent("evil-frameworks", isDirectory: true)
        try fm.createDirectory(at: evilTarget, withIntermediateDirectories: true)
        let frameworksSymlink = stagedApp.appendingPathComponent("Contents/Frameworks")
        try fm.createSymbolicLink(at: frameworksSymlink, withDestinationURL: evilTarget)
        #expect {
            try GitHubReleaseUpdater.verifyBundleIntegrityManifest(manifestHashes, at: stagedApp)
        } throws: { _ in true }
        // Sync-on-quit MUST refuse tampered bundle and leave liveApp completely untouched
        let stagedManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "a", count: 64),
            criticalFileHashes: manifestHashes
        )
        #expect(!GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
            manifest: stagedManifest,
            stagedAppURL: stagedApp,
            stagingRootURL: stagingDir,
            currentBundleURL: liveApp
        ))
        #expect(try Data(contentsOf: liveApp.appendingPathComponent("Contents/MacOS/Himalaya")) == Data("old-bin".utf8))
        try fm.removeItem(at: frameworksSymlink)

        // 3. Same-volume sync swap on quit atomically replaces liveApp and clears stagingDir
        let swapped = GitHubReleaseUpdater.applyStagedUpdateSyncOnQuit(
            manifest: stagedManifest,
            stagedAppURL: stagedApp,
            stagingRootURL: stagingDir,
            currentBundleURL: liveApp
        )
        #expect(swapped)
        #expect(!fm.fileExists(atPath: stagingDir.path))
        let replacedBinary = try Data(contentsOf: liveApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        #expect(replacedBinary == Data("new-bin-052".utf8))
    }

    // MARK: - AppUpdateService (ETag 304, RateLimit Backoff, Stale Staging Cleanup)

    @Test("AppUpdateService supports ETag 304 caching, 403/429 backoff, and stale staged bundle cleanup")
    func updateServiceETagBackoffAndHydration() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("himalaya-updatesvc-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let paths = AppSupportPaths(rootURL: tempRoot)
        try paths.ensureBaseDirectories()

        let releaseJSON = """
        {
          "tag_name": "v0.5.2",
          "name": "Himalaya v0.5.2",
          "body": "Notes",
          "html_url": "https://github.com/admax12959/Himalaya/releases/tag/v0.5.2",
          "assets": [
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg",
              "size": 1024
            },
            {
              "name": "Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "browser_download_url": "https://github.com/admax12959/Himalaya/releases/download/v0.5.2/Himalaya-v0.5.2-macos-arm64.dmg.sha256",
              "size": 90
            }
          ]
        }
        """

        actor StubCounter {
            var callIndex = 0
            var receivedIfNoneMatch: [String?] = []

            func record(ifNoneMatch: String?) -> Int {
                let idx = callIndex
                callIndex += 1
                receivedIfNoneMatch.append(ifNoneMatch)
                return idx
            }

            func ifNoneMatch(at index: Int) -> String? {
                receivedIfNoneMatch[index]
            }
        }
        let counter = StubCounter()

        let service = AppUpdateService(
            paths: paths,
            architecture: "arm64",
            checkInterval: 3600,
            defaultBackoffInterval: 600
        ) { request, _, _ in
            let idx = await counter.record(ifNoneMatch: request.value(forHTTPHeaderField: "If-None-Match"))

            switch idx {
            case 0:
                return HTTPByteResponse(statusCode: 200, etag: "W/\"etag-052\"", data: Data(releaseJSON.utf8))
            case 1:
                return HTTPByteResponse(statusCode: 304, etag: "W/\"etag-052\"", data: Data())
            default:
                return HTTPByteResponse(statusCode: 403, etag: nil, data: Data(), retryAfterSeconds: 1800)
            }
        }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Call 0: 200 OK -> available v0.5.2, persists ETag
        let res0 = try await service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t0)
        guard case .available(let rel0) = res0 else {
            Issue.record("Expected available update on 200 OK")
            return
        }
        #expect(rel0.tagName == "v0.5.2")
        #expect(await !service.isAutomaticCheckDue(now: t0.addingTimeInterval(100)))
        #expect(await service.isAutomaticCheckDue(now: t0.addingTimeInterval(3601)))

        // Call 1: 304 Not Modified -> sends If-None-Match, reuses cached release without quota loss
        let res1 = try await service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t0.addingTimeInterval(4000))
        guard case .available(let rel1) = res1 else {
            Issue.record("Expected cached available update on 304 Not Modified")
            return
        }
        #expect(rel1.tagName == "v0.5.2")
        #expect(await counter.ifNoneMatch(at: 0) == nil)
        #expect(await counter.ifNoneMatch(at: 1) == "W/\"etag-052\"")

        // Call 2: 403 Rate Limited -> records backoff until t + 1800s
        let t2 = t0.addingTimeInterval(8000)
        await #expect(throws: GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: 1800)) {
            _ = try await service.checkForUpdate(currentVersionString: "0.5.1", route: .direct, now: t2)
        }
        #expect(await !service.isAutomaticCheckDue(now: t2.addingTimeInterval(900)))
        #expect(await service.isAutomaticCheckDue(now: t2.addingTimeInterval(1801)))

        // Cold-start hydration purges stale staged bundle when currentVersion >= stagedVersion
        let stagedApp = paths.updateStagingDirectoryURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        try fm.createDirectory(at: stagedApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))
        try Data("bin".utf8).write(to: stagedApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        let hashes = try GitHubReleaseUpdater.computeBundleIntegrityManifest(at: stagedApp)
        let manifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.2"),
            dmgSHA256: String(repeating: "b", count: 64),
            criticalFileHashes: hashes
        )
        try AtomicFileStore.writeJSON(manifest, to: paths.updateStagedManifestURL, permissions: 0o600)

        // Create an orphaned crashed work-* directory and verify cold-start hydration sweeps it
        let orphanWorkDir = paths.updateStagingDirectoryURL.appendingPathComponent("work-crashed-1234", isDirectory: true)
        try fm.createDirectory(at: orphanWorkDir, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: orphanWorkDir.appendingPathComponent("partial.dmg"))

        let hydratedNewer = await service.hydrateAndCleanup(currentVersionString: "0.5.1", now: t2)
        #expect(hydratedNewer.stagedManifest?.release.tagName == "v0.5.2")
        #expect(!fm.fileExists(atPath: orphanWorkDir.path))

        // Path traversal in stagedAppRelativePath must be rejected and purged fail-closed
        let traversalManifest = StagedUpdateManifest(
            release: makeSampleRelease(tag: "v0.5.3"),
            dmgSHA256: String(repeating: "c", count: 64),
            stagedAppRelativePath: "../../escape.app",
            criticalFileHashes: hashes
        )
        try AtomicFileStore.writeJSON(traversalManifest, to: paths.updateStagedManifestURL, permissions: 0o600)
        let hydratedTraversal = await service.hydrateAndCleanup(currentVersionString: "0.5.1", now: t2)
        #expect(hydratedTraversal.stagedManifest == nil)
        #expect(!fm.fileExists(atPath: paths.updateStagingDirectoryURL.path))

        // Restore valid manifest to verify obsolete version cleanup (currentVersion >= stagedVersion)
        try fm.createDirectory(at: stagedApp.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))
        try Data("bin".utf8).write(to: stagedApp.appendingPathComponent("Contents/MacOS/Himalaya"))
        try AtomicFileStore.writeJSON(manifest, to: paths.updateStagedManifestURL, permissions: 0o600)
        let hydratedObsolete = await service.hydrateAndCleanup(currentVersionString: "0.5.2", now: t2)
        #expect(hydratedObsolete.stagedManifest == nil)
        #expect(!fm.fileExists(atPath: paths.updateStagingDirectoryURL.path))
    }

    // MARK: - Chunked Streaming File Download Contract (`ProxyAwareHTTPClient.downloadFileLimited`)

    @Test("ProxyAwareHTTPClient.downloadFileLimited streams chunks with single-pass SHA-256 and cleans up on error or overflow")
    func chunkedFileDownloadLimitedContracts() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("himalaya-dl-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdaterDownloadStubProtocol.self]
        let session = URLSession(configuration: config, delegate: HTTPSOnlyRedirectDelegate(allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // 1. 200 OK multi-chunk download computes exact single-pass SHA-256
        let okURL = tempDir.appendingPathComponent("ok.dmg")
        let okReq = URLRequest(url: URL(string: "https://objects.githubusercontent.com/ok.dmg")!)
        let dlResult = try await ProxyAwareHTTPClient.downloadFileLimited(
            request: okReq,
            to: okURL,
            using: session,
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
            expectedAssetSize: Int64(UpdaterDownloadStubProtocol.okPayload.count),
            maxBytes: 1_000_000
        )
        let expectedHash = SHA256.hash(data: UpdaterDownloadStubProtocol.okPayload)
            .map { String(format: "%02x", $0) }
            .joined()
        #expect(dlResult.statusCode == 200)
        #expect(dlResult.bytesWritten == Int64(UpdaterDownloadStubProtocol.okPayload.count))
        #expect(dlResult.sha256Hex == expectedHash)
        #expect(try Data(contentsOf: okURL) == UpdaterDownloadStubProtocol.okPayload)

        // 2. Exceeding maxBytes mid-stream aborts fail-closed and deletes partial file
        let overflowURL = tempDir.appendingPathComponent("overflow.dmg")
        await #expect(throws: HTTPClientError.responseTooLarge(limit: 1024)) {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: okReq,
                to: overflowURL,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1024
            )
        }
        #expect(!fm.fileExists(atPath: overflowURL.path))

        // 3. Non-2xx status fails closed and removes pre-created destination file
        let errURL = tempDir.appendingPathComponent("err.dmg")
        let errReq = URLRequest(url: URL(string: "https://objects.githubusercontent.com/server-error.dmg")!)
        await #expect {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: errReq,
                to: errURL,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        } throws: { error in
            if case HTTPClientError.networkFailed(let detail) = error {
                return detail.contains("503")
            }
            return false
        }
        #expect(!fm.fileExists(atPath: errURL.path))

        // 4. Untrusted host rejected before issuing any network request
        let untrustedURL = tempDir.appendingPathComponent("untrusted.dmg")
        let untrustedReq = URLRequest(url: URL(string: "https://evil.example.com/payload.dmg")!)
        await #expect(throws: HTTPClientError.insecureURL("https://evil.example.com/payload.dmg")) {
            _ = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: untrustedReq,
                to: untrustedURL,
                using: session,
                allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
                maxBytes: 1_000_000
            )
        }
        #expect(!fm.fileExists(atPath: untrustedURL.path))
    }

    // MARK: - AppPreferences Backward Compatibility & ProxyAwareHTTPClient Routes

    @Test("AppPreferences decodes legacy JSON and unknown updateProxyPolicy gracefully; HTTPProxyRoute configures transport accurately")
    func preferencesCompatibilityAndHTTPProxyRoutes() throws {
        // Legacy preferences JSON without update fields -> safe defaults
        let legacyJSON = """
        {
          "appearance": "dark",
          "palette": "glacier",
          "language": "zh-Hans",
          "autoCollapseSidebar": false,
          "menuBarEnabled": true,
          "launchAtLogin": false,
          "logLevel": 0
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.autoCheckForUpdates == true)
        #expect(decodedLegacy.autoDownloadUpdates == true)
        #expect(decodedLegacy.updateProxyPolicy == .automatic)

        // Unknown future policy value must NOT wipe out the entire preferences file
        let futureJSON = """
        {
          "appearance": "light",
          "updateProxyPolicy": "quantum_tunnel_v9"
        }
        """
        let decodedFuture = try JSONDecoder().decode(AppPreferences.self, from: Data(futureJSON.utf8))
        #expect(decodedFuture.appearance == .light)
        #expect(decodedFuture.updateProxyPolicy == .automatic)

        // Verify HTTPProxyRoute configurations
        let splitProxy = ProxyConfig(
            sourceMode: .external,
            portMode: .split,
            host: "localhost",
            mixedPort: 2081,
            socksPort: 10808,
            httpPort: 10809,
            httpsPort: 10809
        )
        let httpConnectSession = try ProxyAwareHTTPClient.makeEphemeralSession(
            route: .appProxy(splitProxy, transport: .httpConnect),
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts
        )
        defer { httpConnectSession.finishTasksAndInvalidate() }
        #expect(httpConnectSession.configuration.proxyConfigurations.count == 1)
        #expect(httpConnectSession.configuration.urlCache == nil)

        let systemSession = try ProxyAwareHTTPClient.makeEphemeralSession(route: .systemProxy)
        defer { systemSession.finishTasksAndInvalidate() }
        #expect(systemSession.configuration.proxyConfigurations.isEmpty)
        #expect(systemSession.configuration.connectionProxyDictionary == nil)

        // Host allowlist redirect guard
        let guardDelegate = HTTPSOnlyRedirectDelegate(allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts)
        #expect(guardDelegate.isAllowedURL(URL(string: "https://objects.githubusercontent.com/file.dmg")))
        #expect(!guardDelegate.isAllowedURL(URL(string: "https://evil.example.com/file.dmg")))
        #expect(!guardDelegate.isAllowedURL(URL(string: "http://github.com/file.dmg")))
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

private final class UpdaterDownloadStubProtocol: URLProtocol, @unchecked Sendable {
    static let okPayload = Data((0..<131_072).map { UInt8(($0 * 7) & 0xFF) })

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "objects.githubusercontent.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.path == "/server-error.dmg" {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "11"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("unavailable".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let payload = Self.okPayload
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil // Unknown Content-Length forces chunked streaming cap check
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunkSize = 16_384
        var offset = 0
        while offset < payload.count {
            let end = min(offset + chunkSize, payload.count)
            client?.urlProtocol(self, didLoad: payload.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
