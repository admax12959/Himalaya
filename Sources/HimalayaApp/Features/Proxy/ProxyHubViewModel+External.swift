import Foundation
import HimalayaCore
import HimalayaInfra

extension ProxyHubViewModel {
    public func selectExternalPreset(_ preset: ProxyPreset) {
        clearFeedbackBannerIfIdle()
        config.apply(preset: preset)
        confirmCurrentConfig()
        syncTextFieldsFromConfig()
        logApp(
            .info,
            category: .proxy,
            "Applied external preset \(preset.displayName) (\(config.normalizedHost):\(config.effectiveSocksPort))"
        )
        handleExternalConfigCommitted()
    }

    public func setRoutingMode(_ mode: ProxyRoutingMode) {
        if config.routingMode == mode {
            confirmCurrentConfig()
            return
        }
        clearFeedbackBannerIfIdle()
        var updated = config
        updated.routingMode = mode
        config = updated
        confirmCurrentConfig()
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

    public func commitSocksOnlyPort(
        _ raw: String,
        probeDelayMs: Int = ProxyHubViewModel.configCommitDebounceMs
    ) {
        cancelPendingPortCommit()
        let digits = raw.filter(\.isNumber)
        if digits != socksPortText { socksPortText = digits }
        guard let port = Int(digits), (1...65535).contains(port) else {
            markProbeStale()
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
        handleExternalConfigCommitted(delayMs: probeDelayMs)
    }

    public func scheduleSocksOnlyPortCommit(
        _ raw: String,
        delayMs: Int = ProxyHubViewModel.fieldEditDebounceMs
    ) {
        let digits = raw.filter(\.isNumber)
        if digits != socksPortText { socksPortText = digits }
        guard let port = Int(digits), (1...65535).contains(port) else {
            cancelPendingPortCommit()
            markProbeStale()
            return
        }
        if config.socksPort == port {
            commitSocksOnlyPort(digits)
            return
        }
        scheduleDebouncedPortCommit(kind: .socks5Only, delayMs: delayMs)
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
            markProbeStale()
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
        confirmCurrentConfig()
        syncTextFieldsFromConfig()
        logApp(.info, category: .proxy, "Applied pasted proxy endpoint \(parsed.host):\(parsed.port)")
        handleExternalConfigCommitted()
    }

    public func commitMixedPort(
        _ raw: String,
        probeDelayMs: Int = ProxyHubViewModel.configCommitDebounceMs
    ) {
        cancelPendingPortCommit()
        let digits = raw.filter(\.isNumber)
        if digits != mixedPortText { mixedPortText = digits }
        guard let port = Int(digits), (1...65535).contains(port) else {
            markProbeStale()
            return
        }
        if config.mixedPort == port &&
            config.socksPort == port &&
            config.httpPort == port &&
            config.httpsPort == port {
            confirmCurrentConfig()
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
        handleExternalConfigCommitted(delayMs: probeDelayMs)
    }

    public func scheduleMixedPortCommit(
        _ raw: String,
        delayMs: Int = ProxyHubViewModel.fieldEditDebounceMs
    ) {
        let digits = raw.filter(\.isNumber)
        if digits != mixedPortText { mixedPortText = digits }
        guard let port = Int(digits), (1...65535).contains(port) else {
            cancelPendingPortCommit()
            markProbeStale()
            return
        }
        if config.mixedPort == port &&
            config.socksPort == port &&
            config.httpPort == port &&
            config.httpsPort == port {
            commitMixedPort(digits)
            return
        }
        scheduleDebouncedPortCommit(kind: .mixed, delayMs: delayMs)
    }

    public func commitSplitPort(
        socks: String? = nil,
        http: String? = nil,
        https: String? = nil,
        probeDelayMs: Int = ProxyHubViewModel.configCommitDebounceMs
    ) {
        cancelPendingPortCommit()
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
            markProbeStale()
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
        handleExternalConfigCommitted(delayMs: probeDelayMs)
    }

    public func scheduleSplitPortCommit(
        socks: String? = nil,
        http: String? = nil,
        https: String? = nil,
        delayMs: Int = ProxyHubViewModel.fieldEditDebounceMs
    ) {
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
            cancelPendingPortCommit()
            markProbeStale()
            return
        }

        if config.socksPort == parsedSocks &&
            config.httpPort == parsedHttp &&
            config.httpsPort == parsedHttps {
            commitSplitPort()
            return
        }

        scheduleDebouncedPortCommit(kind: .split, delayMs: delayMs)
    }

    public func commitNoProxy(_ raw: String, normalizeFieldText: Bool = true) {
        cancelPendingNoProxyCommit()
        let normalized = Self.normalizeNoProxyList(raw)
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

    public func scheduleNoProxyCommit(
        _ raw: String,
        delayMs: Int = ProxyHubViewModel.fieldEditDebounceMs
    ) {
        cancelPendingNoProxyCommit()
        let normalized = Self.normalizeNoProxyList(raw)
        guard config.noProxy != normalized else { return }
        noProxyCommitDebounceGeneration &+= 1
        let expectedGen = noProxyCommitDebounceGeneration
        let task = Task { [weak self] in
            defer {
                if let self, self.noProxyCommitDebounceGeneration == expectedGen {
                    self.noProxyCommitDebounceTask = nil
                    self.registerManagedTask(nil as Task<Void, Never>?, for: .noProxyCommitDebounce)
                }
            }
            if delayMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self, self.noProxyCommitDebounceGeneration == expectedGen else { return }
            self.commitNoProxy(self.noProxyText, normalizeFieldText: false)
        }
        noProxyCommitDebounceTask = task
        registerManagedTask(task, for: .noProxyCommitDebounce)
    }

    public func flushPendingPortCommit(probeDelayMs: Int = 0) {
        guard let kind = pendingPortCommitKind else { return }
        cancelPendingPortCommit()
        switch kind {
        case .mixed:
            commitMixedPort(mixedPortText, probeDelayMs: probeDelayMs)
        case .socks5Only:
            commitSocksOnlyPort(socksPortText, probeDelayMs: probeDelayMs)
        case .split:
            commitSplitPort(probeDelayMs: probeDelayMs)
        }
    }

    public func flushPendingNoProxyCommit(normalizeFieldText: Bool = false) {
        guard noProxyCommitDebounceTask != nil else { return }
        cancelPendingNoProxyCommit()
        commitNoProxy(noProxyText, normalizeFieldText: normalizeFieldText)
    }

    func cancelPendingFieldCommits() {
        cancelPendingPortCommit()
        cancelPendingNoProxyCommit()
    }

    private func cancelPendingPortCommit() {
        portCommitDebounceGeneration &+= 1
        portCommitDebounceTask?.cancel()
        portCommitDebounceTask = nil
        pendingPortCommitKind = nil
        registerManagedTask(nil as Task<Void, Never>?, for: .portCommitDebounce)
    }

    private func cancelPendingNoProxyCommit() {
        noProxyCommitDebounceGeneration &+= 1
        noProxyCommitDebounceTask?.cancel()
        noProxyCommitDebounceTask = nil
        registerManagedTask(nil as Task<Void, Never>?, for: .noProxyCommitDebounce)
    }

    private func scheduleDebouncedPortCommit(kind: PendingPortCommitKind, delayMs: Int) {
        portCommitDebounceTask?.cancel()
        portCommitDebounceGeneration &+= 1
        let expectedGen = portCommitDebounceGeneration
        pendingPortCommitKind = kind
        let task = Task { [weak self] in
            defer {
                if let self, self.portCommitDebounceGeneration == expectedGen {
                    self.portCommitDebounceTask = nil
                    self.pendingPortCommitKind = nil
                    self.registerManagedTask(nil as Task<Void, Never>?, for: .portCommitDebounce)
                }
            }
            if delayMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self, self.portCommitDebounceGeneration == expectedGen else { return }
            switch kind {
            case .mixed:
                self.commitMixedPort(self.mixedPortText, probeDelayMs: 0)
            case .socks5Only:
                self.commitSocksOnlyPort(self.socksPortText, probeDelayMs: 0)
            case .split:
                self.commitSplitPort(probeDelayMs: 0)
            }
        }
        portCommitDebounceTask = task
        registerManagedTask(task, for: .portCommitDebounce)
    }

    private static func normalizeNoProxyList(_ raw: String) -> String {
        raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
    }

    public func importFromSystemProxy(l10n: L10n) {
        guard beginWorkflowJob(.readingSystemProxy) else { return }
        externalDiscoveryTask?.cancel()
        externalDiscoveryGeneration &+= 1
        if externalDiscoveryGeneration == 0 {
            externalDiscoveryGeneration = 1
        }
        let generation = externalDiscoveryGeneration
        let reader = systemProxyReader
        logApp(.info, category: .proxy, "Reading macOS system proxy configuration")
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.externalDiscoveryGeneration == generation {
                    self.externalDiscoveryTask = nil
                    self.registerManagedTask(nil as Task<Void, Never>?, for: .externalDiscovery)
                }
            }
            let snapshot = await Self.runDetachedCancellable(priority: .userInitiated) {
                reader()
            }
            guard !Task.isCancelled, self.externalDiscoveryGeneration == generation else {
                if self.externalDiscoveryGeneration == generation && self.workflowState.activeJob == .readingSystemProxy {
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
                self.confirmCurrentConfig()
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
                self.confirmCurrentConfig()
                self.syncTextFieldsFromConfig()
                self.markProbeStale()
                let report = await self.probeAndAwait(reason: .configCommitted, l10n: l10n)
                guard !Task.isCancelled, self.externalDiscoveryGeneration == generation else {
                    if self.externalDiscoveryGeneration == generation && self.workflowState.activeJob == .readingSystemProxy {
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
        externalDiscoveryTask = task
        registerManagedTask(task, for: .externalDiscovery)
    }

    public func runAutoScan(l10n: L10n) {
        guard beginWorkflowJob(.scanningExternal) else { return }
        externalDiscoveryTask?.cancel()
        externalDiscoveryGeneration &+= 1
        if externalDiscoveryGeneration == 0 {
            externalDiscoveryGeneration = 1
        }
        let generation = externalDiscoveryGeneration
        candidatePickerState = .closed
        logApp(.info, category: .proxy, "Scanning local ports for active SOCKS5 proxies")
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.externalDiscoveryGeneration == generation {
                    self.externalDiscoveryTask = nil
                    self.registerManagedTask(nil as Task<Void, Never>?, for: .externalDiscovery)
                }
            }
            let found = await ProxyAutoDetector.scan()
            guard !Task.isCancelled, self.externalDiscoveryGeneration == generation else {
                if self.externalDiscoveryGeneration == generation && self.workflowState.activeJob == .scanningExternal {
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
        externalDiscoveryTask = task
        registerManagedTask(task, for: .externalDiscovery)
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
        confirmCurrentConfig()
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

    public func refreshDiscoveredChannels() {
        guard enableIO else {
            isScanningChannels = false
            return
        }
        channelScanTask?.cancel()
        channelScanGeneration &+= 1
        if channelScanGeneration == 0 {
            channelScanGeneration = 1
        }
        let generation = channelScanGeneration
        let reader = systemProxyReader
        isScanningChannels = true

        let task = Task { [weak self] in
            defer {
                if let self, self.channelScanGeneration == generation {
                    self.isScanningChannels = false
                    self.channelScanTask = nil
                    self.registerManagedTask(nil as Task<Void, Never>?, for: .channelScan)
                }
            }
            async let scannedCandidates = ProxyAutoDetector.scan()
            async let systemProxySnapshot = Self.runDetachedCancellable(priority: .userInitiated) {
                reader()
            }
            async let localInterfaces = Self.runDetachedCancellable(priority: .userInitiated) {
                ProxySentinelProbeService.inspectLocalInterfaces()
            }

            let candidates = await scannedCandidates
            let systemProxy = await systemProxySnapshot
            let interfaces = await localInterfaces

            guard !Task.isCancelled, let self, self.channelScanGeneration == generation else {
                return
            }

            let l10n = self.activeL10n()
            var channels: [DiscoveredProxyChannel] = []
            channels.reserveCapacity(candidates.count + 1 + interfaces.activeTunnelInterfaces.count + interfaces.physicalInterfaces.count)
            var seenEndpoints: Set<String> = []

            for candidate in candidates {
                seenEndpoints.insert("\(candidate.host):\(candidate.socksPort)")
                let protoSummary: String = switch candidate.portMode {
                case .mixed:
                    "Mixed · \(candidate.latencyMs) ms"
                case .split:
                    "SOCKS5 :\(candidate.socksPort) / HTTP :\(candidate.httpPort) · \(candidate.latencyMs) ms"
                case .socks5Only:
                    "SOCKS5 · \(candidate.latencyMs) ms"
                }
                channels.append(
                    DiscoveredProxyChannel(
                        id: "external.\(candidate.preset.rawValue).\(candidate.host).\(candidate.socksPort)",
                        title: candidate.preset.displayName,
                        detail: "\(candidate.host):\(candidate.socksPort)",
                        protocolSummary: protoSummary,
                        kind: .externalProxy(
                            host: candidate.host,
                            port: candidate.socksPort,
                            portMode: candidate.portMode,
                            preset: candidate.preset,
                            httpPort: candidate.httpPort,
                            httpsPort: candidate.httpsPort,
                            latencyMs: candidate.latencyMs
                        )
                    )
                )
            }

            if let snapshot = systemProxy,
               let primaryPort = snapshot.socksPort ?? snapshot.httpPort ?? snapshot.httpsPort
            {
                let key = "\(snapshot.host):\(primaryPort)"
                if !seenEndpoints.contains(key) {
                    seenEndpoints.insert(key)
                    let portMode: ProxyPortMode = snapshot.socksPort != nil ? snapshot.portMode : .mixed
                    let httpPort = snapshot.httpPort ?? primaryPort
                    let httpsPort = snapshot.httpsPort ?? httpPort
                    let preset = ProxyPreset.detectPreset(
                        portMode: portMode,
                        socksPort: primaryPort,
                        httpPort: httpPort
                    )
                    let protoSummary: String = switch portMode {
                    case .mixed:
                        "Mixed"
                    case .split:
                        "SOCKS5 :\(primaryPort) / HTTP :\(httpPort)"
                    case .socks5Only:
                        "SOCKS5"
                    }
                    channels.append(
                        DiscoveredProxyChannel(
                            id: "system.\(snapshot.host).\(primaryPort)",
                            title: l10n.proxyChannelSystemProxyTitle,
                            detail: "\(snapshot.host):\(primaryPort)",
                            protocolSummary: protoSummary,
                            kind: .externalProxy(
                                host: snapshot.host,
                                port: primaryPort,
                                portMode: portMode,
                                preset: preset,
                                httpPort: httpPort,
                                httpsPort: httpsPort,
                                latencyMs: 0
                            )
                        )
                    )
                }
            }

            for tun in interfaces.activeTunnelInterfaces where tun.hasPrefix("utun") {
                channels.append(
                    DiscoveredProxyChannel(
                        id: "tun.\(tun)",
                        title: l10n.proxyChannelTUNTitle,
                        detail: tun,
                        protocolSummary: "TUN",
                        kind: .transparentTUN(interface: tun)
                    )
                )
            }

            for nic in interfaces.physicalInterfaces {
                channels.append(
                    DiscoveredProxyChannel(
                        id: "gateway.\(nic)",
                        title: l10n.proxyChannelGatewayTitle,
                        detail: "\(l10n.proxyChannelInterfacePrefix) \(nic)",
                        protocolSummary: l10n.proxyChannelGatewayTag,
                        kind: .transparentGateway(interface: nic)
                    )
                )
            }

            self.discoveredChannels = channels
        }
        channelScanTask = task
        registerManagedTask(task, for: .channelScan)
    }

    public func applyDiscoveredChannel(_ channel: DiscoveredProxyChannel) {
        clearFeedbackBannerIfIdle()
        switch channel.kind {
        case .externalProxy(
            let host,
            let port,
            let portMode,
            let preset,
            let httpPort,
            let httpsPort,
            let latencyMs
        ):
            var updated = config
            updated.routingMode = .externalProxy
            updated.preset = preset
            updated.host = host
            updated.portMode = portMode
            updated.mixedPort = port
            updated.socksPort = port
            updated.httpPort = httpPort
            updated.httpsPort = httpsPort
            config = updated
            confirmCurrentConfig()
            syncTextFieldsFromConfig()
            logApp(
                .info,
                category: .proxy,
                "Applied discovered proxy channel \(preset.displayName) at \(host):\(port) (latency=\(latencyMs)ms)"
            )
            flashConfirmation(.autoScan(port: port))
            markProbeStale()
            if enableIO {
                probe(reason: .configCommitted, l10n: activeL10n())
            }

        case .transparentTUN(let iface), .transparentGateway(let iface):
            setRoutingMode(.direct)
            logApp(.info, category: .proxy, "Applied transparent channel on \(iface)")
        }
    }

    @discardableResult
    public func commitSmartEndpoint(
        _ raw: String,
        probeDelayMs: Int = ProxyHubViewModel.configCommitDebounceMs
    ) -> Bool {
        flushPendingNoProxyCommit(normalizeFieldText: false)
        guard let parsed = ProxyURLParser.parse(raw),
              Self.isValidHostText(parsed.host),
              (1...65535).contains(parsed.port)
        else {
            markProbeStale()
            return false
        }

        let targetPortMode: ProxyPortMode = {
            if parsed.scheme == .socks5
                || parsed.scheme == .socks5h
                || parsed.port == 1080
                || parsed.port == 10808
            {
                return .socks5Only
            }
            return .mixed
        }()

        var updated = config
        updated.routingMode = .externalProxy
        updated.host = parsed.host
        updated.portMode = targetPortMode
        updated.mixedPort = parsed.port
        updated.socksPort = parsed.port
        if targetPortMode == .mixed {
            updated.httpPort = parsed.port
            updated.httpsPort = parsed.port
        }
        updated.preset = ProxyPreset.detectPreset(
            portMode: updated.portMode,
            socksPort: updated.effectiveSocksPort,
            httpPort: updated.effectiveHttpPort
        )

        if updated == config {
            confirmCurrentConfig()
            syncTextFieldsFromConfig()
            if probeState.isStale || probeState == .unprobed {
                handleExternalConfigCommitted(delayMs: probeDelayMs)
            }
            return true
        }

        clearFeedbackBannerIfIdle()
        config = updated
        confirmCurrentConfig()
        syncTextFieldsFromConfig()
        logApp(
            .info,
            category: .proxy,
            "Committed smart proxy endpoint \(parsed.host):\(parsed.port) (mode=\(targetPortMode.rawValue))"
        )
        handleExternalConfigCommitted(delayMs: probeDelayMs)
        return true
    }
}
