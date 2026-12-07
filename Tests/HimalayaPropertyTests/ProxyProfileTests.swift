import Foundation
import Testing
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures

@Suite("Proxy Profiles Core, Persistence, Shell Export & ViewModel Contracts")
struct ProxyProfileTests {

    private func makeIsolatedTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-profile-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("ProxyEndpointSnapshot.applying(to:) replaces routing fields while strictly preserving global Antigravity settings")
    func applyingSnapshotPreservesGlobalAntigravitySettings() {
        let customOverrides = AntigravityLaunchOverrides(
            customAppArguments: ["--enable-logging"],
            customEnvironment: ["CUSTOM_TOKEN": "abc"],
            customAgyPath: "/tmp/mock-agy",
            agyTerminalApp: .ghostty,
            customAgyArguments: ["--verbose"]
        )
        let base = ProxyConfig(
            routingMode: .externalProxy,
            preset: .clashVerge,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 7897,
            httpPort: 7897,
            httpsPort: 7897,
            noProxy: ProxyConfig.defaultNoProxy,
            selectedSourceAppPath: "/tmp/MockTarget.app",
            preLaunchGateEnabled: false,
            blockUDP: false,
            launchOverrides: customOverrides
        )

        let targetSnapshot = ProxyEndpointSnapshot(
            routingMode: .externalProxy,
            preset: .v2ray,
            portMode: .split,
            host: "::1",
            mixedPort: 10808,
            socksPort: 10808,
            httpPort: 10809,
            httpsPort: 10810,
            noProxy: "localhost,127.0.0.1,corp.internal"
        )

        let applied = targetSnapshot.applying(to: base)

        // All 9 routing fields updated
        #expect(applied.routingMode == .externalProxy)
        #expect(applied.preset == .v2ray)
        #expect(applied.portMode == .split)
        #expect(applied.host == "::1")
        #expect(applied.mixedPort == 10808)
        #expect(applied.socksPort == 10808)
        #expect(applied.httpPort == 10809)
        #expect(applied.httpsPort == 10810)
        #expect(applied.noProxy == "localhost,127.0.0.1,corp.internal")
        #expect(targetSnapshot.matches(applied))

        // All global Antigravity launch settings preserved intact
        #expect(applied.selectedSourceAppPath == "/tmp/MockTarget.app")
        #expect(applied.preLaunchGateEnabled == false)
        #expect(applied.blockUDP == false)
        #expect(applied.launchOverrides == customOverrides)
    }

    @Test("ProxyProfileStoreState.normalizedName validates trimming, length cap (1...32), and control-character rejection")
    func normalizedNameValidation() {
        #expect(ProxyProfileStoreState.normalizedName("  Home Clash  ") == .success("Home Clash"))
        #expect(ProxyProfileStoreState.normalizedName(String(repeating: "a", count: 32)) == .success(String(repeating: "a", count: 32)))
        #expect(ProxyProfileStoreState.normalizedName("") == .failure(.emptyName))
        #expect(ProxyProfileStoreState.normalizedName("   \t\n  ") == .failure(.emptyName))
        #expect(ProxyProfileStoreState.normalizedName("Home\nClash") == .failure(.emptyName))
        #expect(ProxyProfileStoreState.normalizedName("Home\0Clash") == .failure(.emptyName))
        #expect(ProxyProfileStoreState.normalizedName("Home\u{0007}Clash") == .failure(.emptyName))
        #expect(ProxyProfileStoreState.normalizedName(String(repeating: "b", count: 33)) == .failure(.nameTooLong))
    }

    @Test("ProxyProfileStoreState enforces 8-profile cap, case-insensitive uniqueness, rename, update, delete, and modification tracking")
    func storeStateCRUDAndMatching() throws {
        var state = ProxyProfileStoreState()
        let baseConfig = ProxyConfig(host: "127.0.0.1", mixedPort: 7897)
        let officeConfig = ProxyConfig(preset: .v2ray, portMode: .split, host: "127.0.0.1", mixedPort: 10808, socksPort: 10808, httpPort: 10809, httpsPort: 10809)

        let p1 = try state.saveNew(name: "  Home Clash ", config: baseConfig).get()
        #expect(p1.name == "Home Clash")
        #expect(state.activeProfileID == p1.id)
        #expect(state.matchedProfile(for: baseConfig)?.id == p1.id)
        #expect(!state.isActiveProfileModified(for: baseConfig))

        // Duplicate name rejected case-insensitively
        #expect(state.saveNew(name: "home clash", config: officeConfig) == .failure(.duplicateName))

        // Editing config causes active profile divergence
        #expect(state.isActiveProfileModified(for: officeConfig))

        // Save second profile
        let p2 = try state.saveNew(name: "Office V2Ray", config: officeConfig).get()
        #expect(state.activeProfileID == p2.id)
        #expect(!state.isActiveProfileModified(for: officeConfig))
        #expect(state.matchedProfile(for: baseConfig)?.id == p1.id)
        #expect(state.matchedProfile(for: officeConfig)?.id == p2.id)

        // Rename to same name with different case succeeds; colliding with another profile fails
        let renamedP2 = try state.rename(id: p2.id, name: "office v2ray").get()
        #expect(renamedP2.name == "office v2ray")
        #expect(state.rename(id: p2.id, name: "HOME CLASH") == .failure(.duplicateName))
        #expect(state.rename(id: UUID(), name: "Ghost") == .failure(.notFound))

        // Update active profile with modified config clears divergence
        var tweakedOffice = officeConfig
        tweakedOffice.socksPort = 10818
        #expect(state.isActiveProfileModified(for: tweakedOffice))
        let updatedP2 = try state.update(id: p2.id, config: tweakedOffice).get()
        #expect(updatedP2.endpoint.socksPort == 10818)
        #expect(!state.isActiveProfileModified(for: tweakedOffice))
        #expect(state.update(id: UUID(), config: tweakedOffice) == .failure(.notFound))

        // Fill up to maxCount (8) and verify 9th is rejected with .limitReached
        for idx in 3...ProxyProfile.maxCount {
            let cfg = ProxyConfig(mixedPort: 7800 + idx)
            let saved = try state.saveNew(name: "Profile \(idx)", config: cfg).get()
            #expect(saved.name == "Profile \(idx)")
        }
        #expect(state.profiles.count == ProxyProfile.maxCount)
        #expect(state.saveNew(name: "Profile 9", config: baseConfig) == .failure(.limitReached))

        // Delete active profile clears activeProfileID
        let activeBeforeDelete = try #require(state.activeProfileID)
        let removed = state.delete(id: activeBeforeDelete)
        #expect(removed?.id == activeBeforeDelete)
        #expect(state.activeProfileID == nil)
        #expect(state.profiles.count == ProxyProfile.maxCount - 1)
        #expect(state.delete(id: UUID()) == nil)
    }

    @Test("ProxyProfileStoreState decode self-heals oversized arrays, duplicate IDs, and dangling activeProfileID")
    func storeStateSelfHealingDecode() throws {
        let sharedID = UUID()
        let extraProfiles = (0..<12).map { idx in
            ProxyProfile(
                id: idx == 1 ? sharedID : (idx == 0 ? sharedID : UUID()),
                name: "P\(idx)",
                endpoint: ProxyEndpointSnapshot(mixedPort: 7900 + idx)
            )
        }
        let payload: [String: Any] = [
            "profiles": try extraProfiles.map { profile -> Any in
                let data = try JSONEncoder().encode(profile)
                return try JSONSerialization.jsonObject(with: data)
            },
            "activeProfileID": UUID().uuidString
        ]
        let raw = try JSONSerialization.data(withJSONObject: payload)
        let decoded = try JSONDecoder().decode(ProxyProfileStoreState.self, from: raw)

        #expect(decoded.profiles.count == ProxyProfile.maxCount)
        #expect(Set(decoded.profiles.map(\.id)).count == decoded.profiles.count)
        #expect(decoded.activeProfileID == nil)
    }

    @Test("ProxyShellSyntax formats POSIX and Fish commands consistently for mixed, split/IPv6, socks5Only, direct, and special chars")
    func shellExportFormatting() {
        let mixed = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            noProxy: "localhost,127.0.0.1"
        )
        let posixMixed = ProxyShellSyntax.exportCommand(for: mixed, shell: .posix)
        #expect(posixMixed.contains("export HTTP_PROXY='http://127.0.0.1:7897'"))
        #expect(posixMixed.contains("export HTTPS_PROXY='http://127.0.0.1:7897'"))
        #expect(posixMixed.contains("export ALL_PROXY='socks5h://127.0.0.1:7897'"))
        #expect(posixMixed.contains("export NO_PROXY='localhost,127.0.0.1'"))
        #expect(posixMixed.contains("export http_proxy='http://127.0.0.1:7897'"))
        #expect(posixMixed.contains("export https_proxy='http://127.0.0.1:7897'"))
        #expect(posixMixed.contains("export all_proxy='socks5h://127.0.0.1:7897'"))
        #expect(posixMixed.contains("export no_proxy='localhost,127.0.0.1'"))
        #expect(posixMixed.contains("export NODE_USE_ENV_PROXY='1'"))

        let fishMixed = ProxyShellSyntax.exportCommand(for: mixed, shell: .fish)
        #expect(fishMixed.contains("set -gx HTTP_PROXY 'http://127.0.0.1:7897'"))
        #expect(fishMixed.contains("set -gx ALL_PROXY 'socks5h://127.0.0.1:7897'"))
        #expect(fishMixed.contains("set -gx NODE_USE_ENV_PROXY '1'"))

        // Split ports with IPv6 host
        let splitIPv6 = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .split,
            host: "::1",
            socksPort: 1080,
            httpPort: 8080,
            httpsPort: 8443,
            noProxy: "localhost"
        )
        let posixSplit = ProxyShellSyntax.exportCommand(for: splitIPv6, shell: .posix)
        #expect(posixSplit.contains("export HTTP_PROXY='http://[::1]:8080'"))
        #expect(posixSplit.contains("export HTTPS_PROXY='http://[::1]:8443'"))
        #expect(posixSplit.contains("export ALL_PROXY='socks5h://[::1]:1080'"))

        // SOCKS5-only must unset HTTP-only variables and export only SOCKS5 + NO_PROXY
        let socksOnly = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .socks5Only,
            host: "127.0.0.1",
            socksPort: 1080,
            noProxy: "localhost"
        )
        let posixSocks = ProxyShellSyntax.exportCommand(for: socksOnly, shell: .posix)
        #expect(posixSocks.contains("unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NODE_USE_ENV_PROXY"))
        #expect(posixSocks.contains("export ALL_PROXY='socks5h://127.0.0.1:1080'"))
        #expect(!posixSocks.contains("export HTTP_PROXY="))
        let fishSocks = ProxyShellSyntax.exportCommand(for: socksOnly, shell: .fish)
        #expect(fishSocks.contains("set -e HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NODE_USE_ENV_PROXY"))
        #expect(fishSocks.contains("set -gx ALL_PROXY 'socks5h://127.0.0.1:1080'"))

        // Direct mode unsets all managed proxy keys
        let direct = ProxyConfig(routingMode: .direct)
        #expect(
            ProxyShellSyntax.exportCommand(for: direct, shell: .posix)
                == "unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy NODE_USE_ENV_PROXY"
        )
        #expect(
            ProxyShellSyntax.exportCommand(for: direct, shell: .fish)
                == "set -e HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy NODE_USE_ENV_PROXY"
        )

        // Single quotes and newlines in noProxy are neutralized
        let weirdNoProxy = ProxyConfig(
            routingMode: .externalProxy,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            noProxy: "a'b\nrm -rf /"
        )
        let safePosix = ProxyShellSyntax.exportCommand(for: weirdNoProxy, shell: .posix)
        #expect(safePosix.contains("export NO_PROXY='a'\\''brm -rf /'"))
        #expect(!safePosix.contains("\nrm -rf /"))
    }

    @Test("ProxyHubViewModel persists profiles with 0o600 permissions, recovers cleanly from corrupted file, and switches atomically without double-probing")
    @MainActor
    func viewModelProfilePersistenceAndAtomicSwitch() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)
        try paths.ensureBaseDirectories()

        let initialConfig = ProxyConfig(
            routingMode: .externalProxy,
            preset: .clashVerge,
            portMode: .mixed,
            host: "127.0.0.1",
            mixedPort: 7897,
            socksPort: 7897,
            httpPort: 7897,
            httpsPort: 7897,
            selectedSourceAppPath: "/tmp/MockTarget.app",
            preLaunchGateEnabled: false,
            blockUDP: false
        )
        let initialHealth = ProxyHealthReport(
            isHealthy: true,
            latencyMs: 3,
            socksReachable: true,
            httpReachable: true,
            httpsReachable: true
        )

        let vm = ProxyHubViewModel(
            paths: paths,
            enableIO: true,
            overrideConfig: initialConfig,
            overrideHealth: initialHealth,
            autoStartTasks: false
        )

        let homeProfile = try vm.saveCurrentAsProfile(name: "Home Clash").get()
        #expect(vm.profiles.count == 1)
        #expect(vm.activeProfile?.id == homeProfile.id)
        #expect(!vm.isActiveProfileModified)

        // Mutate routing config to create a second profile
        var officeCfg = vm.config
        officeCfg.preset = .v2ray
        officeCfg.portMode = .split
        officeCfg.mixedPort = 10808
        officeCfg.socksPort = 10808
        officeCfg.httpPort = 10809
        officeCfg.httpsPort = 10810
        vm.config = officeCfg
        #expect(vm.isActiveProfileModified)

        let officeProfile = try vm.saveCurrentAsProfile(name: "Office V2Ray").get()
        #expect(vm.profiles.count == 2)
        #expect(vm.activeProfileID == officeProfile.id)
        #expect(!vm.isActiveProfileModified)

        // Flush persistence and verify proxy-profiles.json exists with 0o600 permissions
        await vm.flushPersistence()
        #expect(FileManager.default.fileExists(atPath: paths.proxyProfilesURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.proxyProfilesURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)

        // Reload a fresh VM from disk and verify profiles + activeProfileID hydrated
        let reloaded = ProxyHubViewModel(
            paths: paths,
            enableIO: true,
            overrideHealth: initialHealth,
            autoStartTasks: false
        )
        #expect(reloaded.profiles.count == 2)
        #expect(reloaded.activeProfile?.id == officeProfile.id)
        #expect(reloaded.matchedProfile?.id == officeProfile.id)

        // Atomic switch back to Home Clash: onConfigChanged fires ONCE, global settings preserved,
        // text fields synced, probe marked stale, zero auto-probe triggered
        var configChangeCount = 0
        reloaded.onConfigChanged = {
            configChangeCount += 1
        }
        let switched = reloaded.selectProfile(id: homeProfile.id)
        #expect(switched?.id == homeProfile.id)
        #expect(configChangeCount == 1)
        #expect(reloaded.config.mixedPort == 7897)
        #expect(reloaded.config.portMode == .mixed)
        #expect(reloaded.mixedPortText == "7897")
        #expect(reloaded.hostText == "127.0.0.1")
        #expect(reloaded.hasExplicitConfig)
        #expect(reloaded.probeState.isStale)
        #expect(!reloaded.isProbing)
        #expect(reloaded.config.selectedSourceAppPath == "/tmp/MockTarget.app")
        #expect(reloaded.config.preLaunchGateEnabled == false)
        #expect(reloaded.config.blockUDP == false)
        #expect(reloaded.shellProxyExportCommand(shell: .posix).contains("export ALL_PROXY='socks5h://127.0.0.1:7897'"))

        // Update active profile & rename & delete
        var modifiedHome = reloaded.config
        modifiedHome.mixedPort = 7899
        reloaded.config = modifiedHome
        #expect(reloaded.isActiveProfileModified)
        let updatedHome = try reloaded.updateActiveProfile().get()
        #expect(updatedHome.endpoint.mixedPort == 7899)
        #expect(!reloaded.isActiveProfileModified)

        let renamedHome = try reloaded.renameProfile(id: homeProfile.id, name: "Home Updated").get()
        #expect(renamedHome.name == "Home Updated")

        let deleted = reloaded.deleteProfile(id: officeProfile.id)
        #expect(deleted?.id == officeProfile.id)
        #expect(reloaded.profiles.count == 1)
        await reloaded.flushPersistence()

        // Corrupted proxy-profiles.json must fail-safe to empty state without crashing
        try Data("{corrupted json".utf8).write(to: paths.proxyProfilesURL, options: .atomic)
        let recovered = ProxyHubViewModel(
            paths: paths,
            enableIO: true,
            autoStartTasks: false
        )
        #expect(recovered.profiles.isEmpty)
        #expect(recovered.activeProfileID == nil)
        #expect(recovered.externalErrorMessage == nil)
    }
}
