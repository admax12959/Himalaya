import Foundation
import Testing
import HimalayaInfra

@Suite("Architecture, Privacy, Host Safety & App-Wide Design Contracts")
struct ArchitectureAndSafetyContractTests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func swiftFilesRecursively(in relativePath: String) throws -> [URL] {
        let dir = repoRoot.appendingPathComponent(relativePath).resolvingSymlinksInPath()
        let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var result: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "swift" {
                result.append(url)
            }
        }
        #expect(!result.isEmpty, "Anti-vacuous-truth guard: expected >= 1 Swift file under \(relativePath)")
        return result.sorted { $0.path < $1.path }
    }

    private func nonCommentLines(in source: String) -> [(lineNumber: Int, text: String)] {
        source.components(separatedBy: .newlines).enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("*") {
                return nil
            }
            return (index + 1, line)
        }
    }

    private func scriptFilesRecursively() throws -> [URL] {
        let dir = repoRoot.appendingPathComponent("scripts").resolvingSymlinksInPath()
        let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var result: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "sh" || url.pathExtension == "swift" {
                result.append(url)
            }
        }
        #expect(!result.isEmpty, "Anti-vacuous-truth guard: expected >= 1 script under scripts/")
        return result.sorted { $0.path < $1.path }
    }

    private func nonCommentShellLines(in source: String) -> [(lineNumber: Int, text: String)] {
        source.components(separatedBy: .newlines).enumerated().compactMap { index, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                return nil
            }
            return (index + 1, line)
        }
    }

    /// Extracts the balanced `{ ... }` block starting at the first `{` at or after `searchStart`,
    /// ignoring braces inside string literals and `//` or `/* ... */` comments.
    private func extractBalancedBraces(in source: String, from searchStart: String.Index) -> (body: String, end: String.Index)? {
        let chars = Array(source[searchStart...])
        var idx = 0
        var depth = 0
        var bodyStartOffset: Int?
        var inString = false
        var inLineComment = false
        var inBlockComment = false

        while idx < chars.count {
            let ch = chars[idx]
            let next: Character? = (idx + 1 < chars.count) ? chars[idx + 1] : nil

            if inLineComment {
                if ch == "\n" { inLineComment = false }
                idx += 1
                continue
            }
            if inBlockComment {
                if ch == "*", next == "/" {
                    inBlockComment = false
                    idx += 2
                    continue
                }
                idx += 1
                continue
            }
            if inString {
                if ch == "\\" {
                    idx += 2
                    continue
                }
                if ch == "\"" {
                    inString = false
                }
                idx += 1
                continue
            }

            if ch == "/", next == "/" {
                inLineComment = true
                idx += 2
                continue
            }
            if ch == "/", next == "*" {
                inBlockComment = true
                idx += 2
                continue
            }
            if ch == "\"" {
                inString = true
                idx += 1
                continue
            }

            if ch == "{" {
                if depth == 0 {
                    bodyStartOffset = idx
                }
                depth += 1
            } else if ch == "}" {
                if depth > 0 {
                    depth -= 1
                    if depth == 0, let startOffset = bodyStartOffset {
                        let startIdx = source.index(searchStart, offsetBy: startOffset)
                        let endIdx = source.index(searchStart, offsetBy: idx + 1)
                        return (String(source[startIdx..<endIdx]), endIdx)
                    }
                }
            }
            idx += 1
        }
        return nil
    }

    private func extractStructDeclarations(in source: String) throws -> [(name: String, body: String)] {
        let structDeclRegex = try NSRegularExpression(pattern: #"\bstruct\s+([A-Za-z_][A-Za-z0-9_]*)\b"#)
        let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)
        var results: [(name: String, body: String)] = []
        for match in structDeclRegex.matches(in: source, range: nsRange) {
            guard let nameRange = Range(match.range(at: 1), in: source),
                  let fullRange = Range(match.range, in: source),
                  let block = extractBalancedBraces(in: source, from: fullRange.upperBound)
            else {
                continue
            }
            results.append((String(source[nameRange]), block.body))
        }
        return results
    }

    private func relativePath(of url: URL) -> String {
        let resolvedRoot = repoRoot.resolvingSymlinksInPath().path + "/"
        return url.resolvingSymlinksInPath().path.replacingOccurrences(of: resolvedRoot, with: "")
    }

    // MARK: - 1. Module-Agnostic Shell

    @Test("Shell layer never hardcodes business feature ViewModels or ModuleViews")
    func verifyModuleAgnosticShell() throws {
        let shellFiles = try swiftFilesRecursively(in: "Sources/HimalayaApp/Shell")
        #expect(!shellFiles.isEmpty)

        let forbiddenSymbols = [
            "ProxyHubViewModel",
            "ProxyHubModuleView",
            "AntigravityViewModel",
            "AntigravityModuleView",
            "UsageViewModel",
            "UsageModuleView",
            "LogsViewModel",
            "LogsModuleView",
            "ComputeViewModel",
            "ComputeModuleView",
            "AppUpdateViewModel",
            "SettingsModuleView"
        ]

        var violations: [String] = []
        for file in shellFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (lineNo, line) in nonCommentLines(in: source) {
                for symbol in forbiddenSymbols where line.contains(symbol) {
                    violations.append("\(rel):\(lineNo): references \(symbol)")
                }
            }
        }

        #expect(
            violations.isEmpty,
            "Shell must remain module-agnostic (attach features via WorkspaceModule only): \(violations.joined(separator: "; "))"
        )
    }

    // MARK: - 2. ProxyConfig Single Source of Truth

    @Test("Downstream feature views do not own duplicate ProxyConfig state or external proxy cards")
    func verifyProxyConfigSingleSourceOfTruth() throws {
        let downstreamDirs = [
            "Sources/HimalayaApp/Features/Antigravity",
            "Sources/HimalayaApp/Features/Usage",
            "Sources/HimalayaApp/Features/Logs",
            "Sources/HimalayaApp/Features/Compute",
            "Sources/HimalayaApp/Features/Settings"
        ]
        let stateProxyRegex = try NSRegularExpression(pattern: #"@State\b.*\bProxyConfig\b"#)
        var violations: [String] = []

        for dir in downstreamDirs {
            for file in try swiftFilesRecursively(in: dir) {
                let source = try String(contentsOf: file, encoding: .utf8)
                let rel = relativePath(of: file)
                for (lineNo, line) in nonCommentLines(in: source) {
                    let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                    if stateProxyRegex.firstMatch(in: line, range: nsRange) != nil {
                        violations.append("\(rel):\(lineNo): owns local @State ProxyConfig")
                    }
                    if line.contains("ProxyHubExternalCard(") {
                        violations.append("\(rel):\(lineNo): duplicates ProxyHubExternalCard")
                    }
                }
            }
        }

        #expect(
            violations.isEmpty,
            "ProxyHubViewModel is the single source of truth for ProxyConfig: \(violations.joined(separator: "; "))"
        )
    }

    // MARK: - 3. Explicit State Machines & 7-Machine Formal Spec Sync

    @Test("ViewModels forbid loose lifecycle booleans and all 7 core state machines stay synced across Code, BFS, and TLA+")
    func verifyExplicitStateMachinesAndFormalSync() throws {
        let appFiles = try swiftFilesRecursively(in: "Sources/HimalayaApp")
        let vmFiles = appFiles.filter { $0.lastPathComponent.contains("ViewModel") }
        #expect(vmFiles.count >= 5)

        let looseBoolRegex = try NSRegularExpression(
            pattern: #"\bvar\s+(isLoading|isReady|hasError)\s*[:=]"#
        )
        let hoverBoolRegex = try NSRegularExpression(
            pattern: #"\bvar\s+(isTriggerHovered|isCardHovered)\b"#
        )

        var violations: [String] = []
        for file in vmFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (lineNo, line) in nonCommentLines(in: source) {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if looseBoolRegex.firstMatch(in: line, range: nsRange) != nil {
                    violations.append("\(rel):\(lineNo): loose lifecycle boolean flag")
                }
            }
        }

        let uiFiles = appFiles + (try swiftFilesRecursively(in: "Sources/HimalayaDesign"))
        for file in uiFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (lineNo, line) in nonCommentLines(in: source) {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if hoverBoolRegex.firstMatch(in: line, range: nsRange) != nil {
                    violations.append("\(rel):\(lineNo): loose hover boolean pair (use PopoverHoverPhase)")
                }
            }
        }

        #expect(
            violations.isEmpty,
            "Implicit boolean state machines are forbidden: \(violations.joined(separator: "; "))"
        )

        let coreMachines: [(name: String, tlaInit: String, tlaNext: String, tlaSpec: String)] = [
            ("LaunchGateMachine", "GateInit ==", "GateNext ==", "GateSpec =="),
            ("NetworkDiagnosticsMachine", "DiagInit ==", "DiagNext ==", "DiagSpec =="),
            ("AntigravityTargetLifecycleMachine", "TargetInit ==", "TargetNext ==", "TargetSpec =="),
            ("SidebarMachine", "SidebarInit ==", "SidebarNext ==", "SidebarSpec =="),
            ("AppPresentationPolicyMachine", "PresentationInit ==", "PresentationNext ==", "PresentationSpec =="),
            ("UsageTelemetryMachine", "UsageTelemetryInit ==", "UsageTelemetryNext ==", "UsageTelemetrySpec =="),
            ("PricingCatalogMachine", "PricingCatalogInit ==", "PricingCatalogNext ==", "PricingCatalogSpec =="),
            ("AppUpdateMachine", "AppUpdateInit ==", "AppUpdateNext ==", "AppUpdateSpec ==")
        ]
        let coreSources = try swiftFilesRecursively(in: "Sources/HimalayaCore")
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        let bfsSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Tests/HimalayaFormalTests/ExhaustiveBFSModelCheckerTests.swift"),
            encoding: .utf8
        )
        let tlaSource = try String(
            contentsOf: repoRoot.appendingPathComponent("specs/HimalayaMachines.tla"),
            encoding: .utf8
        )

        #expect(
            !tlaSource.contains("=> TRUE"),
            "Anti-vacuous-truth guard: specs/HimalayaMachines.tla must never contain vacuous `=> TRUE` tautologies"
        )
        for machine in coreMachines {
            #expect(
                coreSources.contains("enum \(machine.name)") || coreSources.contains("struct \(machine.name)"),
                "Missing \(machine.name) in HimalayaCore"
            )
            #expect(bfsSource.contains(machine.name), "Missing \(machine.name) in ExhaustiveBFSModelCheckerTests.swift")
            #expect(tlaSource.contains(machine.tlaInit), "Missing active TLA+ definition `\(machine.tlaInit)` for \(machine.name) in specs/HimalayaMachines.tla")
            #expect(tlaSource.contains(machine.tlaNext), "Missing active TLA+ definition `\(machine.tlaNext)` for \(machine.name) in specs/HimalayaMachines.tla")
            #expect(tlaSource.contains(machine.tlaSpec), "Missing active TLA+ definition `\(machine.tlaSpec)` for \(machine.name) in specs/HimalayaMachines.tla")
        }
        #expect(tlaSource.contains("CombinedInit =="), "Missing CombinedInit == in specs/HimalayaMachines.tla")
        #expect(tlaSource.contains("CombinedNext =="), "Missing CombinedNext == in specs/HimalayaMachines.tla")
        #expect(tlaSource.contains("CombinedSpec =="), "Missing CombinedSpec == in specs/HimalayaMachines.tla")

        // Verify Usage explicit UI & interaction total FSMs stay synced between HimalayaCore and UsageUIFSMFormalTests
        let implicitTlaSource = try String(
            contentsOf: repoRoot.appendingPathComponent("specs/HimalayaImplicitMachines.tla"),
            encoding: .utf8
        )
        #expect(
            !implicitTlaSource.contains("=> TRUE"),
            "Anti-vacuous-truth guard: specs/HimalayaImplicitMachines.tla must never contain vacuous `=> TRUE` tautologies"
        )
        let usageFormalSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Tests/HimalayaFormalTests/UsageUIFSMFormalTests.swift"),
            encoding: .utf8
        )
        let usageUIMachines = [
            "UsageNavigationMachine",
            "UsageScatterInteractionMachine",
            "UsageExploreGridLayoutMachine",
            "UsageCustomDateDraftMachine",
            "UsageDebouncedSearchMachine",
            "UsageHitstopConfirmationMachine",
            "UsageExportMachine"
        ]
        for machineName in usageUIMachines {
            #expect(
                coreSources.contains("enum \(machineName)") || coreSources.contains("struct \(machineName)"),
                "Missing explicit Usage UI FSM \(machineName) in HimalayaCore"
            )
            #expect(
                usageFormalSource.contains(machineName),
                "Missing exhaustive BFS formal verification for \(machineName) in UsageUIFSMFormalTests.swift"
            )
        }
    }

    // MARK: - 4. CFNetwork & SOCKS5h Anti-Bypass Static Invariants

    @Test("Sources enforce CFNetwork fail-closed proxyConfigurations and zero nw_parameters_create_secure_tcp disable sentinel")
    func verifyCFNetworkAndSocks5hAntiBypass() throws {
        let sourceFiles = try swiftFilesRecursively(in: "Sources")
        var proxyConfigFilesScanned = 0
        var violations: [String] = []

        for file in sourceFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            let codeLines = nonCommentLines(in: source)
            let codeOnly = codeLines.map(\.text).joined(separator: "\n")

            if codeOnly.contains("proxyConfigurations") {
                proxyConfigFilesScanned += 1
                if !codeOnly.contains("allowFailover = false") {
                    violations.append("\(rel): uses proxyConfigurations without allowFailover = false")
                }
                if !codeOnly.contains("waitsForConnectivity = false") {
                    violations.append("\(rel): uses proxyConfigurations without waitsForConnectivity = false")
                }
                if codeOnly.contains("allowFailover = true") {
                    violations.append("\(rel): sets allowFailover = true")
                }
            }

            for (lineNo, line) in codeLines {
                if line.contains("nw_parameters_create_secure_tcp") {
                    violations.append("\(rel):\(lineNo): forbidden nw_parameters_create_secure_tcp bridge")
                }
            }
        }

        #expect(
            proxyConfigFilesScanned >= 1,
            "Anti-vacuous-truth guard: expected >= 1 source file configuring URLSessionConfiguration.proxyConfigurations"
        )

        #expect(
            violations.isEmpty,
            "CFNetwork / SOCKS5h anti-bypass invariant violated: \(violations.joined(separator: "; "))"
        )
    }

    // MARK: - 5. Zero Repo PII & Private Logging Hygiene

    @Test("Repo contains zero host user paths, non-RFC5737 private/public IPs, or public logging of sensitive identifiers")
    func verifyZeroRepoPIIAndPrivateLoggingHygiene() throws {
        let hostHomePrefix = "/" + "Users" + "/"
        var filesToScanForHostPaths: [URL] = []
        filesToScanForHostPaths += try swiftFilesRecursively(in: "Sources")
        filesToScanForHostPaths += try swiftFilesRecursively(in: "Tests")

        let scannedScripts = try scriptFilesRecursively()
        filesToScanForHostPaths += scannedScripts

        let requiredDocs = ["README.md", "README.zh-CN.md", "AGENTS.md"]
        for doc in requiredDocs {
            let url = repoRoot.appendingPathComponent(doc)
            #expect(FileManager.default.fileExists(atPath: url.path), "Anti-vacuous-truth guard: missing expected doc \(doc)")
            filesToScanForHostPaths.append(url)
        }

        var pathViolations: [String] = []
        for file in filesToScanForHostPaths {
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (index, line) in content.components(separatedBy: .newlines).enumerated() {
                if line.contains(hostHomePrefix) {
                    pathViolations.append("\(rel):\(index + 1)")
                }
            }
        }
        #expect(
            pathViolations.isEmpty,
            "Host-specific user paths are forbidden in repo files: \(pathViolations.joined(separator: ", "))"
        )

        // Check for hardcoded non-RFC5737 IPv4 addresses in Sources/ and Tests/
        let ipv4Regex = try NSRegularExpression(pattern: #"(?<![0-9.])(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})(?![0-9.])"#)
        let allowedExactIPs: Set<String> = [
            "127.0.0.1", "0.0.0.0", "255.255.255.255",
            "1.1.1.1", "8.8.8.8",
            "127.0.0.0", "10.0.0.0", "172.16.0.0", "192.168.0.0", "169.254.0.0"
        ]
        let allowedPrefixes = ["192.0.2.", "198.51.100.", "203.0.113."]
        var ipViolations: [String] = []

        for file in (try swiftFilesRecursively(in: "Sources")) + (try swiftFilesRecursively(in: "Tests")) {
            if file.lastPathComponent == "ArchitectureAndSafetyContractTests.swift" { continue }
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (lineNo, line) in nonCommentLines(in: content) {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                for match in ipv4Regex.matches(in: line, range: nsRange) {
                    guard let range = Range(match.range(at: 1), in: line) else { continue }
                    let ip = String(line[range])
                    let octets = ip.split(separator: ".").compactMap { Int($0) }
                    guard octets.count == 4, octets.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { continue }
                    if octets[0] == 0 && ip != "0.0.0.0" {
                        continue // 4-component semver strings like "0.5.1.2"
                    }
                    if allowedExactIPs.contains(ip) || allowedPrefixes.contains(where: { ip.hasPrefix($0) }) {
                        continue
                    }
                    // Allow explicit RFC 1918/link-local unit tests for NoProxyMatcher CIDR rules
                    if rel.contains("CorePropertyTests.swift") || rel.contains("NoProxyMatcher") {
                        continue
                    }
                    ipViolations.append("\(rel):\(lineNo): \(ip)")
                }
            }
        }
        #expect(
            ipViolations.isEmpty,
            "Use RFC 5737 documentation IPs (192.0.2.x / 198.51.100.x / 203.0.113.x) or 127.0.0.1 instead of raw IPs: \(ipViolations.joined(separator: "; "))"
        )

        // os.Logger must never log sensitive identifiers with `privacy: .public` (multiline-safe scan)
        let sensitivePublicLogRegex = try NSRegularExpression(
            pattern: #"\\\([^)]*\b(convID|conversationID|sessionID|egressIP|publicIP|homeDirectory|homePath|brainDir|password|secret|apiKey|url\.path)\b[^)]*privacy:\s*\.public"#,
            options: [.dotMatchesLineSeparators]
        )
        var logViolations: [String] = []
        for file in try swiftFilesRecursively(in: "Sources") {
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            let codeOnly = nonCommentLines(in: content).map(\.text).joined(separator: "\n")
            let nsRange = NSRange(codeOnly.startIndex..<codeOnly.endIndex, in: codeOnly)
            for match in sensitivePublicLogRegex.matches(in: codeOnly, range: nsRange) {
                if let range = Range(match.range, in: codeOnly) {
                    let snippet = codeOnly[range].replacingOccurrences(of: "\n", with: " ")
                    logViolations.append("\(rel): \(snippet)")
                }
            }
        }
        #expect(
            logViolations.isEmpty,
            "Sensitive identifiers must use privacy: .private in os.Logger: \(logViolations.joined(separator: "; "))"
        )
    }

    // MARK: - 6. Hard Host Safety Red Lines in Code, Tests & Scripts

    @Test("Sources, Tests, and scripts/ never invoke launchctl, touch LaunchAgents, run indiscriminate pkill/killall, or touch host Antigravity.app")
    func verifyHostSafetyRedLinesInCodeAndTests() throws {
        let launchctlToken = "launch" + "ctl"
        let launchAgentsToken = "Launch" + "Agents"
        let hostAppToken = "Antigravity" + ".app"
        let hostRootAppPath = "/Applications/" + hostAppToken
        let hostHomeAppPath = "~/Applications/" + hostAppToken
        let hostRelAppPath = "Applications/" + hostAppToken
        let indiscriminateKillRegex = try NSRegularExpression(pattern: #"\b(pkill|killall)\b"#)

        let swiftTargets = (try swiftFilesRecursively(in: "Sources")) + (try swiftFilesRecursively(in: "Tests"))
        let allScripts = try scriptFilesRecursively()
        let shellScripts = allScripts.filter { $0.pathExtension == "sh" }
        let swiftScripts = allScripts.filter { $0.pathExtension == "swift" }
        #expect(shellScripts.count >= 5, "Anti-vacuous-truth guard: expected >= 5 shell scripts under scripts/")

        var launchdAndKillViolations: [String] = []
        for file in swiftTargets + swiftScripts {
            if file.lastPathComponent == "ArchitectureAndSafetyContractTests.swift" { continue }
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (lineNo, line) in nonCommentLines(in: content) {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if line.contains(launchctlToken) || line.contains(launchAgentsToken) {
                    launchdAndKillViolations.append("\(rel):\(lineNo): \(line.trimmingCharacters(in: .whitespaces))")
                }
                if indiscriminateKillRegex.firstMatch(in: line, range: nsRange) != nil {
                    let isNegativeSafetyAssertionInTest = rel.hasPrefix("Tests/")
                        && line.contains("#expect(!")
                        && line.contains(".contains(")
                    if !isNegativeSafetyAssertionInTest {
                        launchdAndKillViolations.append("\(rel):\(lineNo): forbidden pkill/killall: \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
            }
        }

        var scriptSafetyViolations: [String] = []
        for script in shellScripts {
            let content = try String(contentsOf: script, encoding: .utf8)
            let rel = relativePath(of: script)
            for (lineNo, line) in nonCommentShellLines(in: content) {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if line.contains(launchctlToken) || line.contains(launchAgentsToken) {
                    launchdAndKillViolations.append("\(rel):\(lineNo): \(line.trimmingCharacters(in: .whitespaces))")
                }
                if indiscriminateKillRegex.firstMatch(in: line, range: nsRange) != nil {
                    let isNegativeSafetyAssertionInTest = rel.hasPrefix("Tests/")
                        && line.contains("#expect(!")
                        && line.contains(".contains(")
                    if !isNegativeSafetyAssertionInTest {
                        launchdAndKillViolations.append("\(rel):\(lineNo): forbidden pkill/killall: \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
                if line.contains(hostRootAppPath) || line.contains(hostHomeAppPath) || line.contains(hostRelAppPath) {
                    scriptSafetyViolations.append("\(rel):\(lineNo): shell script touches host Antigravity.app path")
                }
                if script.lastPathComponent == "verify_all.sh" && line.contains("compile_and_run.sh") {
                    scriptSafetyViolations.append("\(rel):\(lineNo): verify_all.sh must not launch unsandboxed compile_and_run.sh")
                }
            }
        }

        let verifyScriptSource = try String(contentsOf: repoRoot.appendingPathComponent("scripts/verify_all.sh"), encoding: .utf8)
        let verifyExecLines = nonCommentShellLines(in: verifyScriptSource).map(\.text).joined(separator: "\n")
        if !verifyExecLines.contains("--cli-status")
            || !verifyExecLines.contains("--app-support-dir")
            || !verifyExecLines.contains("--skip-app-discovery")
        {
            scriptSafetyViolations.append("scripts/verify_all.sh: --cli-status must run isolated with --app-support-dir and --skip-app-discovery")
        }

        #expect(
            launchdAndKillViolations.isEmpty,
            "Sources, Tests, and scripts/ must never invoke launchctl, touch LaunchAgents, or run pkill/killall: \(launchdAndKillViolations.joined(separator: "; "))"
        )
        #expect(
            scriptSafetyViolations.isEmpty,
            "Verification & build scripts violated Host Safety isolation: \(scriptSafetyViolations.joined(separator: "; "))"
        )

        // Tests must never combine real host /Applications/Antigravity.app or ~/Applications/Antigravity.app with process execution, signaling, or mutation
        let dangerousTestOpPatterns: [(label: String, pattern: String)] = [
            ("Process(", #"(?<![A-Za-z0-9_])Process\("#),
            ("executableURL", #"\bexecutableURL\b"#),
            ("openApplication", #"\bopenApplication\b"#),
            ("launchApplication", #"\blaunchApplication\b"#),
            ("kill(", #"(?<![A-Za-z0-9_])kill\("#),
            ("terminate(", #"(?<![A-Za-z0-9_])terminate\("#),
            ("codesign", #"\bcodesign\b"#),
            ("removeItem", #"\bremoveItem\b"#),
            ("moveItem", #"\bmoveItem\b"#),
            ("replaceItem", #"\breplaceItem\b"#)
        ]
        let compiledDangerousOps = try dangerousTestOpPatterns.map {
            (label: $0.label, regex: try NSRegularExpression(pattern: $0.pattern))
        }
        var hostExecViolations: [String] = []
        for file in try swiftFilesRecursively(in: "Tests") {
            if file.lastPathComponent == "ArchitectureAndSafetyContractTests.swift" { continue }
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            let codeOnly = nonCommentLines(in: content).map(\.text).joined(separator: "\n")
            let referencesHostApp = codeOnly.contains(hostRootAppPath)
                || codeOnly.contains(hostHomeAppPath)
                || codeOnly.contains(hostRelAppPath)
            if referencesHostApp {
                let range = NSRange(codeOnly.startIndex..<codeOnly.endIndex, in: codeOnly)
                let matchedOps = compiledDangerousOps.compactMap { entry in
                    entry.regex.firstMatch(in: codeOnly, range: range) != nil ? entry.label : nil
                }
                if !matchedOps.isEmpty {
                    hostExecViolations.append("\(rel): references host Antigravity.app alongside \(matchedOps.joined(separator: ", "))")
                }
            }
        }
        #expect(
            hostExecViolations.isEmpty,
            "Tests must target ephemeral MockTarget.app in temp dirs, never real host Antigravity.app: \(hostExecViolations.joined(separator: "; "))"
        )
    }

    // MARK: - 7. App-Wide Design & Interaction Safety

    @Test("Sources/HimalayaApp enforces zero .brightness/Canvas/subpixel-offset/borderlessButton, unified SheetChrome, destructive safety, theme-backed logs, and StatusBar contract")
    func verifyAppWideDesignAndInteractionSafety() throws {
        let appFiles = try swiftFilesRecursively(in: "Sources/HimalayaApp")
        let canvasRegex = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])Canvas\s*[\(\{]"#)
        let subpixelOffsetRegex = try NSRegularExpression(pattern: #"\.offset\([^)]*(?:x|y):\s*-?\d+\.\d+"#)
        var styleViolations: [String] = []
        var sheetFilesScanned = 0
        var destructiveSitesScanned = 0

        for file in appFiles {
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (lineNo, line) in nonCommentLines(in: content) {
                let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if line.contains(".brightness(") {
                    styleViolations.append("\(rel):\(lineNo): forbidden .brightness(")
                }
                if canvasRegex.firstMatch(in: line, range: nsRange) != nil {
                    styleViolations.append("\(rel):\(lineNo): forbidden Canvas (DisplayLink SIGTRAP hazard)")
                }
                if line.contains(".menuStyle(.borderlessButton)") {
                    styleViolations.append("\(rel):\(lineNo): forbidden .menuStyle(.borderlessButton)")
                }
                if subpixelOffsetRegex.firstMatch(in: line, range: nsRange) != nil {
                    styleViolations.append("\(rel):\(lineNo): forbidden non-integer .offset")
                }
            }

            // Every modal *Sheet.swift must adopt HimalayaSheetChrome; UsageRequestDetailSheet.swift hosts in-page push UsageRequestDetailPageView with zero modal sheets
            if file.lastPathComponent == "UsageRequestDetailSheet.swift" {
                #expect(
                    content.contains("UsageRequestDetailPageView") && content.contains("UsageDetailBreadcrumbBar") && !content.contains(".sheet("),
                    "\(rel) must host in-page UsageRequestDetailPageView + UsageDetailBreadcrumbBar with zero modal .sheet( presentations"
                )
            } else if file.lastPathComponent.hasSuffix("Sheet.swift") {
                sheetFilesScanned += 1
                #expect(
                    content.contains("HimalayaSheetChrome("),
                    "\(rel) must adopt unified HimalayaSheetChrome"
                )
            }

            // Destructive buttons must never pair with .keyboardShortcut(.defaultAction)
            let lines = content.components(separatedBy: .newlines)
            for (idx, line) in lines.enumerated() where line.contains("HimalayaDestructiveButton") || line.contains("role: .destructive") {
                destructiveSitesScanned += 1
                let end = min(lines.count, idx + 12)
                let window = lines[idx..<end].joined(separator: "\n")
                if window.contains(".keyboardShortcut(.defaultAction)") {
                    styleViolations.append("\(rel):\(idx + 1): destructive button paired with .defaultAction shortcut")
                }
            }
        }

        let uiFiles = appFiles + (try swiftFilesRecursively(in: "Sources/HimalayaDesign"))
        var allStructBodies: [(name: String, body: String)] = []
        for file in uiFiles {
            let content = try String(contentsOf: file, encoding: .utf8)
            allStructBodies += try extractStructDeclarations(in: content)
        }

        // Build transitive set of View structs backed by HimalayaSheetChrome(
        var chromeBackedSheetTypes: Set<String> = []
        for decl in allStructBodies where decl.name != "HimalayaSheetChrome" && decl.body.contains("HimalayaSheetChrome(") {
            chromeBackedSheetTypes.insert(decl.name)
        }
        var didExpand = true
        while didExpand {
            didExpand = false
            for decl in allStructBodies where decl.name != "HimalayaSheetChrome" && !chromeBackedSheetTypes.contains(decl.name) {
                if chromeBackedSheetTypes.contains(where: { decl.body.contains("\($0)(") }) {
                    chromeBackedSheetTypes.insert(decl.name)
                    didExpand = true
                }
            }
        }

        let sheetCallRegex = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])\.sheet\s*\("#)
        var sheetCallSitesScanned = 0
        for file in uiFiles {
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            let nsRange = NSRange(content.startIndex..<content.endIndex, in: content)
            for match in sheetCallRegex.matches(in: content, range: nsRange) {
                guard let matchRange = Range(match.range, in: content) else { continue }
                let linePrefixStart = content[..<matchRange.lowerBound].lastIndex(of: "\n")
                    .map { content.index(after: $0) } ?? content.startIndex
                let linePrefix = content[linePrefixStart..<matchRange.lowerBound].trimmingCharacters(in: .whitespaces)
                if linePrefix.hasPrefix("//") || linePrefix.hasPrefix("*") || linePrefix.hasPrefix("/*") {
                    continue
                }
                let lineNo = content[..<matchRange.lowerBound].filter { $0 == "\n" }.count + 1
                sheetCallSitesScanned += 1

                guard let closure = extractBalancedBraces(in: content, from: matchRange.upperBound) else {
                    styleViolations.append("\(rel):\(lineNo): unable to parse .sheet(...) presentation closure")
                    continue
                }
                let adoptsChrome = closure.body.contains("HimalayaSheetChrome(")
                    || chromeBackedSheetTypes.contains(where: { closure.body.contains("\($0)(") })
                if !adoptsChrome {
                    styleViolations.append("\(rel):\(lineNo): .sheet(...) presentation must route through HimalayaSheetChrome")
                }
            }
        }

        #expect(sheetFilesScanned >= 2, "Anti-vacuous-truth guard: expected >= 2 *Sheet.swift files under Sources/HimalayaApp")
        #expect(sheetCallSitesScanned >= 2, "Anti-vacuous-truth guard: expected >= 2 .sheet( call sites across UI sources")
        #expect(destructiveSitesScanned >= 1, "Anti-vacuous-truth guard: expected >= 1 destructive control site under Sources/HimalayaApp")

        #expect(
            styleViolations.isEmpty,
            "App-wide visual/interaction safety contract violated: \(styleViolations.joined(separator: "; "))"
        )

        // LogStreamTableView must use theme tokens, never hardcoded sRGB literals
        let logTableSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Logs/LogStreamTableView.swift"),
            encoding: .utf8
        )
        #expect(!logTableSource.contains("srgbRed:"), "LogStreamTableView must derive palette from HimalayaTheme/HimalayaColor, not srgbRed literals")
        #expect(!logTableSource.contains("Color(red:"), "LogStreamTableView must not hardcode Color(red:)")

        // StatusBarController single-trigger leftMouseUp & immediate teardown on close
        let statusBarSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/App/StatusBarController.swift"),
            encoding: .utf8
        )
        #expect(statusBarSource.contains("sendAction(on: [.leftMouseUp])"))
        #expect(statusBarSource.contains("popover?.contentViewController = nil"))

        // Host Safety Red Line: AntigravityViewModel.handleApplicationWillTerminate must NEVER terminate launched processes
        let agVMSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Antigravity/AntigravityViewModel.swift"),
            encoding: .utf8
        )
        let willTermRange = try #require(
            agVMSource.range(of: "public func handleApplicationWillTerminate()"),
            "Missing AntigravityViewModel.handleApplicationWillTerminate()"
        )
        let willTermBlock = try #require(
            extractBalancedBraces(in: agVMSource, from: willTermRange.upperBound)?.body,
            "Unable to extract handleApplicationWillTerminate() body"
        )
        #expect(!willTermBlock.contains("stopManagedAppGracefully"))
        #expect(!willTermBlock.contains("stopSession"))
        #expect(!willTermBlock.contains("executeGracefulStop"))
        #expect(!willTermBlock.contains("terminate("))
        #expect(!willTermBlock.contains("kill("))
    }

    // MARK: - 8. Ablation-Hardened Recurring Failure-Mode Lints

    @Test("App-wide recurring failure-mode guards: no duplicate RevealPhase, no ICU formatters, no inline Binding(, reduceMotion on animated views, zero try! across all Sources, and zero dangling DESIGN.md refs")
    func verifyAblationHardenedFailureModeGuards() throws {
        let appFiles = try swiftFilesRecursively(in: "Sources/HimalayaApp")
        let designFiles = try swiftFilesRecursively(in: "Sources/HimalayaDesign")
        let allSourceFiles = try swiftFilesRecursively(in: "Sources")

        let dupRevealRegex = try NSRegularExpression(pattern: #"\benum\s+[A-Za-z0-9_]*RevealPhase\b"#)
        let icuFormatterRegex = try NSRegularExpression(pattern: #"\b(NumberFormatter|DateFormatter)\b"#)
        let inlineBindingRegex = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])Binding\("#)
        let motionTokens = [
            ".snappy(", ".smooth(", ".spring(",
            ".easeOut(", ".easeInOut(", ".linear(",
            "withAnimation(", ".scaleEffect(", "repeatForever",
            "HimalayaMotion."
        ]
        // Spatial SwiftUI view transitions (.move, .scale, .slide, .offset, .asymmetric, .push) require reduceMotion gating;
        // excludes FSM `machine.transition(...)`, `.transition(.identity)`, and non-spatial `.transition(.opacity)`.
        let spatialTransitionRegex = try NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9_?])\.transition\((?!\s*\.(?:identity|opacity)\b)"#
        )

        var animatedFilesCount = 0
        var violations: [String] = []
        for file in appFiles + designFiles {
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            let codeLines = nonCommentLines(in: content)
            let codeOnly = codeLines.map(\.text).joined(separator: "\n")

            if file.lastPathComponent == "Tokens.swift" {
                #expect(
                    codeOnly.contains("reduceMotion: Bool"),
                    "HimalayaMotion token primitives in Tokens.swift must remain gated by `reduceMotion: Bool`"
                )
            } else {
                let codeRange = NSRange(codeOnly.startIndex..<codeOnly.endIndex, in: codeOnly)
                let usesMotion = motionTokens.contains { codeOnly.contains($0) }
                    || spatialTransitionRegex.firstMatch(in: codeOnly, range: codeRange) != nil
                if usesMotion {
                    animatedFilesCount += 1
                    if !codeOnly.contains("accessibilityReduceMotion") {
                        violations.append("\(rel): animated view missing accessibilityReduceMotion")
                    }
                }
            }

            if rel.hasPrefix("Sources/HimalayaApp/") {
                for (lineNo, line) in codeLines {
                    let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                    if dupRevealRegex.firstMatch(in: line, range: nsRange) != nil {
                        violations.append("\(rel):\(lineNo): duplicate RevealPhase enum (reuse HimalayaDesign.ProbingRevealPhase)")
                    }
                    if icuFormatterRegex.firstMatch(in: line, range: nsRange) != nil {
                        violations.append("\(rel):\(lineNo): forbidden NumberFormatter/DateFormatter in HimalayaApp")
                    }
                    if inlineBindingRegex.firstMatch(in: line, range: nsRange) != nil {
                        violations.append("\(rel):\(lineNo): forbidden inline Binding(get:set:)")
                    }
                }
            }
        }

        #expect(
            animatedFilesCount >= 15,
            "Anti-vacuous-truth guard: expected >= 15 animated UI files across HimalayaApp and HimalayaDesign (found \(animatedFilesCount))"
        )

        for file in allSourceFiles {
            let content = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            for (lineNo, line) in nonCommentLines(in: content) where line.contains("try!") {
                violations.append("\(rel):\(lineNo): forbidden force-try (`try!`) in Sources")
            }
            if content.contains("DESIGN.md") {
                violations.append("\(rel): dangling reference to deleted DESIGN.md")
            }
        }

        #expect(
            violations.isEmpty,
            "Ablation-hardened recurring failure-mode guard violated: \(violations.joined(separator: "; "))"
        )
    }

    @Test("AppLogRedactor enforces path-boundary home redaction and non-loopback IPv4 redaction")
    func verifyAppLogRedactorHardenedPrimitives() {
        let shortHome = "/" + "home" + "/al"
        let siblingHome = "/" + "home" + "/alice/notes"
        let nestedBackupHome = "/backup\(shortHome)/file"
        let exactHome = "\(shortHome)/Library/Logs"
        #expect(AppLogRedactor.redactHomePath(exactHome, homePath: shortHome) == "~/Library/Logs")
        #expect(AppLogRedactor.redactHomePath(siblingHome, homePath: shortHome) == siblingHome)
        #expect(AppLogRedactor.redactHomePath(nestedBackupHome, homePath: shortHome) == nestedBackupHome)
        #expect(AppLogRedactor.redactHomePath("dir=\(shortHome) end", homePath: "\(shortHome)/") == "dir=~ end")

        let text = "local=127.0.0.1 zero=0.0.0.0 egress=192.0.2.10. ver=v1.2.3.4 rel=1.2.3.4rc1 bad=999.1.1.1 peer=203.0.113.42:7897"
        let redacted = AppLogRedactor.redactNonLoopbackIPv4(text)
        #expect(redacted.contains("local=127.0.0.1"))
        #expect(redacted.contains("zero=0.0.0.0"))
        #expect(redacted.contains("egress=<redacted-ip>."))
        #expect(redacted.contains("ver=v1.2.3.4"))
        #expect(redacted.contains("rel=1.2.3.4rc1"))
        #expect(redacted.contains("bad=999.1.1.1"))
        #expect(redacted.contains("peer=<redacted-ip>:7897"))
        #expect(!redacted.contains("192.0.2.10"))
        #expect(!redacted.contains("203.0.113.42"))
    }

    // MARK: - 9. Strict Swift 6 & Scripted Verification Gate

    @Test("Package.swift, verify_all.sh, and CI enforce Swift 6 strict concurrency and -warnings-as-errors")
    func verifyScriptAndCIStrictConcurrencyGate() throws {
        let packageSource = try String(contentsOf: repoRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
        let verifyScript = try String(contentsOf: repoRoot.appendingPathComponent("scripts/verify_all.sh"), encoding: .utf8)
        let displayLinkScript = try String(contentsOf: repoRoot.appendingPathComponent("scripts/check_displaylink_safety.sh"), encoding: .utf8)
        let ciWorkflow = try String(contentsOf: repoRoot.appendingPathComponent(".github/workflows/ci.yml"), encoding: .utf8)

        #expect(packageSource.contains("swift-tools-version: 6.0"))
        #expect(verifyScript.contains("swift build -Xswiftc -warnings-as-errors"))
        #expect(verifyScript.contains("-warnings-as-errors"))
        #expect(displayLinkScript.contains("len(foreach_referenced_syms) == 0"))
        #expect(displayLinkScript.contains("len(shape_path_syms) == 0"))
        #expect(displayLinkScript.contains("len(on_geometry_change_syms) == 0"))
        #expect(ciWorkflow.contains("scripts/verify_all.sh"))
    }

    // MARK: - 10. Atomic Persistence Gate (Zero Raw .write(to:) Bypass)

    @Test("Business sources never bypass AtomicFileStore with raw .write(to:) calls")
    func verifyNoRawWriteBypassingAtomicFileStore() throws {
        let targetDirs = [
            "Sources/HimalayaCore",
            "Sources/HimalayaInfra",
            "Sources/HimalayaApp"
        ]
        let exemptFiles: Set<String> = [
            "AtomicFileStore.swift",
            "SnapshotRenderer.swift"
        ]

        var filesScanned = 0
        var sawAtomicFileStore = false
        var violations: [String] = []

        for dir in targetDirs {
            for file in try swiftFilesRecursively(in: dir) {
                let name = file.lastPathComponent
                if name == "AtomicFileStore.swift" {
                    sawAtomicFileStore = true
                }
                if exemptFiles.contains(name) {
                    continue
                }
                filesScanned += 1
                let source = try String(contentsOf: file, encoding: .utf8)
                let rel = relativePath(of: file)
                for (lineNo, line) in nonCommentLines(in: source) {
                    if line.contains(".write(to:") {
                        violations.append("\(rel):\(lineNo): raw `.write(to:` bypasses AtomicFileStore")
                    }
                }
            }
        }

        #expect(sawAtomicFileStore, "Anti-vacuous-truth guard: AtomicFileStore.swift must exist under Sources/HimalayaInfra")
        #expect(filesScanned >= 40, "Anti-vacuous-truth guard: expected >= 40 source files scanned (found \(filesScanned))")
        #expect(
            violations.isEmpty,
            "All business file writes must go through AtomicFileStore: \(violations.joined(separator: "; "))"
        )
    }

    // MARK: - 11. Repo-Wide Icon-Only Button & ProxyHubExternalCard Accessibility Contracts

    @Test("All icon-only buttons in HimalayaApp and HimalayaDesign enforce both .help and .accessibilityLabel, and ProxyHubExternalCard TextFields enforce .accessibilityLabel")
    func verifyIconOnlyButtonsAndProxyTextFieldAccessibility() throws {
        let uiFiles = (try swiftFilesRecursively(in: "Sources/HimalayaApp"))
            + (try swiftFilesRecursively(in: "Sources/HimalayaDesign"))

        let viewStructRegex = try NSRegularExpression(
            pattern: #"\bstruct\s+([A-Za-z_][A-Za-z0-9_]*)(?:<[^>]+>)?\s*:\s*[^{]*\bView\b[^{]*\{"#
        )
        let buttonOrMenuRegex = try NSRegularExpression(pattern: #"\b(Button|Menu)\s*[\(\{]"#)
        let visibleTextRegex = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])(Text|Label)\s*\("#)
        let iconButtonCallRegex = try NSRegularExpression(pattern: #"\bHimalayaIconButton\s*\("#)

        var iconOnlyStructsScanned = 0
        var iconButtonCallSitesScanned = 0
        var violations: [String] = []

        for file in uiFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let rel = relativePath(of: file)
            let nsRange = NSRange(source.startIndex..<source.endIndex, in: source)

            for match in viewStructRegex.matches(in: source, range: nsRange) {
                guard let nameRange = Range(match.range(at: 1), in: source),
                      let fullRange = Range(match.range, in: source),
                      let braceStart = source.index(fullRange.upperBound, offsetBy: -1, limitedBy: source.startIndex),
                      let block = extractBalancedBraces(in: source, from: braceStart)
                else {
                    continue
                }
                let structName = String(source[nameRange])
                let body = block.body
                let bodyRange = NSRange(body.startIndex..<body.endIndex, in: body)

                let hasButtonOrMenu = buttonOrMenuRegex.firstMatch(in: body, range: bodyRange) != nil
                let hasIcon = body.contains("HimalayaIcon(")
                    || body.contains("Image(systemName:")
                    || body.contains("LeadingIndicatorSlot(")
                let hasVisibleText = visibleTextRegex.firstMatch(in: body, range: bodyRange) != nil

                if hasButtonOrMenu && hasIcon && !hasVisibleText {
                    iconOnlyStructsScanned += 1
                    if !body.contains(".help(") {
                        violations.append("\(rel)::\(structName) icon-only button missing .help(")
                    }
                    if !body.contains(".accessibilityLabel(") {
                        violations.append("\(rel)::\(structName) icon-only button missing .accessibilityLabel(")
                    }
                }
            }

            for match in iconButtonCallRegex.matches(in: source, range: nsRange) {
                guard let matchRange = Range(match.range, in: source) else { continue }
                let tailEnd = source.index(matchRange.upperBound, offsetBy: 240, limitedBy: source.endIndex) ?? source.endIndex
                let snippet = String(source[matchRange.lowerBound..<tailEnd])
                iconButtonCallSitesScanned += 1
                if !snippet.contains("helpText:") {
                    let lineNo = source[..<matchRange.lowerBound].filter { $0 == "\n" }.count + 1
                    violations.append("\(rel):\(lineNo): HimalayaIconButton call missing explicit helpText:")
                }
            }
        }

        // Verify ProxyHubExternalCard TextFields all declare .accessibilityLabel(
        let externalCardURL = repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Proxy/ProxyHubExternalCard.swift")
        let externalCardSource = try String(contentsOf: externalCardURL, encoding: .utf8)
        let textFieldRegex = try NSRegularExpression(pattern: #"\bTextField\s*\("#)
        let extRange = NSRange(externalCardSource.startIndex..<externalCardSource.endIndex, in: externalCardSource)
        var textFieldCount = 0
        for match in textFieldRegex.matches(in: externalCardSource, range: extRange) {
            guard let matchRange = Range(match.range, in: externalCardSource) else { continue }
            textFieldCount += 1
            let windowEnd = externalCardSource.index(matchRange.upperBound, offsetBy: 450, limitedBy: externalCardSource.endIndex)
                ?? externalCardSource.endIndex
            let modifierWindow = String(externalCardSource[matchRange.lowerBound..<windowEnd])
            if !modifierWindow.contains(".accessibilityLabel(") {
                let lineNo = externalCardSource[..<matchRange.lowerBound].filter { $0 == "\n" }.count + 1
                violations.append("ProxyHubExternalCard.swift:\(lineNo): TextField missing .accessibilityLabel(")
            }
        }

        // Verify Usage liveness cancel hooks are wired in BOTH UsageModuleView (overflow menu) and UsageRootHeaderControls (primary buttons),
        // and custom date TextFields declare .accessibilityLabel(
        let usageViewSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage/UsageModuleView.swift"),
            encoding: .utf8
        )
        let usageHeaderControlsSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/HimalayaApp/Features/Usage/UsageRootHeaderControls.swift"),
            encoding: .utf8
        )
        #expect(usageViewSource.contains("viewModel.cancelActiveScan()"), "UsageModuleView must wire viewModel.cancelActiveScan()")
        #expect(usageViewSource.contains("viewModel.cancelActivePricingRefresh()"), "UsageModuleView must wire viewModel.cancelActivePricingRefresh()")
        #expect(usageViewSource.contains("UsageHeaderScanActionButton("), "UsageModuleView must mount UsageHeaderScanActionButton")
        #expect(usageViewSource.contains("UsagePricingStatusPopoverTrigger("), "UsageModuleView must mount UsagePricingStatusPopoverTrigger")
        #expect(usageHeaderControlsSource.contains("viewModel.cancelActiveScan()"), "UsageRootHeaderControls must wire viewModel.cancelActiveScan()")
        #expect(usageHeaderControlsSource.contains("viewModel.cancelActivePricingRefresh()"), "UsageRootHeaderControls must wire viewModel.cancelActivePricingRefresh()")

        let headerRange = NSRange(usageHeaderControlsSource.startIndex..<usageHeaderControlsSource.endIndex, in: usageHeaderControlsSource)
        let usageDateMatches = textFieldRegex.matches(in: usageHeaderControlsSource, range: headerRange)
        var usageDateTextFieldCount = 0
        for (idx, match) in usageDateMatches.enumerated() {
            guard let matchRange = Range(match.range, in: usageHeaderControlsSource) else { continue }
            usageDateTextFieldCount += 1
            let maxWindowEnd = usageHeaderControlsSource.index(matchRange.upperBound, offsetBy: 1200, limitedBy: usageHeaderControlsSource.endIndex)
                ?? usageHeaderControlsSource.endIndex
            let nextMatchStart: String.Index = if idx + 1 < usageDateMatches.count,
                let nextRange = Range(usageDateMatches[idx + 1].range, in: usageHeaderControlsSource) {
                nextRange.lowerBound
            } else {
                usageHeaderControlsSource.endIndex
            }
            let windowEnd = min(maxWindowEnd, nextMatchStart)
            let modifierWindow = String(usageHeaderControlsSource[matchRange.lowerBound..<windowEnd])
            if !modifierWindow.contains(".accessibilityLabel(") {
                let lineNo = usageHeaderControlsSource[..<matchRange.lowerBound].filter { $0 == "\n" }.count + 1
                violations.append("UsageRootHeaderControls.swift:\(lineNo): TextField missing .accessibilityLabel(")
            }
        }
        #expect(usageDateTextFieldCount == 2, "Anti-vacuous-truth guard: expected 2 custom-date TextField controls in UsageRootHeaderControls.swift (found \(usageDateTextFieldCount))")

        #expect(iconOnlyStructsScanned >= 8, "Anti-vacuous-truth guard: expected >= 8 icon-only button structs across HimalayaApp & HimalayaDesign (found \(iconOnlyStructsScanned))")
        #expect(iconButtonCallSitesScanned >= 10, "Anti-vacuous-truth guard: expected >= 10 HimalayaIconButton call sites (found \(iconButtonCallSitesScanned))")
        #expect(textFieldCount >= 4, "Anti-vacuous-truth guard: expected >= 4 TextField controls in ProxyHubExternalCard.swift (found \(textFieldCount))")
        #expect(
            violations.isEmpty,
            "Icon-only button / TextField accessibility contract violated: \(violations.joined(separator: "; "))"
        )
    }
}
