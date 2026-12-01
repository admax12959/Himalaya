import Foundation
import HimalayaCore
import HimalayaInfra
import os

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
        guard beginWorkflowJob(.installingSingBox) else { return }
        let downloadProxy: ProxyConfig? = (config.sourceMode == .external) ? config : nil
        logApp(.info, category: .singBox, "Installing official sing-box release (viaProxy=\(downloadProxy != nil))")
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.singBoxController.installLatestOfficialRelease(proxyConfig: downloadProxy)
                await self.refreshSingBoxStatus()
                self.logApp(.info, category: .singBox, "Installed sing-box binary successfully")
                self.finishWorkflowJob(banner: nil, drainQueuedRecompile: true)
                if self.workflowState.isIdle && !self.singBoxProfile.parsedNodes.isEmpty {
                    self.compileAndVerifyConfig(autoRestartIfRunning: true)
                }
            } catch {
                Self.logger.error("Failed installing sing-box: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .singBox, "Failed installing sing-box: \(error.localizedDescription)")
                self.finishWorkflowJob(
                    banner: .singBoxError(error.localizedDescription),
                    drainQueuedRecompile: false
                )
            }
        }
    }

    public func importLocalSingBoxBinary() {
        guard beginWorkflowJob(.importingLocalSingBox) else { return }
        logApp(.info, category: .singBox, "Importing local sing-box binary")
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.singBoxController.importLocalBinary()
                await self.refreshSingBoxStatus()
                self.logApp(.info, category: .singBox, "Imported local sing-box binary successfully")
                self.finishWorkflowJob(banner: nil, drainQueuedRecompile: true)
                if self.workflowState.isIdle && !self.singBoxProfile.parsedNodes.isEmpty {
                    self.compileAndVerifyConfig(autoRestartIfRunning: true)
                }
            } catch {
                Self.logger.error("Failed importing local sing-box: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .singBox, "Failed importing local sing-box binary: \(error.localizedDescription)")
                self.finishWorkflowJob(
                    banner: .singBoxError(error.localizedDescription),
                    drainQueuedRecompile: false
                )
            }
        }
    }

    public func importNodesOrSubscription() {
        let raw = nodeInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }

        let version = singBoxStatus.version ?? .v1_14

        // Local paste (<1ms, zero HTTP requests) vs single-line HTTP(S) subscription URL
        if !SingBoxSubscriptionParser.isRemoteSubscriptionURL(raw) {
            let parsed = SingBoxSubscriptionParser.parse(raw, singBoxVersion: version)
            guard !parsed.isEmpty else {
                logApp(.warning, category: .singBox, "Local node import produced 0 valid nodes")
                setFeedbackBannerIfIdle(.singBoxError(SingBoxConfigError.noNodesAvailable.localizedDescription))
                return
            }
            singBoxProfile.subscriptionURL = nil // Clear stale subscription URL on local paste
            singBoxProfile.rawNodeInput = raw
            singBoxProfile.parsedNodes = parsed
            logApp(.info, category: .singBox, "Imported \(parsed.count) local node(s)")
            flashConfirmation(.importNodes)
            triggerAutoRecompileOrQueue()
            return
        }

        // Remote HTTP(S) subscription fetch (log host only, never secret path/query tokens)
        guard beginWorkflowJob(.importingNodes) else { return }
        let hostForLog = URL(string: raw)?.host ?? "remote"
        let currentProxy: ProxyConfig? = (lastHealthReport?.isHealthy == true) ? config : nil
        logApp(.info, category: .singBox, "Fetching remote subscription from host=\(hostForLog) (viaProxy=\(currentProxy != nil))")

        Task { [weak self] in
            guard let self else { return }
            do {
                let payload = try await self.singBoxController.fetchRemoteSubscription(
                    urlString: raw,
                    proxyConfig: currentProxy
                )
                let parsed = SingBoxSubscriptionParser.parse(payload, singBoxVersion: version)
                guard !parsed.isEmpty else {
                    self.logApp(.warning, category: .singBox, "Remote subscription from host=\(hostForLog) produced 0 valid nodes")
                    self.finishWorkflowJob(
                        banner: .singBoxError(SingBoxConfigError.noNodesAvailable.localizedDescription),
                        drainQueuedRecompile: true
                    )
                    return
                }
                self.singBoxProfile.subscriptionURL = raw
                self.singBoxProfile.rawNodeInput = payload
                self.singBoxProfile.parsedNodes = parsed
                self.logApp(.info, category: .singBox, "Imported \(parsed.count) node(s) from remote subscription host=\(hostForLog)")
                self.finishWorkflowJob(banner: .confirmed(.importNodes), drainQueuedRecompile: true)
                if self.workflowState.isIdle {
                    self.triggerAutoRecompileOrQueue()
                }
            } catch {
                Self.logger.error("Failed fetching remote subscription: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .singBox, "Failed fetching remote subscription from host=\(hostForLog): \(error.localizedDescription)")
                self.finishWorkflowJob(
                    banner: .singBoxError(error.localizedDescription),
                    drainQueuedRecompile: true
                )
            }
        }
    }

    public func setRoutingMode(_ mode: SingBoxRoutingMode) {
        guard singBoxProfile.routingMode != mode else { return }
        clearFeedbackBannerIfIdle()
        singBoxProfile.routingMode = mode
        logApp(.info, category: .singBox, "Changed sing-box routing policy to \(mode.rawValue)")
        if !singBoxProfile.parsedNodes.isEmpty {
            triggerAutoRecompileOrQueue()
        }
    }

    public func saveCustomTemplate(_ rawJSON: String) -> String? {
        let normalized = SingBoxTemplateCompiler.normalizeSmartQuotes(rawJSON)
        do {
            _ = try JSONValue.parse(normalized)
        } catch {
            logApp(.warning, category: .singBox, "Rejected invalid custom sing-box template JSON: \(error.localizedDescription)")
            return error.localizedDescription
        }
        singBoxProfile.customTemplateJSON = normalized
        logApp(.info, category: .singBox, "Saved custom sing-box template (\(normalized.utf8.count) bytes)")
        if !singBoxProfile.parsedNodes.isEmpty {
            triggerAutoRecompileOrQueue()
        }
        return nil
    }

    public func resetCustomTemplate() {
        singBoxProfile.customTemplateJSON = nil
        logApp(.info, category: .singBox, "Reset sing-box template to default")
        if !singBoxProfile.parsedNodes.isEmpty {
            triggerAutoRecompileOrQueue()
        }
    }

    public func previewCompiledConfigText() -> String {
        if !singBoxProfile.parsedNodes.isEmpty {
            let ver = singBoxStatus.version ?? .v1_14
            do {
                return try SingBoxTemplateCompiler.compile(profile: singBoxProfile, singBoxVersion: ver)
            } catch {
                Self.logger.warning("Live template preview compilation failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if FileManager.default.fileExists(atPath: paths.singBoxConfigURL.path) {
            do {
                let onDisk = try AtomicFileStore.readData(at: paths.singBoxConfigURL)
                if let str = String(data: onDisk, encoding: .utf8) {
                    return str
                }
            } catch {
                Self.logger.warning("Reading on-disk sing-box config failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return SingBoxTemplateCompiler.defaultTemplateJSON(for: singBoxProfile)
    }

    public func triggerAutoRecompileOrQueue() {
        guard singBoxStatus.isInstalled, !singBoxProfile.parsedNodes.isEmpty else { return }
        if !workflowState.isIdle {
            markQueuedRecompileIfBusy()
            return
        }
        compileAndVerifyConfig(autoRestartIfRunning: true)
    }

    public func compileAndVerifyConfig(autoRestartIfRunning: Bool = true) {
        guard singBoxStatus.isInstalled else {
            setFeedbackBannerIfIdle(.singBoxError(ManagedSingBoxError.binaryNotInstalled.localizedDescription))
            return
        }
        guard !singBoxProfile.parsedNodes.isEmpty else {
            setFeedbackBannerIfIdle(.singBoxError(SingBoxConfigError.noNodesAvailable.localizedDescription))
            return
        }
        guard beginWorkflowJob(.compilingConfig) else {
            markQueuedRecompileIfBusy()
            return
        }

        let profileSnapshot = singBoxProfile
        let wasRunning = singBoxStatus.isRunning
        logApp(.info, category: .singBox, "Compiling and validating sing-box config (nodes=\(profileSnapshot.parsedNodes.count), port=\(profileSnapshot.listenPort))")

        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.singBoxController.compileValidateAndInstallConfig(profile: profileSnapshot)
                await self.refreshSingBoxStatus()
                if autoRestartIfRunning && wasRunning {
                    _ = try await self.singBoxController.restart()
                    await self.refreshSingBoxStatus()
                    if self.config.sourceMode == .managedSingBox {
                        self.markProbeStale()
                        await self.runAutoProbe()
                    }
                }
                self.logApp(.info, category: .singBox, "Compiled and verified sing-box config (restarted=\(autoRestartIfRunning && wasRunning))")
                self.finishWorkflowJob(banner: .confirmed(.compileConfig), drainQueuedRecompile: true)
            } catch {
                Self.logger.error("Failed compiling/verifying sing-box config: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .singBox, "Failed compiling/verifying sing-box config: \(error.localizedDescription)")
                self.finishWorkflowJob(
                    banner: .singBoxError(error.localizedDescription),
                    drainQueuedRecompile: false
                )
            }
        }
    }

    public func toggleSingBoxRunning() {
        guard singBoxStatus.isInstalled else { return }
        guard beginWorkflowJob(.togglingSingBox) else { return }
        let shouldStop = singBoxStatus.isRunning
        logApp(.info, category: .singBox, shouldStop ? "Stopping managed sing-box service" : "Starting managed sing-box service")

        Task { [weak self] in
            guard let self else { return }
            do {
                if shouldStop {
                    await self.singBoxController.stop()
                } else {
                    if !self.singBoxStatus.hasValidConfig && !self.singBoxProfile.parsedNodes.isEmpty {
                        _ = try await self.singBoxController.compileValidateAndInstallConfig(profile: self.singBoxProfile)
                    }
                    _ = try await self.singBoxController.start()
                }
                await self.refreshSingBoxStatus()
                self.logApp(.info, category: .singBox, "Managed sing-box state updated: running=\(self.singBoxStatus.isRunning), pid=\(self.singBoxStatus.runningPID ?? 0)")
                self.finishWorkflowJob(banner: nil, drainQueuedRecompile: true)
                if self.config.sourceMode == .managedSingBox {
                    self.markProbeStale()
                    await self.runAutoProbe()
                }
            } catch {
                Self.logger.error("Failed toggling sing-box state: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .singBox, "Failed toggling sing-box state: \(error.localizedDescription)")
                self.finishWorkflowJob(
                    banner: .singBoxError(error.localizedDescription),
                    drainQueuedRecompile: true
                )
            }
        }
    }

    public func setSingBoxAutoStart(_ enabled: Bool) {
        guard beginWorkflowJob(.updatingAutoStart) else { return }
        singBoxProfile.autoStartOnLogin = enabled
        logApp(.info, category: .singBox, "Updating sing-box start-on-login: enabled=\(enabled)")
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.singBoxController.setAutoStartOnLogin(enabled)
                await self.refreshSingBoxStatus()
                self.finishWorkflowJob(banner: nil, drainQueuedRecompile: true)
            } catch {
                Self.logger.error("Failed updating sing-box auto-start: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .singBox, "Failed updating sing-box start-on-login: \(error.localizedDescription)")
                await self.refreshSingBoxStatus()
                self.finishWorkflowJob(
                    banner: .singBoxError(error.localizedDescription),
                    drainQueuedRecompile: true
                )
            }
        }
    }
}
