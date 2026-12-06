import Foundation

enum LocationGPXReader {
    enum Failure: LocalizedError {
        case invalidFile, disconnectedSegments, oversized
        var errorDescription: String? {
            switch self {
            case .invalidFile: "GPX 文件无法读取，或缺少至少两个有效坐标。"
            case .disconnectedSegments: "GPX 包含多段独立轨迹。请分别导入，避免跨段跳点。"
            case .oversized: "GPX 超过 32 MB 或 10 万个坐标。请拆分文件后再导入。"
            }
        }
    }

    nonisolated static func read(_ url: URL) throws -> LocationSimulationRoute {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let fileSize, fileSize <= 32 * 1024 * 1024 else { throw Failure.oversized }
        guard let stream = InputStream(url: url) else { throw Failure.invalidFile }
        let parser = XMLParser(stream: stream)
        let track = Track()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = track
        let parsed = parser.parse()
        try Task.checkCancellation()
        if track.exceededPointCount { throw Failure.oversized }
        if track.segments.count > 1 { throw Failure.disconnectedSegments }
        guard parsed, track.isGPX else { throw Failure.invalidFile }
        guard let route = LocationSimulationRoute(points: track.segments.first ?? track.waypoints) else {
            try Task.checkCancellation()
            throw Failure.invalidFile
        }
        return route
    }

    private final class Track: NSObject, XMLParserDelegate {
        var isGPX = false
        var depth = 0
        var segments: [[SimulationCoordinate]] = []
        var waypoints: [SimulationCoordinate] = []
        var exceededPointCount = false
        private var pointCount = 0
        private var path: [String] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            guard !Task.isCancelled else { parser.abortParsing(); return }
            if depth == 0 { isGPX = elementName == "gpx" }
            depth += 1
            path.append(elementName)
            guard depth <= 32, isGPX else { parser.abortParsing(); return }
            if path == ["gpx", "trk", "trkseg"] || path == ["gpx", "rte"] {
                segments.append([])
                if segments.count > 1 { parser.abortParsing(); return }
            }
            let isTrack = path == ["gpx", "trk", "trkseg", "trkpt"]
            let isRoute = path == ["gpx", "rte", "rtept"]
            let isWaypoint = path == ["gpx", "wpt"]
            guard isTrack || isRoute || isWaypoint else { return }
            pointCount += 1
            guard pointCount <= 100_000 else {
                exceededPointCount = true
                parser.abortParsing()
                return
            }
            guard let lat = attributes["lat"].flatMap({ Double($0) }),
                  let lon = attributes["lon"].flatMap({ Double($0) }),
                  let point = SimulationCoordinate(latitude: lat, longitude: lon) else {
                parser.abortParsing()
                return
            }
            if isWaypoint {
                waypoints.append(point)
            } else if !segments.isEmpty {
                segments[segments.count - 1].append(point)
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
            if !path.isEmpty { path.removeLast() }
        }
    }
}
