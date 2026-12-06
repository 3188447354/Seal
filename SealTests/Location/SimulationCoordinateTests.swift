import Foundation
import Testing
@testable import Seal

struct SimulationCoordinateTests {
    @Test
    func coordinatesRoundTripWithoutPrecisionLoss() throws {
        let point = try #require(SimulationCoordinate(text: "31.123456789012345， 121.98765432109876"))
        let roundTrip = try #require(SimulationCoordinate(text: point.text))
        #expect(point.matchesExactly(roundTrip))
        let decoded = try JSONDecoder().decode(SimulationCoordinate.self, from: JSONEncoder().encode(point))
        #expect(point.matchesExactly(decoded))
        let changedLatitude = try #require(SimulationCoordinate(latitude: point.latitude.nextUp, longitude: point.longitude))
        #expect(!point.matchesExactly(changedLatitude))
        #expect(SimulationCoordinate(text: "90.000000000001, 120") == nil)
        #expect(SimulationCoordinate(text: "NaN, 1") == nil)
    }

    @Test
    func convertsVerifiedMainlandAppleSearchWhileKeepingTheMapPin() throws {
        let mapPoint = try #require(SimulationCoordinate(text: "39.903182, 116.397755"))
        let datum = LocationMapDatum.appleMap(regionCode: "CN", administrativeArea: nil,
                                             locality: "北京市", at: mapPoint)
        let devicePoint = datum.deviceCoordinate(from: mapPoint)
        #expect(datum == .mainlandChina)
        #expect(abs(devicePoint.longitude - 116.3915144362) < 0.000001)
        #expect(datum.displayCoordinate(fromDevice: devicePoint).distance(to: mapPoint) < 0.01)

        let end = try #require(SimulationCoordinate(text: "39.906, 116.400"))
        let route = try #require(LocationSimulationRoute(points: [mapPoint, end], mapDatum: datum))
        #expect(route.previewPoints() == [mapPoint, end])
        #expect(route.start == devicePoint)
        #expect(route.end == datum.deviceCoordinate(from: end))
        #expect(LocationSimulationRoute(points: [mapPoint, end])?.points == [mapPoint, end])
    }

    @Test(arguments: ["香港特别行政区", "澳门特别行政区", "台湾省", "Hong Kong", "Macao", "Taiwan", ""])
    func countryCodeAloneDoesNotTriggerCorrection(locality: String) throws {
        let mapPoint = try #require(SimulationCoordinate(text: "39.903182, 116.397755"))
        let datum = LocationMapDatum.appleMap(regionCode: "CN", administrativeArea: nil,
                                             locality: locality, at: mapPoint)
        #expect(datum.deviceCoordinate(from: mapPoint).matchesExactly(mapPoint))
    }

    @Test
    func unresolvedMapPointsWaitForRegionEvidence() throws {
        let beijing = try #require(SimulationCoordinate(text: "39.90548, 116.39763"))
        #expect(LocationMapDatum.appleMapResolution(regionCode: nil, administrativeArea: nil,
                                                   locality: nil, at: beijing) == .awaitingRegion)
        #expect(LocationMapDatum.appleMapResolution(regionCode: "CN", administrativeArea: nil,
                                                   locality: nil, at: beijing) == .awaitingRegion)
        #expect(LocationMapDatum.appleMapResolution(regionCode: "CN", administrativeArea: nil,
                                                   locality: "北京市", at: beijing) == .mainlandChina)
        let foreign = try #require(SimulationCoordinate(text: "48.8584, 2.2945"))
        #expect(LocationMapDatum.appleMapResolution(regionCode: nil, administrativeArea: nil,
                                                   locality: nil, at: foreign) == .unchanged)
    }

    @Test
    func mixedManualAndMapEndpointsKeepExactDeviceCoordinates() throws {
        let manual = try #require(SimulationCoordinate(text: "39.90548, 116.39763"))
        let middle = try #require(SimulationCoordinate(text: "39.90, 116.40"))
        let mapEnd = try #require(SimulationCoordinate(text: "39.91, 116.41"))
        let datum = LocationMapDatum.mainlandChina
        let manualPin = datum.displayCoordinate(fromDevice: manual)
        let route = try #require(LocationSimulationRoute(
            points: [manualPin, middle, mapEnd], mapDatum: datum,
            startCoordinate: manual, endCoordinate: datum.deviceCoordinate(from: mapEnd)
        ))
        #expect(route.start.matchesExactly(manual))
        #expect(route.points[1] == datum.deviceCoordinate(from: middle))
        #expect(route.previewPoints().first == manualPin)
    }

    @Test
    func estimatesRemainingTimeFromDistanceAndSelectedSpeed() {
        #expect(LocationPlaybackSpeed.estimatedSeconds(distance: 1000, kilometresPerHour: 5) == 720)
        #expect(LocationPlaybackSpeed.estimatedSeconds(distance: 1000, kilometresPerHour: 15) == 240)
        #expect(LocationPlaybackSpeed.estimatedSeconds(distance: 375, kilometresPerHour: 13.5) == 100)
        #expect(LocationPlaybackSpeed.estimatedSeconds(distance: 0, kilometresPerHour: 5) == 0)
        #expect(LocationPlaybackSpeed.estimatedSeconds(distance: 1000, kilometresPerHour: .nan) == 0)
    }

    @Test
    func routePreservesExactVerticesAndUsesShortestLongitudeAcrossDateLine() throws {
        let start = try #require(SimulationCoordinate(text: "0, 179.5"))
        let firstTurn = try #require(SimulationCoordinate(text: "0, -179.5"))
        let end = try #require(SimulationCoordinate(text: "0.6, -178.0"))
        let route = try #require(LocationSimulationRoute(points: [start, start, firstTurn, end]))
        let firstSegment = start.distance(to: firstTurn)
        #expect(route.coordinate(at: 0).matchesExactly(start))
        #expect(route.coordinate(at: firstSegment).matchesExactly(firstTurn))
        #expect(route.coordinate(at: route.distance).matchesExactly(end))
        #expect(abs(route.coordinate(at: firstSegment / 2).longitude) == 180)
    }
    @Test
    func longRoutePreviewKeepsEndpointsAndLeavesPlaybackIntact() throws {
        let points = (0..<10_000).compactMap {
            SimulationCoordinate(latitude: 31, longitude: 120 + Double($0) / 100_000)
        }
        let route = try #require(LocationSimulationRoute(points: points))
        let preview = route.previewPoints()
        #expect(preview.count == 4096)
        #expect(preview.first == points.first)
        #expect(preview.last == points.last)
        #expect(route.points == points)
        #expect(route.coordinate(at: route.distance) == points.last)
    }

}
