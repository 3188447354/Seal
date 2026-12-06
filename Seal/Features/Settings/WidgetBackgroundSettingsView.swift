import AudioToolbox
import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WidgetKit

struct WidgetBackgroundSettingsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var family: SealWidgetPhotoFamily = .small
    @State private var selectedItem: PhotosPickerItem?
    @State private var drafts: [SealWidgetPhotoFamily: PhotoDraft] = [:]
    @State private var photos: [SealWidgetPhoto] = []
    @State private var selectedPhoto: PreviewPhoto?
    @State private var previewSnapshot = SealWidgetSnapshot.empty
    @State private var previewDate = Date()
    @State private var isSavingCrop = false
    @State private var newlySavedPhotoID: UUID?
    @State private var appearances: [SealWidgetPhotoFamily: SealWidgetAppearance] = [:]
    @GestureState private var previewContrast: Int?
    @State private var lastContrastFeedbackLevel: Int?
    @State private var contrastFeedbackID = 0
    @State private var lastContrastSoundAt: ContinuousClock.Instant?
    @State private var contrastTickSounds: [ContrastTickSound: SystemSoundID] = [:]
    @State private var loading = false
    @State private var failure: String?
    @State private var editingPhotoID: UUID?
    @State private var thumbnailRevisions: [UUID: Int] = [:]
    @State private var pendingRemoval: SealWidgetPhoto?
    @State private var removingPhotoIDs = Set<UUID>()
    @GestureState private var drag: CGSize = .zero
    @GestureState private var magnification: CGFloat = 1

    private enum ContrastTickSound: String {
        case regular = "WidgetContrastTick"
        case center = "WidgetContrastTickCenter"
    }

    private struct PhotoDraft: Sendable {
        let id: UUID
        let image: UIImage
        let family: SealWidgetPhotoFamily
        let savedID: UUID?
        let originalData: Data
        var crop = SealWidgetCrop()
    }

    private struct PreviewPhoto: Sendable {
        let id: UUID
        let family: SealWidgetPhotoFamily
        let image: UIImage
        let tone: SigningWidgetPhotoTone
    }

    private var appearance: SealWidgetAppearance { appearances[family] ?? SealWidgetAppearance() }
    private var activeDraft: PhotoDraft? { drafts[family] }
    private var currentPreviewPhoto: PreviewPhoto? {
        selectedPhoto?.family == family ? selectedPhoto : nil
    }

    private struct PhotoPreviewSelection: Equatable {
        let family: SealWidgetPhotoFamily
        let id: UUID?
    }

    private enum BackgroundTileID: Hashable {
        case system
        case photo(UUID)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Picker("组件尺寸", selection: $family) {
                    ForEach(SealWidgetPhotoFamily.allCases) { size in
                        Text(size.title).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isSavingCrop)

                VStack(spacing: 3) {
                    previewCanvas
                    Group {
                        if activeDraft == nil {
                            if appearance.photoID != nil { contrastControls }
                            backgroundPicker
                        } else {
                            cropActions
                        }
                    }
                    .transition(.opacity)
                    .animation(reduceMotion ? .easeOut(duration: 0.09) : .easeInOut(duration: 0.18),
                               value: activeDraft != nil)
                }
                if activeDraft == nil && !SealWidgetSnapshot.canShare {
                    Text("当前签名需要共享 App Group 才能使用照片背景。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .sealReadableWidth()
        }
        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        .tint(Color.sealAccent)
        .navigationTitle("小组件背景")
        .navigationBarTitleDisplayMode(.inline)
        .sealScreenBackground()
        .task {
            let state = await Task.detached(priority: .utility) {
                let preferences = SealWidgetPhotoFamily.allCases.map {
                    ($0, SealWidgetSnapshot.backgroundAppearance(for: $0))
                }
                return (SealWidgetSnapshot.readForDisplay(), SealWidgetBackgrounds.photos(),
                        Dictionary(uniqueKeysWithValues: preferences))
            }.value
            guard !Task.isCancelled else { return }
            previewDate = .now
            previewSnapshot = state.0
            photos = state.1
            appearances.merge(state.2) { current, _ in current }
        }
        .task(id: PhotoPreviewSelection(family: family, id: appearance.photoID)) { await loadPreviewPhoto() }
        .task(id: selectedItem) { await loadPhoto(selectedItem) }
        .task(id: editingPhotoID) { await loadSavedCrop(editingPhotoID) }
        .onChange(of: family) { editingPhotoID = nil }
        .onDisappear {
            for sound in contrastTickSounds.values { AudioServicesDisposeSystemSoundID(sound) }
            contrastTickSounds.removeAll()
            lastContrastSoundAt = nil
        }
        .onChange(of: appearance.photoID) { editingPhotoID = nil }
        .alert("小组件背景", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("好", role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
        .confirmationDialog("移除背景照片？", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible, presenting: pendingRemoval) { photo in
            Button("移除照片", role: .destructive) { Task { await remove(photo) } }
            Button("取消", role: .cancel) {}
        } message: { photo in
            if appearances[photo.family]?.photoID == photo.id {
                if Self.replacementPhotoID(afterRemoving: photo, in: photos, excluding: removingPhotoIDs) != nil {
                    Text("小组件会自动切换到相邻的背景照片。")
                } else {
                    Text("小组件会恢复默认背景。")
                }
            }
        }
    }

    private func loadPreviewPhoto() async {
        guard !Task.isCancelled else { return }
        let size = family
        guard let id = appearance.photoID else {
            selectedPhoto = nil
            return
        }
        guard currentPreviewPhoto?.id != id else { return }
        let preparation = Task.detached(priority: .userInitiated) { () -> PreviewPhoto? in
            guard !Task.isCancelled, let data = SealWidgetBackgrounds.image(id),
                  !Task.isCancelled, let image = UIImage(data: data) else { return nil }
            return PreviewPhoto(id: id, family: size, image: image.preparingForDisplay() ?? image,
                                tone: SigningWidgetPhotoTone(measuring: data))
        }
        let next = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        guard !Task.isCancelled, size == family, id == appearance.photoID, currentPreviewPhoto?.id != id else { return }
        selectedPhoto = next
    }

    private var previewCanvas: some View {
        GeometryReader { geometry in
            let height = min(geometry.size.width / family.aspectRatio, family == .small ? 190 : 170)
            previewCard
                .frame(width: height * family.aspectRatio, height: height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .frame(height: 200)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: family)
    }

    private var previewCard: some View {
        GeometryReader { proxy in
            let input = previewRecords
            let photoDraft = activeDraft
            let backgroundID = photoDraft?.id ?? currentPreviewPhoto?.id
            let crop = photoDraft.map { draft in
                zoomed(draft.crop, by: magnification).moved(by: drag, source: draft.image.size, viewport: proxy.size)
            } ?? SealWidgetCrop()
            let card = SigningWidgetCard(
                date: input.date, records: Array(input.records.prefix(family == .small ? 1 : 3)),
                palette: appearance.palette, small: family == .small, photo: photoDraft?.image ?? currentPreviewPhoto?.image, crop: crop,
                photoTone: currentPreviewPhoto?.tone ?? .init(),
                contrastLevel: previewContrast ?? appearance.contrastLevel
            )
            let shape = RoundedRectangle(cornerRadius: 24)
            card
                .background {
                    ZStack {
                        card.cardBackground
                            .id(backgroundID)
                            .transition(.opacity)
                    }
                    .animation(reduceMotion ? .easeOut(duration: 0.09) : .easeInOut(duration: 0.18),
                               value: backgroundID)
                }
                .containerShape(shape)
                .clipShape(shape)
                .allowsHitTesting(false)
                .overlay {
                    if photoDraft != nil {
                        WidgetCropCorners()
                            .stroke(.white.opacity(0.86), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .padding(11)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if photoDraft != nil {
                        shape.fill(.clear).contentShape(shape)
                    } else if let id = appearance.photoID {
                        Color.clear.contentShape(shape).onTapGesture { editingPhotoID = id }
                    }
                }
                .gesture(DragGesture(minimumDistance: 2)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        guard var current = activeDraft else { return }
                        current.crop = current.crop.moved(by: value.translation, source: current.image.size, viewport: proxy.size)
                        drafts[current.family] = current
                    }, including: photoDraft == nil || isSavingCrop ? .none : .all)
                .simultaneousGesture(MagnifyGesture()
                    .updating($magnification) { value, state, _ in state = value.magnification }
                    .onEnded { value in scaleDraft(by: value.magnification) },
                    including: photoDraft == nil || isSavingCrop ? .none : .all)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(family.title)组件预览")
                .accessibilityHint(photoDraft == nil ? "" : "拖动或双指缩放调整取景")
                .accessibilityActions {
                    if photoDraft != nil {
                        Button("放大照片") { scaleDraft(by: 1.2) }
                        Button("缩小照片") { scaleDraft(by: 1 / 1.2) }
                    } else if let id = appearance.photoID {
                        Button("调整取景") { editingPhotoID = id }
                    }
                }
        }
    }

    private var contrastControls: some View {
        let level = previewContrast ?? appearance.contrastLevel
        let labels = ["最柔", "柔和", "自动", "清晰", "高对比"]
        return GeometryReader { geometry in
            let spacing = geometry.size.width / 5
            let center = geometry.size.width / 2
            ZStack(alignment: .topLeading) {
                ForEach(-2...2, id: \.self) { step in
                    Capsule()
                        .fill(.secondary.opacity(0.48))
                        .frame(width: 2.5, height: contrastTickHeight(step))
                        .opacity(step == level ? 0 : 1)
                        .position(x: center + CGFloat(step) * spacing, y: contrastTickY(step))
                }
                Capsule()
                    .fill(Color.sealAccent)
                    .frame(width: 3.5, height: contrastTickHeight(level) + 3)
                    .position(x: center + CGFloat(level) * spacing, y: contrastTickY(level))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .updating($previewContrast) { value, state, _ in
                    state = contrastStep(at: value.location.x, width: geometry.size.width)
                }
                .onChanged { value in
                    noteContrastStep(contrastStep(at: value.location.x, width: geometry.size.width))
                }
                .onEnded { value in
                    let step = contrastStep(at: value.location.x, width: geometry.size.width)
                    noteContrastStep(step)
                    saveContrast(step)
                    lastContrastFeedbackLevel = nil
                })
            .onChange(of: previewContrast) { _, step in
                if step == nil { lastContrastFeedbackLevel = nil }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: level)
            .sensoryFeedback(.selection, trigger: contrastFeedbackID)
        }
        .frame(width: 96, height: 44)
        .overlay(alignment: .bottom) {
            if previewContrast != nil {
                Text(labels[level + 2])
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("文字对比")
        .accessibilityValue(labels[level + 2])
        .accessibilityAdjustableAction { direction in
            let step: Int
            switch direction {
            case .increment: step = min(2, level + 1)
            case .decrement: step = max(-2, level - 1)
            @unknown default: return
            }
            guard step != level else { return }
            playContrastFeedback(at: step)
            saveContrast(step)
        }
    }

    private func noteContrastStep(_ step: Int) {
        guard step != (lastContrastFeedbackLevel ?? appearance.contrastLevel) else { return }
        lastContrastFeedbackLevel = step
        playContrastFeedback(at: step)
    }

    private func playContrastFeedback(at step: Int) {
        contrastFeedbackID &+= 1
        let now = ContinuousClock.now
        if let lastContrastSoundAt, now - lastContrastSoundAt < .milliseconds(48) { return }
        let tick: ContrastTickSound = step == 0 ? .center : .regular
        if contrastTickSounds[tick] == nil,
           let url = Bundle.main.url(forResource: tick.rawValue, withExtension: "wav") {
            var sound: SystemSoundID = 0
            if AudioServicesCreateSystemSoundID(url as CFURL, &sound) == kAudioServicesNoError {
                contrastTickSounds[tick] = sound
            }
        }
        guard let sound = contrastTickSounds[tick] else { return }
        lastContrastSoundAt = now
        AudioServicesPlaySystemSound(sound)
    }

    private func contrastTickHeight(_ step: Int) -> CGFloat {
        9 - CGFloat(abs(step)) * 1.5
    }

    private func contrastTickY(_ step: Int) -> CGFloat {
        13 + CGFloat(step * step) * 0.85
    }

    private func contrastStep(at x: CGFloat, width: CGFloat) -> Int {
        min(4, max(0, Int(x / max(1, width) * 5))) - 2
    }

    private func saveContrast(_ level: Int) {
        guard level != appearance.contrastLevel else { return }
        var value = appearance
        value.contrastLevel = level
        _ = apply(value, to: family)
    }

    private var backgroundPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if appearance.photoID == nil {
                    Spacer()
                    Menu {
                        ForEach(SigningWidgetPalette.allCases, id: \.self) { palette in
                            Button {
                                var value = appearance
                                value.palette = palette
                                _ = apply(value, to: family)
                            } label: {
                                if palette == appearance.palette {
                                    Label(palette.title, systemImage: "checkmark")
                                } else {
                                    Text(palette.title)
                                }
                            }
                        }
                    } label: {
                        Label(appearance.palette.title, systemImage: "chevron.up.chevron.down")
                            .font(.subheadline)
                    }
                    .accessibilityLabel("默认配色")
                    .accessibilityValue(appearance.palette.title)
                }
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        backgroundButton(selected: appearance.photoID == nil && activeDraft == nil, label: "默认") {
                            LinearGradient(colors: appearance.palette.usesDarkPalette(in: colorScheme)
                                           ? [.indigo.opacity(0.85), .black.opacity(0.87)]
                                           : [.blue.opacity(0.18), .blue.opacity(0.46)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                                .overlay {
                                    Text("默认").font(.caption2.weight(.semibold))
                                        .foregroundStyle(appearance.palette.usesDarkPalette(in: colorScheme) ? .white : .black)
                                }
                        } action: {
                            selectBackground(nil)
                        }
                        .id(BackgroundTileID.system)
                        ForEach(Array(photos.filter { $0.family == family }.enumerated()), id: \.element.id) { index, photo in
                            backgroundButton(selected: appearance.photoID == photo.id && activeDraft == nil,
                                             label: "背景照片 \(index + 1)") {
                                WidgetBackgroundThumbnail(
                                    id: photo.id,
                                    revision: thumbnailRevisions[photo.id, default: 0],
                                    previewImage: currentPreviewPhoto?.id == photo.id ? currentPreviewPhoto?.image : nil
                                )
                            } action: {
                                selectBackground(photo.id)
                            }
                            .id(BackgroundTileID.photo(photo.id))
                            .contextMenu {
                                Button("删除", systemImage: "trash", role: .destructive) { pendingRemoval = photo }
                            }
                        }
                        photoPicker
                    }
                    .padding(2)
                }
                .scrollIndicators(.hidden)
                .onChange(of: PhotoPreviewSelection(family: family, id: appearance.photoID), initial: true) { old, selection in
                    let tile = selection.id.map(BackgroundTileID.photo) ?? .system
                    let justSaved = selection.id != nil && selection.id == newlySavedPhotoID
                    if justSaved { newlySavedPhotoID = nil }
                    let switchedPhoto = old.family == selection.family && old.id != selection.id
                    focusBackground(tile, using: proxy, animated: justSaved || switchedPhoto)
                }
            }
            .padding(.horizontal, -8)
        }
    }

    private func focusBackground(_ tile: BackgroundTileID, using proxy: ScrollViewProxy, animated: Bool) {
        withAnimation(animated && !reduceMotion ? .smooth(duration: 0.28) : nil) {
            proxy.scrollTo(tile, anchor: tile == .system ? .leading : .center)
        }
    }

    private nonisolated static func backgroundTile<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(width: 84, height: 58)
            .background(.quaternary, in: .rect(cornerRadius: 12))
            .clipShape(.rect(cornerRadius: 12))
            .contentShape(Rectangle())
    }

    private func backgroundButton<Content: View>(
        selected: Bool, label: String, @ViewBuilder content: () -> Content, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Self.backgroundTile(content: content)
                .padding(.bottom, 5)
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(Color.sealAccent)
                        .frame(width: 14, height: 2)
                        .opacity(selected ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: selected)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectBackground(_ id: UUID?) {
        guard id != appearance.photoID, id.map({ !removingPhotoIDs.contains($0) }) ?? true else { return }
        var value = appearance
        value.photoID = id
        let applied = withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { apply(value, to: family) }
        if applied { UISelectionFeedbackGenerator().selectionChanged() }
    }

    private var photoPicker: some View {
        let isLoading = loading
        return PhotosPicker(selection: $selectedItem, matching: .images, preferredItemEncoding: .compatible) {
            Self.backgroundTile {
                if isLoading {
                    ProgressView()
                } else {
                    Image(systemName: "plus").font(.headline)
                }
            }
            .foregroundStyle(Color.sealAccent)
            .padding(.bottom, 5)
        }
        .buttonStyle(.plain)
        .disabled(isLoading || !SealWidgetSnapshot.canShare)
        .accessibilityLabel("从相册选择背景")
    }

    private var cropActions: some View {
        VStack(spacing: 8) {
            Text("拖动或双指缩放调整取景")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button {
                    drafts[family] = nil
                } label: {
                    Text("取消")
                        .foregroundStyle(.secondary)
                        .frame(width: 88)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }

                Button {
                    Task { await saveDraft() }
                } label: {
                    Group {
                        if isSavingCrop { ProgressView().accessibilityLabel("正在保存") }
                        else { Text("保存") }
                    }
                        .foregroundStyle(Color.sealAccent)
                        .frame(width: 88)
                        .frame(minHeight: 44)
                        .background(Color.sealAccent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
                        .contentShape(Rectangle())
                }
            }
            .font(.headline)
            .buttonStyle(.plain)
            .disabled(isSavingCrop)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    private func zoomed(_ crop: SealWidgetCrop, by factor: CGFloat) -> SealWidgetCrop {
        var adjusted = crop
        adjusted.zoom = min(3, max(1, crop.zoom * factor))
        return adjusted
    }

    private func scaleDraft(by factor: CGFloat) {
        guard var current = activeDraft else { return }
        current.crop = zoomed(current.crop, by: factor)
        drafts[current.family] = current
    }

    @discardableResult
    private func apply(_ value: SealWidgetAppearance, to size: SealWidgetPhotoFamily) -> Bool {
        guard SealWidgetSnapshot.saveBackgroundAppearance(value, for: size) else {
            appearances[size] = SealWidgetSnapshot.backgroundAppearance(for: size)
            failure = "当前签名无法保存桌面小组件外观。"
            return false
        }
        appearances[size] = value
        WidgetCenter.shared.reloadTimelines(ofKind: size.widgetKind)
        return true
    }

    private var previewRecords: (date: Date, records: [SealWidgetSigningRecord]) {
        let now = previewDate
        let snapshot = previewSnapshot
        let records = snapshot.selected([])
        if (family == .small && snapshot.seal != nil) || (family == .medium && !records.isEmpty) {
            return (now, family == .small ? records.filter { $0.id == snapshot.seal?.id } : records)
        }
        let sample = zip(["Seal", "Renew", "Thrive"], [96.0, 8.0, 48.0]).map { label, hours in
            SealWidgetSigningRecord(id: label, name: label, startsAt: now.addingTimeInterval((hours - 168) * 3600),
                                    expiresAt: now.addingTimeInterval(hours * 3600))
        }
        return (now, sample)
    }


    private func loadPhoto(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        let size = family
        loading = true
        defer {
            if !Task.isCancelled {
                loading = false
                selectedItem = nil
            }
        }
        let photoData: Data?
        if let filePhoto = try? await item.loadTransferable(type: WidgetPickerPhoto.self) {
            photoData = filePhoto.data
        } else if let rawData = try? await item.loadTransferable(type: Data.self) {
            photoData = await Task.detached(priority: .userInitiated) {
                WidgetPickerPhoto.thumbnailData(from: rawData)
            }.value
        } else {
            photoData = nil
        }
        guard !Task.isCancelled else { return }
        guard let photoData, let selected = UIImage(data: photoData) else {
            failure = "无法读取这张照片，请换一张试试。"
            return
        }
        editingPhotoID = nil
        drafts[size] = PhotoDraft(id: UUID(), image: selected, family: size, savedID: nil, originalData: photoData)
    }

    private func loadSavedCrop(_ id: UUID?) async {
        guard let id else { return }
        let size = family
        let original = await Task.detached(priority: .utility) { SealWidgetBackgrounds.editingImage(id) }.value
        guard !Task.isCancelled, editingPhotoID == id else { return }
        editingPhotoID = nil
        guard size == family, appearance.photoID == id, activeDraft == nil else { return }
        guard let original, let image = UIImage(data: original.data) else {
            failure = "无法读取这张背景照片。"
            return
        }
        drafts[size] = PhotoDraft(id: id, image: image, family: size, savedID: id, originalData: original.data,
                                  crop: original.crop)
    }

    private func saveDraft() async {
        guard let draft = activeDraft, !isSavingCrop else { return }
        isSavingCrop = true
        defer { isSavingCrop = false }
        do {
            let (photo, preview) = try await Task.detached(priority: .userInitiated) {
                try Self.saveComposition(draft)
            }.value
            if let photo {
                var value = appearances[draft.family] ?? SealWidgetAppearance()
                value.photoID = photo.id
                guard apply(value, to: draft.family) else {
                    try? SealWidgetBackgrounds.remove(photo.id)
                    return
                }
                photos.insert(photo, at: 0)
                newlySavedPhotoID = photo.id
                UISelectionFeedbackGenerator().selectionChanged()
            } else {
                thumbnailRevisions[draft.id, default: 0] += 1
                WidgetCenter.shared.reloadTimelines(ofKind: draft.family.widgetKind)
            }
            selectedPhoto = preview
            drafts[draft.family] = nil
        } catch {
            failure = "无法保存背景照片。"
        }
    }

    private nonisolated static func saveComposition(_ draft: PhotoDraft) throws -> (SealWidgetPhoto?, PreviewPhoto) {
        let width: CGFloat = draft.family == .small ? 600 : 1000
        let size = CGSize(width: width, height: (width / draft.family.aspectRatio).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rect = draft.crop.imageRect(source: draft.image.size, viewport: size)
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.82) { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            draft.image.draw(in: rect)
        }
        guard let decoded = UIImage(data: jpeg) else { throw CocoaError(.fileReadCorruptFile) }
        let image = decoded.preparingForDisplay() ?? decoded
        let photo: SealWidgetPhoto?
        if let savedID = draft.savedID {
            try SealWidgetBackgrounds.updateCrop(savedID, jpeg: jpeg, crop: draft.crop)
            photo = nil
        } else {
            let added = SealWidgetPhoto(id: draft.id, family: draft.family, createdAt: .now)
            try SealWidgetBackgrounds.save(added, original: draft.originalData, jpeg: jpeg, crop: draft.crop)
            photo = added
        }
        return (photo, PreviewPhoto(id: draft.id, family: draft.family, image: image,
                                    tone: SigningWidgetPhotoTone(measuring: jpeg)))
    }

    private nonisolated static func replacementPhotoID(
        afterRemoving photo: SealWidgetPhoto, in photos: [SealWidgetPhoto], excluding removingIDs: Set<UUID>
    ) -> UUID? {
        let familyPhotos = photos.filter { $0.family == photo.family }
        guard let index = familyPhotos.firstIndex(where: { $0.id == photo.id }) else { return nil }
        return familyPhotos.dropFirst(index + 1).first { !removingIDs.contains($0.id) }?.id
            ?? familyPhotos.prefix(index).last { !removingIDs.contains($0.id) }?.id
    }

    private func remove(_ photo: SealWidgetPhoto) async {
        guard removingPhotoIDs.insert(photo.id).inserted else { return }
        defer { removingPhotoIDs.remove(photo.id) }
        let original = appearances[photo.family] ?? SealWidgetSnapshot.backgroundAppearance(for: photo.family)
        var replacement: SealWidgetAppearance?
        if original.photoID == photo.id {
            var value = original
            value.photoID = Self.replacementPhotoID(afterRemoving: photo, in: photos, excluding: removingPhotoIDs)
            guard apply(value, to: photo.family) else { return }
            replacement = value
        }
        do {
            try await Task.detached(priority: .utility) {
                try SealWidgetBackgrounds.remove(photo.id)
            }.value
            if drafts[photo.family]?.savedID == photo.id { drafts[photo.family] = nil }
            thumbnailRevisions[photo.id] = nil
            photos.removeAll { $0.id == photo.id }
        } catch {
            if let replacement {
                let originalStillAvailable = await Task.detached(priority: .utility) {
                    SealWidgetBackgrounds.image(photo.id) != nil
                }.value
                if originalStillAvailable, appearances[photo.family] == replacement {
                    apply(original, to: photo.family)
                }
            }
            failure = "无法移除背景照片。"
        }
    }
}

private struct WidgetCropCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let length = min(14, rect.width / 3, rect.height / 3)
        let radius = length * 0.45
        var path = Path()
        for (x, horizontal) in [(rect.minX, CGFloat(1)), (rect.maxX, CGFloat(-1))] {
            for (y, vertical) in [(rect.minY, CGFloat(1)), (rect.maxY, CGFloat(-1))] {
                path.move(to: CGPoint(x: x, y: y + vertical * length))
                path.addLine(to: CGPoint(x: x, y: y + vertical * radius))
                path.addQuadCurve(to: CGPoint(x: x + horizontal * radius, y: y), control: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + horizontal * length, y: y))
            }
        }
        return path
    }
}

private struct WidgetBackgroundThumbnail: View {
    let id: UUID
    let revision: Int
    let previewImage: UIImage?
    @State private var image: UIImage?

    var body: some View {
        Color.secondary.opacity(0.12)
            .overlay {
                if let image = previewImage ?? image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: revision) {
                let thumbnail = await Task.detached(priority: .utility) {
                    guard let data = SealWidgetBackgrounds.image(id),
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                              kCGImageSourceCreateThumbnailFromImageAlways: true,
                              kCGImageSourceCreateThumbnailWithTransform: true,
                              kCGImageSourceThumbnailMaxPixelSize: 252
                          ] as CFDictionary) else { return nil as UIImage? }
                    return UIImage(cgImage: image)
                }.value
                guard !Task.isCancelled else { return }
                image = thumbnail
            }
    }
}

private struct WidgetPickerPhoto: Transferable {
    let data: Data

    static func thumbnailData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1800
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.9)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            guard let source = CGImageSourceCreateWithURL(file.file as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1800
                  ] as CFDictionary),
                  let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.9) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return WidgetPickerPhoto(data: data)
        }
    }
}
