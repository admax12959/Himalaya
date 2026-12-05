public import Foundation
import HimalayaCore

public struct GeoIPEnrichmentResult: Sendable, Equatable, Hashable {
    public let ip: String
    public let asn: String?
    public let org: String?
    public let location: String?
    public let countryCode: String?
    public let latitude: Double?
    public let longitude: Double?
    public let carrierTag: String?
    public let rdns: String?
    public let isPrivateOrFakeIP: Bool

    public init(
        ip: String,
        asn: String? = nil,
        org: String? = nil,
        location: String? = nil,
        countryCode: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        carrierTag: String? = nil,
        rdns: String? = nil,
        isPrivateOrFakeIP: Bool = false
    ) {
        self.ip = ip
        self.asn = asn
        self.org = org
        self.location = location
        self.countryCode = countryCode
        self.latitude = latitude
        self.longitude = longitude
        self.carrierTag = carrierTag
        self.rdns = rdns
        self.isPrivateOrFakeIP = isPrivateOrFakeIP
    }
}

/// Offline-first, single-flight, LRU-cached GeoIP/ASN enricher for traceroute hops.
///
/// Guarantees:
/// - **Offline-First (0ms)**: Non-public IPs never leave the device; public hops immediately match
///   `OfflineCarrierClassifier` CIDR/ASN rules.
/// - **Bounded LRU + TTL**: 1,024-entry LRU cache with 30-minute TTL (`1,800s`).
/// - **Single-Flight & Bounded Concurrency**: Concurrent requests for the same IP share one in-flight task,
///   and total concurrent remote lookups are capped at `4`.
/// - **Proxy Route Compliance & Silent Degradation**: Cache-missed public IP lookups strictly obey
///   the supplied `HTTPProxyRoute` (zero direct traffic leaks) and degrade silently on offline/rate-limit errors.
public actor GeoIPASNEnricher {
    public static let maxCacheEntries: Int = 1_024
    public static let defaultTTLSeconds: TimeInterval = 1_800
    public static let maxConcurrentLookups: Int = 4
    public static let lookupTimeout: TimeInterval = 2.5
    public static let maxResponseBytes: Int64 = 8_192

    public typealias RemoteGeoIPFetcher = @Sendable (
        _ canonicalIP: String,
        _ route: HTTPProxyRoute
    ) async throws -> GeoIPEnrichmentResult?

    private struct CacheEntry {
        var result: GeoIPEnrichmentResult
        var expiresAt: Date
    }

    private let maxEntries: Int
    private let ttlSeconds: TimeInterval
    private let maxConcurrency: Int
    private let nowProvider: @Sendable () -> Date
    private let remoteFetcher: RemoteGeoIPFetcher

    private struct InFlightEntry {
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<GeoIPEnrichmentResult?, Never>]
    }

    private var cache: [String: CacheEntry] = [:]
    private var lruKeys: [String] = []
    private var inFlight: [String: InFlightEntry] = [:]
    private var activeLookups: Int = 0
    private var concurrencyWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        maxEntries: Int = GeoIPASNEnricher.maxCacheEntries,
        ttlSeconds: TimeInterval = GeoIPASNEnricher.defaultTTLSeconds,
        maxConcurrency: Int = GeoIPASNEnricher.maxConcurrentLookups,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        httpTransport: @escaping NetworkDiagnosticsService.HTTPTransport = NetworkDiagnosticsService.defaultHTTPTransport,
        remoteFetcher: RemoteGeoIPFetcher? = nil
    ) {
        self.maxEntries = max(1, maxEntries)
        self.ttlSeconds = max(1, ttlSeconds)
        self.maxConcurrency = max(1, maxConcurrency)
        self.nowProvider = nowProvider
        if let remoteFetcher {
            self.remoteFetcher = remoteFetcher
        } else {
            self.remoteFetcher = { canonicalIP, route in
                try await Self.defaultFetchGeoIP(
                    canonicalIP: canonicalIP,
                    route: route,
                    httpTransport: httpTransport
                )
            }
        }
    }

    public func enrich(
        ip: String?,
        route: HTTPProxyRoute
    ) async -> GeoIPEnrichmentResult? {
        guard let rawIP = ip?.trimmingCharacters(in: .whitespacesAndNewlines), !rawIP.isEmpty else {
            return nil
        }

        switch OfflineCarrierClassifier.evaluateTraceTargetGate(rawIP) {
        case .blocked(let scope):
            return GeoIPEnrichmentResult(
                ip: rawIP,
                isPrivateOrFakeIP: scope.isPrivateOrFakeIP
            )

        case .allowed(let canonicalIP, _):
            let offlineMatch = OfflineCarrierClassifier.classify(ip: canonicalIP)
            let now = nowProvider()

            if let cached = cachedResult(for: canonicalIP, now: now) {
                return Self.merge(remote: cached, offline: offlineMatch, canonicalIP: canonicalIP)
            }

            let fetched = await fetchSingleFlight(canonicalIP: canonicalIP, route: route)
            if let fetched {
                let merged = Self.merge(remote: fetched, offline: offlineMatch, canonicalIP: canonicalIP)
                storeCache(merged, for: canonicalIP, now: nowProvider())
                return merged
            }

            // Silent degradation: return 0ms offline CIDR/ASN classification without throwing.
            if let offlineMatch {
                return GeoIPEnrichmentResult(
                    ip: canonicalIP,
                    asn: offlineMatch.asn,
                    org: offlineMatch.organization,
                    carrierTag: offlineMatch.carrierTag,
                    isPrivateOrFakeIP: false
                )
            }
            return GeoIPEnrichmentResult(ip: canonicalIP, isPrivateOrFakeIP: false)
        }
    }

    public func cacheCount() -> Int {
        cache.count
    }

    public func clearCache() {
        cache.removeAll()
        lruKeys.removeAll()
    }

    // MARK: - Single-Flight & Bounded Concurrency

    private func fetchSingleFlight(
        canonicalIP: String,
        route: HTTPProxyRoute
    ) async -> GeoIPEnrichmentResult? {
        guard !Task.isCancelled else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                registerInFlightWaiter(
                    canonicalIP: canonicalIP,
                    waiterID: waiterID,
                    route: route,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task {
                await self.cancelInFlightWaiter(canonicalIP: canonicalIP, waiterID: waiterID)
            }
        }
    }

    private func registerInFlightWaiter(
        canonicalIP: String,
        waiterID: UUID,
        route: HTTPProxyRoute,
        continuation: CheckedContinuation<GeoIPEnrichmentResult?, Never>
    ) {
        if Task.isCancelled {
            continuation.resume(returning: nil)
            return
        }
        if var existing = inFlight[canonicalIP] {
            existing.waiters[waiterID] = continuation
            inFlight[canonicalIP] = existing
            return
        }

        let fetcher = self.remoteFetcher
        var entry = InFlightEntry(task: nil, waiters: [waiterID: continuation])
        let task = Task<Void, Never> {
            await self.acquireConcurrencySlot()
            defer { self.releaseConcurrencySlot() }
            guard !Task.isCancelled else {
                self.completeInFlight(canonicalIP: canonicalIP, result: nil)
                return
            }
            let result: GeoIPEnrichmentResult?
            do {
                result = try await fetcher(canonicalIP, route)
            } catch {
                // Silent degradation on offline / timeout / rate-limit errors.
                result = nil
            }
            self.completeInFlight(canonicalIP: canonicalIP, result: result)
        }
        entry.task = task
        inFlight[canonicalIP] = entry
    }

    private func cancelInFlightWaiter(canonicalIP: String, waiterID: UUID) {
        guard var entry = inFlight[canonicalIP],
              let continuation = entry.waiters.removeValue(forKey: waiterID)
        else {
            return
        }
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: canonicalIP)
            entry.task?.cancel()
        } else {
            inFlight[canonicalIP] = entry
        }
        continuation.resume(returning: nil)
    }

    private func completeInFlight(canonicalIP: String, result: GeoIPEnrichmentResult?) {
        guard let entry = inFlight.removeValue(forKey: canonicalIP) else {
            return
        }
        for continuation in entry.waiters.values {
            continuation.resume(returning: result)
        }
    }

    private func acquireConcurrencySlot() async {
        if activeLookups < maxConcurrency {
            activeLookups += 1
            return
        }
        await withCheckedContinuation { continuation in
            concurrencyWaiters.append(continuation)
        }
    }

    private func releaseConcurrencySlot() {
        if !concurrencyWaiters.isEmpty {
            let next = concurrencyWaiters.removeFirst()
            next.resume()
        } else {
            activeLookups = max(0, activeLookups - 1)
        }
    }

    // MARK: - 1024-Entry LRU + 30-Minute TTL Cache

    private func cachedResult(for key: String, now: Date) -> GeoIPEnrichmentResult? {
        guard let entry = cache[key] else { return nil }
        if now >= entry.expiresAt {
            cache.removeValue(forKey: key)
            lruKeys.removeAll { $0 == key }
            return nil
        }
        touchLRUKey(key)
        return entry.result
    }

    private func storeCache(_ result: GeoIPEnrichmentResult, for key: String, now: Date) {
        if cache[key] == nil && cache.count >= maxEntries, !lruKeys.isEmpty {
            let evicted = lruKeys.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        cache[key] = CacheEntry(result: result, expiresAt: now.addingTimeInterval(ttlSeconds))
        touchLRUKey(key)
    }

    private func touchLRUKey(_ key: String) {
        if let idx = lruKeys.firstIndex(of: key) {
            lruKeys.remove(at: idx)
        }
        lruKeys.append(key)
    }

    // MARK: - Default Controlled HTTPS GeoIP Lookup & Merge

    private static func defaultFetchGeoIP(
        canonicalIP: String,
        route: HTTPProxyRoute,
        httpTransport: NetworkDiagnosticsService.HTTPTransport
    ) async throws -> GeoIPEnrichmentResult? {
        guard let encodedIP = canonicalIP.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://ipinfo.io/\(encodedIP)/json")
        else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = lookupTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Himalaya-Sentinel", forHTTPHeaderField: "User-Agent")

        let response = try await httpTransport(
            request,
            route,
            ["ipinfo.io"],
            maxResponseBytes,
            lookupTimeout
        )
        guard (200...299).contains(response.statusCode) else {
            return nil
        }
        return parseIPInfoLookupJSON(response.data, canonicalIP: canonicalIP)
    }

    private struct IPInfoLookupDTO: Decodable {
        let ip: String?
        let hostname: String?
        let city: String?
        let region: String?
        let country: String?
        let loc: String?
        let org: String?
    }

    public static func parseIPInfoLookupJSON(
        _ data: Data,
        canonicalIP: String
    ) -> GeoIPEnrichmentResult? {
        guard let dto = try? JSONDecoder().decode(IPInfoLookupDTO.self, from: data) else {
            return nil
        }
        let country: String? = dto.country.flatMap { raw in
            let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard upper.count == 2, upper != "XX",
                  upper.unicodeScalars.allSatisfy({ $0 >= "A" && $0 <= "Z" }) else {
                return nil
            }
            return upper
        }
        let city = dto.city?.trimmingCharacters(in: .whitespacesAndNewlines)
        let locationParts = [
            (city?.isEmpty == false) ? city : nil,
            country
        ].compactMap { $0 }
        let location = locationParts.isEmpty ? nil : locationParts.joined(separator: ", ")

        let (parsedASN, parsedOrg) = splitASOrg(dto.org)
        let (lat, lon) = parseLocCoordinates(dto.loc)
        let hostname = dto.hostname?.trimmingCharacters(in: .whitespacesAndNewlines)

        return GeoIPEnrichmentResult(
            ip: canonicalIP,
            asn: parsedASN,
            org: parsedOrg,
            location: location,
            countryCode: country,
            latitude: lat,
            longitude: lon,
            carrierTag: nil,
            rdns: (hostname?.isEmpty == false) ? hostname : nil,
            isPrivateOrFakeIP: false
        )
    }

    private static func splitASOrg(_ raw: String?) -> (asn: String?, org: String?) {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return (nil, nil)
        }
        if trimmed.uppercased().hasPrefix("AS") {
            if let spaceIdx = trimmed.firstIndex(where: \.isWhitespace) {
                let asn = String(trimmed[..<spaceIdx]).uppercased()
                let org = String(trimmed[spaceIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return (asn, org.isEmpty ? nil : org)
            }
            return (trimmed.uppercased(), nil)
        }
        return (nil, trimmed)
    }

    private static func parseLocCoordinates(_ raw: String?) -> (lat: Double?, lon: Double?) {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return (nil, nil)
        }
        let parts = trimmed.split(separator: ",", maxSplits: 1).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard parts.count == 2,
              let lat = Double(parts[0]),
              let lon = Double(parts[1]),
              lat.isFinite, lon.isFinite,
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon)
        else {
            return (nil, nil)
        }
        return (lat, lon)
    }

    private static func merge(
        remote: GeoIPEnrichmentResult,
        offline: OfflineCarrierMatch?,
        canonicalIP: String
    ) -> GeoIPEnrichmentResult {
        let refinedOffline = OfflineCarrierClassifier.classify(
            ip: canonicalIP,
            asn: remote.asn ?? offline?.asn,
            org: remote.org ?? offline?.organization
        ) ?? offline

        let popFallback: (location: String, countryCode: String, latitude: Double, longitude: Double)? = {
            guard remote.latitude == nil || remote.longitude == nil else { return nil }
            let query = remote.location ?? refinedOffline?.location ?? ""
            guard !query.isEmpty else { return nil }
            return OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: query)
        }()

        return GeoIPEnrichmentResult(
            ip: canonicalIP,
            asn: remote.asn ?? refinedOffline?.asn,
            org: remote.org ?? refinedOffline?.organization,
            location: remote.location ?? popFallback?.location ?? refinedOffline?.location,
            countryCode: remote.countryCode ?? popFallback?.countryCode ?? refinedOffline?.countryCode,
            latitude: remote.latitude ?? popFallback?.latitude ?? refinedOffline?.latitude,
            longitude: remote.longitude ?? popFallback?.longitude ?? refinedOffline?.longitude,
            carrierTag: refinedOffline?.carrierTag ?? remote.carrierTag,
            rdns: remote.rdns,
            isPrivateOrFakeIP: false
        )
    }
}
