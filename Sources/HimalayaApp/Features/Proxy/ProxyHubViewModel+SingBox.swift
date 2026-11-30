import Foundation
import HimalayaCore
import HimalayaInfra

extension ProxyHubViewModel {
    public func refreshSingBoxStatus() async {
        let status = await singBoxController.inspectStatus()
        singBoxStatus = status
        // Keep autoStartOnLogin aligned with actual LaunchAgent plist presence
        if singBoxProfile.autoStartOnLogin != status.isLaunchAgentEnabled {
            singBoxProfile.autoStartOnLogin = status.isLaunchAgentEnabled
        }
    }

    public func installSingBoxFromGitHub() {
        guard operationPhase == .idle else { return }
        singBoxErrorMessage = nil
        operationPhase = .installingSingBox
        Task {
            do {
                _ = try await singBoxController.installLatestOfficialRelease()
                await refreshSingBoxStatus()
                operationPhase = .idle
                if !singBoxProfile.parsedNodes.isEmpty {
                    compileAndVerifyConfig(autoRestartIfRunning: true)
                }
            } catch {
                operationPhase = .idle
                singBoxErrorMessage = error.localizedDescription
            }
        }
    }

    public func importLocalSingBoxBinary() {
        guard operationPhase == .idle else { return }
        singBoxErrorMessage = nil
        operationPhase = .importingLocalSingBox
        Task {
            do {
                _ = try await singBoxController.importLocalBinary()
                await refreshSingBoxStatus()
                operationPhase = .idle
                if !singBoxProfile.parsedNodes.isEmpty {
                    compileAndVerifyConfig(autoRestartIfRunning: true)
                }
            } catch {
                operationPhase = .idle
                singBoxErrorMessage = error.localizedDescription
            }
        }
    }

    public func importNodesOrSubscription() {
        let raw = nodeInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        singBoxErrorMessage = nil

        let version = singBoxStatus.version ?? .v1_14

        // Local paste (<1ms, zero HTTP requests) vs single-line HTTP(S) subscription URL
        if !SingBoxSubscriptionParser.isRemoteSubscriptionURL(raw) {
            let parsed = SingBoxSubscriptionParser.parse(raw, singBoxVersion: version)
            guard !parsed.isEmpty else {
                singBoxErrorMessage = SingBoxConfigError.noNodesAvailable.localizedDescription
                return
            }
            singBoxProfile.subscriptionURL = nil // Clear stale subscription URL on local paste
            singBoxProfile.rawNodeInput = raw
            singBoxProfile.parsedNodes = parsed
            flashConfirmation(.importNodes)
            triggerAutoRecompileOrQueue()
            return
        }

        // Remote HTTP(S) subscription fetch
        guard operationPhase == .idle else { return }
        operationPhase = .importingNodes
        let currentProxy: ProxyConfig? = (lastHealthReport?.isHealthy == true) ? config : nil

        Task {
            do {
                let payload = try await singBoxController.fetchRemoteSubscription(
                    urlString: raw,
                    proxyConfig: currentProxy
                )
                let parsed = SingBoxSubscriptionParser.parse(payload, singBoxVersion: version)
                operationPhase = .idle
                guard !parsed.isEmpty else {
                    singBoxErrorMessage = SingBoxConfigError.noNodesAvailable.localizedDescription
                    return
                }
                singBoxProfile.subscriptionURL = raw
                singBoxProfile.rawNodeInput = payload
                singBoxProfile.parsedNodes = parsed
                flashConfirmation(.importNodes)
                triggerAutoRecompileOrQueue()
            } catch {
                operationPhase = .idle
                singBoxErrorMessage = error.localizedDescription
            }
        }
    }

    public func setRoutingMode(_ mode: SingBoxRoutingMode) {
        guard singBoxProfile.routingMode != mode else { return }
        singBoxErrorMessage = nil
        singBoxProfile.routingMode = mode
        if !singBoxProfile.parsedNodes.isEmpty {
            triggerAutoRecompileOrQueue()
        }
    }

    public func saveCustomTemplate(_ rawJSON: String) -> String? {
        let normalized = SingBoxTemplateCompiler.normalizeSmartQuotes(rawJSON)
        do {
            _ = try JSONValue.parse(normalized)
        } catch {
            return error.localizedDescription
        }
        singBoxProfile.customTemplateJSON = normalized
        if !singBoxProfile.parsedNodes.isEmpty {
            triggerAutoRecompileOrQueue()
        }
        return nil
    }

    public func resetCustomTemplate() {
        singBoxProfile.customTemplateJSON = nil
        if !singBoxProfile.parsedNodes.isEmpty {
            triggerAutoRecompileOrQueue()
        }
    }

    public func previewCompiledConfigText() -> String {
        if !singBoxProfile.parsedNodes.isEmpty {
            let ver = singBoxStatus.version ?? .v1_14
            if let live = try? SingBoxTemplateCompiler.compile(profile: singBoxProfile, singBoxVersion: ver) {
                return live
            }
        }
        if let onDisk = try? AtomicFileStore.readData(at: paths.singBoxConfigURL),
           let str = String(data: onDisk, encoding: .utf8) {
            return str
        }
        return SingBoxTemplateCompiler.defaultTemplateJSON(for: singBoxProfile)
    }

    public func triggerAutoRecompileOrQueue() {
        guard singBoxStatus.isInstalled, !singBoxProfile.parsedNodes.isEmpty else { return }
        if operationPhase != .idle {
            pendingRecompileAfterBusy = true
            return
        }
        compileAndVerifyConfig(autoRestartIfRunning: true)
    }

    public func compileAndVerifyConfig(autoRestartIfRunning: Bool = true) {
        guard singBoxStatus.isInstalled else {
            singBoxErrorMessage = ManagedSingBoxError.binaryNotInstalled.localizedDescription
            return
        }
        guard !singBoxProfile.parsedNodes.isEmpty else {
            singBoxErrorMessage = SingBoxConfigError.noNodesAvailable.localizedDescription
            return
        }
        guard operationPhase == .idle else {
            pendingRecompileAfterBusy = true
            return
        }

        singBoxErrorMessage = nil
        operationPhase = .compilingConfig
        let profileSnapshot = singBoxProfile
        let wasRunning = singBoxStatus.isRunning

        Task {
            do {
                _ = try await singBoxController.compileValidateAndInstallConfig(profile: profileSnapshot)
                await refreshSingBoxStatus()
                if autoRestartIfRunning && wasRunning {
                    _ = try await singBoxController.restart()
                    await refreshSingBoxStatus()
                    await runAutoProbe()
                }
                operationPhase = .idle
                flashConfirmation(.compileConfig)
                if pendingRecompileAfterBusy {
                    pendingRecompileAfterBusy = false
                    compileAndVerifyConfig(autoRestartIfRunning: true)
                }
            } catch {
                operationPhase = .idle
                singBoxErrorMessage = error.localizedDescription
                pendingRecompileAfterBusy = false
            }
        }
    }

    public func toggleSingBoxRunning() {
        guard singBoxStatus.isInstalled, operationPhase == .idle else { return }
        singBoxErrorMessage = nil
        operationPhase = .togglingSingBox
        let shouldStop = singBoxStatus.isRunning

        Task {
            do {
                if shouldStop {
                    await singBoxController.stop()
                } else {
                    if !singBoxStatus.hasValidConfig && !singBoxProfile.parsedNodes.isEmpty {
                        _ = try await singBoxController.compileValidateAndInstallConfig(profile: singBoxProfile)
                    }
                    _ = try await singBoxController.start()
                }
                await refreshSingBoxStatus()
                operationPhase = .idle
                await runAutoProbe()
            } catch {
                operationPhase = .idle
                singBoxErrorMessage = error.localizedDescription
            }
        }
    }

    public func setSingBoxAutoStart(_ enabled: Bool) {
        singBoxErrorMessage = nil
        singBoxProfile.autoStartOnLogin = enabled
        Task {
            do {
                try await singBoxController.setAutoStartOnLogin(enabled)
                await refreshSingBoxStatus()
            } catch {
                singBoxErrorMessage = error.localizedDescription
                await refreshSingBoxStatus()
            }
        }
    }
}
