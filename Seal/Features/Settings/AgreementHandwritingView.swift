import SwiftUI
import Vision

enum AgreementHandwritingCharacter: String, CaseIterable, Identifiable {
    case first = "同"
    case second = "意"

    var id: Self { self }
    var position: String { self == .first ? "第一格" : "第二格" }
}

struct AgreementHandwritingDraft {
    struct Cell {
        var strokes: [[CGPoint]] = []
        var verified = false
        var needsRewrite = false
    }

    var first = Cell()
    var second = Cell()

    subscript(_ character: AgreementHandwritingCharacter) -> Cell {
        get { character == .first ? first : second }
        set {
            if character == .first { first = newValue } else { second = newValue }
        }
    }

    var readyToCheck: Bool {
        AgreementHandwritingCharacter.allCases.allSatisfy {
            AgreementOnboardingPresentationState.containsHandwriting(self[$0].strokes)
        }
    }

    var signature: AgreementSignature? {
        guard first.verified, second.verified else { return nil }
        let strokes = first.strokes.map { $0.map { CGPoint(x: $0.x * 0.5, y: $0.y) } }
            + second.strokes.map { $0.map { CGPoint(x: 0.5 + $0.x * 0.5, y: $0.y) } }
        return AgreementSignature(strokes: strokes, aspectRatio: 2)
    }
}

struct AgreementHandwritingView: View {
    let savedSignature: AgreementSignature?
    @Binding var draft: AgreementHandwritingDraft
    let onComplete: (AgreementSignature) -> Void

    @State private var isWriting = false

    var body: some View {
        if let savedSignature {
            AgreementSignedMark(signature: savedSignature)
        } else {
            Button {
                isWriting = true
            } label: {
                Label("签署用户协议", systemImage: "signature")
                    .frame(minHeight: 44)
            }
            .font(.subheadline.weight(.semibold))
            .tint(.sealAccent)
            .accessibilityIdentifier("agreement-open-signature")
            .sheet(isPresented: $isWriting) {
                AgreementHandwritingPanel(draft: $draft) { signature in
                    isWriting = false
                    onComplete(signature)
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.sealSurface)
            }
        }
    }
}

private struct AgreementHandwritingPanel: View {
    @Binding var draft: AgreementHandwritingDraft
    let onComplete: (AgreementSignature) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var check: Task<Void, Never>?
    @State private var checkUnavailable = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("签署用户协议")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("关闭", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .tint(.primary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("请手写「同意」，每格一个字。")
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .accessibilityIdentifier("agreement-handwriting-title")
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(AgreementHandwritingCharacter.allCases) { character in
                            AgreementWritingCell(character: character, cell: $draft[character], locked: check != nil)
                        }
                    }
                    if checkUnavailable {
                        Text("暂时无法识别笔迹，请重试。")
                            .font(.footnote)
                            .foregroundStyle(Color.sealDanger)
                    }
                }
                .frame(maxWidth: 460, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(20)
            }
            Button(action: checkOrSign) {
                if check != nil {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("正在识别笔迹")
                } else {
                    Text(draft.signature == nil ? "检查笔迹" : "确认签署")
                }
            }
            .buttonStyle(SealPrimaryActionStyle(cornerRadius: 16, showsShadow: false))
            .disabled(!draft.readyToCheck || check != nil)
            .accessibilityIdentifier("agreement-handwriting-done")
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .onDisappear {
            check?.cancel()
            check = nil
        }
    }

    private func checkOrSign() {
        if let signature = draft.signature {
            onComplete(signature)
            return
        }
        guard draft.readyToCheck, check == nil else { return }
        checkUnavailable = false
        let first = draft.first.strokes
        let second = draft.second.strokes
        let needsFirst = !draft.first.verified
        let needsSecond = !draft.second.verified
        check = Task {
            let worker = Task.detached(priority: .userInitiated) {
                try AgreementHandwritingRecognition.check(first: first, second: second, needsFirst: needsFirst, needsSecond: needsSecond)
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                draft.first.verified = result.first
                draft.first.needsRewrite = !result.first
                draft.second.verified = result.second
                draft.second.needsRewrite = !result.second
            } catch {
                guard !Task.isCancelled else { return }
                checkUnavailable = true
            }
            check = nil
        }
    }
}

private struct AgreementWritingCell: View {
    let character: AgreementHandwritingCharacter
    @Binding var cell: AgreementHandwritingDraft.Cell
    let locked: Bool
    @State private var activeStroke: [CGPoint] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(character.rawValue)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityLabel("\(character.position)，请写\(character.rawValue)")
                Spacer(minLength: 4)
                if cell.verified {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.sealAccent)
                        .accessibilityLabel("识别通过")
                }
                if !cell.strokes.isEmpty {
                    Button("清除") { cell = .init() }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.sealTextSecondary)
                        .disabled(locked)
                        .accessibilityLabel("清除\(character.position)")
                }
            }
            .font(.footnote)
            .frame(minHeight: 44)

            GeometryReader { geometry in
                let size = geometry.size
                Canvas { context, size in
                    for stroke in cell.strokes + [activeStroke] {
                        guard let first = stroke.first else { continue }
                        func project(_ point: CGPoint) -> CGPoint {
                            CGPoint(x: point.x * size.width, y: point.y * size.height)
                        }
                        if stroke.count == 1 {
                            let dot = project(first)
                            context.fill(Path(ellipseIn: CGRect(x: dot.x - 1.5, y: dot.y - 1.5, width: 3, height: 3)), with: .foreground)
                            continue
                        }
                        var path = Path()
                        path.move(to: project(first))
                        for point in stroke.dropFirst() { path.addLine(to: project(point)) }
                        context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    }
                }
                .background(Color.sealSurface, in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(cell.needsRewrite ? Color.sealDanger : Color.sealHairline)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !locked, !cell.verified, size.width > 0, size.height > 0 else { return }
                        if activeStroke.isEmpty, cell.needsRewrite { cell = .init() }
                        activeStroke.append(CGPoint(
                            x: min(1, max(0, value.location.x / size.width)),
                            y: min(1, max(0, value.location.y / size.height))
                        ))
                    }
                    .onEnded { _ in
                        if !activeStroke.isEmpty { cell.strokes.append(activeStroke) }
                        activeStroke = []
                    }
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("手写区，\(character.position)")
                .accessibilityIdentifier("agreement-handwriting-pad-\(character == .first ? "first" : "second")")
            }
            .aspectRatio(1, contentMode: .fit)

            if cell.needsRewrite {
                Text("没认清，请重写「\(character.rawValue)」")
                    .font(.caption)
                    .foregroundStyle(Color.sealDanger)
                    .accessibilityIdentifier("agreement-handwriting-rewrite-\(character == .first ? "first" : "second")")
            }
        }
        .frame(maxWidth: .infinity)
    }
}

enum AgreementHandwritingRecognition {
    private static let side = 192

    static func check(first: [[CGPoint]], second: [[CGPoint]], needsFirst: Bool, needsSecond: Bool) throws -> (first: Bool, second: Bool) {
        // Recognize the phrase first so Vision can also find two handwritten Chinese glyphs together.
        if try recognize([first, second]) == "同意" {
            return (true, true)
        }
        try Task.checkCancellation()
        let firstMatches = try !needsFirst || recognize([first]) == "同"
        try Task.checkCancellation()
        let secondMatches = try !needsSecond || recognize([second]) == "意"
        return (firstMatches, secondMatches)
    }

    private static func recognize(_ cells: [[[CGPoint]]]) throws -> String {
        guard let context = CGContext(
            data: nil, width: side * cells.count, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { throw RecognitionError.imageUnavailable }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side * cells.count, height: side))
        context.setFillColor(gray: 0, alpha: 1)
        context.setStrokeColor(gray: 0, alpha: 1)
        // Slightly bolder ink improves recognition of the paired Chinese characters.
        let lineWidth: CGFloat = cells.count == 1 ? 9 : 11
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for (index, strokes) in cells.enumerated() {
            let points = strokes.joined()
            guard let minX = points.lazy.map(\.x).min(), let maxX = points.lazy.map(\.x).max(),
                  let minY = points.lazy.map(\.y).min(), let maxY = points.lazy.map(\.y).max() else { continue }
            let scale = 132 / max(maxX - minX, maxY - minY, 0.035)
            let centerX = CGFloat(side * index) + CGFloat(side) / 2
            let centerY = CGFloat(side) / 2
            for stroke in strokes {
                let projected = stroke.map {
                    CGPoint(x: centerX + ($0.x - (minX + maxX) / 2) * scale,
                            y: centerY - ($0.y - (minY + maxY) / 2) * scale)
                }
                guard let first = projected.first else { continue }
                if projected.count == 1 {
                    let radius = lineWidth / 2
                    context.fillEllipse(in: CGRect(x: first.x - radius, y: first.y - radius, width: lineWidth, height: lineWidth))
                    continue
                }
                context.move(to: first)
                for point in projected.dropFirst() { context.addLine(to: point) }
                context.strokePath()
            }
        }

        guard let image = context.makeImage() else { throw RecognitionError.imageUnavailable }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? [])
            .sorted { $0.boundingBox.minX < $1.boundingBox.minX }
            .map { $0.topCandidates(1).first?.string ?? "" }
            .joined()
            .filter { !$0.isWhitespace }
    }

    private enum RecognitionError: Error { case imageUnavailable }
}

struct AgreementPrivacyConfirmation: View {
    let isRead: Bool
    let onRead: () -> Void

    var body: some View {
        if isRead {
            Text("已阅读")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.sealTextSecondary)
        } else {
            Button("我已阅读", action: onRead)
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .tint(.sealAccent)
                .accessibilityIdentifier("agreement-privacy-read")
        }
    }
}

struct AgreementSavedPrivacyConfirmation: View {
    @AppStorage(AgreementVersion.privacyReadVersionKey) private var readVersion = 0

    var body: some View {
        if readVersion == AgreementVersion.current || AgreementVersion.hasReadPrivacy() {
            AgreementPrivacyConfirmation(isRead: true, onRead: {})
        }
    }
}

struct AgreementSavedHandwriting: View {
    @AppStorage(AgreementPolicyDocument.terms.signatureKey) private var signatureData = Data()

    var body: some View {
        if let signature = AgreementSignature.read(signatureData, version: AgreementVersion.current) {
            AgreementSignedMark(signature: signature)
        }
    }
}
