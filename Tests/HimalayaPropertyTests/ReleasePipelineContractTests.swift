import Foundation
import Testing
import HimalayaCore

@Suite("ReleasePipelineContractTests", .serialized)
struct ReleasePipelineContractTests {

    private struct CommandOutput: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        var combinedOutput: String {
            stdout + "\n" + stderr
        }
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func makeIsolatedTempDirectory(prefix: String) throws -> URL {
        let rawDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        return rawDir.resolvingSymlinksInPath()
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        environmentOverrides: [String: String] = [:],
        removingEnvironmentKeys: Set<String> = []
    ) throws -> CommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }

        var env = ProcessInfo.processInfo.environment
        for key in removingEnvironmentKeys {
            env.removeValue(forKey: key)
        }
        for (key, value) in environmentOverrides {
            env[key] = value
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        return CommandOutput(
            exitCode: process.terminationStatus,
            stdout: String(data: outBox.data, encoding: .utf8) ?? "",
            stderr: String(data: errBox.data, encoding: .utf8) ?? ""
        )
    }

    private func initIsolatedGitRepo(
        at dir: URL,
        marketingVersion: String = "0.12.0",
        buildNumber: Int = 120
    ) throws {
        let scriptsDir = dir.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)

        let sourceCutRelease = repoRoot.appendingPathComponent("scripts/cut_release.sh")
        let destCutRelease = scriptsDir.appendingPathComponent("cut_release.sh")
        try FileManager.default.copyItem(at: sourceCutRelease, to: destCutRelease)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destCutRelease.path)

        let versionEnv = """
        APP_NAME="Himalaya"
        BUNDLE_ID="dev.himalaya.macos"
        MARKETING_VERSION="\(marketingVersion)"
        BUILD_NUMBER="\(buildNumber)"
        MACOS_MIN_VERSION="14.0"
        """
        try Data((versionEnv + "\n").utf8).write(to: dir.appendingPathComponent("version.env"))

        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["init", "-b", "main"], currentDirectory: dir).exitCode == 0)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["config", "user.name", "Release Contract Test"], currentDirectory: dir).exitCode == 0)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["config", "user.email", "test@example.invalid"], currentDirectory: dir).exitCode == 0)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["add", "."], currentDirectory: dir).exitCode == 0)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["commit", "-m", "initial"], currentDirectory: dir).exitCode == 0)
    }

    private func parseKeyValueOutputFile(at url: URL) throws -> [String: String] {
        let text = try String(contentsOf: url, encoding: .utf8)
        var result: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let eqIndex = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eqIndex])
            let value = String(trimmed[trimmed.index(after: eqIndex)...])
            result[key] = value
        }
        return result
    }

    // MARK: - 1. GitHub Actions Release Workflow Contract

    @Test("release.yml enforces 5 channels, zero schedule cron, strict prerelease/latest invariants, Info.plist verification, and bilingual channel notes")
    func releaseWorkflowStaticAndBehavioralContract() throws {
        let workflowURL = repoRoot.appendingPathComponent(".github/workflows/release.yml")
        let workflowText = try String(contentsOf: workflowURL, encoding: .utf8)
        #expect(!workflowText.isEmpty)

        let tempDir = try makeIsolatedTempDirectory(prefix: "himalaya-release-yml")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Parse YAML via macOS built-in Ruby stdlib (`yaml` -> JSON) and inspect via Python stdlib (`json`),
        // avoiding any third-party PyYAML dependency on stock macOS CI runners.
        let metaScriptPath = tempDir.appendingPathComponent("step_meta.sh")
        let notesScriptPath = tempDir.appendingPathComponent("step_notes.sh")
        let parsedJSONPath = tempDir.appendingPathComponent("release.parsed.json")

        let rubyConvert = try runProcess(
            executable: "/usr/bin/ruby",
            arguments: [
                "-ryaml",
                "-rjson",
                "-e",
                "doc = YAML.load_file(ARGV[0]); File.write(ARGV[1], JSON.generate(doc))",
                workflowURL.path,
                parsedJSONPath.path
            ]
        )
        #expect(rubyConvert.exitCode == 0, "Ruby stdlib YAML parse failed: \(rubyConvert.combinedOutput)")

        let yamlInspector = """
        import json, pathlib, sys

        parsed_path = pathlib.Path(sys.argv[1])
        meta_out = pathlib.Path(sys.argv[2])
        notes_out = pathlib.Path(sys.argv[3])

        doc = json.loads(parsed_path.read_text(encoding="utf-8"))
        assert isinstance(doc, dict), "Workflow root must be a mapping"
        triggers = doc.get("on") if "on" in doc else doc.get("true")
        assert isinstance(triggers, dict), f"Missing 'on' triggers mapping: {doc.keys()}"

        # Must NOT contain scheduled cron runs
        assert "schedule" not in triggers, "release.yml must never enable scheduled cron triggers"

        push_cfg = triggers.get("push") or {}
        assert push_cfg.get("tags") == ["v*"], f"Expected push.tags == ['v*'], got {push_cfg}"

        dispatch_cfg = triggers.get("workflow_dispatch") or {}
        inputs = dispatch_cfg.get("inputs") or {}
        assert "prerelease" not in inputs, "Manual prerelease checkbox input must be removed to prevent human mismatch"
        assert set(inputs.keys()) == {"channel", "tag", "draft"}, f"Unexpected workflow_dispatch inputs: {inputs.keys()}"

        channel_input = inputs["channel"]
        assert channel_input.get("type") == "choice", f"channel input must be choice: {channel_input}"
        assert channel_input.get("default") == "stable", f"channel default must be stable: {channel_input}"
        assert channel_input.get("options") == ["stable", "rc", "beta", "alpha", "nightly"], (
            f"channel options must be exact 5-stage list: {channel_input.get('options')}"
        )

        steps = doc["jobs"]["release"]["steps"]
        step_by_name = {s.get("name"): s for s in steps if isinstance(s, dict)}
        meta_step = next(s for s in steps if s.get("id") == "meta")
        verify_step = step_by_name["Run 5-stage verification pipeline and build Universal DMG"]
        notes_step = step_by_name["Generate bilingual release notes"]
        publish_step = step_by_name["Publish GitHub Release"]

        verify_run = verify_step["run"]
        assert 'RELEASE_VERSION="${RELEASE_TAG#v}"' in verify_run, "verify_all.sh invocation must inject RELEASE_VERSION"
        assert 'RELEASE_CHANNEL="${RELEASE_CHANNEL}"' in verify_run, "verify_all.sh invocation must inject RELEASE_CHANNEL"
        assert "bash scripts/verify_all.sh --dmg --universal" in verify_run
        assert "HimalayaReleaseVersion" in verify_run, "verify step must check Info.plist HimalayaReleaseVersion"
        assert "HimalayaReleaseChannel" in verify_run, "verify step must check Info.plist HimalayaReleaseChannel"

        publish_run = publish_step["run"]
        assert "--latest=true" in publish_run and "--latest=false" in publish_run, (
            "Publish step must explicitly pass --latest=true / --latest=false"
        )
        assert "gh release edit" in publish_run and "gh release create" in publish_run

        meta_out.write_text(meta_step["run"], encoding="utf-8")
        notes_out.write_text(notes_step["run"], encoding="utf-8")
        """

        let inspectRes = try runProcess(
            executable: "/usr/bin/python3",
            arguments: ["-c", yamlInspector, parsedJSONPath.path, metaScriptPath.path, notesScriptPath.path]
        )
        #expect(inspectRes.exitCode == 0, "YAML contract inspection failed: \(inspectRes.combinedOutput)")

        // Behavioral verification of `meta` step across workflow_dispatch & push.tags in an isolated git repo
        let repoDir = tempDir.appendingPathComponent("repo", isDirectory: true)
        try initIsolatedGitRepo(at: repoDir, marketingVersion: "0.13.0", buildNumber: 130)

        func runMetaStep(
            eventName: String,
            channel: String = "",
            tag: String = "",
            draft: String = "false",
            refType: String = "branch",
            refName: String = "main"
        ) throws -> (output: CommandOutput, githubOutputs: [String: String]) {
            let ghOut = tempDir.appendingPathComponent("gh-out-\(UUID().uuidString).txt")
            try Data().write(to: ghOut)
            let res = try runProcess(
                executable: "/bin/bash",
                arguments: [metaScriptPath.path],
                currentDirectory: repoDir,
                environmentOverrides: [
                    "INPUT_CHANNEL": channel,
                    "INPUT_TAG": tag,
                    "INPUT_DRAFT": draft,
                    "EVENT_NAME": eventName,
                    "REF_TYPE": refType,
                    "REF_NAME": refName,
                    "GITHUB_OUTPUT": ghOut.path
                ]
            )
            let parsed = (try? parseKeyValueOutputFile(at: ghOut)) ?? [:]
            return (res, parsed)
        }

        // 1. workflow_dispatch auto-tag for all 5 channels
        let stableAuto = try runMetaStep(eventName: "workflow_dispatch", channel: "stable")
        #expect(stableAuto.output.exitCode == 0, Comment(rawValue: stableAuto.output.combinedOutput))
        #expect(stableAuto.githubOutputs["release_tag"] == "v0.13.0")
        #expect(stableAuto.githubOutputs["release_version"] == "0.13.0")
        #expect(stableAuto.githubOutputs["release_channel"] == "stable")
        #expect(stableAuto.githubOutputs["is_prerelease"] == "false")
        #expect(stableAuto.githubOutputs["is_latest"] == "true")
        #expect(stableAuto.githubOutputs["is_draft"] == "false")

        // Stable draft must never mark latest=true (GitHub API rejects make_latest=true on drafts)
        let stableDraft = try runMetaStep(eventName: "workflow_dispatch", channel: "stable", draft: "true")
        #expect(stableDraft.output.exitCode == 0)
        #expect(stableDraft.githubOutputs["is_prerelease"] == "false")
        #expect(stableDraft.githubOutputs["is_latest"] == "false")
        #expect(stableDraft.githubOutputs["is_draft"] == "true")

        // Seed existing beta tags .1 and .9 to prove numeric sequence resolution (.10, not .2)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.13.0-beta.1"], currentDirectory: repoDir).exitCode == 0)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.13.0-beta.9"], currentDirectory: repoDir).exitCode == 0)

        let betaAuto = try runMetaStep(eventName: "workflow_dispatch", channel: "beta")
        #expect(betaAuto.output.exitCode == 0, Comment(rawValue: betaAuto.output.combinedOutput))
        #expect(betaAuto.githubOutputs["release_tag"] == "v0.13.0-beta.10")
        #expect(betaAuto.githubOutputs["release_version"] == "0.13.0-beta.10")
        #expect(betaAuto.githubOutputs["release_channel"] == "beta")
        #expect(betaAuto.githubOutputs["is_prerelease"] == "true")
        #expect(betaAuto.githubOutputs["is_latest"] == "false")

        let alphaAuto = try runMetaStep(eventName: "workflow_dispatch", channel: "alpha")
        #expect(alphaAuto.output.exitCode == 0)
        #expect(alphaAuto.githubOutputs["release_tag"] == "v0.13.0-alpha.1")
        #expect(alphaAuto.githubOutputs["is_prerelease"] == "true")
        #expect(alphaAuto.githubOutputs["is_latest"] == "false")

        let rcAuto = try runMetaStep(eventName: "workflow_dispatch", channel: "rc")
        #expect(rcAuto.output.exitCode == 0)
        #expect(rcAuto.githubOutputs["release_tag"] == "v0.13.0-rc.1")
        #expect(rcAuto.githubOutputs["is_prerelease"] == "true")
        #expect(rcAuto.githubOutputs["is_latest"] == "false")

        let nightlyAuto = try runMetaStep(eventName: "workflow_dispatch", channel: "nightly")
        #expect(nightlyAuto.output.exitCode == 0, Comment(rawValue: nightlyAuto.output.combinedOutput))
        let nightlyTag = try #require(nightlyAuto.githubOutputs["release_tag"])
        #expect(nightlyTag.hasPrefix("v0.13.0-nightly.") && nightlyTag.hasSuffix(".1"))
        #expect(nightlyAuto.githubOutputs["is_prerelease"] == "true")
        #expect(nightlyAuto.githubOutputs["is_latest"] == "false")

        // 2. Fail-closed conflict rejection when explicit tag disagrees with selected channel or version.env
        let conflictStableWithBetaTag = try runMetaStep(
            eventName: "workflow_dispatch",
            channel: "stable",
            tag: "v0.13.0-beta.1"
        )
        #expect(conflictStableWithBetaTag.output.exitCode != 0)

        let conflictBetaWithStableTag = try runMetaStep(
            eventName: "workflow_dispatch",
            channel: "beta",
            tag: "v0.13.0"
        )
        #expect(conflictBetaWithStableTag.output.exitCode != 0)

        let conflictWrongBaseVersion = try runMetaStep(
            eventName: "workflow_dispatch",
            channel: "stable",
            tag: "v0.14.0"
        )
        #expect(conflictWrongBaseVersion.output.exitCode != 0)

        // 3. push.tags automatic channel & latest/prerelease classification + malformed tag rejection
        let pushNightly = try runMetaStep(
            eventName: "push",
            refType: "tag",
            refName: "v0.13.0-nightly.20261208.2"
        )
        #expect(pushNightly.output.exitCode == 0, Comment(rawValue: pushNightly.output.combinedOutput))
        #expect(pushNightly.githubOutputs["release_channel"] == "nightly")
        #expect(pushNightly.githubOutputs["is_prerelease"] == "true")
        #expect(pushNightly.githubOutputs["is_latest"] == "false")

        let pushInvalidDate = try runMetaStep(
            eventName: "push",
            refType: "tag",
            refName: "v0.13.0-nightly.20260230.1"
        )
        #expect(pushInvalidDate.output.exitCode != 0)

        // 4. Behavioral verification of bilingual release notes generator (stable vs prerelease notice)
        let buildDir = repoDir.appendingPathComponent("build", isDirectory: true)
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)

        func renderNotes(tag: String, releaseVersion: String, channel: String) throws -> String {
            let res = try runProcess(
                executable: "/bin/bash",
                arguments: [notesScriptPath.path],
                currentDirectory: repoDir,
                environmentOverrides: [
                    "APP_NAME": "Himalaya",
                    "RELEASE_TAG": tag,
                    "RELEASE_VERSION": releaseVersion,
                    "RELEASE_CHANNEL": channel,
                    "MARKETING_VERSION": "0.13.0",
                    "BUILD_NUMBER": "130",
                    "MACOS_MIN_VERSION": "14.0",
                    "ARCH": "universal",
                    "DMG_NAME": "Himalaya-\(tag)-macos-universal.dmg",
                    "SHA_NAME": "Himalaya-\(tag)-macos-universal.dmg.sha256",
                    "DMG_SHA256": String(repeating: "a", count: 64),
                    "DMG_SIZE": "12M",
                    "GIT_SHA_SHORT": "a2e7d02",
                    "GIT_SHA_FULL": "a2e7d02000000000000000000000000000000000",
                    "REPO_URL": "https://github.com/admax12959/Himalaya",
                    "RUN_ID": "42",
                    "RUN_ATTEMPT": "1"
                ]
            )
            #expect(res.exitCode == 0, Comment(rawValue: res.combinedOutput))
            return try String(contentsOf: buildDir.appendingPathComponent("release-notes.md"), encoding: .utf8)
        }

        let stableNotes = try renderNotes(tag: "v0.13.0", releaseVersion: "0.13.0", channel: "stable")
        #expect(stableNotes.contains("**Release Channel / 发布通道** | **Stable**"))
        #expect(!stableNotes.contains("Prerelease Notice"))

        let betaNotes = try renderNotes(tag: "v0.13.0-beta.2", releaseVersion: "0.13.0-beta.2", channel: "beta")
        #expect(betaNotes.contains("**Release Channel / 发布通道** | **Beta**"))
        #expect(betaNotes.contains("试验性预发布版本提示 / Prerelease Notice (`Beta`)"))
        #expect(betaNotes.contains("HimalayaReleaseVersion: 0.13.0-beta.2"))
    }

    // MARK: - 2. Local Release Helper `scripts/cut_release.sh`

    @Test("scripts/cut_release.sh computes deterministic tags across all 5 channels, defaults to safe dry-run, rejects conflicts fail-closed, and updates version.env only with --apply")
    func cutReleaseDryRunAndApplyAcrossAllFiveChannels() throws {
        let tempRepo = try makeIsolatedTempDirectory(prefix: "himalaya-cut-release")
        defer { try? FileManager.default.removeItem(at: tempRepo) }

        try initIsolatedGitRepo(at: tempRepo, marketingVersion: "0.12.0", buildNumber: 120)
        let cutScript = tempRepo.appendingPathComponent("scripts/cut_release.sh").path
        let versionEnvURL = tempRepo.appendingPathComponent("version.env")
        let initialVersionEnv = try String(contentsOf: versionEnvURL, encoding: .utf8)

        // Tag v0.12.0 as already released: ANY cut (stable OR prerelease) against 0.12.0 without bumping --version must fail-closed!
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.12.0"], currentDirectory: tempRepo).exitCode == 0)

        for channel in ["stable", "rc", "beta", "alpha", "nightly"] {
            let conflictRes = try runProcess(
                executable: "/bin/bash",
                arguments: [cutScript, "--channel", channel, "--dry-run"],
                currentDirectory: tempRepo
            )
            #expect(conflictRes.exitCode != 0, "Expected fail-closed rejection on already-released 0.12.0 for channel \(channel)")
        }

        // Fixed UTC timestamp: 2026-12-08T00:00:00Z == 1796688000
        let dec08Epoch = "1796688000"
        let dec07Epoch = "1796601600"

        // 1. Nightly channel (default dry-run, no --dry-run flag needed)
        let nightly1 = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "nightly", "--version", "0.13.0"],
            currentDirectory: tempRepo,
            environmentOverrides: ["SOURCE_DATE_EPOCH": dec08Epoch]
        )
        #expect(nightly1.exitCode == 0, Comment(rawValue: nightly1.combinedOutput))
        #expect(nightly1.stdout.contains("Next Tag:                   v0.13.0-nightly.20261208.1"))
        #expect(nightly1.stdout.contains("GitHub prerelease:          true"))
        #expect(nightly1.stdout.contains("GitHub latest:              false"))
        #expect(nightly1.stdout.contains("gh workflow run release.yml"))
        #expect(nightly1.stdout.contains("git tag -a v0.13.0-nightly.20261208.1"))
        #expect(try String(contentsOf: versionEnvURL, encoding: .utf8) == initialVersionEnv, "Default dry-run must never mutate version.env")

        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.13.0-nightly.20261208.1"], currentDirectory: tempRepo).exitCode == 0)

        let nightly2 = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "nightly", "--version", "0.13.0", "--dry-run", "--dispatch"],
            currentDirectory: tempRepo,
            environmentOverrides: ["SOURCE_DATE_EPOCH": dec08Epoch]
        )
        #expect(nightly2.exitCode == 0, Comment(rawValue: nightly2.combinedOutput))
        #expect(nightly2.stdout.contains("Next Tag:                   v0.13.0-nightly.20261208.2"))
        #expect(nightly2.stdout.contains("Option A (Recommended — GitHub Actions workflow_dispatch):"))

        // Clock-skew nightly date regression (20261207 < existing 20261208) must fail-closed
        let nightlyClockRegression = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "nightly", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo,
            environmentOverrides: ["SOURCE_DATE_EPOCH": dec07Epoch]
        )
        #expect(nightlyClockRegression.exitCode != 0)

        // 2. Alpha channel + stage monotonicity check
        let alpha1 = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "alpha", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo
        )
        #expect(alpha1.exitCode == 0, Comment(rawValue: alpha1.combinedOutput))
        #expect(alpha1.stdout.contains("Next Tag:                   v0.13.0-alpha.1"))
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.13.0-alpha.1"], currentDirectory: tempRepo).exitCode == 0)

        // Once alpha exists for 0.13.0, regressing back to nightly on 0.13.0 must fail-closed
        let regressNightlyAfterAlpha = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "nightly", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo,
            environmentOverrides: ["SOURCE_DATE_EPOCH": dec08Epoch]
        )
        #expect(regressNightlyAfterAlpha.exitCode != 0)

        // 3. Beta channel with multi-digit sequence (.9 -> .10)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.13.0-beta.1"], currentDirectory: tempRepo).exitCode == 0)
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.13.0-beta.9"], currentDirectory: tempRepo).exitCode == 0)
        let beta10 = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "beta", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo
        )
        #expect(beta10.exitCode == 0, Comment(rawValue: beta10.combinedOutput))
        #expect(beta10.stdout.contains("Next Tag:                   v0.13.0-beta.10"))

        let regressAlphaAfterBeta = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "alpha", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo
        )
        #expect(regressAlphaAfterBeta.exitCode != 0)

        // 4. RC channel
        let rc1 = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "rc", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo
        )
        #expect(rc1.exitCode == 0, Comment(rawValue: rc1.combinedOutput))
        #expect(rc1.stdout.contains("Next Tag:                   v0.13.0-rc.1"))
        #expect(try runProcess(executable: "/usr/bin/git", arguments: ["tag", "v0.13.0-rc.1"], currentDirectory: tempRepo).exitCode == 0)

        let regressBetaAfterRC = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "beta", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo
        )
        #expect(regressBetaAfterRC.exitCode != 0)

        // 5. Stable channel finalizing 0.13.0
        let stableCut = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "stable", "--version", "0.13.0", "--dry-run"],
            currentDirectory: tempRepo
        )
        #expect(stableCut.exitCode == 0, Comment(rawValue: stableCut.combinedOutput))
        #expect(stableCut.stdout.contains("Next Tag:                   v0.13.0"))
        #expect(stableCut.stdout.contains("GitHub prerelease:          false"))
        #expect(stableCut.stdout.contains("GitHub latest:              true"))
        #expect(try String(contentsOf: versionEnvURL, encoding: .utf8) == initialVersionEnv)

        // Invalid CLI / SemVer / downgrade flags must fail-closed
        let invalidInvocations: [[String]] = [
            ["--dry-run"],
            ["--channel", "canary", "--version", "0.13.0"],
            ["--channel", "stable", "--version", "v0.13.0"],
            ["--channel", "beta", "--version", "0.13.0-beta.1"],
            ["--channel", "stable", "--version", "0.13.0.1"],
            ["--channel", "stable", "--version", "0.11.9"],
            ["--channel", "stable", "--version", "0.13.0", "--build", "119"],
            ["--channel", "stable", "--version", "0.13.0", "--dry-run", "--apply"]
        ]
        for args in invalidInvocations {
            let res = try runProcess(
                executable: "/bin/bash",
                arguments: [cutScript] + args,
                currentDirectory: tempRepo
            )
            #expect(res.exitCode != 0, "Expected non-zero exit for invalid args: \(args)")
        }

        // Explicit --apply updates local version.env atomically without creating tags or touching remotes
        let tagsBeforeApply = try runProcess(executable: "/usr/bin/git", arguments: ["tag", "-l"], currentDirectory: tempRepo).stdout
        let applyRes = try runProcess(
            executable: "/bin/bash",
            arguments: [cutScript, "--channel", "rc", "--version", "0.13.0", "--build", "130", "--apply"],
            currentDirectory: tempRepo
        )
        #expect(applyRes.exitCode == 0, Comment(rawValue: applyRes.combinedOutput))
        #expect(applyRes.stdout.contains("Next Tag:                   v0.13.0-rc.2"))
        let updatedEnv = try String(contentsOf: versionEnvURL, encoding: .utf8)
        #expect(updatedEnv.contains("MARKETING_VERSION=\"0.13.0\""))
        #expect(updatedEnv.contains("BUILD_NUMBER=\"130\""))
        let tagsAfterApply = try runProcess(executable: "/usr/bin/git", arguments: ["tag", "-l"], currentDirectory: tempRepo).stdout
        #expect(tagsAfterApply == tagsBeforeApply, "--apply must only update version.env and never auto-tag or push")
    }

    // MARK: - 3. `scripts/bundle.sh` & `scripts/verify_all.sh` Info.plist Metadata Contract

    @Test("scripts/bundle.sh and scripts/verify_all.sh stamp and validate HimalayaReleaseVersion and HimalayaReleaseChannel while keeping CFBundleShortVersionString 3-part pure")
    func bundleAndVerifyScriptsStampAndValidateReleaseMetadata() throws {
        let tempRoot = try makeIsolatedTempDirectory(prefix: "himalaya-bundle-contract")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let scriptsDir = tempRoot.appendingPathComponent("scripts", isDirectory: true)
        let mockBinDir = tempRoot.appendingPathComponent("mock_bin", isDirectory: true)
        let mockBuildOut = tempRoot.appendingPathComponent("mock_swift_bin", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockBinDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockBuildOut, withIntermediateDirectories: true)

        for scriptName in ["bundle.sh", "verify_all.sh"] {
            let src = repoRoot.appendingPathComponent("scripts/\(scriptName)")
            let dst = scriptsDir.appendingPathComponent(scriptName)
            try FileManager.default.copyItem(at: src, to: dst)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst.path)
        }
        try Data("# mock icon generator\n".utf8).write(to: scriptsDir.appendingPathComponent("generate_icon.swift"))

        let versionEnv = """
        APP_NAME="Himalaya"
        BUNDLE_ID="dev.himalaya.macos"
        MARKETING_VERSION="0.13.0"
        BUILD_NUMBER="130"
        MACOS_MIN_VERSION="14.0"
        """
        try Data((versionEnv + "\n").utf8).write(to: tempRoot.appendingPathComponent("version.env"))

        // Compile a tiny native Mach-O stub matching `uname -m` so lipo -archs + TN2206 codesign run for real
        let stubC = tempRoot.appendingPathComponent("stub.c")
        try Data("int main(void) { return 0; }\n".utf8).write(to: stubC)
        let clangRes = try runProcess(
            executable: "/usr/bin/clang",
            arguments: [stubC.path, "-o", mockBuildOut.appendingPathComponent("Himalaya").path]
        )
        #expect(clangRes.exitCode == 0, Comment(rawValue: clangRes.combinedOutput))
        let mockSwiftScript = """
        #!/usr/bin/env bash
        set -euo pipefail
        if [[ "${1:-}" == *"generate_icon.swift" ]]; then
            ICON_DIR="$2"
            mkdir -p "${ICON_DIR}"
            touch "${ICON_DIR}/Himalaya.icns" "${ICON_DIR}/menubar-18.png" "${ICON_DIR}/menubar-36.png" "${ICON_DIR}/menubar-54.png"
            exit 0
        fi
        if [[ "${1:-}" == "build" ]]; then
            for arg in "$@"; do
                if [[ "$arg" == "--show-bin-path" ]]; then
                    echo "\(mockBuildOut.path)"
                    exit 0
                fi
            done
            exit 0
        fi
        echo "Unexpected mock swift invocation: $*" >&2
        exit 1
        """
        let mockSwiftURL = mockBinDir.appendingPathComponent("swift")
        try Data(mockSwiftScript.utf8).write(to: mockSwiftURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSwiftURL.path)

        let basePath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let isolatedPath = "\(mockBinDir.path):\(basePath)"
        let bundleScriptPath = scriptsDir.appendingPathComponent("bundle.sh").path
        let verifyScriptPath = scriptsDir.appendingPathComponent("verify_all.sh").path
        let plistURL = tempRoot.appendingPathComponent("build/Himalaya.app/Contents/Info.plist")

        let validCases: [(releaseVersion: String?, explicitChannel: String?, expectedVersion: String, expectedChannel: String)] = [
            (nil, nil, "0.13.0", "stable"),
            ("0.13.0", "stable", "0.13.0", "stable"),
            ("0.13.0-rc.2", nil, "0.13.0-rc.2", "rc"),
            ("0.13.0-beta.1", nil, "0.13.0-beta.1", "beta"),
            ("0.13.0-alpha.4", "alpha", "0.13.0-alpha.4", "alpha"),
            ("0.13.0-nightly.20261208.3", nil, "0.13.0-nightly.20261208.3", "nightly")
        ]

        for testCase in validCases {
            var overrides: [String: String] = ["PATH": isolatedPath]
            var removed: Set<String> = ["RELEASE_VERSION", "RELEASE_CHANNEL", "ARCHES"]
            if let rv = testCase.releaseVersion {
                overrides["RELEASE_VERSION"] = rv
                removed.remove("RELEASE_VERSION")
            }
            if let rc = testCase.explicitChannel {
                overrides["RELEASE_CHANNEL"] = rc
                removed.remove("RELEASE_CHANNEL")
            }

            let res = try runProcess(
                executable: "/bin/bash",
                arguments: [bundleScriptPath],
                currentDirectory: tempRoot,
                environmentOverrides: overrides,
                removingEnvironmentKeys: removed
            )
            #expect(res.exitCode == 0, "bundle.sh failed for \(testCase): \(res.combinedOutput)")

            let plistData = try Data(contentsOf: plistURL)
            let plistObj = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
            let plist = try #require(plistObj as? [String: Any])

            #expect(plist["CFBundleShortVersionString"] as? String == "0.13.0")
            #expect(plist["CFBundleVersion"] as? String == "130")
            #expect(plist["HimalayaReleaseVersion"] as? String == testCase.expectedVersion)
            #expect(plist["HimalayaReleaseChannel"] as? String == testCase.expectedChannel)

            let parsedSemVer = try #require(AppSemanticVersion(parsing: testCase.expectedVersion))
            #expect(parsedSemVer.description == testCase.expectedVersion)
        }

        // Fail-closed validation on both bundle.sh and verify_all.sh
        let invalidEnvCases: [[String: String]] = [
            ["RELEASE_VERSION": "0.14.0"],
            ["RELEASE_VERSION": "v0.13.0"],
            ["RELEASE_VERSION": "0.13.0-beta.01"],
            ["RELEASE_VERSION": "0.13.0-canary.1"],
            ["RELEASE_VERSION": "0.13.0-nightly.20260230.1"],
            ["RELEASE_VERSION": "0.13.0-beta.1", "RELEASE_CHANNEL": "stable"],
            ["RELEASE_VERSION": "0.13.0", "RELEASE_CHANNEL": "beta"]
        ]

        for badEnv in invalidEnvCases {
            var overrides = badEnv
            overrides["PATH"] = isolatedPath
            var removed: Set<String> = ["RELEASE_VERSION", "RELEASE_CHANNEL"]
            for key in badEnv.keys {
                removed.remove(key)
            }

            let bundleFail = try runProcess(
                executable: "/bin/bash",
                arguments: [bundleScriptPath],
                currentDirectory: tempRoot,
                environmentOverrides: overrides,
                removingEnvironmentKeys: removed
            )
            #expect(bundleFail.exitCode != 0, "bundle.sh must fail-closed for \(badEnv)")

            let verifyFail = try runProcess(
                executable: "/bin/bash",
                arguments: [verifyScriptPath],
                currentDirectory: tempRoot,
                environmentOverrides: overrides,
                removingEnvironmentKeys: removed
            )
            #expect(verifyFail.exitCode != 0, "verify_all.sh must fail-closed upfront for \(badEnv)")
        }

        // Static check that verify_all.sh forwards RELEASE_VERSION / RELEASE_CHANNEL and validates Info.plist via PlistBuddy
        let verifySource = try String(contentsOf: repoRoot.appendingPathComponent("scripts/verify_all.sh"), encoding: .utf8)
        #expect(verifySource.contains("RELEASE_VERSION=\"${EXPECTED_RELEASE_VERSION}\""))
        #expect(verifySource.contains("RELEASE_CHANNEL=\"${EXPECTED_RELEASE_CHANNEL}\""))
        #expect(verifySource.contains("Print :HimalayaReleaseVersion"))
        #expect(verifySource.contains("Print :HimalayaReleaseChannel"))
    }
}
