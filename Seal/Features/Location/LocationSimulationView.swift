import MapKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LocationSimulationView: View {
    @ObservedObject var simulation: LocationSimulationCoordinator
    let pairing: PairingRecord?
    let onOpenDevice: () -> Void

    private enum Mode: Int, Identifiable, CaseIterable {
        case point, route
        var id: Self { self }
        var title: String { self == .point ? "单点定位" : "路线模拟" }
    }

    private enum Speed: String, CaseIterable, Identifiable {
        case walking = "步行", cycling = "骑行", driving = "驾车"
        var id: Self { self }
        var kilometresPerHour: Double {
            switch self {
            case .walking: 5
            case .cycling: 15
            case .driving: 50
            }
        }

        var transport: MKDirectionsTransportType {
            switch self {
            case .walking: .walking
            case .cycling: .cycling
            case .driving: .automobile
            }
        }
    }

    private enum Sheet: String, Identifiable {
        case coordinates, saved, speed
        var id: Self { self }
    }

    private enum RouteEndpoint {
        case start, end

        var title: String { self == .start ? "起点" : "终点" }
        var symbol: String { self == .start ? "circle" : "flag" }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("seal.location.firstUseAccepted") private var acceptedUse = false
    @AppStorage("seal.location.favorites") private var favoriteData = Data()
    @AppStorage("seal.location.history") private var historyData = Data()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var camera: MapCameraPosition = .automatic
    @State private var routePolyline: MKPolyline?
    @State private var routeDirections: MKDirections?
    @State private var positionTask: Task<Void, Never>?
    @State private var isPageVisible = false
    @State private var connectionHintDeadline: ContinuousClock.Instant?
    @State private var isMapReady = false
    @State private var candidate: LocationChoice?
    @State private var locationLookupPoint: SimulationCoordinate?
    @State private var origin: LocationChoice?
    @State private var end: LocationChoice?
    @State private var route: LocationSimulationRoute?
    @State private var routeTask: Task<Void, Never>?
    @State private var isPlanning = false
    @State private var importsGPX = false
    @State private var routeIsImported = false
    @State private var routeError: String?
    @State private var cameraMessage: String?
    @State private var mode: Mode = .point
    @State private var modeProgress = CaterpillarTabsProgress(value: 0)
    @State private var speed: Speed = .walking
    @State private var draftSpeed = Speed.walking.kilometresPerHour
    @State private var hybrid = false
    @State private var sheet: Sheet?
    @State private var searchedEndpoint: RouteEndpoint?
    @State private var coordinateEndpoint: RouteEndpoint?
    @State private var searchQuery = ""
    @State private var searchRegionCenter: SimulationCoordinate?
    @State private var visibleMapCenter: SimulationCoordinate?
    @FocusState private var searchFocused: Bool
    @State private var sessionChoice: LocationChoice?
    @State private var showFirstUse = false
    @State private var isReadingPosition = false
    @State private var isMovingMap = false
    @State private var viewingOriginalPosition = false
    @State private var originalProjection: LocationChoice?
    @State private var retryRestorationOnReturn = false
    @State private var didReadInitialPosition = false
    @State private var isReadingInitialPosition = false
    @State private var requestedInitialRecenter = false
    @State private var hasInteractedWithMap = false
    @State private var followsRestoredPosition = false
    @State private var showsRestoreSuccess = false

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        GeometryReader { geometry in
            let panes = SealLayoutMetrics.panes(size: geometry.size, division: geometry.sealDivision,
                                                largeText: textSize.isAccessibilitySize, map: true)
            if isMapReady {
                map.safeAreaPadding(.bottom, panes.secondary == nil ? panes.primary.height / 2 : 0)
                    .frame(width: panes.primary.width, height: panes.primary.height)
                    .clipped()
                    .sealPane(panes.primary)
            } else {
                Color.sealSurface.accessibilityHidden(true)
            }
            if !searchFocused {
                controlOverlay(split: panes.secondary != nil)
                    .sealPane(panes.secondary ?? panes.primary)
            }
        }
            .safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: 58).allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    searchBar
                    if searchFocused, scenePhase != .background {
                        LocationInlineResults(
                            query: $searchQuery, center: searchRegionCenter,
                            homeArea: candidate?.area ?? [],
                            saved: decodedChoices(favoriteData) + decodedChoices(historyData)
                        ) { choice in
                            let endpoint = searchedEndpoint
                            closeSearch()
                            if let endpoint { updateEndpoint(endpoint, with: choice) }
                            select(choice)
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
            .navigationTitle("虚拟定位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { sheet = .saved } label: {
                        Label("收藏与历史", systemImage: "bookmark")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 17, weight: .medium))
                    }
                }
            }
            .onAppear {
                if !isPageVisible {
                    connectionHintDeadline = .now.advanced(by: SealConnectionHint.displayDuration)
                }
                isPageVisible = true
                if simulation.activeRoute != nil { mode = .route }
                if simulation.phase == .restorePending {
                    retryRestorationOnReturn = true
                    retryInterruptedRestoration()
                }
            }
            .task {
                // Let the navigation push settle before MapKit allocates its renderer.
                do { try await Task.sleep(for: .milliseconds(360)) } catch { return }
                guard !Task.isCancelled else { return }
                if candidate == nil, let observed = simulatedPositionOnMap, simulation.phase.hasSession {
                    select(LocationChoice(name: "设备读回", coordinate: observed,
                                          mapDatum: simulation.activeMapDatum))
                } else if candidate == nil, simulation.awaitingRestoredPosition {
                    followsRestoredPosition = true
                }
                isMapReady = true
            }
            .task(id: isMapReady && scenePhase == .active && simulation.phase == .idle
                  && !simulation.awaitingRestoredPosition) {
                await readInitialPosition()
            }
            .task(id: showsRestoreSuccess) {
                guard showsRestoreSuccess else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                showsRestoreSuccess = false
            }
            .onChange(of: isMapReady ? displayedRoute?.id : nil, initial: true) { _, _ in
                routePolyline = (isMapReady ? displayedRoute : nil).map {
                    let coordinates = $0.previewPoints().map(\.mapCoordinate)
                    return MKPolyline(coordinates: coordinates, count: coordinates.count)
                }
            }
            .onChange(of: mode) { _, value in
                modeProgress.value = CGFloat(value.rawValue)
                if value == .point, isPlanning { cancelPlanning() }
            }
            .onChange(of: simulation.phase) { previous, current in
                if previous.hasSession != current.hasSession {
                    viewingOriginalPosition = false
                }
                if current == .restoring, previous != .restorePending {
                    followsRestoredPosition = true
                    showRestorePreview()
                } else if previous == .restoring, current == .idle {
                    retryRestorationOnReturn = false
                    showsRestoreSuccess = true
                    sessionChoice = nil
                    cameraMessage = nil
                    if followsRestoredPosition, !hasActiveMapInteraction, let position = simulation.restoredPosition {
                        showRestoredPosition(position)
                    }
                } else if current == .restorePending {
                    retryInterruptedRestoration()
                } else if current == .connecting {
                    followsRestoredPosition = false
                    showsRestoreSuccess = false
                }
                if (previous == .runningRoute || previous == .paused),
                   current != .runningRoute, current != .paused, sheet == .speed {
                    sheet = nil
                }
            }
            .onChange(of: simulation.restoredPosition) { _, position in
                if let position, isPageVisible, simulation.phase == .idle,
                   followsRestoredPosition, !hasActiveMapInteraction {
                    showRestoredPosition(position)
                }
            }
            .task(id: shouldReadRestoredPosition) {
                guard shouldReadRestoredPosition else { return }
                if await simulation.readRestoredPosition() == nil, !Task.isCancelled {
                    _ = await simulation.readRestoredPosition()
                }
            }
            .sheet(item: $sheet, onDismiss: { coordinateEndpoint = nil }) { item in
                switch item {
                case .coordinates:
                    LocationCoordinateSheet { choice in
                        if let coordinateEndpoint { updateEndpoint(coordinateEndpoint, with: choice) }
                        select(choice)
                    }
                case .saved:
                    savedLocations
                case .speed:
                    speedSheet
                }
            }
            .fileImporter(isPresented: $importsGPX, allowedContentTypes: [UTType(filenameExtension: "gpx") ?? .xml]) { result in
                switch result {
                case .success(let url): importGPX(url)
                case .failure(let error):
                    guard (error as NSError).code != NSUserCancelledError else { return }
                    routeError = "无法导入 GPX：" + error.localizedDescription
                    Task { await simulation.recordGPXImportFailure(error) }
                }
            }
            .confirmationDialog("启用虚拟定位", isPresented: $showFirstUse, titleVisibility: .visible) {
                Button("继续") {
                    acceptedUse = true
                    startSimulation()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅在已授权的设备上用于开发与测试。Seal 需要读取精确位置来核对模拟结果。")
            }
            .task(id: isMapReady && simulation.phase.hasSession ? simulation.originalPosition : nil) {
                guard isMapReady, simulation.phase.hasSession, let point = simulation.originalPosition else {
                    originalProjection = nil
                    return
                }
                if candidate?.rawDeviceCoordinate == point, let choice = candidate, !choice.needsPlaceName {
                    originalProjection = choice
                } else {
                    let place = await lookupPlace(at: point)
                    guard !Task.isCancelled, simulation.originalPosition == point else { return }
                    originalProjection = resolvedChoice(realChoice(at: point), place: place)
                }
            }
            .onChange(of: originalProjection) { _, projection in
                guard followsRestoredPosition, viewingOriginalPosition, !hasActiveMapInteraction,
                      let projection, candidate?.coordinate != projection.coordinate else { return }
                showRestorePreview()
            }
            .task(id: visibleLookupPoint == nil ? nil : candidate?.id) {
                if let visibleLookupPoint { await resolveName(at: visibleLookupPoint) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    if simulation.phase == .restoring || simulation.phase == .restorePending {
                        retryRestorationOnReturn = true
                    }
                    closeSearch()
                    cancelPageRequests()
                } else if phase == .active {
                    retryInterruptedRestoration()
                }
            }
            .onDisappear {
                retryRestorationOnReturn = false
                isPageVisible = false
                connectionHintDeadline = nil
                isMapReady = false
                closeSearch()
                cancelPageRequests()
            }
            .tint(Color.sealAccent)
    }

    private var shouldReadRestoredPosition: Bool {
        isPageVisible && scenePhase == .active
            && simulation.awaitingRestoredPosition && simulation.canReadPrecisePosition
    }

    private var displayedRoute: LocationSimulationRoute? {
        simulation.activeRoute ?? (mode == .route ? route : nil)
    }

    private var simulatedPosition: SimulationCoordinate? { simulation.observed ?? simulation.applied }
    private var simulatedPositionOnMap: SimulationCoordinate? {
        simulatedPosition.map(simulation.activeMapDatum.displayCoordinate(fromDevice:))
    }

    private var recentersOnSimulation: Bool {
        simulation.phase.hasSession && (viewingOriginalPosition || originalPositionOnMap == nil)
    }

    private var originalPositionOnMap: SimulationCoordinate? {
        guard let originalProjection, originalProjection.rawDeviceCoordinate == simulation.originalPosition else { return nil }
        return originalProjection.coordinate
    }

    private var canRecenter: Bool {
        guard !isReadingPosition, !simulation.isReadingRestoredPosition, !simulation.phase.isBusy else { return false }
        guard simulation.phase.hasSession else { return true }
        return recentersOnSimulation ? simulatedPositionOnMap != nil : originalPositionOnMap != nil
    }

    private var visibleLookupPoint: SimulationCoordinate? {
        isPageVisible && scenePhase != .background && sheet == nil && !isMovingMap && !searchFocused ? locationLookupPoint : nil
    }

    private var map: some View {
        mapContent
            .mapStyle(hybrid ? .hybrid : .standard)
            .onMapCameraChange(frequency: .continuous) { _ in
                guard camera.positionedByUser, !isMovingMap else { return }
                noteMapInteraction()
                locationLookupPoint = nil
                isMovingMap = true
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                visibleMapCenter = SimulationCoordinate(context.camera.centerCoordinate)
                if camera.positionedByUser || isMovingMap {
                    updateMapSelection(at: context.camera.centerCoordinate)
                }
                isMovingMap = false
            }
            .overlay {
                if isMovingMap {
                    LocationMapReticle()
                        .frame(width: 32, height: 32)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .animation(nil, value: mode)
            .animation(nil, value: hybrid)
        .overlay(alignment: .trailing) {
            VStack(spacing: 8) {
                if mode == .route, let routePolyline {
                    mapAction("viewfinder", label: "查看整条路线") { fitRoute(routePolyline.boundingMapRect) }
                }
                mapAction(hybrid ? "map" : "square.3.layers.3d", label: "切换地图图层") { hybrid.toggle() }
                mapAction(
                    recentersOnSimulation ? "scope" : "location",
                    label: recentersOnSimulation ? "回到模拟位置"
                        : (simulation.phase.hasSession ? "查看模拟前的位置" : "回到真实位置"),
                    action: recenter
                )
                .disabled(!canRecenter)
            }
            .padding(.trailing, 14)
        }
    }

    private func updateMapSelection(at mapCoordinate: CLLocationCoordinate2D) {
        viewingOriginalPosition = false
        // The map camera supplies the geographic coordinate. The reticle is drawn at
        // that coordinate and is never used to infer one from screen pixels.
        let coordinate = SimulationCoordinate(mapCoordinate)
        if let coordinate, let current = candidate,
           current.coordinate.matchesExactly(coordinate) {
            if current.needsPlaceName || current.mapDatum == .awaitingRegion { locationLookupPoint = coordinate }
            return
        }
        candidate = coordinate.map {
            let datum: LocationMapDatum = LocationCoordinateSystem.isPossibleMainlandMapCoordinate($0)
                ? .awaitingRegion : .unchanged
            return LocationChoice(name: LocationChoice.lookupTitle, coordinate: $0, mapDatum: datum)
        }
        locationLookupPoint = coordinate
    }

    private var mapContent: some View {
        Map(position: $camera, interactionModes: [.pan, .zoom]) {
            if !isMovingMap, let center = candidate?.coordinate {
                Annotation("地图选点", coordinate: center.mapCoordinate, anchor: .center) {
                    LocationMapReticle()
                        .frame(width: 32, height: 32)
                        .allowsHitTesting(false)
                }
                .annotationTitles(.hidden)
            }
            if mode == .route, let routePolyline {
                MapPolyline(routePolyline)
                    .stroke(Color.sealAccent, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            }
            if mode == .route, let origin {
                Marker("起点", systemImage: "circle.fill", coordinate: origin.coordinate.mapCoordinate)
                    .tint(Color.sealAccent)
            }
            if mode == .route, let end {
                Marker("终点", systemImage: "flag.fill", coordinate: end.coordinate.mapCoordinate)
                    .tint(Color.sealAccent)
            }
            if simulation.phase.hasSession, let simulatedPositionOnMap {
                Annotation("当前模拟位置", coordinate: simulatedPositionOnMap.mapCoordinate) {
                    Circle()
                        .fill(Color.sealAccent)
                        .frame(width: 13, height: 13)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                }
            }
            if simulation.phase.hasSession, viewingOriginalPosition, let original = originalPositionOnMap {
                Marker("模拟前的位置", systemImage: "location.fill", coordinate: original.mapCoordinate)
                    .tint(.secondary)
            }
        }
    }

    private func mapAction(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.sealAccent)
                .frame(width: 44, height: 44)
                .glassSurface(cornerRadius: 22)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func controlOverlay(split: Bool) -> some View {
        GeometryReader { geometry in
            ViewThatFits(in: .vertical) {
                controls.fixedSize(horizontal: false, vertical: true)
                ScrollView { controls }
                    .scrollBounceBehavior(.basedOnSize)
            }
            .overlay(alignment: .topTrailing) {
                SealConnectionHint(
                    guidance: "开始前，请连接 Wi-Fi 并开启回环工具。",
                    warning: simulation.hasDeviceConnectionFailure
                        ? (simulation.message ?? "请检查网络和回环连接后重试。")
                        : nil,
                    entryDeadline: connectionHintDeadline,
                    onDismissEntry: { connectionHintDeadline = nil }
                )
                .padding(.top, 4)
                .padding(.trailing, 14)
            }
            .sealReadableWidth()
            .frame(maxHeight: split ? .infinity : geometry.size.height * 0.59, alignment: .bottom)
            .padding(.horizontal, 14)
            .padding(.bottom, split ? 8 : 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private var controls: some View {
        VStack(spacing: 11) {
            SealSheetGrabber()
                .frame(maxWidth: .infinity)
                .frame(minHeight: 24)
            if !simulation.phase.hasSession {
                CaterpillarSegmentedTabs(
                    items: Mode.allCases, title: { $0.title }, selection: $mode, progress: modeProgress
                )
                .disabled(simulation.phase.isBusy)
            }

            selectionHeader

            if let observed = simulation.observed, let sent = simulation.applied, !sent.matchesExactly(observed) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("坐标偏差约 \(sent.distance(to: observed).formatted(.number.precision(.fractionLength(0...2)))) 米")
                        .foregroundStyle(Color.orange)
                        .font(.caption.weight(.semibold))
                    coordinateEntry("目标坐标", sent)
                    coordinateEntry("设备读回", observed)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let message = locationMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if simulation.phase == .restorePending, simulation.needsPreciseLocationSettings {
                    Button("前往设置", action: openLocationSettings)
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if mode == .route && !simulation.phase.hasSession { routeEditor }
            if simulation.activeRoute != nil,
               [.runningRoute, .paused, .arrived].contains(simulation.phase) {
                routeProgressStatus
            }
            primaryAction
        }
        .padding(14)
        .sealContentCard(cornerRadius: 25)
    }

    private var locationMessage: String? {
        if simulation.phase == .idle, simulation.needsPreciseLocationSettings {
            return "请允许 Seal 使用精确位置。"
        }
        if simulation.hasDeviceConnectionFailure, !simulation.phase.hasSession {
            return routeError ?? cameraMessage
        }
        return simulation.message ?? routeError ?? cameraMessage
    }

    private var selectionHeader: some View {
        let inSession = simulation.phase.hasSession
        let routeActive = inSession && simulation.activeRoute != nil
        let shownChoice = isMovingMap ? nil : (viewingOriginalPosition ? originalProjection : (candidate ?? sessionChoice))
        let point = isMovingMap ? nil : (shownChoice?.deviceCoordinate ?? simulatedPosition)
        let title = if isMovingMap {
            "停稳后识别地点"
        } else if (viewingOriginalPosition && (simulation.phase == .restoring || simulation.phase == .restorePending))
                    || (followsRestoredPosition && simulation.awaitingRestoredPosition) {
            shownChoice?.name == "真实位置" ? "模拟前的位置" : shownChoice?.name ?? "模拟前的位置"
        } else {
            shownChoice?.name ?? (routeActive ? "路线模拟" : (inSession ? "当前模拟位置" : "拖动地图或输入经纬度"))
        }
        let isConfirmed = inSession && !viewingOriginalPosition && simulation.applied.map { target in
            simulation.observed?.matchesExactly(target) == true
                && (routeActive || point?.matchesExactly(target) == true)
        } == true
        return HStack(alignment: .center, spacing: 11) {
            Image(systemName: routeActive ? "point.topleft.down.to.point.bottomright.curvepath" : "mappin.circle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.sealAccent)
                .frame(width: 37, height: 37)
                .background(Color.sealAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if let locality = shownChoice?.locality {
                    Text(locality).font(.caption).foregroundStyle(Color.sealTextSecondary).lineLimit(1)
                }
                if let point { coordinateLabel(point) }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 3) {
                if !statusTitle.isEmpty { Text(statusTitle) }
                if isConfirmed, [.singlePoint, .runningRoute, .paused, .arrived].contains(simulation.phase) {
                    Label("已核对", systemImage: "checkmark.circle")
                        .foregroundStyle(Color.sealSuccess)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(simulation.phase == .uncertain || simulation.phase == .restorePending
                             ? Color.orange : Color.sealTextSecondary)
            .multilineTextAlignment(.trailing)
        }
    }

    private var statusTitle: String {
        if simulation.phase.isBusy { return "" }
        guard simulation.phase == .idle else { return simulation.phase.title }
        if showsRestoreSuccess { return "已恢复真实定位" }
        return pairing?.isRemotePairing == true ? "" : "未连接"
    }

    private func coordinateEntry(_ title: String, _ point: SimulationCoordinate) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold))
            coordinateLabel(point)
        }
    }

    private func coordinateLabel(_ point: SimulationCoordinate) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: point.displayText).lineLimit(1).fixedSize()
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: point.displayLatitude)
                Text(verbatim: point.displayLongitude)
            }
        }
        .font(.system(.caption2, design: .monospaced))
        .foregroundStyle(Color.sealTextSecondary)
        .textSelection(.enabled)
        .contextMenu {
            Button("复制经纬度", systemImage: "doc.on.doc") { UIPasteboard.general.string = point.text }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("纬度 \(point.latitude)，经度 \(point.longitude)")
    }

    private var routeEditor: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                VStack(spacing: 0) {
                    endpointMenu(.start, choice: origin)
                    Divider().padding(.leading, 22)
                    endpointMenu(.end, choice: end)
                }
                Button {
                    let previousOrigin = origin
                    origin = end
                    end = previousOrigin
                    invalidateRoute()
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .foregroundStyle(Color.sealAccent)
                        .frame(width: 44, height: 44)
                        .background(Color.sealSurfaceElevated, in: Circle())
                }
                .disabled(origin == nil || end == nil)
                .accessibilityLabel("互换起点和终点")
            }
            HStack {
                Picker("出行方式", selection: $speed) {
                    ForEach(Speed.allCases) { value in Text(value.rawValue).tag(value) }
                }
                .pickerStyle(.menu)
                .onChange(of: speed) { _, value in
                    draftSpeed = value.kilometresPerHour
                    if !routeIsImported { invalidateRoute() }
                }
                Spacer(minLength: 8)
                Button("导入 GPX") { importsGPX = true }
                    .foregroundStyle(Color.sealAccent)
                    .font(.subheadline)
                    .frame(minHeight: 44)
                if let route {
                    Text(distanceText(route.distance))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.sealTextSecondary)
                }
            }
            HStack {
                speedButton(draftSpeed)
                Spacer(minLength: 8)
                if let route {
                    let duration = LocationPlaybackSpeed.estimatedSeconds(
                        distance: route.distance, kilometresPerHour: draftSpeed
                    )
                    Text("预计 \(timeText(duration, roundUp: true))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.sealTextSecondary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var routeProgressStatus: some View {
        VStack(spacing: 5) {
            HStack {
                if simulation.phase == .runningRoute || simulation.phase == .paused {
                    speedButton(simulation.routeKilometresPerHour)
                }
                Spacer(minLength: 4)
                if simulation.phase == .arrived {
                    Text("实际用时 \(timeText(simulation.activeRouteTime))")
                } else if simulation.phase == .runningRoute || simulation.phase == .paused {
                    Text("预计剩余 \(timeText(simulation.estimatedRemaining, roundUp: true))")
                }
            }
            .foregroundStyle(Color.sealTextSecondary)
            .font(.caption.monospacedDigit())
            HStack(spacing: 10) {
                ProgressView(value: simulation.progress)
                    .accessibilityLabel("模拟路线进度")
                if let activeRoute = simulation.activeRoute {
                    Text("已行进 \(distanceText(activeRoute.distance * simulation.progress))")
                        .lineLimit(1)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.sealTextSecondary)
                }
            }
        }
    }

    private func distanceText(_ metres: Double) -> String {
        if metres < 1_000 { return metres.formatted(.number.precision(.fractionLength(0))) + " 米" }
        return (metres / 1_000).formatted(.number.precision(.fractionLength(0...1))) + " 公里"
    }

    private func speedButton(_ value: Double) -> some View {
        Button { sheet = .speed } label: {
            Label(speedText(value), systemImage: "speedometer")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.sealAccent)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("调节模拟速度，当前 \(speedText(value))")
    }

    private var speedSheet: some View {
        let adjustingActiveRoute = simulation.phase == .runningRoute || simulation.phase == .paused
        let value = Binding(
            get: { adjustingActiveRoute ? simulation.routeKilometresPerHour : draftSpeed },
            set: { value in
                if adjustingActiveRoute { simulation.changeRouteSpeed(to: value) }
                else { draftSpeed = value }
            }
        )
        return SealDrawer(title: "模拟速度", heightTier: .compact) {
            VStack(alignment: .leading, spacing: 12) {
                Text(speedText(value.wrappedValue)).font(.title2.weight(.semibold).monospacedDigit())
                Slider(value: value, in: LocationPlaybackSpeed.options, step: 0.5)
                    .accessibilityLabel("模拟速度")
                Stepper("精调 0.5 km/h", value: value, in: LocationPlaybackSpeed.options, step: 0.5)
                    .font(.subheadline)
            }
        } footer: {
            Button("完成") { sheet = nil }.sealPrimaryAction(cornerRadius: 15)
        }
    }

    private func speedText(_ kilometresPerHour: Double) -> String {
        kilometresPerHour.formatted(.number.precision(.fractionLength(0...1))) + " km/h"
    }

    private func timeText(_ seconds: TimeInterval, roundUp: Bool = false) -> String {
        let whole = roundUp ? seconds.rounded(.up) : seconds.rounded(.down)
        return Duration.seconds(whole).formatted(.time(pattern: whole >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color.sealTextSecondary)
                TextField(searchedEndpoint.map { "搜索\($0.title)" } ?? "搜索地点或地址", text: $searchQuery)
                    .font(.subheadline)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Color.sealTextSecondary)
                    }
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .glassSurface(cornerRadius: 16)
            Button(searchFocused ? "取消" : "经纬度") {
                if searchFocused { closeSearch() }
                else { openSearch(coordinatesOnly: true) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.sealAccent)
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .glassSurface(cornerRadius: 16)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .onChange(of: searchFocused) { _, focused in
            if focused {
                connectionHintDeadline = nil
                noteMapInteraction()
                searchRegionCenter = visibleMapCenter ?? candidate?.coordinate
            } else { closeSearch() }
        }
    }

    private func closeSearch() {
        searchFocused = false
        searchQuery = ""
        searchedEndpoint = nil
    }

    private func openSearch(endpoint: RouteEndpoint? = nil, coordinatesOnly: Bool = false) {
        noteMapInteraction()
        if coordinatesOnly {
            closeSearch()
            coordinateEndpoint = endpoint
            sheet = .coordinates
        } else {
            searchedEndpoint = endpoint
            searchFocused = true
        }
    }

    private func updateEndpoint(_ endpoint: RouteEndpoint, with choice: LocationChoice?) {
        if endpoint == .start { origin = choice }
        else { end = choice }
        invalidateRoute()
    }

    private func endpointMenu(_ endpoint: RouteEndpoint, choice: LocationChoice?) -> some View {
        Menu {
            Button("搜索\(endpoint.title)", systemImage: "magnifyingglass") { openSearch(endpoint: endpoint) }
            Button("输入经纬度", systemImage: "number") {
                openSearch(endpoint: endpoint, coordinatesOnly: true)
            }
            Button("使用地图选点", systemImage: "mappin") { updateEndpoint(endpoint, with: candidate) }
                .disabled(candidate == nil || isMovingMap)
            if choice != nil {
                Button("移除\(endpoint.title)", systemImage: "xmark", role: .destructive) {
                    updateEndpoint(endpoint, with: nil)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: endpoint.symbol).foregroundStyle(Color.sealAccent)
                Text(endpoint.title).foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text(choice?.name ?? "选择地点")
                    .foregroundStyle(Color.sealTextSecondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(Color.sealTextSecondary)
            }
            .font(.subheadline)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(endpoint.title)，\(choice?.name ?? "未选择")")
    }

    private var nextSimulationPoint: LocationChoice? {
        guard simulation.phase == .singlePoint, !viewingOriginalPosition, !isMovingMap,
              let candidate, let current = simulation.applied,
              !candidate.deviceCoordinate.matchesExactly(current) else { return nil }
        return candidate
    }

    private func updateSimulationPoint(_ choice: LocationChoice) {
        cancelPositionRead()
        Task {
            let datum: LocationMapDatum = choice.mapDatum == .mainlandChina ? .mainlandChina : .unchanged
            if await simulation.updatePoint(to: choice.deviceCoordinate, mapDatum: datum) {
                sessionChoice = choice
                historyData = encodedAdding(choice, to: historyData)
            }
        }
    }

    private var primaryAction: some View {
        VStack(spacing: 7) {
            if simulation.phase == .runningRoute || simulation.phase == .paused {
                HStack(spacing: 8) {
                    Button(simulation.phase == .paused ? "继续路线" : "暂停路线") {
                        if simulation.phase == .paused { Task { await simulation.resumeRoute() } }
                        else { simulation.pauseRoute() }
                    }
                    .sealPrimaryAction(cornerRadius: 15)
                    Button("结束并恢复定位", action: activate)
                        .sealOutlineAction(cornerRadius: 15)
                        .accessibilityHint("结束路线并恢复设备真实定位")
                }
            } else if let nextSimulationPoint {
                HStack(spacing: 8) {
                    Button("模拟到这里") { updateSimulationPoint(nextSimulationPoint) }
                        .sealPrimaryAction(cornerRadius: 15)
                    Button("恢复真实定位", action: activate)
                        .sealOutlineAction(cornerRadius: 15)
                }
            } else {
                Button(action: activate) {
                    if simulation.phase.isBusy || isPlanning {
                        HStack(spacing: 8) {
                            ProgressView().tint(.white)
                            Text(isPlanning ? "正在规划路线" : (simulation.phase == .restoring ? "正在恢复…" : simulation.phase.title))
                        }
                    } else {
                        Text(primaryTitle)
                    }
                }
                .sealPrimaryAction(cornerRadius: 15)
                .disabled(simulation.phase.isBusy || isPlanning || !canActivate)
            }

        }
    }

    private var primaryTitle: String {
        if simulation.phase == .restorePending { return "重试恢复" }
        if simulation.phase.hasSession {
            return simulation.activeRoute == nil ? "恢复真实定位" : "结束并恢复定位"
        }
        if simulation.needsPreciseLocationSettings { return "前往设置" }
        if pairing?.isRemotePairing != true { return "连接设备" }
        if mode == .point { return "开始模拟" }
        if origin == nil { return "请设置起点" }
        if end == nil { return "请设置终点" }
        if origin?.deviceCoordinate == end?.deviceCoordinate { return "起点和终点须不同" }
        return route == nil ? "预览路线" : "开始路线模拟"
    }

    private var canActivate: Bool {
        if simulation.phase.hasSession || simulation.needsPreciseLocationSettings || pairing?.isRemotePairing != true { return true }
        if mode == .point {
            return candidate != nil && !isMovingMap
        }
        return origin != nil && end != nil
            && origin?.deviceCoordinate != end?.deviceCoordinate
    }

    private func retryInterruptedRestoration() {
        guard retryRestorationOnReturn, scenePhase == .active, isPageVisible,
              simulation.phase == .restorePending else { return }
        retryRestorationOnReturn = false
        Task { await simulation.restore() }
    }

    private func activate() {
        if simulation.phase.hasSession {
            cancelPositionRead()
            Task { await simulation.restore() }
        } else if simulation.needsPreciseLocationSettings {
            openLocationSettings()
        } else if pairing?.isRemotePairing != true {
            onOpenDevice()
        } else if mode == .route && route == nil {
            planRoute()
        } else if !acceptedUse {
            showFirstUse = true
        } else {
            startSimulation()
        }
    }

    private func openLocationSettings() {
        if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
    }

    private func startSimulation() {
        let choice = mode == .route ? origin : candidate
        let planned = mode == .route ? route : nil
        guard let choice, mode == .point || planned != nil else { return }
        cancelPositionRead()
        sessionChoice = choice
        Task {
            await simulation.start(
                at: planned?.start ?? choice.deviceCoordinate, route: planned,
                kilometresPerHour: draftSpeed, mapDatum: choice.mapDatum == .mainlandChina ? .mainlandChina : .unchanged
            )
            if simulation.phase == .singlePoint || simulation.phase == .runningRoute {
                historyData = encodedAdding(choice, to: historyData)
            }
        }
    }

    private func planRoute() {
        guard let origin, let end, origin.deviceCoordinate != end.deviceCoordinate else { return }
        cancelPlanning()
        routeError = nil
        isPlanning = true
        routeTask = Task {
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin.coordinate.mapCoordinate))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end.coordinate.mapCoordinate))
            request.transportType = speed.transport
            let directions = MKDirections(request: request)
            routeDirections = directions
            defer {
                if routeDirections === directions { routeDirections = nil }
            }
            do {
                let response = try await directions.calculate()
                try Task.checkCancellation()
                guard let planned = response.routes.first else {
                    routeError = "未找到可用路线。请更换起点或终点。"
                    isPlanning = false
                    return
                }
                let polyline = planned.polyline
                let mapPoints = Array(UnsafeBufferPointer(start: polyline.points(), count: polyline.pointCount))
                let datum: LocationMapDatum = origin.mapDatum == .mainlandChina && end.mapDatum == .mainlandChina
                    ? .mainlandChina : .unchanged
                let worker = Task.detached(priority: .userInitiated) {
                    let coordinates = mapPoints.compactMap { SimulationCoordinate($0.coordinate) }
                    return LocationSimulationRoute(points: [origin.coordinate] + coordinates + [end.coordinate], mapDatum: datum,
                                                   startCoordinate: origin.deviceCoordinate, endCoordinate: end.deviceCoordinate)
                }
                let plannedRoute = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                route = plannedRoute
                fitRoute(polyline.boundingMapRect)
            } catch {
                guard !Task.isCancelled else { return }
                routeError = "地图路线暂不可用。请检查网络，或更换起点与终点。"
            }
            if !Task.isCancelled { isPlanning = false }
        }
    }

    private func importGPX(_ url: URL) {
        cancelPlanning()
        routeError = nil
        isPlanning = true
        routeTask = Task {
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try LocationGPXReader.read(url)
                }
                let imported = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                origin = LocationChoice(name: "GPX 起点", coordinate: imported.start)
                end = LocationChoice(name: "GPX 终点", coordinate: imported.end)
                route = imported
                routeIsImported = true
                let preview = imported.previewPoints().map(\.mapCoordinate)
                fitRoute(MKPolyline(coordinates: preview, count: preview.count).boundingMapRect)
            } catch {
                guard !Task.isCancelled else { return }
                routeError = error.localizedDescription
                await simulation.recordGPXImportFailure(error)
            }
            if !Task.isCancelled { isPlanning = false }
        }
    }

    private func cancelPlanning() {
        routeTask?.cancel()
        routeTask = nil
        routeDirections?.cancel()
        routeDirections = nil
        isPlanning = false
    }

    private func cancelPageRequests() {
        cancelPlanning()
        cancelPositionRead()
    }

    private func cancelPositionRead() {
        positionTask?.cancel()
        positionTask = nil
        isReadingPosition = false
    }

    private func invalidateRoute() {
        cancelPlanning()
        route = nil
        routeIsImported = false
        routeError = nil
    }

    private var hasActiveMapInteraction: Bool {
        searchFocused || isMovingMap || sheet != nil
    }

    private func noteMapInteraction() {
        hasInteractedWithMap = true
        requestedInitialRecenter = false
        followsRestoredPosition = false
    }

    private func readInitialPosition() async {
        guard isMapReady, scenePhase == .active, simulation.phase == .idle,
              !simulation.awaitingRestoredPosition, !didReadInitialPosition else { return }
        isReadingInitialPosition = true
        defer { isReadingInitialPosition = false }
        let point = await simulation.realPosition()
        guard !Task.isCancelled else { return }
        didReadInitialPosition = true
        let requested = requestedInitialRecenter
        requestedInitialRecenter = false
        guard !hasActiveMapInteraction, simulation.phase == .idle,
              requested || (!hasInteractedWithMap && candidate == nil) else { return }
        guard let point else {
            if requested { cameraMessage = "暂未获取当前位置。" }
            return
        }
        select(resolvedChoice(realChoice(at: point), place: nil), automatic: true)
    }

    private func showRestorePreview() {
        guard let point = simulation.originalPosition else { return }
        let projection = originalProjection.flatMap { $0.rawDeviceCoordinate == point ? $0 : nil }
            ?? resolvedChoice(realChoice(at: point), place: nil)
        select(projection, automatic: true)
        originalProjection = projection
        viewingOriginalPosition = true
        cameraMessage = "地图已回到模拟前的位置。"
    }

    private func showRestoredPosition(_ position: SimulationCoordinate) {
        followsRestoredPosition = false
        sessionChoice = nil
        mode = .point
        select(resolvedChoice(realChoice(at: position), place: nil), automatic: true)
    }

    private func recenter() {
        guard canRecenter else { return }
        noteMapInteraction()
        if isReadingInitialPosition, simulation.phase == .idle {
            requestedInitialRecenter = true
            return
        }
        if simulation.phase.hasSession {
            let returnsToSimulation = recentersOnSimulation
            guard let point = returnsToSimulation ? simulatedPositionOnMap : originalPositionOnMap else { return }
            viewingOriginalPosition = !returnsToSimulation
            focusCamera(at: point)
            return
        }

        isReadingPosition = true
        cameraMessage = nil
        positionTask = Task {
            let position = await simulation.realPosition()
            guard !Task.isCancelled else { return }
            guard let point = position else {
                isReadingPosition = false
                positionTask = nil
                cameraMessage = "暂未获取当前位置。"
                return
            }
            isReadingPosition = false
            positionTask = nil
            guard simulation.phase == .idle else { return }
            select(resolvedChoice(realChoice(at: point), place: nil))
        }
    }

    private func select(_ choice: LocationChoice, automatic: Bool = false) {
        if !automatic { noteMapInteraction() }
        cancelPositionRead()
        viewingOriginalPosition = false
        var choice = choice
        if choice.name == LocationChoice.rawCoordinateTitle, choice.rawDeviceCoordinate == nil {
            choice.rawDeviceCoordinate = choice.coordinate
        }
        candidate = choice
        locationLookupPoint = choice.needsPlaceName || choice.mapDatum == .awaitingRegion ? choice.coordinate : nil
        cameraMessage = nil
        focusCamera(at: choice.coordinate)
        sheet = nil
    }

    private func focusCamera(at point: SimulationCoordinate) {
        isMovingMap = false
        moveCamera(to: .region(MKCoordinateRegion(center: point.mapCoordinate,
                                                  latitudinalMeters: 1450, longitudinalMeters: 1450)))
    }

    private func realChoice(at point: SimulationCoordinate) -> LocationChoice {
        LocationChoice(name: "真实位置", coordinate: point, rawDeviceCoordinate: point)
    }

    private func lookupPlace(at point: SimulationCoordinate) async -> MapPlaceLabel? {
        let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
        var mapLabel: MapPlaceLabel?
        if #available(iOS 26, *) { mapLabel = await mapPlaceLabel(for: location) }
        if let mapLabel, mapLabel.name != nil, LocationMapDatum.appleMapResolution(
            regionCode: mapLabel.regionCode, administrativeArea: mapLabel.administrativeArea,
            locality: mapLabel.locality, at: point
        ) != .awaitingRegion { return mapLabel }
        guard !Task.isCancelled else { return nil }
        let fallback = try? await legacyPlaceLabel(for: location)
        if let mapLabel, let fallback {
            return (mapLabel.name ?? fallback.name, fallback.locality ?? mapLabel.locality,
                    fallback.regionCode ?? mapLabel.regionCode, fallback.administrativeArea ?? mapLabel.administrativeArea,
                    mapLabel.area.isEmpty ? fallback.area : mapLabel.area)
        }
        return fallback ?? mapLabel
    }

    private func resolveName(at point: SimulationCoordinate) async {
        guard let choice = candidate, choice.coordinate.matchesExactly(point) else { return }
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        let place = await lookupPlace(at: choice.rawDeviceCoordinate ?? point)
        guard !Task.isCancelled, isPageVisible, !isMovingMap, candidate?.id == choice.id else { return }
        let coordinatesInUse = isPlanning || route != nil || simulation.phase.hasSession || simulation.phase.isBusy
        let resolved = resolvedChoice(choice, place: place, preserveCoordinates: coordinatesInUse)
        candidate = resolved
        if origin?.id == choice.id { origin = resolved }
        if end?.id == choice.id { end = resolved }
        if (origin?.id == choice.id || end?.id == choice.id),
           choice.coordinate != resolved.coordinate || choice.mapDatum != resolved.mapDatum {
            invalidateRoute()
        }
        if sessionChoice?.id == choice.id { sessionChoice = resolved }
        if choice.coordinate != resolved.coordinate { focusCamera(at: resolved.coordinate) }
    }

    private func resolvedChoice(
        _ choice: LocationChoice, place: MapPlaceLabel?, preserveCoordinates: Bool = false
    ) -> LocationChoice {
        let fallback = choice.name == LocationChoice.lookupTitle ? LocationChoice.unresolvedTitle : choice.name
        let name = place?.name ?? fallback
        let datum: LocationMapDatum?
        if !preserveCoordinates, choice.mapDatum == .awaitingRegion || choice.rawDeviceCoordinate != nil {
            let reference = choice.rawDeviceCoordinate ?? choice.coordinate
            let resolved = LocationMapDatum.appleMapResolution(
                regionCode: place?.regionCode, administrativeArea: place?.administrativeArea,
                locality: place?.locality, at: reference
            )
            datum = resolved == .awaitingRegion ? choice.mapDatum ?? resolved : resolved
        } else {
            datum = choice.mapDatum
        }
        let locality = place.flatMap {
            let area = $0.area.filter { !name.localizedCaseInsensitiveContains($0) }.joined(separator: " · ")
            return area.isEmpty ? $0.locality.flatMap { name.localizedCaseInsensitiveContains($0) ? nil : $0 } : area
        } ?? (place == nil ? choice.locality : nil)
        let displayCoordinate = preserveCoordinates ? choice.coordinate
            : choice.rawDeviceCoordinate.map { (datum ?? .unchanged).displayCoordinate(fromDevice: $0) } ?? choice.coordinate
        return LocationChoice(id: choice.id, name: name, coordinate: displayCoordinate,
                              locality: locality, mapDatum: datum, area: place?.area ?? choice.area,
                              rawDeviceCoordinate: choice.rawDeviceCoordinate)
    }

    private typealias MapPlaceLabel = (name: String?, locality: String?, regionCode: String?, administrativeArea: String?, area: [String])

    @available(iOS 26.0, *)
    private func mapPlaceLabel(for location: CLLocation) async -> MapPlaceLabel? {
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        let cancellation = LocationLookupCancellation { request.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.getMapItems { items, _ in
                    let labels = items?.compactMap { item -> MapPlaceLabel? in
                        let placemark = item.placemark
                        let address = item.addressRepresentations
                        let locality = placemark.locality ?? address?.cityName
                        return placeLabel(
                            names: [item.name, item.address?.shortAddress, placemark.thoroughfare,
                                    placemark.subLocality, locality, placemark.administrativeArea,
                                    address?.cityWithContext, item.address?.fullAddress, address?.regionName, placemark.country],
                            locality: locality, regionCode: placemark.isoCountryCode ?? address?.region?.identifier,
                            administrativeArea: placemark.administrativeArea,
                            area: locationArea(placemark) + [locality, address?.regionName ?? placemark.country].compactMap { $0 }
                        )
                    }
                    continuation.resume(returning: labels?.first { $0.name != nil } ?? labels?.first)
                }
            }
        } onCancel: {
            Task { @MainActor in cancellation.cancel() }
        }
    }

    private func legacyPlaceLabel(for location: CLLocation) async throws -> MapPlaceLabel? {
        let geocoder = CLGeocoder()
        let cancellation = LocationLookupCancellation { geocoder.cancelGeocode() }
        let placemarks = try await withTaskCancellationHandler {
            try await geocoder.reverseGeocodeLocation(location)
        } onCancel: {
            Task { @MainActor in cancellation.cancel() }
        }
        guard let placemark = placemarks.first else { return nil }
        return placeLabel(
            names: [placemark.name, placemark.thoroughfare, placemark.subLocality,
                    placemark.locality, placemark.subAdministrativeArea, placemark.administrativeArea, placemark.country],
            locality: placemark.locality, regionCode: placemark.isoCountryCode,
            administrativeArea: placemark.administrativeArea,
            area: locationArea(placemark) + [placemark.country].compactMap { $0 }
        )
    }

    private func placeLabel(
        names: [String?], locality: String?, regionCode: String?, administrativeArea: String?, area: [String]
    ) -> MapPlaceLabel? {
        let placeholders = ["dropped pin", "unknown location", "pinned location", "未命名位置", "标记的位置", "未知位置"]
        let name = names.lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && !placeholders.contains($0.lowercased()) && SimulationCoordinate(text: $0) == nil }
        guard name != nil || regionCode != nil || locality != nil || administrativeArea != nil else { return nil }
        var seen = Set<String>()
        let parts = area.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        return (name, locality, regionCode, administrativeArea, parts)
    }

    private func fitRoute(_ rect: MKMapRect) {
        isMovingMap = false
        // The controls overlay the map. Offset the fitted rectangle toward the bottom so
        // the route is drawn above the controls without changing the map's layout.
        let width = max(rect.width, 200)
        let height = max(rect.height, 200)
        moveCamera(to: .rect(MKMapRect(
            x: rect.midX - width * 0.75, y: rect.midY - height * 0.65,
            width: width * 1.5, height: height * 2.4
        )))
    }

    private func moveCamera(to target: MapCameraPosition) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.27)) { camera = target }
    }

    private var savedLocations: some View {
        SealDrawer(title: "收藏与历史", heightTier: .standard) {
            VStack(alignment: .leading, spacing: 12) {
                Button("收藏当前选点") {
                    if let candidate { favoriteData = encodedAdding(candidate, to: favoriteData) }
                }
                .disabled(candidate == nil || isMovingMap)
                savedSection("收藏", data: favoriteData) { favoriteData = $0 }
                savedSection("最近模拟", data: historyData) { historyData = $0 }
            }
        } footer: {
            Button("完成") { sheet = nil }.sealPrimaryAction(cornerRadius: 15)
        }
    }

    private func savedSection(_ title: String, data: Data, onChange: @escaping (Data) -> Void) -> some View {
        let entries = decodedChoices(data)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer()
                if !entries.isEmpty {
                    Button("清空", role: .destructive) { onChange(Data()) }.font(.caption)
                }
            }
            if entries.isEmpty { Text("暂无记录").font(.caption).foregroundStyle(Color.sealTextSecondary) }
            ForEach(entries) { item in
                HStack {
                    Button { select(item) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name)
                            coordinateLabel(item.coordinate)
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 4)
                    Button(role: .destructive) {
                        onChange((try? JSONEncoder().encode(entries.filter { $0.id != item.id })) ?? Data())
                    } label: { Image(systemName: "minus.circle") }
                    .accessibilityLabel("移除 \(item.name)")
                }
                .frame(minHeight: 44)
            }
        }
    }

    private func decodedChoices(_ data: Data) -> [LocationChoice] {
        (try? JSONDecoder().decode([LocationChoice].self, from: data)) ?? []
    }

    private func encodedAdding(_ choice: LocationChoice, to data: Data) -> Data {
        let other = decodedChoices(data).filter { $0.coordinate != choice.coordinate }
        return (try? JSONEncoder().encode(Array(([choice] + other).prefix(30)))) ?? data
    }
}

@MainActor
private final class LocationLookupCancellation {
    let cancel: () -> Void

    init(_ cancel: @escaping () -> Void) {
        self.cancel = cancel
    }
}

private struct LocationMapReticle: View {
    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            var ticks = Path()
            ticks.move(to: CGPoint(x: center.x - 13, y: center.y))
            ticks.addLine(to: CGPoint(x: center.x - 8, y: center.y))
            ticks.move(to: CGPoint(x: center.x + 8, y: center.y))
            ticks.addLine(to: CGPoint(x: center.x + 13, y: center.y))
            ticks.move(to: CGPoint(x: center.x, y: center.y - 13))
            ticks.addLine(to: CGPoint(x: center.x, y: center.y - 8))
            ticks.move(to: CGPoint(x: center.x, y: center.y + 8))
            ticks.addLine(to: CGPoint(x: center.x, y: center.y + 13))
            context.stroke(ticks, with: .color(.white.opacity(0.92)),
                           style: StrokeStyle(lineWidth: 4, lineCap: .round))
            context.stroke(ticks, with: .color(.sealAccent),
                           style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            let dot = CGRect(x: center.x - 2.75, y: center.y - 2.75, width: 5.5, height: 5.5)
            context.fill(Path(ellipseIn: dot.insetBy(dx: -1, dy: -1)), with: .color(.white))
            context.fill(Path(ellipseIn: dot), with: .color(.sealAccent))
        }
    }
}

struct LocationChoice: Codable, Identifiable, Equatable {
    static let rawCoordinateTitle = "经纬度 · WGS 84"
    static let lookupTitle = "正在识别地点"
    static let unresolvedTitle = "未命名位置"

    var needsPlaceName: Bool {
        [Self.rawCoordinateTitle, Self.lookupTitle, Self.unresolvedTitle, "地图中心", "真实位置", "设备读回"].contains(name)
    }

    var id = UUID()
    let name: String
    let coordinate: SimulationCoordinate
    var locality: String? = nil
    var mapDatum: LocationMapDatum? = nil
    var area: [String]? = nil
    var rawDeviceCoordinate: SimulationCoordinate? = nil

    var deviceCoordinate: SimulationCoordinate {
        rawDeviceCoordinate ?? mapDatum?.deviceCoordinate(from: coordinate) ?? coordinate
    }
}

extension SimulationCoordinate {
    init?(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    var mapCoordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}
