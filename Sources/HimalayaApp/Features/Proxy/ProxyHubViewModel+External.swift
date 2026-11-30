import Foundation
import HimalayaCore
import HimalayaInfra

extension ProxyHubViewModel {
    public func selectExternalPreset(_ preset: ProxyPreset) {
        externalErrorMessage = nil
        config.apply(preset: preset)
        config.sourceMode = .external
        syncTextFieldsFromConfig()
        scheduleAutoProbe()
    }

    public func setPortMode(_ mode: ProxyPortMode) {
        guard config.portMode != mode else { return }
        externalErrorMessage = nil
        config.portMode = mode
        if mode == .split {
            if config.socksPort == 0 { config.socksPort = config.mixedPort }
            if config.httpPort == 0 { config.httpPort = config.mixedPort }
            if config.httpsPort == 0 { config.httpsPort = config.httpPort }
        } else {
            config.mixedPort = config.socksPort
        }
        config.preset = ProxyPreset.detectPreset(
            portMode: config.portMode,
            socksPort: config.effectiveSocksPort,
            httpPort: config.effectiveHttpPort
        )
        syncTextFieldsFromConfig()
        scheduleAutoProbe()
    }

    /// Handles edits to the Address field.
    /// Triggers invisible smart-paste parsing ONLY on multi-character paste (`newValue.count - oldValue.count > 1`)
    /// so manual typing of `127.0.0.1:7890` or `http://...` is never hijacked mid-keystroke.
    public func handleHostFieldChange(oldValue: String, newValue: String, l10n: L10n) {
        externalErrorMessage = nil
        let isLikelyPaste = (newValue.count - oldValue.count) > 1
        if isLikelyPaste, let parsed = ProxyURLParser.parse(newValue) {
            applyParsedEndpoint(parsed, l10n: l10n)
            return
        }
        config.host = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        scheduleAutoProbe()
    }

    public func applyParsedEndpoint(_ parsed: ParsedProxyEndpoint, l10n: L10n) {
        config.host = parsed.host
        switch parsed.scheme {
        case .http, .https:
            if config.portMode == .split {
                if parsed.scheme == .http {
                    config.httpPort = parsed.port
                } else {
                    config.httpsPort = parsed.port
                }
            } else {
                config.mixedPort = parsed.port
                config.socksPort = parsed.port
                config.httpPort = parsed.port
                config.httpsPort = parsed.port
            }
        case .socks5, .socks5h, .unspecified:
            if config.portMode == .mixed {
                config.mixedPort = parsed.port
                config.socksPort = parsed.port
                config.httpPort = parsed.port
                config.httpsPort = parsed.port
            } else {
                config.socksPort = parsed.port
            }
        }
        config.preset = ProxyPreset.detectPreset(
            portMode: config.portMode,
            socksPort: config.effectiveSocksPort,
            httpPort: config.effectiveHttpPort
        )
        syncTextFieldsFromConfig()
        Task {
            await runAutoProbe()
            if lastHealthReport?.httpOnlyDetected == true {
                externalErrorMessage = l10n.httpOnlyWarning
            }
        }
    }

    public func commitMixedPort(_ raw: String) {
        let digits = raw.filter(\.isNumber)
        if digits != mixedPortText { mixedPortText = digits }
        guard let port = Int(digits), (1...65535).contains(port) else { return }
        externalErrorMessage = nil
        config.mixedPort = port
        config.socksPort = port
        config.httpPort = port
        config.httpsPort = port
        config.preset = ProxyPreset.detectPreset(portMode: .mixed, socksPort: port, httpPort: port)
        scheduleAutoProbe()
    }

    public func commitSplitPort(socks: String? = nil, http: String? = nil, https: String? = nil) {
        externalErrorMessage = nil
        if let socks {
            let d = socks.filter(\.isNumber)
            if d != socksPortText { socksPortText = d }
            if let p = Int(d), (1...65535).contains(p) { config.socksPort = p }
        }
        if let http {
            let d = http.filter(\.isNumber)
            if d != httpPortText { httpPortText = d }
            if let p = Int(d), (1...65535).contains(p) { config.httpPort = p }
        }
        if let https {
            let d = https.filter(\.isNumber)
            if d != httpsPortText { httpsPortText = d }
            if let p = Int(d), (1...65535).contains(p) { config.httpsPort = p }
        }
        config.preset = ProxyPreset.detectPreset(
            portMode: .split,
            socksPort: config.socksPort,
            httpPort: config.httpPort
        )
        scheduleAutoProbe()
    }

    public func importFromSystemProxy(l10n: L10n) {
        externalErrorMessage = nil
        operationPhase = .readingSystemProxy
        Task {
            let snapshot = SystemProxyReader.readCurrent()
            operationPhase = .idle
            guard let snapshot else {
                externalErrorMessage = l10n.noSystemProxyFound
                return
            }
            config.sourceMode = .external
            config.host = snapshot.host
            if let socks = snapshot.socksPort {
                config.portMode = snapshot.portMode
                config.mixedPort = socks
                config.socksPort = socks
                config.httpPort = snapshot.httpPort ?? socks
                config.httpsPort = snapshot.httpsPort ?? config.httpPort
                config.preset = ProxyPreset.detectPreset(
                    portMode: config.portMode,
                    socksPort: config.effectiveSocksPort,
                    httpPort: config.effectiveHttpPort
                )
                syncTextFieldsFromConfig()
                flashConfirmation(.systemProxy, badge: ":\(socks)")
                await runAutoProbe()
            } else if let http = snapshot.httpPort ?? snapshot.httpsPort {
                config.portMode = .mixed
                config.mixedPort = http
                config.socksPort = http
                config.httpPort = http
                config.httpsPort = snapshot.httpsPort ?? http
                syncTextFieldsFromConfig()
                await runAutoProbe()
                if lastHealthReport?.isHealthy == true {
                    flashConfirmation(.systemProxy, badge: ":\(http)")
                } else {
                    externalErrorMessage = l10n.httpOnlyWarning
                }
            }
        }
    }

    public func runAutoScan(l10n: L10n) {
        externalErrorMessage = nil
        operationPhase = .scanningExternal
        Task {
            let found = await ProxyAutoDetector.scan()
            operationPhase = .idle
            detectedCandidates = found
            if found.isEmpty {
                externalErrorMessage = l10n.noLocalProxyFound
            } else if found.count == 1 {
                applyDetectedCandidate(found[0])
            } else {
                showDetectedCandidatesPopover = true
            }
        }
    }

    public func applyDetectedCandidate(_ candidate: DetectedProxyCandidate) {
        showDetectedCandidatesPopover = false
        externalErrorMessage = nil
        config.sourceMode = .external
        config.preset = candidate.preset
        config.host = candidate.host
        config.portMode = candidate.portMode
        config.mixedPort = candidate.socksPort
        config.socksPort = candidate.socksPort
        config.httpPort = candidate.httpPort
        config.httpsPort = candidate.httpsPort
        syncTextFieldsFromConfig()
        flashConfirmation(.autoScan, badge: ":\(candidate.socksPort)")
        scheduleAutoProbe()
    }
}
