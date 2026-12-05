import Foundation

/// Geographic coordinate on the WGS-84 reference sphere (degrees).
public struct GlobeCoordinate: Codable, Sendable, Equatable, Hashable {
    public let lon: Double
    public let lat: Double

    public nonisolated init(lon: Double, lat: Double) {
        self.lon = lon
        self.lat = lat
    }
}

/// Camera center coordinate on the globe surface (degrees).
public struct GlobeCamera: Codable, Sendable, Equatable, Hashable {
    public let lon: Double
    public let lat: Double

    public nonisolated init(lon: Double, lat: Double) {
        self.lon = lon
        self.lat = lat
    }
}

/// Screen-space orthographic projection coordinates `(x, y)` and unit-sphere depth `z` (`z >= 0` faces camera).
public struct GlobeProjectedPoint: Sendable, Equatable, Hashable {
    public let x: Double
    public let y: Double
    public let z: Double

    public nonisolated init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    /// `true` when the point lies on the visible hemisphere facing the camera (`z >= 0`).
    public nonisolated var isVisible: Bool {
        z >= 0
    }
}

/// Sample along a spherical great-circle arc with optional radial altitude lift (`1.0` = sphere surface).
public struct GlobeArcSample: Codable, Sendable, Equatable, Hashable {
    public let lon: Double
    public let lat: Double
    public let altitude: Double

    public nonisolated init(lon: Double, lat: Double, altitude: Double = 1.0) {
        self.lon = lon
        self.lat = lat
        self.altitude = altitude
    }
}

/// Pure Foundation 3D orthographic globe projection, great-circle SLERP arc sampling,
/// spherical distance & auto-fit framing, bilingual POP/city localization, and Natural Earth 110m-grade coastlines.
public enum GlobeProjection {
    private nonisolated static let degToRad: Double = .pi / 180.0
    private nonisolated static let radToDeg: Double = 180.0 / .pi
    private nonisolated static let earthRadiusKm: Double = 6371.0
    private nonisolated static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Normalizes any finite longitude into `[-180, 180]`. Returns `0` for non-finite inputs.
    public nonisolated static func normalizeLongitude(_ lon: Double) -> Double {
        guard lon.isFinite else { return 0 }
        var wrapped = lon.truncatingRemainder(dividingBy: 360.0)
        if wrapped > 180.0 {
            wrapped -= 360.0
        } else if wrapped < -180.0 {
            wrapped += 360.0
        }
        return wrapped == 0 ? 0 : wrapped
    }

    /// Clamps latitude to `[-90, 90]`. Returns `0` for non-finite inputs.
    private nonisolated static func clampLatitude(_ lat: Double) -> Double {
        guard lat.isFinite else { return 0 }
        let clamped = min(90.0, max(-90.0, lat))
        return clamped == 0 ? 0 : clamped
    }

    /// Projects `(lon, lat)` onto a 2D viewport via standard orthographic projection centered on `camera`.
    ///
    /// Equations:
    /// - `x = cos(lat) * sin(dl)`
    /// - `y = cos(lat0) * sin(lat) - sin(lat0) * cos(lat) * cos(dl)`
    /// - `z = sin(lat0) * sin(lat) + cos(lat0) * cos(lat) * cos(dl)`
    /// - `sx = centerX + x * radius * altitude`
    /// - `sy = centerY - y * radius * altitude`
    public nonisolated static func project(
        lon: Double,
        lat: Double,
        camera: GlobeCamera,
        centerX: Double,
        centerY: Double,
        radius: Double,
        altitude: Double = 1.0
    ) -> GlobeProjectedPoint {
        guard lon.isFinite,
              lat.isFinite,
              camera.lon.isFinite,
              camera.lat.isFinite,
              centerX.isFinite,
              centerY.isFinite,
              radius.isFinite,
              altitude.isFinite
        else {
            return GlobeProjectedPoint(
                x: centerX.isFinite ? centerX : 0,
                y: centerY.isFinite ? centerY : 0,
                z: -1.0
            )
        }

        let latRad = clampLatitude(lat) * degToRad
        let lat0Rad = clampLatitude(camera.lat) * degToRad
        let dlRad = normalizeLongitude(lon - camera.lon) * degToRad

        let cosLat = cos(latRad)
        let sinLat = sin(latRad)
        let cosLat0 = cos(lat0Rad)
        let sinLat0 = sin(lat0Rad)
        let sinDL = sin(dlRad)
        let cosDL = cos(dlRad)

        let nx = cosLat * sinDL
        let ny = cosLat0 * sinLat - sinLat0 * cosLat * cosDL
        let z = sinLat0 * sinLat + cosLat0 * cosLat * cosDL

        let scale = radius * altitude
        let sx = centerX + nx * scale
        let sy = centerY - ny * scale

        return GlobeProjectedPoint(x: sx, y: sy, z: z)
    }

    /// Convenience overload projecting a `GlobeCoordinate`.
    public nonisolated static func project(
        _ coordinate: GlobeCoordinate,
        camera: GlobeCamera,
        centerX: Double,
        centerY: Double,
        radius: Double,
        altitude: Double = 1.0
    ) -> GlobeProjectedPoint {
        project(
            lon: coordinate.lon,
            lat: coordinate.lat,
            camera: camera,
            centerX: centerX,
            centerY: centerY,
            radius: radius,
            altitude: altitude
        )
    }

    /// Computes spherical linear interpolation (SLERP) samples along the great circle from `from` to `to`,
    /// applying radial altitude lift `1 + liftFactor * sin(pi * t) * min(1, omega / 1.3)`.
    public nonisolated static func slerpGreatCircle(
        from: GlobeCoordinate,
        to: GlobeCoordinate,
        steps: Int = 36,
        liftFactor: Double = 0.14
    ) -> [GlobeArcSample] {
        let safeSteps = max(1, steps)
        let safeLift = liftFactor.isFinite ? liftFactor : 0.0

        let fromLon = normalizeLongitude(from.lon)
        let fromLat = clampLatitude(from.lat)
        let toLon = normalizeLongitude(to.lon)
        let toLat = clampLatitude(to.lat)

        let lat0 = fromLat * degToRad
        let lon0 = fromLon * degToRad
        let lat1 = toLat * degToRad
        let lon1 = toLon * degToRad

        let x0 = cos(lat0) * cos(lon0)
        let y0 = cos(lat0) * sin(lon0)
        let z0 = sin(lat0)

        let x1 = cos(lat1) * cos(lon1)
        let y1 = cos(lat1) * sin(lon1)
        let z1 = sin(lat1)

        let dot = min(1.0, max(-1.0, x0 * x1 + y0 * y1 + z0 * z1))
        let omega = acos(dot)
        let sinOmega = sin(omega)

        // Precompute an orthogonal unit tangent vector in case endpoints are antipodal (sinOmega ~= 0, dot < 0).
        let antipodalAxis: (Double, Double, Double) = {
            let sx = abs(z0) < 0.9 ? 0.0 : 1.0
            let sy = 0.0
            let sz = abs(z0) < 0.9 ? 1.0 : 0.0
            let cx = y0 * sz - z0 * sy
            let cy = z0 * sx - x0 * sz
            let cz = x0 * sy - y0 * sx
            let len = sqrt(cx * cx + cy * cy + cz * cz)
            guard len > 1e-12 else { return (0.0, 1.0, 0.0) }
            return (cx / len, cy / len, cz / len)
        }()

        let angleScale = min(1.0, omega / 1.3)
        var samples: [GlobeArcSample] = []
        samples.reserveCapacity(safeSteps + 1)

        for i in 0...safeSteps {
            if i == 0 {
                samples.append(GlobeArcSample(lon: fromLon, lat: fromLat, altitude: 1.0))
                continue
            }
            if i == safeSteps {
                samples.append(GlobeArcSample(lon: toLon, lat: toLat, altitude: 1.0))
                continue
            }

            let t = Double(i) / Double(safeSteps)
            let altitude = 1.0 + safeLift * sin(.pi * t) * angleScale

            let vx: Double
            let vy: Double
            let vz: Double

            if omega < 1e-6 {
                vx = x0
                vy = y0
                vz = z0
            } else if sinOmega < 1e-6 && dot < 0 {
                let angle = t * .pi
                let c = cos(angle)
                let s = sin(angle)
                vx = c * x0 + s * antipodalAxis.0
                vy = c * y0 + s * antipodalAxis.1
                vz = c * z0 + s * antipodalAxis.2
            } else {
                let w0 = sin((1.0 - t) * omega) / sinOmega
                let w1 = sin(t * omega) / sinOmega
                let rx = w0 * x0 + w1 * x1
                let ry = w0 * y0 + w1 * y1
                let rz = w0 * z0 + w1 * z1
                let len = sqrt(rx * rx + ry * ry + rz * rz)
                if len > 1e-12 {
                    vx = rx / len
                    vy = ry / len
                    vz = rz / len
                } else {
                    vx = x0
                    vy = y0
                    vz = z0
                }
            }

            let sampleLat = clampLatitude(atan2(vz, hypot(vx, vy)) * radToDeg)
            let sampleLon = normalizeLongitude(atan2(vy, vx) * radToDeg)
            samples.append(GlobeArcSample(lon: sampleLon, lat: sampleLat, altitude: altitude))
        }

        return samples
    }

    /// Computes a camera framed on the unit-sphere vector average of `coordinates`,
    /// clamping latitude to `[-55, 55]`. Returns `GlobeCamera(lon: 140, lat: 30)` for empty inputs.
    public nonisolated static func focusCamera(for coordinates: [GlobeCoordinate]) -> GlobeCamera {
        let valid = coordinates.filter { $0.lon.isFinite && $0.lat.isFinite }
        guard let first = valid.first else {
            return GlobeCamera(lon: 140, lat: 30)
        }

        var sumX = 0.0
        var sumY = 0.0
        var sumZ = 0.0

        for coord in valid {
            let latRad = clampLatitude(coord.lat) * degToRad
            let lonRad = normalizeLongitude(coord.lon) * degToRad
            let cosLat = cos(latRad)
            sumX += cosLat * cos(lonRad)
            sumY += cosLat * sin(lonRad)
            sumZ += sin(latRad)
        }

        let norm = sqrt(sumX * sumX + sumY * sumY + sumZ * sumZ)
        guard norm > 1e-6 else {
            return GlobeCamera(
                lon: normalizeLongitude(first.lon),
                lat: min(55.0, max(-55.0, clampLatitude(first.lat)))
            )
        }

        let ux = sumX / norm
        let uy = sumY / norm
        let uz = sumZ / norm

        let rawLat = atan2(uz, hypot(ux, uy)) * radToDeg
        let rawLon = normalizeLongitude(atan2(uy, ux) * radToDeg)
        let clampedLat = min(55.0, max(-55.0, rawLat))

        return GlobeCamera(lon: rawLon, lat: clampedLat == 0 ? 0 : clampedLat)
    }

    /// Computes spherical great-circle distance in kilometers (`R = 6371.0 km`) using the haversine formula.
    /// Returns `0` if any coordinate component is non-finite.
    public nonisolated static func greatCircleDistanceKm(
        from: GlobeCoordinate,
        to: GlobeCoordinate
    ) -> Double {
        guard from.lon.isFinite,
              from.lat.isFinite,
              to.lon.isFinite,
              to.lat.isFinite
        else {
            return 0.0
        }

        let lat0 = clampLatitude(from.lat) * degToRad
        let lon0 = normalizeLongitude(from.lon) * degToRad
        let lat1 = clampLatitude(to.lat) * degToRad
        let lon1 = normalizeLongitude(to.lon) * degToRad

        let dLat = lat1 - lat0
        let dLon = lon1 - lon0
        let sinHalfLat = sin(dLat * 0.5)
        let sinHalfLon = sin(dLon * 0.5)
        let haversine = sinHalfLat * sinHalfLat + cos(lat0) * cos(lat1) * sinHalfLon * sinHalfLon
        let clampedH = min(1.0, max(0.0, haversine))
        let centralAngle = 2.0 * asin(sqrt(clampedH))
        let distance = earthRadiusKm * centralAngle
        guard distance.isFinite else { return 0.0 }
        return distance <= 0 ? 0.0 : distance
    }

    /// Computes a smooth auto-fit zoom factor clamped to `[1.0, 2.0]` from the maximum spherical
    /// angular spread across `coordinates`: empty -> `1.0`, single point -> `1.35`,
    /// regional (`< 25 deg`) -> `~1.75`, trans-Pacific (`80-110 deg`) -> `~1.22`, detour (`> 130 deg`) -> `~1.05`.
    public nonisolated static func autoFitZoom(for coordinates: [GlobeCoordinate]) -> Double {
        let valid = coordinates.filter { $0.lon.isFinite && $0.lat.isFinite }
        guard !valid.isEmpty else { return 1.0 }
        guard valid.count >= 2 else { return 1.35 }

        let unitVectors: [(x: Double, y: Double, z: Double)] = valid.map { coord in
            let latRad = clampLatitude(coord.lat) * degToRad
            let lonRad = normalizeLongitude(coord.lon) * degToRad
            let cosLat = cos(latRad)
            return (cosLat * cos(lonRad), cosLat * sin(lonRad), sin(latRad))
        }

        var maxAngleDeg = 0.0
        for i in 0..<(unitVectors.count - 1) {
            let a = unitVectors[i]
            for j in (i + 1)..<unitVectors.count {
                let b = unitVectors[j]
                let dot = min(1.0, max(-1.0, a.x * b.x + a.y * b.y + a.z * b.z))
                let angleDeg = acos(dot) * radToDeg
                if angleDeg > maxAngleDeg {
                    maxAngleDeg = angleDeg
                }
            }
        }

        guard maxAngleDeg >= 1e-4 else { return 1.35 }

        let knots: [(angle: Double, zoom: Double)] = [
            (0.0, 1.92),
            (15.0, 1.78),
            (25.0, 1.68),
            (55.0, 1.42),
            (85.0, 1.25),
            (95.0, 1.22),
            (110.0, 1.16),
            (135.0, 1.06),
            (160.0, 1.01),
            (180.0, 1.00)
        ]

        let clampedAngle = min(180.0, max(0.0, maxAngleDeg))
        for idx in 0..<(knots.count - 1) {
            let k0 = knots[idx]
            let k1 = knots[idx + 1]
            if clampedAngle <= k1.angle {
                let t = (clampedAngle - k0.angle) / (k1.angle - k0.angle)
                let interpolated = k0.zoom + (k1.zoom - k0.zoom) * t
                return min(2.0, max(1.0, interpolated))
            }
        }
        return 1.0
    }

    // MARK: - Bilingual Global Hub City & IATA POP Lookup

    private struct CityHubEntry: Sendable {
        let english: String
        let chinese: String
        let iata: String?
        let aliases: [String]

        nonisolated init(
            _ english: String,
            _ chinese: String,
            iata: String?,
            aliases: [String] = []
        ) {
            self.english = english
            self.chinese = chinese
            self.iata = iata
            self.aliases = aliases
        }
    }

    private nonisolated static let cityHubCatalog: [CityHubEntry] = [
        // China & East Asia
        CityHubEntry("Shanghai", "上海", iata: "PVG", aliases: ["shang hai"]),
        CityHubEntry("Beijing", "北京", iata: "PEK", aliases: ["peking"]),
        CityHubEntry("Guangzhou", "广州", iata: "CAN", aliases: ["canton"]),
        CityHubEntry("Shenzhen", "深圳", iata: "SZX"),
        CityHubEntry("Hong Kong", "香港", iata: "HKG", aliases: ["hongkong"]),
        CityHubEntry("Macau", "澳门", iata: "MFM", aliases: ["macao", "澳門"]),
        CityHubEntry("Taipei", "台北", iata: "TPE", aliases: ["臺北"]),
        CityHubEntry("Kaohsiung", "高雄", iata: "KHH"),
        CityHubEntry("Taichung", "台中", iata: "RMQ", aliases: ["臺中"]),
        CityHubEntry("Chengdu", "成都", iata: "CTU"),
        CityHubEntry("Hangzhou", "杭州", iata: "HGH"),
        CityHubEntry("Nanjing", "南京", iata: "NKG"),
        CityHubEntry("Wuhan", "武汉", iata: "WUH"),
        CityHubEntry("Xi'an", "西安", iata: "XIY", aliases: ["xian", "xi an"]),
        CityHubEntry("Chongqing", "重庆", iata: "CKG"),
        CityHubEntry("Tianjin", "天津", iata: "TSN"),
        CityHubEntry("Qingdao", "青岛", iata: "TAO"),
        CityHubEntry("Dalian", "大连", iata: "DLC"),
        CityHubEntry("Xiamen", "厦门", iata: "XMN"),
        CityHubEntry("Fuzhou", "福州", iata: "FOC"),
        CityHubEntry("Ningbo", "宁波", iata: "NGB"),
        CityHubEntry("Suzhou", "苏州", iata: nil),
        CityHubEntry("Kunming", "昆明", iata: "KMG"),
        CityHubEntry("Zhengzhou", "郑州", iata: "CGO"),
        CityHubEntry("Changsha", "长沙", iata: "CSX"),
        CityHubEntry("Shenyang", "沈阳", iata: "SHE"),
        CityHubEntry("Harbin", "哈尔滨", iata: "HRB"),
        CityHubEntry("Zhuhai", "珠海", iata: "ZUH"),
        CityHubEntry("Haikou", "海口", iata: "HAK"),
        CityHubEntry("Tokyo", "东京", iata: "NRT"),
        CityHubEntry("Osaka", "大阪", iata: "KIX"),
        CityHubEntry("Nagoya", "名古屋", iata: "NGO"),
        CityHubEntry("Fukuoka", "福冈", iata: "FUK"),
        CityHubEntry("Sapporo", "札幌", iata: "CTS"),
        CityHubEntry("Seoul", "首尔", iata: "ICN"),
        CityHubEntry("Incheon", "仁川", iata: "ICN"),
        CityHubEntry("Busan", "釜山", iata: "PUS"),

        // Southeast, South & Central Asia
        CityHubEntry("Singapore", "新加坡", iata: "SIN"),
        CityHubEntry("Bangkok", "曼谷", iata: "BKK"),
        CityHubEntry("Kuala Lumpur", "吉隆坡", iata: "KUL"),
        CityHubEntry("Jakarta", "雅加达", iata: "CGK"),
        CityHubEntry("Manila", "马尼拉", iata: "MNL"),
        CityHubEntry("Hanoi", "河内", iata: "HAN"),
        CityHubEntry("Ho Chi Minh City", "胡志明市", iata: "SGN", aliases: ["ho chi minh", "saigon"]),
        CityHubEntry("Phnom Penh", "金边", iata: "PNH"),
        CityHubEntry("Yangon", "仰光", iata: "RGN"),
        CityHubEntry("Mumbai", "孟买", iata: "BOM", aliases: ["bombay"]),
        CityHubEntry("New Delhi", "新德里", iata: "DEL", aliases: ["delhi"]),
        CityHubEntry("Bengaluru", "班加罗尔", iata: "BLR", aliases: ["bangalore"]),
        CityHubEntry("Chennai", "金奈", iata: "MAA"),
        CityHubEntry("Hyderabad", "海得拉巴", iata: "HYD"),
        CityHubEntry("Colombo", "科伦坡", iata: "CMB"),
        CityHubEntry("Dhaka", "达卡", iata: "DAC"),
        CityHubEntry("Karachi", "卡拉奇", iata: "KHI"),
        CityHubEntry("Almaty", "阿拉木图", iata: "ALA"),

        // North America
        CityHubEntry("San Jose", "圣何塞", iata: "SJC"),
        CityHubEntry("Los Angeles", "洛杉矶", iata: "LAX"),
        CityHubEntry("San Francisco", "旧金山", iata: "SFO"),
        CityHubEntry("Seattle", "西雅图", iata: "SEA"),
        CityHubEntry("Portland", "波特兰", iata: "PDX"),
        CityHubEntry("Phoenix", "菲尼克斯", iata: "PHX"),
        CityHubEntry("Dallas", "达拉斯", iata: "DFW"),
        CityHubEntry("Houston", "休斯顿", iata: "IAH"),
        CityHubEntry("Ashburn", "阿什本", iata: "IAD", aliases: ["dulles"]),
        CityHubEntry("Washington", "华盛顿", iata: "IAD", aliases: ["washington dc", "washington d.c."]),
        CityHubEntry("New York", "纽约", iata: "JFK", aliases: ["new york city"]),
        CityHubEntry("Newark", "纽瓦克", iata: "EWR"),
        CityHubEntry("Boston", "波士顿", iata: "BOS"),
        CityHubEntry("Chicago", "芝加哥", iata: "ORD"),
        CityHubEntry("Miami", "迈阿密", iata: "MIA"),
        CityHubEntry("Atlanta", "亚特兰大", iata: "ATL"),
        CityHubEntry("Denver", "丹佛", iata: "DEN"),
        CityHubEntry("Las Vegas", "拉斯维加斯", iata: "LAS"),
        CityHubEntry("Salt Lake City", "盐湖城", iata: "SLC"),
        CityHubEntry("San Diego", "圣迭戈", iata: "SAN"),
        CityHubEntry("Honolulu", "火奴鲁鲁", iata: "HNL"),
        CityHubEntry("Toronto", "多伦多", iata: "YYZ"),
        CityHubEntry("Vancouver", "温哥华", iata: "YVR"),
        CityHubEntry("Montreal", "蒙特利尔", iata: "YUL"),
        CityHubEntry("Mexico City", "墨西哥城", iata: "MEX"),

        // Europe & Russia
        CityHubEntry("Frankfurt", "法兰克福", iata: "FRA", aliases: ["frankfurt am main"]),
        CityHubEntry("Munich", "慕尼黑", iata: "MUC", aliases: ["munchen"]),
        CityHubEntry("Berlin", "柏林", iata: "BER"),
        CityHubEntry("Dusseldorf", "杜塞尔多夫", iata: "DUS"),
        CityHubEntry("London", "伦敦", iata: "LHR"),
        CityHubEntry("Manchester", "曼彻斯特", iata: "MAN"),
        CityHubEntry("Amsterdam", "阿姆斯特丹", iata: "AMS"),
        CityHubEntry("Paris", "巴黎", iata: "CDG"),
        CityHubEntry("Marseille", "马赛", iata: "MRS"),
        CityHubEntry("Zurich", "苏黎世", iata: "ZRH"),
        CityHubEntry("Geneva", "日内瓦", iata: "GVA", aliases: ["geneve"]),
        CityHubEntry("Stockholm", "斯德哥尔摩", iata: "ARN"),
        CityHubEntry("Dublin", "都柏林", iata: "DUB"),
        CityHubEntry("Madrid", "马德里", iata: "MAD"),
        CityHubEntry("Barcelona", "巴塞罗那", iata: "BCN"),
        CityHubEntry("Milan", "米兰", iata: "MXP", aliases: ["milano"]),
        CityHubEntry("Rome", "罗马", iata: "FCO", aliases: ["roma"]),
        CityHubEntry("Vienna", "维也纳", iata: "VIE", aliases: ["wien"]),
        CityHubEntry("Warsaw", "华沙", iata: "WAW", aliases: ["warszawa"]),
        CityHubEntry("Prague", "布拉格", iata: "PRG", aliases: ["praha"]),
        CityHubEntry("Brussels", "布鲁塞尔", iata: "BRU", aliases: ["bruxelles"]),
        CityHubEntry("Copenhagen", "哥本哈根", iata: "CPH", aliases: ["kobenhavn"]),
        CityHubEntry("Oslo", "奥斯陆", iata: "OSL"),
        CityHubEntry("Helsinki", "赫尔辛基", iata: "HEL"),
        CityHubEntry("Lisbon", "里斯本", iata: "LIS", aliases: ["lisboa"]),
        CityHubEntry("Athens", "雅典", iata: "ATH"),
        CityHubEntry("Istanbul", "伊斯坦布尔", iata: "IST"),
        CityHubEntry("Bucharest", "布加勒斯特", iata: "OTP"),
        CityHubEntry("Moscow", "莫斯科", iata: "SVO"),
        CityHubEntry("Saint Petersburg", "圣彼得堡", iata: "LED", aliases: ["st petersburg", "st. petersburg"]),

        // Middle East, Africa, South America & Oceania
        CityHubEntry("Dubai", "迪拜", iata: "DXB"),
        CityHubEntry("Abu Dhabi", "阿布扎比", iata: "AUH"),
        CityHubEntry("Doha", "多哈", iata: "DOH"),
        CityHubEntry("Riyadh", "利雅得", iata: "RUH"),
        CityHubEntry("Tel Aviv", "特拉维夫", iata: "TLV"),
        CityHubEntry("Cairo", "开罗", iata: "CAI"),
        CityHubEntry("Johannesburg", "约翰内斯堡", iata: "JNB"),
        CityHubEntry("Cape Town", "开普敦", iata: "CPT"),
        CityHubEntry("Nairobi", "内罗毕", iata: "NBO"),
        CityHubEntry("Sao Paulo", "圣保罗", iata: "GRU"),
        CityHubEntry("Rio de Janeiro", "里约热内卢", iata: "GIG"),
        CityHubEntry("Buenos Aires", "布宜诺斯艾利斯", iata: "EZE"),
        CityHubEntry("Santiago", "圣地亚哥", iata: "SCL"),
        CityHubEntry("Bogota", "波哥大", iata: "BOG"),
        CityHubEntry("Sydney", "悉尼", iata: "SYD"),
        CityHubEntry("Melbourne", "墨尔本", iata: "MEL"),
        CityHubEntry("Brisbane", "布里斯班", iata: "BNE"),
        CityHubEntry("Perth", "珀斯", iata: "PER"),
        CityHubEntry("Auckland", "奥克兰", iata: "AKL")
    ]

    private nonisolated static let cityNameLookup: [String: CityHubEntry] = {
        var map: [String: CityHubEntry] = [:]
        map.reserveCapacity(cityHubCatalog.count * 3)
        for entry in cityHubCatalog {
            map[normalizeCityKey(entry.english)] = entry
            map[entry.chinese] = entry
            for alias in entry.aliases {
                map[normalizeCityKey(alias)] = entry
            }
        }
        return map
    }()

    private nonisolated static let sortedEnglishKeys: [(key: String, entry: CityHubEntry)] = {
        var pairs: [(key: String, entry: CityHubEntry)] = []
        for entry in cityHubCatalog {
            pairs.append((normalizeCityKey(entry.english), entry))
            for alias in entry.aliases {
                pairs.append((normalizeCityKey(alias), entry))
            }
        }
        return pairs.sorted { $0.key.count > $1.key.count }
    }()

    private nonisolated static let iataToCityLookup: [String: CityHubEntry] = {
        var map: [String: CityHubEntry] = [:]
        for entry in cityHubCatalog {
            if let code = entry.iata, map[code] == nil {
                map[code] = entry
            }
        }
        let secondaryPOPs: [(code: String, cityKey: String)] = [
            ("SHA", "shanghai"),
            ("BJS", "beijing"),
            ("PKX", "beijing"),
            ("HND", "tokyo"),
            ("TYO", "tokyo"),
            ("OSA", "osaka"),
            ("ITM", "osaka"),
            ("SEL", "seoul"),
            ("LON", "london"),
            ("LGW", "london"),
            ("PAR", "paris"),
            ("CHI", "chicago"),
            ("NYC", "new york"),
            ("DME", "moscow")
        ]
        for (code, key) in secondaryPOPs {
            if let entry = cityNameLookup[key] {
                map[code] = entry
            }
        }
        return map
    }()

    private nonisolated static func normalizeCityKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .diacriticInsensitive, locale: posixLocale)
            .lowercased()
    }

    private nonisolated static func isThreeLetterUpperIATA(_ segment: String) -> Bool {
        segment.count == 3 && segment.allSatisfy { $0.isASCII && $0.isUppercase }
    }

    private nonisolated static func lookupCityNameEntry(_ segment: String) -> CityHubEntry? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = cityNameLookup[trimmed] {
            return direct
        }
        let folded = normalizeCityKey(trimmed)
        if let match = cityNameLookup[folded] {
            return match
        }
        if trimmed.hasSuffix("市"), trimmed.count >= 3 {
            let withoutSuffix = String(trimmed.dropLast())
            if let match = cityNameLookup[withoutSuffix] {
                return match
            }
        }
        return nil
    }

    private nonisolated static func splitDelimitedSegments(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",()/·|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private nonisolated static func wordBoundaryMatch(in normalizedText: String) -> CityHubEntry? {
        let tokens = normalizedText.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        let padded = " " + tokens.joined(separator: " ") + " "
        for (key, entry) in sortedEnglishKeys where padded.contains(" \(key) ") {
            return entry
        }
        return nil
    }

    /// Resolves a raw city or `"City, CC"` string to its localized display name across 115+ global network hubs.
    /// Extracts/normalizes the city name when matched; returns trimmed input unchanged if unknown.
    public nonisolated static func localizedCityName(_ raw: String, preferChinese: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let direct = lookupCityNameEntry(trimmed) {
            return preferChinese ? direct.chinese : direct.english
        }

        let segments = splitDelimitedSegments(trimmed)
        for segment in segments {
            if let match = lookupCityNameEntry(segment) {
                return preferChinese ? match.chinese : match.english
            }
        }

        let folded = normalizeCityKey(trimmed)
        if let phraseMatch = wordBoundaryMatch(in: folded) {
            return preferChinese ? phraseMatch.chinese : phraseMatch.english
        }

        for segment in segments where isThreeLetterUpperIATA(segment) {
            if let entry = iataToCityLookup[segment] {
                return preferChinese ? entry.chinese : entry.english
            }
        }

        if trimmed.count == 3, let entry = iataToCityLookup[trimmed.uppercased()] {
            return preferChinese ? entry.chinese : entry.english
        }

        return trimmed
    }

    /// Resolves a city name, `"City, CC"` label, or 3-letter POP/IATA code to its canonical 3-letter airport code.
    public nonisolated static func airportCode(forCityOrPOP raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.count == 3 {
            let upper = trimmed.uppercased()
            if iataToCityLookup[upper] != nil {
                return upper
            }
        }

        if let direct = lookupCityNameEntry(trimmed) {
            return direct.iata
        }

        let segments = splitDelimitedSegments(trimmed)
        for segment in segments {
            if isThreeLetterUpperIATA(segment), iataToCityLookup[segment] != nil {
                return segment
            }
            if let match = lookupCityNameEntry(segment) {
                return match.iata
            }
        }

        let folded = normalizeCityKey(trimmed)
        if let phraseMatch = wordBoundaryMatch(in: folded) {
            return phraseMatch.iata
        }

        let words = trimmed.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        for word in words where isThreeLetterUpperIATA(word) {
            if iataToCityLookup[word] != nil {
                return word
            }
        }

        return nil
    }

    /// High-precision Natural Earth 110m-grade non-self-intersecting world landmass coastline polygons
    /// (`39` closed polygons, `993` vertices) covering China coastal geography, Taiwan, Japan (4 main islands),
    /// Korea, SE Asia, Indonesia/Philippines archipelagos, South Asia, Arabia, Europe & Mediterranean islands,
    /// Africa, Madagascar, North & South America, Greenland, Arctic & Caribbean islands, Australia, Tasmania,
    /// New Guinea, and New Zealand.
    public nonisolated static let worldCoastlines: [[GlobeCoordinate]] = [
        // 1. Eurasia mainland (323 vertices, closed)
        [
            c(-9.3, 38.7), c(-9.5, 41.2), c(-9.2, 43), c(-7, 43.7), c(-4, 43.5), c(-1.8, 43.4),
            c(-1.2, 45.6), c(-2.3, 47.2), c(-4.7, 48.4), c(-1.9, 48.6), c(-1.9, 49.7), c(0.1, 49.5),
            c(1.6, 50.9), c(4.1, 52), c(5, 53.2), c(8.5, 54), c(8.1, 56.2), c(8.5, 57.1),
            c(10.6, 57.7), c(10.3, 56.2), c(9.9, 54.5), c(11.5, 54.1), c(14.2, 53.9), c(16.5, 54.5),
            c(18.8, 54.4), c(21.1, 55.7), c(21.6, 57.6), c(24, 57), c(24.4, 58.2), c(23.6, 59),
            c(24.8, 59.5), c(27.8, 59.5), c(30.1, 60), c(28.2, 60.6), c(24.8, 60.2), c(22.3, 60.3),
            c(21.3, 61.6), c(21.5, 63.2), c(24.5, 64.8), c(25.4, 65.4), c(24, 65.8), c(22.2, 65.4),
            c(21, 63.8), c(18.6, 62.6), c(17.2, 60.7), c(18.9, 60), c(18.1, 59.3), c(16.6, 57.6),
            c(16, 56.2), c(13.1, 55.4), c(12.7, 56.1), c(11.9, 57.7), c(11.2, 58.9), c(10.7, 59.9),
            c(9.6, 59), c(7.9, 58.1), c(5.6, 59), c(5.3, 60.4), c(5, 62), c(7.5, 63.1),
            c(10.4, 63.4), c(12.5, 65.8), c(14.6, 67.3), c(17.5, 68.5), c(19, 69.7), c(22.8, 70.6),
            c(25.8, 71.1), c(28.5, 70.9), c(31.1, 70.4), c(33.1, 69), c(38, 68.2), c(41.2, 66.8),
            c(37.5, 66.1), c(34.6, 66.8), c(35, 65), c(38, 64.2), c(40.5, 64.6), c(40.3, 66.2),
            c(44.1, 66.5), c(43.5, 68.5), c(49, 68.2), c(55, 68.6), c(60.4, 69.8), c(64.5, 69.2),
            c(68, 69.5), c(67.5, 71.5), c(72.5, 72.9), c(73.5, 70.8), c(75, 72.8), c(80.5, 73.5),
            c(86.5, 74.5), c(95, 76.2), c(104.3, 77.7), c(111.5, 75.5), c(115, 73.6), c(124, 73.5),
            c(129, 72), c(136, 71.4), c(142, 72.5), c(150, 71.4), c(161, 69.6), c(169.5, 69.9),
            c(177.5, 68.6), c(179.8, 66.4), c(179.7, 65.5), c(176.5, 64.6), c(173.5, 63), c(170.5, 62.1),
            c(165.5, 60.2), c(162.8, 59.3), c(163.2, 56.2), c(159.5, 53), c(156.7, 50.9), c(155.7, 55.2),
            c(158, 58.2), c(161.2, 60.5), c(155.5, 60.5), c(150.8, 59.6), c(144, 59.2), c(139, 57.5),
            c(136.5, 54.8), c(141.3, 53), c(140.5, 50.2), c(138.2, 46.8), c(135.5, 44), c(131.9, 43.1),
            c(130.7, 42.3), c(129.2, 40.8), c(127.5, 39.2), c(128.4, 38), c(129.4, 36.8), c(129.1, 35.1),
            c(127.7, 34.8), c(126.4, 34.6), c(126.6, 36.2), c(126.6, 37.5), c(125.4, 37.9), c(125.2, 39.5),
            c(124.3, 39.8), c(122.7, 39.6), c(121.6, 38.9), c(121.1, 38.8), c(121.5, 39.6), c(122.1, 40.7),
            c(121, 40.9), c(119.6, 39.9), c(117.7, 39), c(118.4, 38.2), c(119.2, 37.3), c(120.7, 37.8),
            c(122.1, 37.5), c(122.7, 37.4), c(121.7, 36.8), c(120.4, 36.1), c(119.5, 35.4), c(119.4, 34.6),
            c(120.5, 33.6), c(121.9, 32), c(121.5, 31.45), c(121.9, 30.9), c(121.1, 30.5), c(120.5, 30.25),
            c(121.6, 30), c(122.2, 29.7), c(121.7, 28.6), c(120.8, 27.9), c(120.3, 27), c(119.7, 26),
            c(119.2, 25.1), c(118.6, 24.8), c(118.1, 24.5), c(117.4, 23.7), c(116.7, 23.3), c(115.4, 22.7),
            c(114.3, 22.3), c(113.8, 22.6), c(113.3, 22.1), c(112.4, 21.6), c(111, 21.4), c(110.4, 20.9),
            c(109.9, 20.2), c(109.7, 21), c(109.1, 21.5), c(108.1, 21.5), c(106.7, 20.8), c(105.9, 19.6),
            c(107.6, 16.5), c(108.3, 16), c(109.2, 13.8), c(109.2, 12.2), c(108.1, 10.9), c(106.7, 10.4),
            c(105, 8.6), c(104.5, 10.4), c(102.9, 11.6), c(101.4, 12.6), c(100.5, 13.5), c(100, 11.8),
            c(99.2, 9.1), c(100.5, 7.2), c(102.3, 6.2), c(103.5, 3.8), c(104.2, 1.4), c(103.8, 1.2),
            c(103.3, 1.5), c(102.2, 2.2), c(101.2, 3.2), c(100.3, 5.4), c(98.3, 8), c(98.5, 10),
            c(98, 12.8), c(97.5, 15.2), c(96.2, 16.5), c(94.3, 16), c(94.3, 19), c(92.3, 20.8),
            c(91.8, 22.3), c(89.5, 21.8), c(88, 21.6), c(86.8, 20.6), c(85, 19.5), c(83.3, 17.7),
            c(81.2, 16.3), c(80.3, 15), c(80.3, 13.1), c(79.8, 10.3), c(78.8, 9.2), c(77.5, 8.1),
            c(76.2, 10), c(74.8, 13), c(73.8, 15.5), c(72.8, 19), c(72.9, 21.5), c(71.2, 20.8),
            c(69, 22.3), c(70, 23), c(68.5, 23.7), c(67, 24.8), c(64.5, 25.2), c(61.5, 25.2),
            c(57, 25.8), c(56.3, 27.1), c(52.5, 27.5), c(50, 29.9), c(48.5, 29.5), c(50.1, 26.3),
            c(51.5, 25.3), c(54.4, 24.5), c(56.4, 25.6), c(56.4, 26.2), c(58.6, 23.6), c(59.8, 22.5),
            c(57.8, 20.2), c(54.1, 17), c(49.1, 14.5), c(45, 12.8), c(43.5, 12.75), c(42.8, 15),
            c(41, 18), c(39.1, 21.5), c(37, 25), c(35, 29.5), c(34.3, 27.8), c(32.7, 29.9),
            c(32.6, 31.2), c(34.2, 31.3), c(35.5, 33.9), c(36, 36.6), c(34.6, 36.8), c(30.7, 36.9),
            c(28.5, 36.6), c(27.1, 38.4), c(26.2, 39.8), c(27.8, 40.3), c(29.2, 41.2), c(32.2, 41.7),
            c(36.3, 41.3), c(41.6, 41.6), c(39.7, 43.6), c(36.9, 45.15), c(39, 47), c(35.4, 46.2),
            c(36.2, 45.45), c(34, 44.4), c(32.5, 45.6), c(30.7, 46.5), c(28.6, 44.2), c(27.9, 43.2),
            c(28, 41.3), c(26.6, 40.6), c(26, 40.5), c(24.2, 40.2), c(22.9, 40.6), c(23.7, 37.9),
            c(22.5, 36.4), c(21.5, 37.8), c(20, 39.5), c(19.4, 41.3), c(16.4, 43.5), c(13.8, 45.6),
            c(12.3, 45.4), c(13.5, 43.6), c(16.9, 41.1), c(18.4, 40.1), c(17.2, 39.8), c(17.1, 38.9),
            c(15.85, 38), c(15.8, 39.5), c(14.2, 40.8), c(12.5, 41.9), c(10.3, 43.5), c(8.9, 44.4),
            c(7.3, 43.7), c(5.4, 43.3), c(3.2, 42.4), c(2.2, 41.4), c(-0.4, 39.5), c(-1, 37.6),
            c(-4.4, 36.7), c(-5.5, 36.05), c(-6.3, 36.5), c(-9, 37), c(-9.3, 38.7)
        ],
        // 2. Japan - Honshu (25 vertices, closed)
        [
            c(139.8, 35.6), c(140.9, 35.8), c(140.7, 36.4), c(141.1, 38), c(142, 39.6), c(141.4, 41.4),
            c(140.3, 41.2), c(140, 40), c(139, 37.9), c(137.1, 37.4), c(136.5, 36.6), c(135.4, 35.6),
            c(133.2, 35.5), c(131, 34.2), c(130.9, 33.9), c(132.2, 34.1), c(134, 34.6), c(135.4, 34.7),
            c(135.1, 34.2), c(135.8, 33.5), c(136.9, 34.6), c(137.6, 34.6), c(138.9, 34.6), c(139.4, 35.2),
            c(139.8, 35.6)
        ],
        // 3. Japan - Hokkaido (14 vertices, closed)
        [
            c(140.1, 41.4), c(141.3, 41.9), c(143.2, 41.9), c(145.6, 43.3), c(144.8, 43.7), c(145.3, 44.3),
            c(143.8, 44.1), c(142.5, 44.9), c(141.7, 45.5), c(141.5, 44.4), c(141.3, 43.3), c(140.4, 43.3),
            c(139.8, 42.2), c(140.1, 41.4)
        ],
        // 4. Japan - Kyushu (11 vertices, closed)
        [
            c(130.9, 33.8), c(131.7, 33.3), c(132, 32.8), c(131.5, 31.9), c(130.7, 31), c(130.2, 31.5),
            c(130.5, 32.3), c(129.8, 32.8), c(129.6, 33.4), c(130.4, 33.7), c(130.9, 33.8)
        ],
        // 5. Japan - Shikoku (8 vertices, closed)
        [
            c(132.2, 33.4), c(133.6, 33.9), c(134.7, 34.2), c(134.2, 33.2), c(133.4, 33.5), c(133, 32.7),
            c(132.4, 33), c(132.2, 33.4)
        ],
        // 6. Sakhalin (10 vertices, closed)
        [
            c(141.8, 46), c(143.5, 46.8), c(142.8, 48.5), c(144.6, 50.4), c(143.3, 52.8), c(142.8, 54.4),
            c(141.9, 53.8), c(142, 52), c(142, 49), c(141.8, 46)
        ],
        // 7. Taiwan (12 vertices, closed)
        [
            c(120.8, 21.9), c(121.2, 22.6), c(121.5, 23.6), c(121.7, 24.4), c(122, 25), c(121.6, 25.3),
            c(120.9, 24.8), c(120.4, 24.1), c(120.1, 23.2), c(120.2, 22.6), c(120.5, 22.2), c(120.8, 21.9)
        ],
        // 8. Hainan (8 vertices, closed)
        [
            c(108.7, 18.5), c(109.5, 18.2), c(110.5, 18.8), c(111, 19.8), c(110.3, 20), c(109.3, 19.8),
            c(108.6, 19.1), c(108.7, 18.5)
        ],
        // 9. Philippines - Luzon (13 vertices, closed)
        [
            c(120, 14), c(121, 13.7), c(122.4, 13.8), c(124, 13.2), c(123.5, 14.2), c(121.8, 14.8),
            c(122.4, 16.5), c(122.3, 18.5), c(120.8, 18.6), c(120.4, 17.5), c(120.2, 16), c(119.8, 15),
            c(120, 14)
        ],
        // 10. Philippines - Mindanao (10 vertices, closed)
        [
            c(122, 6.9), c(124, 6.2), c(125.4, 5.6), c(126.2, 6.8), c(126.3, 8.8), c(125.5, 9.8),
            c(124.6, 8.6), c(123.6, 8.5), c(122.6, 7.8), c(122, 6.9)
        ],
        // 11. Sumatra (13 vertices, closed)
        [
            c(95.3, 5.5), c(97.5, 5.1), c(99.6, 3.6), c(102, 1.5), c(104.2, -0.5), c(105.9, -3),
            c(105.8, -5.9), c(104.5, -5.6), c(102.5, -4), c(100.4, -1), c(98.8, 1.8), c(96.5, 3.8),
            c(95.3, 5.5)
        ],
        // 12. Java (11 vertices, closed)
        [
            c(105.2, -6.7), c(106.8, -6.1), c(109, -6.8), c(111.5, -6.7), c(113.2, -7.6), c(114.5, -7.9),
            c(114.3, -8.7), c(111.8, -8.3), c(109, -7.7), c(106.5, -7.2), c(105.2, -6.7)
        ],
        // 13. Borneo (14 vertices, closed)
        [
            c(109.2, 1.5), c(111, 2.5), c(113.8, 4.3), c(115.6, 5.8), c(117, 7), c(118.9, 5.3),
            c(117.7, 3.2), c(118.8, 1), c(117.5, -1.5), c(116.2, -3.8), c(113.5, -3.3), c(111.5, -3.5),
            c(110, -2.5), c(109.2, 1.5)
        ],
        // 14. Sulawesi (16 vertices, closed)
        [
            c(119.3, -5.6), c(119.5, -3.6), c(119, -1.5), c(120.8, 1), c(123.2, 1), c(125.1, 1.6),
            c(124.2, 0.5), c(121.6, 0.3), c(121.5, -1.5), c(123.3, -0.9), c(122, -2.5), c(122.9, -4.5),
            c(121.5, -4.8), c(121, -3), c(120.3, -4.7), c(119.3, -5.6)
        ],
        // 15. Sri Lanka (8 vertices, closed)
        [
            c(80.1, 9.8), c(81.3, 8.6), c(81.9, 7.3), c(81.2, 6.1), c(80.2, 6), c(79.8, 7.1),
            c(79.8, 8.6), c(80.1, 9.8)
        ],
        // 16. Great Britain (26 vertices, closed)
        [
            c(-5.7, 50.1), c(-3.5, 50.4), c(-1.2, 50.7), c(1.4, 51.1), c(1, 51.6), c(1.7, 52.6),
            c(0.3, 52.9), c(0, 53.7), c(-1.4, 55.2), c(-2.6, 56), c(-2.1, 57.5), c(-3.5, 57.7),
            c(-3.1, 58.6), c(-5, 58.6), c(-5.9, 57.5), c(-5.5, 55.6), c(-4.8, 55), c(-3.4, 54.4),
            c(-3, 53.4), c(-4.5, 53.3), c(-4.1, 52.3), c(-5.2, 51.8), c(-3.7, 51.55), c(-2.9, 51.45),
            c(-3.8, 51.15), c(-5.7, 50.1)
        ],
        // 17. Ireland (12 vertices, closed)
        [
            c(-9.5, 51.5), c(-8, 51.9), c(-6.3, 52.2), c(-6.1, 53.4), c(-5.5, 54.4), c(-6.2, 55.2),
            c(-7.5, 55.3), c(-8.7, 54.6), c(-10, 54), c(-9.2, 53.2), c(-10.2, 52), c(-9.5, 51.5)
        ],
        // 18. Iceland (11 vertices, closed)
        [
            c(-24, 65.5), c(-22.3, 66.4), c(-18, 66.2), c(-14.7, 66.3), c(-13.6, 65.1), c(-15.5, 64.1),
            c(-19, 63.4), c(-22.7, 63.9), c(-22, 64.4), c(-23.8, 64.8), c(-24, 65.5)
        ],
        // 19. Sicily (5 vertices, closed)
        [
            c(12.4, 37.9), c(15.35, 38.2), c(15.05, 36.7), c(13.6, 37.2), c(12.4, 37.9)
        ],
        // 20. Sardinia (6 vertices, closed)
        [
            c(8.2, 40.9), c(9.5, 41.2), c(9.7, 39.6), c(8.9, 38.9), c(8.3, 39.8), c(8.2, 40.9)
        ],
        // 21. Corsica (5 vertices, closed)
        [
            c(8.7, 42.5), c(9.5, 43), c(9.4, 41.4), c(8.6, 41.9), c(8.7, 42.5)
        ],
        // 22. Svalbard (7 vertices, closed)
        [
            c(11, 78.2), c(14.5, 79.8), c(21.5, 79.9), c(21.8, 77.5), c(17, 76.6), c(13.5, 77.3),
            c(11, 78.2)
        ],
        // 23. Novaya Zemlya (7 vertices, closed)
        [
            c(52, 71.5), c(56.5, 74.5), c(68, 76.9), c(66, 74.8), c(58, 71), c(54, 70.6),
            c(52, 71.5)
        ],
        // 24. Africa (60 vertices, closed)
        [
            c(-5.7, 35.65), c(-1.5, 35.2), c(3.1, 36.8), c(8.6, 36.9), c(10.3, 37.3), c(11.2, 34.5),
            c(13.2, 32.9), c(15.5, 31.2), c(20.1, 32.1), c(25.2, 31.6), c(30, 31.3), c(32.3, 31.2),
            c(32.5, 29.9), c(34, 27.2), c(35.5, 24), c(37.2, 19.6), c(39.5, 15.6), c(43.1, 12.4),
            c(45, 10.5), c(51.3, 11.9), c(49, 6), c(45.3, 2), c(41, -2), c(39.7, -5),
            c(40.5, -10.5), c(40.7, -15), c(36.5, -18.5), c(34.8, -19.8), c(35.5, -23.8), c(32.6, -26),
            c(31, -29.8), c(28, -33), c(24, -34.2), c(20, -34.8), c(18.4, -34.3), c(17.8, -32),
            c(15.1, -26.6), c(14.4, -22.5), c(12, -16), c(13.2, -8.8), c(12.2, -5.8), c(9.4, 0.4),
            c(9.7, 4), c(6, 4.3), c(3.4, 6.4), c(-1.5, 5), c(-4, 5.3), c(-7.7, 4.4),
            c(-11.5, 6.8), c(-13.3, 8.5), c(-16.5, 12.5), c(-17.5, 14.7), c(-16.2, 19), c(-17, 21),
            c(-15, 24.5), c(-13.2, 27.1), c(-10, 30.2), c(-7.6, 33.6), c(-5.9, 35.55), c(-5.7, 35.65)
        ],
        // 25. Madagascar (12 vertices, closed)
        [
            c(49.3, -12), c(50.4, -15.4), c(49.4, -17.5), c(47.5, -25), c(45.1, -25.6), c(43.8, -24.5),
            c(43.3, -23.3), c(44.4, -20.3), c(44.4, -17.2), c(46.3, -15.7), c(48.3, -13.3), c(49.3, -12)
        ],
        // 26. North America (134 vertices, closed)
        [
            c(-168.1, 65.6), c(-165, 66.6), c(-162.5, 66.9), c(-166.7, 68.4), c(-161, 70.3), c(-156.5, 71.3),
            c(-148, 70.3), c(-140, 69.7), c(-135, 69.5), c(-128, 70.5), c(-120, 69.5), c(-110, 68.5),
            c(-100, 68.8), c(-94.5, 70.5), c(-89, 68.5), c(-82, 67), c(-86, 65), c(-91, 64),
            c(-94.2, 58.8), c(-88, 56.5), c(-82.5, 55.2), c(-79.5, 51.5), c(-78.8, 55), c(-77.5, 59),
            c(-78, 62.5), c(-73, 62.2), c(-69.5, 58.8), c(-64.5, 60.4), c(-60.5, 56), c(-55.6, 52.2),
            c(-60, 50.3), c(-66.5, 50.1), c(-64.2, 48.8), c(-64.9, 46.8), c(-63.5, 45.8), c(-60, 46),
            c(-62.5, 44.7), c(-66.1, 43.8), c(-64.8, 45.2), c(-67.1, 44.8), c(-70.2, 43.6), c(-71, 42.3),
            c(-70, 41.7), c(-74, 40.7), c(-74.8, 39), c(-76, 36.9), c(-75.5, 35.2), c(-78, 33.9),
            c(-81.1, 32.1), c(-81.4, 30.3), c(-80.1, 26.8), c(-80.2, 25.8), c(-81.1, 25.2), c(-81.8, 26.5),
            c(-82.7, 28), c(-84.2, 29.8), c(-87.2, 30.4), c(-89.2, 29), c(-92.5, 29.6), c(-95, 29.2),
            c(-97.2, 27.8), c(-97.3, 25.9), c(-97.7, 22.2), c(-96.1, 19.2), c(-93, 18.4), c(-90.5, 20),
            c(-90.3, 21.3), c(-86.8, 21.2), c(-88.2, 18.5), c(-88.3, 15.9), c(-86, 15.9), c(-83.2, 15),
            c(-83.6, 12), c(-83, 10), c(-79.9, 9.4), c(-77.4, 8.6), c(-78, 8.1), c(-80.5, 7.3),
            c(-82.8, 8.4), c(-85.8, 10.2), c(-88, 13), c(-92.2, 14.5), c(-95.2, 16.1), c(-99.9, 16.8),
            c(-104.3, 19.1), c(-105.6, 20.4), c(-106.4, 23.2), c(-109, 25.6), c(-110.9, 27.9), c(-113, 30.5),
            c(-114.7, 31.8), c(-114, 30.2), c(-112.4, 27.5), c(-111, 25), c(-109.9, 22.9), c(-112.3, 24.6),
            c(-114.8, 27.8), c(-116.1, 30.4), c(-117.1, 32.5), c(-118.5, 34), c(-120.6, 34.5), c(-121.9, 36.6),
            c(-122.5, 37.8), c(-123.8, 39.3), c(-124.4, 40.4), c(-124.5, 42.8), c(-124, 46.2), c(-124.7, 48.3),
            c(-122.9, 48), c(-122.3, 47.3), c(-122.3, 48.2), c(-123.1, 49.3), c(-124.9, 50.3), c(-128, 52),
            c(-130.5, 54.5), c(-133.5, 56), c(-135.3, 57), c(-138, 59.2), c(-142.5, 60), c(-146, 60.5),
            c(-149.8, 61.2), c(-151.9, 59.1), c(-154, 58.1), c(-158, 56.3), c(-163, 55), c(-161.2, 56.4),
            c(-158, 58.7), c(-162.3, 59.8), c(-166.1, 61.6), c(-165.6, 62.6), c(-162.8, 63.1), c(-161.2, 64.5),
            c(-166.2, 64.5), c(-168.1, 65.6)
        ],
        // 27. Vancouver Island (7 vertices, closed)
        [
            c(-128.4, 50.8), c(-125.7, 50), c(-123.6, 48.5), c(-124.8, 48.7), c(-126.5, 49.5), c(-127.9, 50.1),
            c(-128.4, 50.8)
        ],
        // 28. Newfoundland (9 vertices, closed)
        [
            c(-55.6, 51.6), c(-53.6, 49.5), c(-52.7, 47.6), c(-53.4, 46.6), c(-56, 46.9), c(-59.3, 47.6),
            c(-58.2, 49.2), c(-56.8, 50.7), c(-55.6, 51.6)
        ],
        // 29. Baffin Island (12 vertices, closed)
        [
            c(-77.5, 73.7), c(-68, 70.5), c(-61.5, 66.5), c(-64.5, 62.8), c(-68.5, 63.8), c(-74, 64.5),
            c(-78, 64.2), c(-74, 66.2), c(-78.5, 69.5), c(-85, 72), c(-83, 73.8), c(-77.5, 73.7)
        ],
        // 30. Greenland (24 vertices, closed)
        [
            c(-43.9, 59.8), c(-41.5, 62.5), c(-39, 65.5), c(-32, 68.5), c(-22, 70.5), c(-21, 73.5),
            c(-18, 77), c(-19, 80), c(-12, 81.5), c(-22, 82.8), c(-32, 83.6), c(-45, 82.8),
            c(-54, 82), c(-64, 80.5), c(-70, 77.5), c(-65, 76), c(-56, 74), c(-54.5, 71.5),
            c(-53.5, 69), c(-53.2, 66.5), c(-51.7, 64.2), c(-49.5, 61.5), c(-46.5, 60.3), c(-43.9, 59.8)
        ],
        // 31. Cuba (11 vertices, closed)
        [
            c(-84.9, 21.9), c(-82.4, 23.1), c(-80, 23.1), c(-77.5, 22.1), c(-74.1, 20.2), c(-75.8, 19.9),
            c(-77.7, 19.8), c(-79.5, 21.5), c(-81.8, 22.2), c(-83.5, 21.8), c(-84.9, 21.9)
        ],
        // 32. Hispaniola (8 vertices, closed)
        [
            c(-74.4, 18.4), c(-72.6, 19.9), c(-70, 19.5), c(-68.3, 18.6), c(-69.9, 18.4), c(-71.4, 17.6),
            c(-73.2, 18.2), c(-74.4, 18.4)
        ],
        // 33. South America (51 vertices, closed)
        [
            c(-77.2, 8.6), c(-75.5, 10.4), c(-73.5, 11.4), c(-71.6, 12.2), c(-70, 11.5), c(-66.9, 10.6),
            c(-61.8, 10.6), c(-58, 6.8), c(-54, 5.8), c(-51.5, 4.2), c(-49.8, 1), c(-48.5, -1.4),
            c(-44.2, -2.5), c(-38.5, -3.7), c(-35.2, -5.8), c(-34.8, -7.1), c(-36.5, -10.5), c(-38.5, -13),
            c(-39, -17.5), c(-41, -22), c(-43.2, -23), c(-46.3, -24), c(-48.5, -27.6), c(-50.5, -30.5),
            c(-53.4, -33.7), c(-56.2, -34.9), c(-58, -35), c(-57.6, -38), c(-62.2, -39.5), c(-64.2, -42.7),
            c(-66, -45), c(-67.5, -46), c(-68.4, -52.4), c(-71.2, -53.8), c(-74.5, -52.5), c(-75.2, -48),
            c(-73.9, -41.8), c(-73.2, -37), c(-71.6, -33), c(-71, -27), c(-70.4, -18.5), c(-73.5, -16.2),
            c(-77.1, -12), c(-79.5, -8), c(-81.3, -4.7), c(-79.9, -2.2), c(-80.8, -1), c(-79, 1.8),
            c(-77.4, 3.9), c(-77.8, 6.8), c(-77.2, 8.6)
        ],
        // 34. Tierra del Fuego (6 vertices, closed)
        [
            c(-71.2, -54), c(-68.5, -52.6), c(-65.2, -54.6), c(-67.3, -55.9), c(-71, -54.9), c(-71.2, -54)
        ],
        // 35. Australia (38 vertices, closed)
        [
            c(130.8, -12.4), c(134, -11.9), c(136.8, -12.2), c(135.8, -14.8), c(138, -16.2), c(140.8, -17.5),
            c(141.6, -13.5), c(142.5, -10.7), c(144.2, -14.2), c(145.8, -16.9), c(148.9, -20.5), c(150.8, -23.5),
            c(153.1, -27.4), c(153.6, -28.6), c(151.2, -33.9), c(149.9, -37.5), c(147, -38.7), c(144.9, -38.4),
            c(142, -38.4), c(138.6, -35), c(136.8, -35), c(135.5, -34.6), c(133.7, -32.1), c(129, -31.7),
            c(125, -33), c(121.9, -33.9), c(118, -35), c(115.1, -34.4), c(115.8, -32), c(114.6, -28.8),
            c(113.5, -24.5), c(114.1, -21.8), c(118.6, -20.3), c(122.2, -18), c(123.5, -15.5), c(127, -13.8),
            c(129.5, -14.5), c(130.8, -12.4)
        ],
        // 36. Tasmania (6 vertices, closed)
        [
            c(144.7, -40.7), c(148.2, -40.8), c(148, -42.8), c(146.9, -43.6), c(145.2, -42.5), c(144.7, -40.7)
        ],
        // 37. New Guinea (17 vertices, closed)
        [
            c(130.8, -1.2), c(132.8, -0.4), c(134.2, -1), c(135.8, -2.5), c(138.8, -1.7), c(140.7, -2.5),
            c(144.5, -3.8), c(147, -6.7), c(150.8, -10.3), c(147.2, -9.5), c(144.5, -8), c(141, -9.1),
            c(137.8, -7.8), c(135.2, -4.5), c(133, -3.8), c(132.2, -2.5), c(130.8, -1.2)
        ],
        // 38. New Zealand - North Island (12 vertices, closed)
        [
            c(172.7, -34.4), c(174.8, -36.8), c(176.2, -37.7), c(178.5, -37.7), c(177.9, -39.1), c(176.3, -40.4),
            c(175.3, -41.6), c(174.7, -41.3), c(175.1, -40.3), c(173.8, -39.1), c(174.7, -37), c(172.7, -34.4)
        ],
        // 39. New Zealand - South Island (11 vertices, closed)
        [
            c(174.3, -41.2), c(173.7, -42.8), c(173, -43.8), c(171.2, -44.4), c(170.5, -45.9), c(168.4, -46.6),
            c(166.4, -46.2), c(167.9, -44.6), c(171.2, -42.4), c(172.7, -40.5), c(174.3, -41.2)
        ]
    ]

    private nonisolated static func c(_ lon: Double, _ lat: Double) -> GlobeCoordinate {
        GlobeCoordinate(lon: lon, lat: lat)
    }
}
