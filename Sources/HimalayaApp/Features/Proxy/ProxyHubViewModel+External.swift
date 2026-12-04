import Foundation
import HimalayaCore
import HimalayaInfra

extension ProxyHubViewModel {
    public func selectExternalPreset(_ preset: ProxyPreset) {
        clearFeedbackBannerIfIdle()
        config.apply(preset: preset)
        syncTextFieldsFromConfig()
        logApp(
            .info,
            category: .proxy,
            "Applied external preset \(preset.displayName) (\(config.normalizedHost):\(config.effectiveSocksPort))"
        )
        handleExternalConfigCommitted()
    }

    public func setRoutingMode(_ mode: ProxyRoutingMode) {
        guard config.routingMode != mode else { return }
        clearFeedbackBannerIfIdle()
        var updated = config
        updated.routingMode = mode
        config = updated
        logApp(.info, category: .proxy, "Changed routing mode to \(mode.rawValue)")
        if mode == .direct {
            cancelScheduledProbe()
            cancelProbe()
        } else {
            handleExternalConfigCommitted()
        }
    }

    public func setPortMode(_ mode: ProxyPortMode) {
        guard config.portMode != mode else { return }
        clearFeedbackBannerIfIdle()
        var updated = config
        updated.portMode = mode
        switch mode {
        case .split:
            if updated.socksPort == 0 { updated.socksPort = updated.mixedPort }
            if updated.httpPort == 0 { updated.httpPort = updated.mixedPort }
            if updated.httpsPort == 0 { updated.httpsPort = updated.httpPort }
        case .mixed:
            updated.mixedPort = updated.socksPort
        case .socks5Only:
            if updated.socksPort == 0 { updated.socksPort = updated.mixedPort }
        }
        updated.preset = ProxyPreset.detectPreset(
            portMode: updated.portMode,
            socksPort: updated.effectiveSocksPort,
            httpPort: updated.effectiveHttpPort
        )
        config = updated
        syncTextFieldsFromConfig()
        logApp(
            .info,
            category: .proxy,
            "Changed port mode to \(mode.rawValue) (socks=\(config.effectiveSocksPort), http=\(config.effectiveHttpPort))"
        )
        handleExternalConfigCommitted()
    }

    public func commitSocksOnlyPort(_ raw: String) {
        let digits = raw.filter(\.isNumber)
        if digits != socksPortText { socksPortText = digits }
        guard let port = Int(digits), (1...65535).contains(port) else {
            cancelScheduledProbe()
            return
        }
        if config.socksPort == port {
            resumeCommittedProbeIfStale()
            return
        }
        clearFeedbackBannerIfIdle()
        var updated = config
        updated.socksPort = port
        updated.preset = .custom
        config = updated
        handleExternalConfigCommitted()
    }

    /// Handles edits to the Address field.
    /// Triggers invisible smart-paste parsing ONLY on multi-character paste (`newValue.count - oldValue.count > 1`)
    /// so manual typing of `127.0.0.1:7890` or `http://...` is never hijacked mid-keystroke.
    /// Invalid drafts are NEVER committed to `config` and NEVER trigger a probe.
    public func handleHostFieldChange(oldValue: String, newValue: String, l10n: L10n) {
        let isLikelyPaste = (newValue.count - oldValue.count) > 1
        if isLikelyPaste, let parsed = ProxyURLParser.parse(newValue) {
            clearFeedbackBannerIfIdle()
            applyParsedEndpoint(parsed, l10n: l10n)
            return
        }
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidHostText(trimmed) else {
            cancelScheduledProbe()
            return
        }
        guard trimmed != config.host else {
            resumeCommittedProbeIfStale()
            return
        }
        clearFeedbackBannerIfIdle()
        var updated = config
        updated.host = trimmed
        config = updated
        handleExternalConfigCommitted()
    }

    public func applyParsedEndpoint(_ parsed: ParsedProxyEndpoint, l10n: L10n) {
        var updated = config
        updated.host = parsed.host
        switch parsed.scheme {
        case .http, .https:
            if updated.portMode == .split {
                if parsed.scheme == .http {
                    updated.httpPort = parsed.port
                } else {
                    updated.httpsPort = parsed.port
                }
            } else {
                updated.mixedPort = parsed.port
                updated.socksPort = parsed.port
                updated.httpPort = parsed.port
                updated.httpsPort = parsed.port
            }
        case .socks5, .socks5h, .unspecified:
            if updated.portMode == .mixed {
                updated.mixedPort = parsed.port
                updated.socksPort = parsed.port
                updated.httpPort = parsed.port
                updated.httpsPort = parsed.port
            } else {
                updated.socksPort = parsed.port
            }
        }
        updated.preset = ProxyPreset.detectPreset(
            portMode: updated.portMode,
            socksPort: updated.effectiveSocksPort,
            httpPort: updated.effectiveHttpPort
        )
        config = updated
        syncTextFieldsFromConfig()
        logApp(.info, category: .proxy, "Applied pasted proxy endpoint \(parsed.host):\(parsed.port)")
        handleExternalConfigCommitted()
    }

    public func commitMixedPort(_ raw: String) {
        let digits = raw.filter(\.isNumber)
        if digits != mixedPortText { mixedPortText = digits }
        guard let port = Int(digits), (1...65535).contains(port) else {
            cancelScheduledProbe()
            return
        }
        if config.mixedPort == port &&
            config.socksPort == port &&
            config.httpPort == port &&
            config.httpsPort == port {
            resumeCommittedProbeIfStale()
            return
        }
        clearFeedbackBannerIfIdle()
        var updated = config
        updated.mixedPort = port
        updated.socksPort = port
        updated.httpPort = port
        updated.httpsPort = port
        updated.preset = ProxyPreset.detectPreset(portMode: .mixed, socksPort: port, httpPort: port)
        config = updated
        handleExternalConfigCommitted()
    }

    public func commitSplitPort(socks: String? = nil, http: String? = nil, https: String? = nil) {
        if let socks {
            let digits = socks.filter(\.isNumber)
            if digits != socksPortText { socksPortText = digits }
        }
        if let http {
            let digits = http.filter(\.isNumber)
            if digits != httpPortText { httpPortText = digits }
        }
        if let https {
            let digits = https.filter(\.isNumber)
            if digits != httpsPortText { httpsPortText = digits }
        }

        let trimmedSocks = socksPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHttp = httpPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHttps = httpsPortText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let parsedSocks = Int(trimmedSocks), (1...65535).contains(parsedSocks),
              let parsedHttp = Int(trimmedHttp), (1...65535).contains(parsedHttp),
              let parsedHttps = Int(trimmedHttps), (1...65535).contains(parsedHttps) else {
            cancelScheduledProbe()
            return
        }

        if config.socksPort == parsedSocks &&
            config.httpPort == parsedHttp &&
            config.httpsPort == parsedHttps {
            resumeCommittedProbeIfStale()
            return
        }

        clearFeedbackBannerIfIdle()
        var updated = config
        updated.socksPort = parsedSocks
        updated.httpPort = parsedHttp
        updated.httpsPort = parsedHttps
        updated.preset = ProxyPreset.detectPreset(
            portMode: .split,
            socksPort: parsedSocks,
            httpPort: parsedHttp
        )
        config = updated
        handleExternalConfigCommitted()
    }

    public func commitNoProxy(_ raw: String, normalizeFieldText: Bool = true) {
        let normalized = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
        if normalizeFieldText && normalized != noProxyText {
            noProxyText = normalized
        }
        guard config.noProxy != normalized else { return }
        clearFeedbackBannerIfIdle()
        var updated = config
        updated.noProxy = normalized
        config = updated
        logApp(.info, category: .proxy, "Updated NO_PROXY rules (\(normalized.isEmpty ? "empty" : normalized))")
    }

    public func importFromSystemProxy(l10n: L10n) {
        guard beginWorkflowJob(.readingSystemProxy) else { return }
        externalDiscoveryTask?.cancel()
        logApp(.info, category: .proxy, "Reading macOS system proxy configuration")
        externalDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.externalDiscoveryTask = nil }
            let snapshot = SystemProxyReader.readCurrent()
            guard !Task.isCancelled else {
                if self.workflowState.activeJob == .readingSystemProxy {
                    self.finishWorkflowJob(banner: nil)
                }
                return
            }
            guard let snapshot else {
                self.logApp(.warning, category: .proxy, "No active macOS system proxy found")
                self.finishWorkflowJob(banner: .externalError(l10n.noSystemProxyFound))
                return
            }
            if let socks = snapshot.socksPort {
                var updated = self.config
                updated.routingMode = .externalProxy
                updated.host = snapshot.host
                updated.portMode = snapshot.portMode
                updated.mixedPort = socks
                updated.socksPort = socks
                updated.httpPort = snapshot.httpPort ?? socks
                updated.httpsPort = snapshot.httpsPort ?? updated.httpPort
                updated.preset = ProxyPreset.detectPreset(
                    portMode: updated.portMode,
                    socksPort: updated.effectiveSocksPort,
                    httpPort: updated.effectiveHttpPort
                )
                self.config = updated
                self.syncTextFieldsFromConfig()
                self.markProbeStale()
                self.logApp(
                    .info,
                    category: .proxy,
                    "Imported macOS system proxy \(snapshot.host):\(socks) (mode=\(snapshot.portMode.rawValue))"
                )
                self.finishWorkflowJob(banner: .confirmed(.systemProxy(port: socks)))
                _ = await self.probeAndAwait(reason: .configCommitted, l10n: l10n)
            } else if let http = snapshot.httpPort ?? snapshot.httpsPort {
                var updated = self.config
                updated.routingMode = .externalProxy
                updated.host = snapshot.host
                updated.portMode = .mixed
                updated.mixedPort = http
                updated.socksPort = http
                updated.httpPort = http
                updated.httpsPort = snapshot.httpsPort ?? http
                updated.preset = ProxyPreset.detectPreset(
                    portMode: .mixed,
                    socksPort: http,
                    httpPort: http
                )
                self.config = updated
                self.syncTextFieldsFromConfig()
                self.markProbeStale()
                let report = await self.probeAndAwait(reason: .configCommitted, l10n: l10n)
                guard !Task.isCancelled else {
                    if self.workflowState.activeJob == .readingSystemProxy {
                        self.finishWorkflowJob(banner: nil)
                    }
                    return
                }
                guard let report else {
                    if self.workflowState.activeJob == .readingSystemProxy {
                        self.finishWorkflowJob(banner: nil)
                    }
                    return
                }
                if report.isHealthy {
                    self.logApp(.info, category: .proxy, "Imported macOS system proxy \(snapshot.host):\(http) (mixed verified)")
                    self.finishWorkflowJob(banner: .confirmed(.systemProxy(port: http)))
                } else {
                    self.logApp(.warning, category: .proxy, "Imported macOS system proxy \(snapshot.host):\(http) is HTTP-only")
                    self.finishWorkflowJob(banner: .externalError(l10n.httpOnlyWarning))
                }
            } else {
                self.logApp(.warning, category: .proxy, "macOS system proxy snapshot contained no usable port")
                self.finishWorkflowJob(banner: .externalError(l10n.noSystemProxyFound))
            }
        }
    }

    public func runAutoScan(l10n: L10n) {
        guard beginWorkflowJob(.scanningExternal) else { return }
        externalDiscoveryTask?.cancel()
        candidatePickerState = .closed
        logApp(.info, category: .proxy, "Scanning local ports for active SOCKS5 proxies")
        externalDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.externalDiscoveryTask = nil }
            let found = await ProxyAutoDetector.scan()
            guard !Task.isCancelled else {
                if self.workflowState.activeJob == .scanningExternal {
                    self.finishWorkflowJob(banner: nil)
                }
                return
            }
            if found.isEmpty {
                self.logApp(.warning, category: .proxy, "Local proxy scan completed: 0 candidates found")
                self.candidatePickerState = .closed
                self.finishWorkflowJob(banner: .externalError(l10n.noLocalProxyFound))
            } else if found.count == 1 {
                self.logApp(.info, category: .proxy, "Local proxy scan found 1 candidate: \(found[0].host):\(found[0].socksPort)")
                self.finishWorkflowJob(banner: nil)
                self.applyDetectedCandidate(found[0])
            } else {
                self.logApp(.info, category: .proxy, "Local proxy scan found \(found.count) candidates; awaiting user selection")
                self.candidatePickerState = .presenting(found)
                self.finishWorkflowJob(banner: nil)
            }
        }
    }

    public func applyDetectedCandidate(_ candidate: DetectedProxyCandidate) {
        candidatePickerState = .closed
        var updated = config
        updated.routingMode = .externalProxy
        updated.preset = candidate.preset
        updated.host = candidate.host
        updated.portMode = candidate.portMode
        updated.mixedPort = candidate.socksPort
        updated.socksPort = candidate.socksPort
        updated.httpPort = candidate.httpPort
        updated.httpsPort = candidate.httpsPort
        config = updated
        syncTextFieldsFromConfig()
        logApp(
            .info,
            category: .proxy,
            "Applied scanned proxy candidate \(candidate.preset.displayName) at \(candidate.host):\(candidate.socksPort) (latency=\(candidate.latencyMs)ms)"
        )
        flashConfirmation(.autoScan(port: candidate.socksPort))
        markProbeStale()
        probe(reason: .configCommitted, l10n: activeL10n())
    }
}
