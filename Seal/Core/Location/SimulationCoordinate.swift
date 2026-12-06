import Foundation

struct SimulationCoordinate: Codable, Equatable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    init?(latitude: Double, longitude: Double) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.latitude = latitude
        self.longitude = longitude
    }

    init?(text: String, longitudeFirst: Bool = false) {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace })
        guard parts.count == 2, let first = Double(parts[0]), let second = Double(parts[1]) else { return nil }
        self.init(latitude: longitudeFirst ? second : first, longitude: longitudeFirst ? first : second)
    }

    private enum CodingKeys: String, CodingKey { case latitude, longitude }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let latitude = try values.decode(Double.self, forKey: .latitude)
        let longitude = try values.decode(Double.self, forKey: .longitude)
        guard let coordinate = Self(latitude: latitude, longitude: longitude) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "Coordinate is outside WGS84 bounds"
            ))
        }
        self = coordinate
    }

    /// Swift's shortest decimal spelling round-trips to the same Double.
    var text: String { "\(latitude), \(longitude)" }

    /// Presentation precision only. Copying and sending continue to use the original values.
    var displayLatitude: String { latitude.formatted(Self.displayFormat) }
    var displayLongitude: String { longitude.formatted(Self.displayFormat) }
    var displayText: String { "\(displayLatitude), \(displayLongitude)" }

    private static var displayFormat: FloatingPointFormatStyle<Double> {
        .number.precision(.fractionLength(6)).grouping(.never)
    }

    func matchesExactly(_ other: Self) -> Bool {
        latitude.bitPattern == other.latitude.bitPattern && longitude.bitPattern == other.longitude.bitPattern
    }

    func distance(to other: Self) -> Double {
        let radians = Double.pi / 180
        let dLat = (other.latitude - latitude) * radians
        let dLon = (other.longitude - longitude) * radians
        let h = pow(sin(dLat / 2), 2)
            + cos(latitude * radians) * cos(other.latitude * radians) * pow(sin(dLon / 2), 2)
        return 12_742_017.6 * asin(sqrt(max(0, min(1, h))))
    }

    func interpolated(to other: Self, fraction: Double) -> Self {
        if fraction <= 0 { return self }
        if fraction >= 1 { return other }
        let delta = (other.longitude - longitude + 540).truncatingRemainder(dividingBy: 360) - 180
        let lon = (longitude + delta * fraction + 540).truncatingRemainder(dividingBy: 360) - 180
        return Self(latitude: latitude + (other.latitude - latitude) * fraction, longitude: lon) ?? self
    }
}

enum LocationCoordinateSystem: String, CaseIterable, Identifiable {
    case wgs84, gcj02, bd09

    var id: Self { self }

    var label: String {
        switch self {
        case .wgs84: "GPS · WGS 84"
        case .gcj02: "高德 / 腾讯 · GCJ-02"
        case .bd09: "百度 · BD-09"
        }
    }

    /// Converts coordinates from a known coordinate system to the device GPS datum.
    func wgs84Coordinate(from coordinate: SimulationCoordinate) -> SimulationCoordinate? {
        switch self {
        case .wgs84:
            return coordinate
        case .gcj02:
            return Self.inverseGCJ(coordinate)
        case .bd09:
            let x = coordinate.longitude - 0.0065
            let y = coordinate.latitude - 0.006
            let frequency = Double.pi * 3000 / 180
            let radius = hypot(x, y) - 0.00002 * sin(y * frequency)
            let angle = atan2(y, x) - 0.000003 * cos(x * frequency)
            guard let gcj = SimulationCoordinate(latitude: radius * sin(angle), longitude: radius * cos(angle)) else {
                return nil
            }
            return Self.inverseGCJ(gcj)
        }
    }

    static func isPossibleMainlandMapCoordinate(_ coordinate: SimulationCoordinate) -> Bool {
        (0.8293...55.8271).contains(coordinate.latitude)
            && (72.004...137.8347).contains(coordinate.longitude)
    }

    static func mainlandMapCoordinate(fromWGS84 coordinate: SimulationCoordinate) -> SimulationCoordinate {
        guard isPossibleMainlandMapCoordinate(coordinate) else { return coordinate }
        let offset = gcjOffset(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return SimulationCoordinate(latitude: coordinate.latitude + offset.latitude,
                                    longitude: coordinate.longitude + offset.longitude) ?? coordinate
    }

    // Invert the commonly documented GCJ transform by iterating the forward error.
    // https://github.com/googollee/eviltransform/blob/master/swift/LocationTransform.swift
    private static func inverseGCJ(_ value: SimulationCoordinate) -> SimulationCoordinate? {
        guard isPossibleMainlandMapCoordinate(value) else { return value }
        var latitude = value.latitude
        var longitude = value.longitude
        for _ in 0..<12 {
            let offset = gcjOffset(latitude: latitude, longitude: longitude)
            let correctedLatitude = value.latitude - offset.latitude
            let correctedLongitude = value.longitude - offset.longitude
            if abs(correctedLatitude - latitude) < 1e-10 && abs(correctedLongitude - longitude) < 1e-10 {
                return SimulationCoordinate(latitude: correctedLatitude, longitude: correctedLongitude)
            }
            latitude = correctedLatitude
            longitude = correctedLongitude
        }
        return nil
    }

    private static func gcjOffset(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double) {
        let x = longitude - 105
        let y = latitude - 35
        let pi = Double.pi
        let common = (20 * sin(6 * x * pi) + 20 * sin(2 * x * pi)) * 2 / 3
        let dLat = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
            + common + (20 * sin(y * pi) + 40 * sin(y * pi / 3)) * 2 / 3
            + (160 * sin(y * pi / 12) + 320 * sin(y * pi / 30)) * 2 / 3
        let dLon = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
            + common + (20 * sin(x * pi) + 40 * sin(x * pi / 3)) * 2 / 3
            + (150 * sin(x * pi / 12) + 300 * sin(x * pi / 30)) * 2 / 3
        let angle = latitude * pi / 180
        let radius = 6_378_245.0
        let eccentricitySquared = 0.006693421622965943
        let scale = 1 - eccentricitySquared * pow(sin(angle), 2)
        return (
            dLat * 180 / (radius * (1 - eccentricitySquared) / (scale * sqrt(scale)) * pi),
            dLon * 180 / (radius / sqrt(scale) * cos(angle) * pi)
        )
    }
}

enum LocationMapDatum: String, Codable, Sendable {
    case awaitingRegion, mainlandChina, unchanged

    static func appleMapResolution(
        regionCode: String?, administrativeArea: String?, locality: String?, at coordinate: SimulationCoordinate
    ) -> Self {
        if LocationCoordinateSystem.isPossibleMainlandMapCoordinate(coordinate) {
            if regionCode?.isEmpty != false { return .awaitingRegion }
            if regionCode?.uppercased() == "CN",
               [administrativeArea, locality].compactMap({ $0 }).allSatisfy({
                   $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
               }) { return .awaitingRegion }
        }
        return appleMap(regionCode: regionCode, administrativeArea: administrativeArea, locality: locality, at: coordinate)
    }

    static func appleMap(
        regionCode: String?,
        administrativeArea: String?,
        locality: String?,
        at coordinate: SimulationCoordinate
    ) -> Self {
        guard regionCode?.uppercased() == "CN",
              LocationCoordinateSystem.isPossibleMainlandMapCoordinate(coordinate) else { return .unchanged }

        // Apple may report CN for Hong Kong, Macao and Taiwan, too.
        let areas = [administrativeArea, locality].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let excluded = ["香港", "澳门", "澳門", "台湾", "臺灣", "台北", "臺北",
                        "hongkong", "macao", "macau", "taiwan", "taipei"]
        guard !areas.isEmpty else { return .unchanged }
        for area in areas {
            let normalized = area.lowercased().filter { !$0.isWhitespace && $0 != "-" }
            if excluded.contains(where: normalized.contains) { return .unchanged }
        }
        return .mainlandChina
    }

    func displayCoordinate(fromDevice coordinate: SimulationCoordinate) -> SimulationCoordinate {
        self == .mainlandChina ? LocationCoordinateSystem.mainlandMapCoordinate(fromWGS84: coordinate) : coordinate
    }

    func deviceCoordinate(from coordinate: SimulationCoordinate) -> SimulationCoordinate {
        guard self == .mainlandChina else { return coordinate }
        return LocationCoordinateSystem.gcj02.wgs84Coordinate(from: coordinate) ?? coordinate
    }
}

enum LocationPlaybackSpeed {
    static let options = 0.5...160.0

    static func estimatedSeconds(distance: Double, kilometresPerHour: Double) -> TimeInterval {
        guard distance.isFinite, distance > 0, options.contains(kilometresPerHour) else { return 0 }
        return distance * 3.6 / kilometresPerHour
    }
}

struct LocationSimulationRoute: Sendable {
    let id = UUID()
    let points: [SimulationCoordinate]
    private let cumulative: [Double]
    private let mapPoints: [SimulationCoordinate]
    let mapDatum: LocationMapDatum

    init?(points mapPoints: [SimulationCoordinate], mapDatum: LocationMapDatum = .unchanged,
          startCoordinate: SimulationCoordinate? = nil, endCoordinate: SimulationCoordinate? = nil) {
        guard mapPoints.count > 1 else { return nil }
        var points = mapDatum == .mainlandChina ? mapPoints.map(mapDatum.deviceCoordinate(from:)) : mapPoints
        if let startCoordinate { points[0] = startCoordinate }
        if let endCoordinate { points[points.count - 1] = endCoordinate }
        let first = points[0]
        var distances: [Double] = [0]
        distances.reserveCapacity(points.count)
        var previous = first
        for point in points.dropFirst() {
            if distances.count.isMultiple(of: 256), Task.isCancelled { return nil }
            distances.append((distances.last ?? 0) + previous.distance(to: point))
            previous = point
        }
        guard let total = distances.last, total > 0 else { return nil }
        self.points = points
        self.mapPoints = mapPoints
        self.mapDatum = mapDatum
        cumulative = distances
    }

    var distance: Double { cumulative[cumulative.count - 1] }
    var start: SimulationCoordinate { points[0] }
    var end: SimulationCoordinate { points[points.count - 1] }

    /// Bound map rendering independently from the full-precision playback geometry.
    func previewPoints() -> [SimulationCoordinate] {
        let limit = 4096
        guard mapPoints.count > limit else { return mapPoints }
        let step = Double(mapPoints.count - 1) / Double(limit - 1)
        return (0..<limit).map { index in
            mapPoints[min(mapPoints.count - 1, Int((Double(index) * step).rounded()))]
        }
    }

    func coordinate(at metres: Double) -> SimulationCoordinate {
        if metres <= 0 { return start }
        if metres >= distance { return end }
        var lower = 0
        var upper = cumulative.count - 1
        while upper - lower > 1 {
            let middle = (upper + lower) / 2
            if cumulative[middle] < metres {
                lower = middle
            } else {
                upper = middle
            }
        }
        let segmentLength = cumulative[upper] - cumulative[lower]
        guard segmentLength > 0 else { return points[upper] }
        return points[lower].interpolated(to: points[upper], fraction: (metres - cumulative[lower]) / segmentLength)
    }
}
