import SwiftUI
import UIKit

/// Observe the real scroll view without replacing SwiftUI's scroll delegate.
struct SourceScrollObserver: UIViewRepresentable {
    var onChange: (CGFloat, CGFloat, CGFloat, Bool, Bool, CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onAttach = { [weak coordinator = context.coordinator] view in
            coordinator?.attach(from: view)
        }
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        context.coordinator.onChange = onChange
        view.scheduleAttach()
    }

    static func dismantleUIView(_ view: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        var onAttach: ((UIView) -> Void)?
        private var attachScheduled = false
        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleAttach()
        }
        func scheduleAttach() {
            guard !attachScheduled else { return }
            attachScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.attachScheduled = false
                guard self.window != nil else { return }
                self.onAttach?(self)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onChange: (CGFloat, CGFloat, CGFloat, Bool, Bool, CGFloat) -> Void
        private weak var scrollView: UIScrollView?
        private var offsetObservation: NSKeyValueObservation?
        private var sizeObservation: NSKeyValueObservation?
        private var reportScheduled = false
        private var reported: Sample?

        private struct Sample: Equatable {
            var offset: CGFloat
            var height: CGFloat
            var remaining: CGFloat
            var moving: Bool
            var dragging: Bool
            var velocity: CGFloat
        }

        init(onChange: @escaping (CGFloat, CGFloat, CGFloat, Bool, Bool, CGFloat) -> Void) {
            self.onChange = onChange
        }

        func attach(from view: UIView) {
            var ancestor = view.superview
            while let candidate = ancestor {
                if let scroll = candidate as? UIScrollView {
                    guard scrollView !== scroll else { return }
                    detach()
                    scrollView = scroll
                    offsetObservation = scroll.observe(\.contentOffset, options: [.initial, .new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.scheduleReport() }
                    }
                    sizeObservation = scroll.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.scheduleReport() }
                    }
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(panChanged))
                    return
                }
                ancestor = candidate.superview
            }
        }

        func detach() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(panChanged))
            offsetObservation = nil
            sizeObservation = nil
            scrollView = nil
            reported = nil
        }

        @objc private func panChanged() { scheduleReport() }

        private func scheduleReport() {
            guard !reportScheduled else { return }
            reportScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reportScheduled = false
                self.report()
            }
        }

        private func report() {
            guard let scrollView, scrollView.bounds.height > 0 else { return }
            let offset = max(0, scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
            let remaining = scrollView.contentSize.height - scrollView.contentOffset.y
                - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            let moving = scrollView.isDragging || scrollView.isDecelerating
            let dragging = scrollView.isDragging
            let sample = Sample(offset: offset, height: scrollView.bounds.height, remaining: remaining,
                                moving: moving, dragging: dragging,
                                velocity: dragging ? scrollView.panGestureRecognizer.velocity(in: scrollView).y : 0)
            guard sample != reported else { return }
            reported = sample
            onChange(sample.offset, sample.height, sample.remaining, sample.moving, sample.dragging, sample.velocity)
        }
    }
}
