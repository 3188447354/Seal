import MapKit
import SwiftUI

struct LocationCoordinateSheet: View {
    let onSelect: (LocationChoice) -> Void

    @State private var query = ""
    @State private var coordinateSystem = LocationCoordinateSystem.wgs84
    @State private var longitudeFirst = false
    @Environment(\.dismiss) private var dismiss

    private var coordinate: SimulationCoordinate? {
        guard let input = SimulationCoordinate(text: query, longitudeFirst: longitudeFirst) else { return nil }
        return coordinateSystem.wgs84Coordinate(from: input)
    }

    var body: some View {
        SealDrawer(title: "输入经纬度", closeTitle: "取消", onClose: { dismiss() }, heightTier: .standard) {
            VStack(alignment: .leading, spacing: 12) {
                Picker("坐标系", selection: $coordinateSystem) {
                    ForEach(LocationCoordinateSystem.allCases) { system in
                        Text(system.label).tag(system)
                    }
                }
                .onChange(of: coordinateSystem) { _, value in longitudeFirst = value != .wgs84 }
                Picker("坐标顺序", selection: $longitudeFirst) {
                    Text("纬度，经度").tag(false)
                    Text("经度，纬度").tag(true)
                }
                .pickerStyle(.segmented)
                TextField(longitudeFirst ? "例如 121.4737, 31.2304" : "例如 31.2304, 121.4737", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(confirm)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 46)
                    .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 14))
                Text(coordinate.map { "WGS 84 · \($0.displayText)" } ??
                     (query.isEmpty ? "可粘贴两项坐标。" : "请核对坐标顺序及数值。"))
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
            }
        } footer: {
            Button("使用此坐标", action: confirm)
                .sealPrimaryAction(cornerRadius: 15)
                .disabled(coordinate == nil)
        }
    }

    private func confirm() {
        if let coordinate {
            onSelect(LocationChoice(name: LocationChoice.rawCoordinateTitle, coordinate: coordinate, rawDeviceCoordinate: coordinate))
        }
    }
}

func locationArea(_ placemark: CLPlacemark) -> [String] {
    var seen: Set<String> = []
    return [placemark.administrativeArea, placemark.locality,
            placemark.subAdministrativeArea, placemark.subLocality]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && seen.insert($0).inserted }
}

struct LocationInlineResults: View {
    @Binding var query: String
    let center: SimulationCoordinate?
    let homeArea: [String]
    let saved: [LocationChoice]
    let onSelect: (LocationChoice) -> Void

    @StateObject private var search = LocationPlaceSearch()
    @State private var scope: [String] = []

    private struct Input: Equatable {
        let text: String
        let scope: [String]
        let center: SimulationCoordinate?
    }

    private var input: Input { Input(text: query.trimmingCharacters(in: .whitespacesAndNewlines), scope: scope, center: center) }
    private var coordinate: SimulationCoordinate? { SimulationCoordinate(text: input.text) }

    private var areaOptions: [[String]] {
        var seen: Set<[String]> = []
        return ([homeArea, scope] + search.places.compactMap(\.area)).filter {
            !$0.isEmpty && seen.insert($0).inserted
        }
    }

    private var places: [LocationChoice] {
        let remote = search.places
        let local = input.text.isEmpty ? [] : search.matchingSaved(saved, query: input.text, scope: scope)
        var seen: Set<String> = []
        return (remote + local).filter { seen.insert($0.name + "|" + $0.coordinate.displayText).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !areaOptions.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        Button("全部地区") { scope = [] }
                            .foregroundStyle(scope.isEmpty ? Color.sealAccent : Color.sealTextSecondary)
                        ForEach(nextAreas, id: \.self) { path in
                            Button(path.last ?? "") { scope = path }
                                .foregroundStyle(scope == path ? Color.sealAccent : Color.sealTextSecondary)
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                }
                .scrollIndicators(.hidden)
                Divider()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let coordinate {
                        resultRow(LocationChoice(name: LocationChoice.rawCoordinateTitle, coordinate: coordinate, rawDeviceCoordinate: coordinate))
                    } else {
                        ForEach(places) { choice in resultRow(choice) }
                        ForEach(search.suggestions, id: \.self) { item in
                            Button {
                                search.resolve(item, scope: scope, onSelect: onSelect)
                            } label: {
                                row(item.title, subtitle: item.subtitle, symbol: "magnifyingglass")
                            }
                            .buttonStyle(.plain)
                            .disabled(search.isResolving)
                        }
                        if search.isResolving {
                            ProgressView("正在确认地点").padding(12)
                        } else if places.isEmpty && search.suggestions.isEmpty {
                            if search.isLoading { ProgressView("正在搜索").padding(12) }
                            else {
                                Text(search.message ?? "输入地点、地址、拼音或经纬度")
                                    .font(.footnote)
                                    .foregroundStyle(Color.sealTextSecondary)
                                    .padding(12)
                            }
                        } else if let message = search.message {
                            Text(message).font(.footnote).foregroundStyle(Color.sealTextSecondary).padding(12)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.never)
            .frame(maxHeight: 235)
        }
        .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .task(id: input) {
            await search.run(input.text, scope: scope, center: center)
        }
        .onDisappear { search.stop() }
    }

    private var nextAreas: [[String]] {
        var paths = scope.indices.map { Array(scope.prefix($0 + 1)) }
        for area in areaOptions where area.starts(with: scope) && area.count > scope.count {
            let next = Array(area.prefix(scope.count + 1))
            if !paths.contains(next) { paths.append(next) }
        }
        return paths
    }

    private func resultRow(_ choice: LocationChoice) -> some View {
        Button { onSelect(choice) } label: {
            row(choice.name, subtitle: choice.locality ?? choice.coordinate.displayText, symbol: "mappin")
        }
        .buttonStyle(.plain)
    }

    private func row(_ title: String, subtitle: String, symbol: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.medium))
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(Color.sealTextSecondary)
                }
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(Color.sealAccent)
        }
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
    }
}

@MainActor
private final class LocationPlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var places: [LocationChoice] = []
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isResolving = false
    @Published private(set) var message: String?

    private var recent: [LocationChoice] = []
    private var request: MKLocalSearch?
    private var requestID: UUID?
    private var completer: MKLocalSearchCompleter?
    private var resolution: MKLocalSearch?
    private var selection: Task<Void, Never>?

    func stop() {
        request?.cancel()
        request = nil
        requestID = nil
        completer?.delegate = nil
        completer?.cancel()
        completer = nil
        selection?.cancel()
        selection = nil
        resolution?.cancel()
        resolution = nil
        isLoading = false
        isResolving = false
    }

    func run(_ input: String, scope: [String], center: SimulationCoordinate?) async {
        stop()
        places = []
        suggestions = []
        message = nil
        guard SimulationCoordinate(text: input) == nil else { return }
        if (input.contains(",") || input.contains("，")),
           let first = input.first, first.isNumber || first == "+" || first == "-" {
            message = "请核对经纬度数值及顺序。"
            return
        }

        let query = (scope + (input.isEmpty ? [] : [input])).joined(separator: " ")
        guard !query.isEmpty else { return }
        isLoading = true
        do {
            try await Task.sleep(for: .milliseconds(280))
            let region = center.map {
                MKCoordinateRegion(center: $0.mapCoordinate, latitudinalMeters: 35_000, longitudinalMeters: 35_000)
            }
            if !input.isEmpty {
                let autocomplete = MKLocalSearchCompleter()
                autocomplete.delegate = self
                autocomplete.resultTypes = [.address, .pointOfInterest, .query]
                if let region { autocomplete.region = region }
                completer = autocomplete
                autocomplete.queryFragment = query
            }

            let parameters = MKLocalSearch.Request()
            parameters.naturalLanguageQuery = query
            if let region { parameters.region = region }
            let lookup = MKLocalSearch(request: parameters)
            let id = UUID()
            request = lookup
            requestID = id
            defer {
                if requestID == id {
                    request = nil
                    requestID = nil
                    isLoading = false
                }
            }
            let response = try await withTaskCancellationHandler {
                try await lookup.start()
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.requestID == id else { return }
                    self.request?.cancel()
                }
            }
            try Task.checkCancellation()
            guard requestID == id else { return }
            let resolved = response.mapItems.compactMap { Self.choice($0) }
            places = Array(resolved.filter { Self.inScope($0, scope) }.prefix(15))
            recent = Array((resolved + recent).prefix(80))
            if places.isEmpty && suggestions.isEmpty { message = "未找到地点，可尝试街道名、完整地址或经纬度。" }
        } catch {
            guard !Task.isCancelled, !isResolving, suggestions.isEmpty else { return }
            message = "暂无地点结果，可尝试完整地址或经纬度。"
        }
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let id = ObjectIdentifier(completer)
        Task { @MainActor [weak self] in self?.updateSuggestions(from: id) }
    }

    private func updateSuggestions(from id: ObjectIdentifier) {
        guard let completer, ObjectIdentifier(completer) == id else { return }
        let resolvedNames = Set(places.map(\.name))
        var seen: Set<String> = []
        suggestions = Array(completer.results.filter {
            (!resolvedNames.contains($0.title) || !$0.subtitle.isEmpty) &&
                seen.insert($0.title + "|" + $0.subtitle).inserted
        }.prefix(12))
        if !suggestions.isEmpty && !isResolving { message = nil }
    }

    func resolve(_ item: MKLocalSearchCompletion, scope: [String], onSelect: @escaping (LocationChoice) -> Void) {
        guard !isResolving else { return }
        request?.cancel()
        request = nil
        requestID = nil
        completer?.delegate = nil
        completer?.cancel()
        completer = nil
        isLoading = false
        isResolving = true
        message = nil
        let lookup = MKLocalSearch(request: MKLocalSearch.Request(completion: item))
        resolution = lookup
        selection = Task {
            defer {
                if resolution === lookup {
                    resolution = nil
                    selection = nil
                    isResolving = false
                }
            }
            do {
                let response = try await lookup.start()
                try Task.checkCancellation()
                let matches = response.mapItems.compactMap { Self.choice($0) }.filter { Self.inScope($0, scope) }
                if matches.count == 1, let choice = matches.first {
                    onSelect(choice)
                } else if !matches.isEmpty {
                    places = Array(matches.prefix(15))
                    suggestions = []
                } else {
                    message = scope.isEmpty ? "无法确认这个地点，请选择其他结果。" : "该地点不在所选地区。"
                }
            } catch {
                if !Task.isCancelled { message = "无法确认这个地点，请选择其他结果。" }
            }
        }
    }

    func matchingSaved(_ saved: [LocationChoice], query: String, scope: [String]) -> [LocationChoice] {
        let key = Self.searchKey(query)
        guard !key.isEmpty else { return [] }
        return Array((saved + recent).filter { choice in
            guard Self.inScope(choice, scope) else { return false }
            let fields = [choice.name, choice.locality ?? ""]
            return fields.contains { field in
                if Self.searchKey(field).contains(key) { return true }
                guard let latin = field.applyingTransform(.toLatin, reverse: false) else { return false }
                let initials = String(latin.split(whereSeparator: { !$0.isLetter }).compactMap { $0.first })
                return Self.searchKey(latin).contains(key) || Self.searchKey(initials).hasPrefix(key)
            }
        }.prefix(8))
    }

    private static func searchKey(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func inScope(_ choice: LocationChoice, _ scope: [String]) -> Bool {
        scope.isEmpty || (choice.area ?? []).starts(with: scope)
    }

    private static func choice(_ item: MKMapItem) -> LocationChoice? {
        let mark = item.placemark
        guard let coordinate = SimulationCoordinate(mark.coordinate) else { return nil }
        var area = locationArea(mark)
        var regionCode = mark.isoCountryCode
        var locality = mark.locality
        if #available(iOS 26, *) {
            regionCode = regionCode ?? item.addressRepresentations?.region?.identifier
            locality = locality ?? item.addressRepresentations?.cityName
            if let locality, !area.contains(locality) { area.append(locality) }
        }
        let name = item.name ?? mark.thoroughfare ?? area.last ?? "地图地点"
        var details = area
        if let street = mark.thoroughfare, !details.contains(street), street != name {
            details.append(street + (mark.subThoroughfare.map { " " + $0 } ?? ""))
        }
        return LocationChoice(
            name: name, coordinate: coordinate,
            locality: details.isEmpty ? nil : details.joined(separator: " · "),
            mapDatum: .appleMapResolution(regionCode: regionCode, administrativeArea: mark.administrativeArea,
                                          locality: locality, at: coordinate),
            area: area
        )
    }
}
