import UIKit

/// One running guest shown in the side dock.
struct BoxDockItem {
    let containerID: UUID
    let name: String
    let icon: UIImage?
    let isCurrent: Bool
}

/// Side dock guest switcher (MJ final design 2026-12-18): left-edge
/// handle, pull out a liquid-glass vertical dock, scrub up/down without
/// lifting the finger — icons magnify in a Mac Dock wave (centre
/// largest, neighbours taper, continuous interpolation), the magnified
/// guest's name floats beside it, each guest crossed ticks a haptic,
/// release switches; scrub to the house and release returns to Seal;
/// pull back to the edge cancels. Tap-to-open / tap-to-select also work.
///
/// Motion discipline: every visual value (reveal progress, per-icon
/// magnification, dock height, name pill) is integrated on a
/// CADisplayLink at up to 120Hz toward its target with spring/lerp
/// smoothing — no discrete UIView animations during a gesture, so the
/// dock tracks the finger 1:1 and settles with spring overshoot
/// instead of snapping. Nothing here is a static mock: layout is
/// recomputed from the live magnification every frame, neighbours are
/// pushed apart exactly like the Mac Dock.
@MainActor
final class BoxSideDockView: UIView, UIGestureRecognizerDelegate {
    /// Fresh items each time the dock starts opening (running guests
    /// change while hidden).
    var itemsProvider: (() -> [BoxDockItem])?
    var onSelectGuest: ((UUID) -> Void)?
    var onReturnHome: (() -> Void)?

    // MARK: - Layout constants (Mac Dock proportions, vertical)

    private let baseIcon: CGFloat = 38
    private let maxMagnification: CGFloat = 0.95
    private let magnificationSigma: CGFloat = 46
    private let itemSpacing: CGFloat = 12
    private let dockWidth: CGFloat = 66
    private let dockPaddingY: CGFloat = 12
    private let separatorHeight: CGFloat = 13
    private let openThreshold: CGFloat = 56

    // MARK: - Subviews

    private let dimView = UIView()
    /// Full-height transparent strip on the left edge carrying the
    /// pull-out pan + tap. Entry must not depend on
    /// UIScreenEdgePanGestureRecognizer: on device (1.1.3/1.1.4) the
    /// edge recognizer never began — touches starting at the edge
    /// are claimed by the system/hosted-scene path before a
    /// screen-edge recognizer on an overlay view sees them, and the
    /// dock gave zero reaction and zero log lines. A plain pan on a
    /// real subview that hitTest returns for the whole edge strip
    /// is delivered like any other touch (the old host-overlay home
    /// button proved overlay touches work).
    private let edgeStripView = UIView()
    private let rightStripView = UIView()
    /// Which edge the dock lives on (MJ 2026-12-18: right-hand use).
    /// Both edges pull the dock out on their own side; the last used
    /// side is remembered and the handle sits there.
    private enum DockSide { case left, right }
    private var side: DockSide =
        UserDefaults.standard.string(forKey: "box.dock.side") == "right"
        ? .right : .left
    private var sideSign: CGFloat { side == .left ? 1 : -1 }
    private func setSide(_ newSide: DockSide) {
        side = newSide
        UserDefaults.standard.set(
            newSide == .right ? "right" : "left", forKey: "box.dock.side")
    }
    private let handleView = UIVisualEffectView(effect: nil)
    private let dockView = UIView()
    private let glassView = UIVisualEffectView(effect: nil)
    private let namePill = UILabel()
    private var itemViews: [ItemView] = []
    private var separatorView: UIView?
    private var homeView: ItemView?

    private final class ItemView: UIView {
        let iconView = UIImageView()
        let fallbackLabel = UILabel()
        let dotView = UIView()
        let ringView = UIView()
        var containerID: UUID?
        var isHome = false
        var name = ""
        var scale: CGFloat = 1
        var targetScale: CGFloat = 1
        var centerY0: CGFloat = 0 // unmagnified centre, dock coords
    }

    // MARK: - State

    private enum Phase { case collapsed, pulling, scrubbing, pinned, settling }
    private var phase: Phase = .collapsed
    private var progress: CGFloat = 0          // 0 hidden … 1 fully out
    private var progressTarget: CGFloat = 0
    private var progressVelocity: CGFloat = 0
    private var fingerY: CGFloat?              // in dock coords, scrubbing
    private var nearestIndex: Int?             // index into allTargets
    /// nonisolated(unsafe)：deinit 是非隔离上下文，不能访问 @MainActor
    /// 隔离的 non-Sendable 属性；CADisplayLink.invalidate() 线程安全，
    /// 且 displayLink 只在主 actor 上赋值/置空，deinit 时无并发访问。
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var lastFrameTime: CFTimeInterval = 0
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let impactHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)

    /// Guests + home as one scrub list (home is the last target).
    private var allTargets: [ItemView] { itemViews + (homeView.map { [$0] } ?? []) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false

        dimView.backgroundColor = .black
        dimView.alpha = 0
        dimView.isHidden = true
        addSubview(dimView)
        let dimTap = UITapGestureRecognizer(target: self, action: #selector(dimTapped))
        dimView.addGestureRecognizer(dimTap)

        // Liquid glass: real UIGlassEffect on iOS 26 (same material
        // family as Seal's SwiftUI glassEffect surfaces), ultra-thin
        // blur + hairline below that.
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = true
            glassView.effect = glass
        } else {
            glassView.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        glassView.layer.cornerRadius = 28
        glassView.layer.cornerCurve = .continuous
        glassView.clipsToBounds = true
        glassView.layer.borderWidth = 0.7
        glassView.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        dockView.addSubview(glassView)
        dockView.layer.shadowColor = UIColor.black.cgColor
        dockView.layer.shadowOpacity = 0.38
        dockView.layer.shadowRadius = 24
        dockView.layer.shadowOffset = CGSize(width: 6, height: 10)
        dockView.alpha = 0
        addSubview(dockView)

        namePill.font = .systemFont(ofSize: 12, weight: .semibold)
        namePill.textColor = .white
        namePill.textAlignment = .center
        namePill.backgroundColor = UIColor(red: 0.12, green: 0.14, blue: 0.2, alpha: 0.92)
        namePill.layer.cornerRadius = 10
        namePill.layer.cornerCurve = .continuous
        namePill.layer.borderWidth = 0.5
        namePill.layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor
        namePill.clipsToBounds = true
        namePill.alpha = 0
        addSubview(namePill)

        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = true
            handleView.effect = glass
        } else {
            handleView.effect = UIBlurEffect(style: .systemUltraThinMaterialLight)
        }
        handleView.backgroundColor = UIColor.white.withAlphaComponent(0.88)
        handleView.layer.cornerRadius = 6
        handleView.clipsToBounds = true
        handleView.layer.borderWidth = 0.7
        handleView.layer.borderColor = UIColor.black.withAlphaComponent(0.35).cgColor
        handleView.layer.shadowColor = UIColor.black.cgColor
        handleView.layer.shadowOpacity = 0.55
        handleView.layer.shadowRadius = 6
        // MJ 2026-12-18: no visible handle bar. Both edge strips
        // are full-height and pull the dock out from anywhere along
        // either edge; the handle view stays hidden for good.
        handleView.isHidden = true
        handleView.accessibilityLabel = "切换客应用"
        handleView.accessibilityTraits = .button
        edgeStripView.backgroundColor = .clear
        edgeStripView.isOpaque = false
        addSubview(edgeStripView)
        rightStripView.backgroundColor = .clear
        rightStripView.isOpaque = false
        addSubview(rightStripView)
        addSubview(handleView)
        // Strip stays below dock/name pill so open-dock touches hit
        // items, not the strip; hitTest routes collapsed edge
        // touches to the strip explicitly.
        bringSubviewToFront(dockView)
        bringSubviewToFront(namePill)
        bringSubviewToFront(handleView)

        // 1.1.7 entry repair: recognizers live on the overlay view
        // itself, not on the transparent strip subviews. 1.1.6
        // (dual strips + hidden handle) gave zero edge-pan log
        // lines on device while 1.1.5's single strip worked; the
        // overlay is the one view proven to receive touches (old
        // host home button, 1.1.5 dock). hitTest returns self for
        // both edge zones and the delegate gates recognizers to
        // those zones, so delivery no longer depends on a clear
        // subview being the hit-test result. Strips stay as layout
        // markers only and take no touches.
        edgeStripView.isUserInteractionEnabled = false
        rightStripView.isUserInteractionEnabled = false
        let edgePan = UIPanGestureRecognizer(
            target: self, action: #selector(edgePanChanged(_:)))
        edgePan.maximumNumberOfTouches = 1
        edgePan.cancelsTouchesInView = true
        edgePan.delaysTouchesBegan = false
        edgePan.delegate = self
        addGestureRecognizer(edgePan)
        let handleTap = UITapGestureRecognizer(
            target: self, action: #selector(handleTapped(_:)))
        handleTap.delegate = self
        addGestureRecognizer(handleTap)

        let dockPan = UIPanGestureRecognizer(target: self, action: #selector(dockPanChanged(_:)))
        dockPan.cancelsTouchesInView = true
        dockPan.delaysTouchesBegan = false
        dockView.addGestureRecognizer(dockPan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { displayLink?.invalidate() }

    // MARK: - Hit testing: only handle / dock / dim (when open) take
    // touches; everything else passes through to the guest.

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if phase == .pinned || phase == .scrubbing || progress > 0.05 {
            if dockView.frame.insetBy(dx: -6, dy: -6).contains(point) {
                return super.hitTest(point, with: event)
            }
            if phase == .pinned { return dimView }
            return nil
        }
        // Collapsed: the whole left edge strip (28pt, full height)
        // belongs to the dock; hitTest returns the strip subview
        // itself so its plain pan/tap recognizers are guaranteed
        // delivery. Everything right of the strip passes through
        // to the guest.
        if point.x < 40 || point.x > bounds.width - 40 {
            return self
        }
        return nil
    }

    private var loggedLayout = false

    override func layoutSubviews() {
        super.layoutSubviews()
        dimView.frame = bounds
        edgeStripView.frame = CGRect(x: 0, y: 0, width: 32, height: bounds.height)
        rightStripView.frame = CGRect(
            x: bounds.width - 32, y: 0, width: 32, height: bounds.height)
        if !loggedLayout, bounds.width > 0 {
            loggedLayout = true
            BoxLog.write("dock layout bounds=\(Int(bounds.width))x\(Int(bounds.height)) strip=32x\(Int(bounds.height))")
        }
        let handleHeight: CGFloat = 110
        handleView.frame = CGRect(
            x: side == .left ? 0 : bounds.width - 12,
            y: (bounds.height - handleHeight) / 2,
            width: 12, height: handleHeight)
        layoutDock()
    }

    // MARK: - Items

    private func rebuildItems() {
        for view in allTargets { view.removeFromSuperview() }
        separatorView?.removeFromSuperview()
        itemViews = []
        homeView = nil

        let items = itemsProvider?() ?? []
        for item in items {
            let view = makeItemView(name: item.name, icon: item.icon,
                                    isCurrent: item.isCurrent, isHome: false)
            view.containerID = item.containerID
            dockView.addSubview(view)
            itemViews.append(view)
        }
        let separator = UIView()
        separator.backgroundColor = UIColor.white.withAlphaComponent(0.3)
        dockView.addSubview(separator)
        separatorView = separator

        let home = makeItemView(name: "回到 Seal",
                                icon: UIImage(systemName: "house.fill"),
                                isCurrent: false, isHome: true)
        dockView.addSubview(home)
        homeView = home
        computeBaseCenters()
        layoutDock()
    }

    private func makeItemView(name: String, icon: UIImage?,
                              isCurrent: Bool, isHome: Bool) -> ItemView {
        let view = ItemView()
        view.name = name
        view.isHome = isHome
        view.accessibilityLabel = name
        view.accessibilityTraits = .button

        view.ringView.layer.borderWidth = 2
        view.ringView.layer.borderColor = UIColor.white.cgColor
        view.ringView.layer.cornerCurve = .continuous
        view.ringView.isHidden = !isCurrent
        view.addSubview(view.ringView)

        view.iconView.contentMode = .scaleAspectFill
        view.iconView.clipsToBounds = true
        view.iconView.layer.cornerCurve = .continuous
        if isHome {
            view.iconView.image = icon?.withRenderingMode(.alwaysTemplate)
            view.iconView.tintColor = UIColor(red: 0.08, green: 0.1, blue: 0.16, alpha: 1)
            view.iconView.contentMode = .center
            view.iconView.backgroundColor = UIColor.white.withAlphaComponent(0.96)
        } else if let icon {
            view.iconView.image = icon
        } else {
            // No extracted icon: letter tile, never a blank hole.
            view.iconView.backgroundColor = UIColor(
                red: 0.35, green: 0.42, blue: 0.85, alpha: 1)
            view.fallbackLabel.text = String(name.prefix(1))
            view.fallbackLabel.font = .systemFont(ofSize: 19, weight: .bold)
            view.fallbackLabel.textColor = .white
            view.fallbackLabel.textAlignment = .center
        }
        view.addSubview(view.iconView)
        view.addSubview(view.fallbackLabel)

        view.dotView.backgroundColor = UIColor(red: 0.19, green: 0.82, blue: 0.35, alpha: 1)
        view.dotView.layer.borderWidth = 2
        view.dotView.layer.borderColor = UIColor(red: 0.11, green: 0.14, blue: 0.21, alpha: 1).cgColor
        view.dotView.isHidden = isHome
        view.addSubview(view.dotView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(itemTapped(_:)))
        view.addGestureRecognizer(tap)
        return view
    }

    /// Unmagnified centres in dock coordinates; magnification distances
    /// are measured against these so the wave is stable while layout
    /// pushes neighbours apart.
    private func computeBaseCenters() {
        var y = dockPaddingY + baseIcon / 2
        for view in itemViews {
            view.centerY0 = y
            y += baseIcon + itemSpacing
        }
        if !itemViews.isEmpty { y += separatorHeight - itemSpacing }
        homeView?.centerY0 = y
    }

    private var baseDockHeight: CGFloat {
        let count = CGFloat(allTargets.count)
        guard count > 0 else { return 0 }
        return dockPaddingY * 2 + count * baseIcon
            + max(0, count - 1) * itemSpacing
            + (itemViews.isEmpty ? 0 : separatorHeight - itemSpacing)
    }

    // MARK: - Per-frame layout from live magnification

    private func layoutDock() {
        guard bounds.width > 0 else { return }
        let targets = allTargets
        // Total height grows with magnification; dock centre stays
        // pinned to screen centre (clamped to safe area).
        var total = dockPaddingY * 2
        for (index, view) in targets.enumerated() {
            total += baseIcon * view.scale
            if index < targets.count - 1 { total += itemSpacing }
            if view === homeView, !itemViews.isEmpty {
                total += separatorHeight - itemSpacing
            }
        }
        let height = max(total, baseDockHeight)
        let safe = safeAreaInsets
        let centerY = min(max(bounds.height / 2, safe.top + height / 2 + 8),
                          bounds.height - safe.bottom - height / 2 - 8)
        // Reveal: slides in from off-edge with a slight scale settle.
        let revealX = side == .left
            ? -dockWidth - 16 + (dockWidth + 24) * progress
            : bounds.width + 16 - (dockWidth + 24) * progress
        let settleScale = 0.94 + 0.06 * progress
        dockView.frame = CGRect(x: revealX, y: centerY - height / 2,
                                width: dockWidth, height: height)
        dockView.transform = CGAffineTransform(scaleX: settleScale, y: settleScale)
        dockView.alpha = min(1, progress * 1.6)
        glassView.frame = dockView.bounds
        dimView.alpha = progress * 0.28
        dimView.isHidden = progress <= 0.01
        handleView.alpha = 1 - progress
        handleView.transform = CGAffineTransform(
            translationX: -10 * progress * sideSign, y: 0)

        var y = dockPaddingY
        for (index, view) in targets.enumerated() {
            if view === homeView, !itemViews.isEmpty {
                separatorView?.frame = CGRect(
                    x: (dockWidth - 34) / 2, y: y + (separatorHeight - itemSpacing) / 2,
                    width: 34, height: 1)
                y += separatorHeight - itemSpacing
            }
            let size = baseIcon * view.scale
            // Magnified icons bulge right, out of the dock, like Mac.
            let bulge = (view.scale - 1) * 20 * sideSign
            let iconX = (dockWidth - size) / 2 + bulge
            view.frame = CGRect(x: 0, y: y, width: dockWidth, height: size)
            view.iconView.frame = CGRect(x: iconX, y: 0, width: size, height: size)
            view.iconView.layer.cornerRadius = view.isHome ? size / 2 : size * 0.24
            if view.isHome {
                view.iconView.preferredSymbolConfiguration =
                    UIImage.SymbolConfiguration(pointSize: size * 0.52, weight: .semibold)
            }
            view.fallbackLabel.frame = view.iconView.frame
            view.fallbackLabel.font = .systemFont(
                ofSize: 19 * view.scale, weight: .bold)
            view.ringView.frame = view.iconView.frame.insetBy(dx: -3, dy: -3)
            view.ringView.layer.cornerRadius = size * 0.24 + 3
            let dot: CGFloat = 11
            view.dotView.frame = CGRect(
                x: iconX + size - dot + 2, y: size - dot + 2,
                width: dot, height: dot)
            view.dotView.layer.cornerRadius = dot / 2
            y += size
            if index < targets.count - 1 { y += itemSpacing }
        }
        layoutNamePill()
    }

    private func layoutNamePill() {
        guard let nearestIndex, allTargets.indices.contains(nearestIndex),
              phase == .scrubbing || phase == .pinned else {
            namePill.alpha = 0
            return
        }
        let view = allTargets[nearestIndex]
        let strength = min(1, max(0, (view.scale - 1) / 0.35))
        guard strength > 0.02 else { namePill.alpha = 0; return }
        namePill.text = view.name
        namePill.sizeToFit()
        let pillWidth = namePill.bounds.width + 22
        let pillHeight: CGFloat = 26
        let itemCenterY = dockView.frame.minY + view.frame.midY
        namePill.frame = CGRect(
            x: side == .left
                ? dockView.frame.maxX + 18 + (1 - strength) * -8
                : dockView.frame.minX - 18 - pillWidth + (1 - strength) * 8,
            y: itemCenterY - pillHeight - 14,
            width: pillWidth, height: pillHeight)
        namePill.alpha = strength * progress
        namePill.transform = CGAffineTransform(
            scaleX: 0.9 + 0.1 * strength, y: 0.9 + 0.1 * strength)
    }

    // MARK: - Display-link integration (spring + magnification lerp)

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frameTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastFrameTime = 0
    }

    private func stopDisplayLinkIfIdle() {
        let settled = phase == .collapsed || phase == .pinned
        let scalesSettled = allTargets.allSatisfy {
            abs($0.scale - $0.targetScale) < 0.001
        }
        if settled, abs(progress - progressTarget) < 0.001, scalesSettled {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    @objc private func frameTick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastFrameTime == 0 ? 1.0 / 120 : min(1.0 / 30, now - lastFrameTime)
        lastFrameTime = now

        // Spring toward target while settling/pinned/collapsed; during
        // an active pull the finger owns progress directly.
        if phase != .pulling {
            let reduceMotion = UIAccessibility.isReduceMotionEnabled
            let stiffness: CGFloat = reduceMotion ? 320 : 210
            let damping: CGFloat = reduceMotion ? 34 : 24 // underdamped: overshoot
            let force = (progressTarget - progress) * stiffness
                - progressVelocity * damping
            progressVelocity += force * CGFloat(dt)
            progress += progressVelocity * CGFloat(dt)
            if abs(progressTarget - progress) < 0.001,
               abs(progressVelocity) < 0.01 {
                progress = progressTarget
                progressVelocity = 0
                if phase == .settling {
                    phase = progressTarget > 0.5 ? .pinned : .collapsed
                }
            }
            progress = min(1.06, max(-0.02, progress))
        }

        // Magnification targets from finger position (Mac Dock curve).
        for view in allTargets {
            if let fingerY, phase == .scrubbing || phase == .pinned {
                let distance = abs(fingerY - view.centerY0)
                let wave = exp(-pow(distance / magnificationSigma, 2))
                view.targetScale = 1 + maxMagnification * wave * progress
            } else {
                view.targetScale = 1
            }
            let lerp = 1 - exp(-CGFloat(dt) * 30)
            view.scale += (view.targetScale - view.scale) * lerp
        }
        layoutDock()
        stopDisplayLinkIfIdle()
    }

    // MARK: - Entry delivery proof + recognizer gating

    /// Every touch the overlay actually receives is logged (hitTest
    /// only lets edge zones and the open dock through), so a dead
    /// entry is distinguishable from a dead recognizer in box.log.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            let point = touch.location(in: self)
            BoxLog.write("dock touch x=\(Int(point.x)) y=\(Int(point.y)) phase=\(phase)")
        }
        super.touchesBegan(touches, with: event)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        // Dock-item taps and dock pan are on subviews; only the
        // overlay's own edge recognizers are gated here.
        guard gestureRecognizer.view === self else { return true }
        guard phase == .collapsed || phase == .pulling else { return false }
        let point = touch.location(in: self)
        return point.x < 40 || point.x > bounds.width - 40
    }

    // MARK: - Gestures

    /// While the dock owns a gesture the hosted guest must not also
    /// receive it (device video 1.1.5: left-edge pull also dragged
    /// the guest's own back-swipe, page overlapping the dock).
    /// Sibling subviews of the overlay (the guest scene) stop taking
    /// touches until the gesture ends; the dock subtree is exempt.
    private func setGuestInteractionEnabled(_ enabled: Bool) {
        guard let superview else { return }
        for sibling in superview.subviews where sibling !== self {
            sibling.isUserInteractionEnabled = enabled
        }
    }

    @objc private func edgePanChanged(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            setSide(location.x > bounds.width / 2 ? .right : .left)
            BoxLog.write("dock edge pan began side=\(side == .right ? "right" : "left")")
            setGuestInteractionEnabled(false)
            rebuildItems()
            phase = .pulling
            progressVelocity = 0
            selectionHaptic.prepare()
            impactHaptic.prepare()
            startDisplayLinkIfNeeded()
        case .changed:
            // Finger owns reveal 1:1, rubber-banded past fully open.
            let raw = translation.x * sideSign / openThreshold
            progress = raw <= 1 ? max(0, raw) : 1 + (raw - 1) * 0.18
            progressTarget = progress
            if progress > 0.55 {
                // Vertical travel while held = scrubbing.
                fingerY = location.y - dockView.frame.minY
                if phase == .pulling, abs(translation.y) > 18 {
                    phase = .scrubbing
                }
                if phase == .scrubbing { updateNearest() }
            }
            layoutDock()
        case .ended, .cancelled, .failed:
            setGuestInteractionEnabled(true)
            let velocity = gesture.velocity(in: self)
            let pulledBack = side == .left
                ? location.x < 26 : location.x > bounds.width - 26
            if phase == .scrubbing, !pulledBack,
               let nearestIndex, allTargets.indices.contains(nearestIndex),
               nearestDistance() < 72 {
                activate(allTargets[nearestIndex])
            } else if pulledBack || (progress < 0.5 && velocity.x * sideSign < 420) {
                closeDock(cancelled: phase == .scrubbing)
            } else {
                // Released open without scrubbing: pin it, tap to pick.
                phase = .settling
                progressTarget = 1
                progressVelocity = max(0, velocity.x * sideSign / openThreshold) * 0.6
                fingerY = nil
                nearestIndex = nil
                impactHaptic.impactOccurred(intensity: 0.6)
                startDisplayLinkIfNeeded()
            }
        default:
            break
        }
    }

    @objc private func dockPanChanged(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            setGuestInteractionEnabled(false)
            phase = .scrubbing
            selectionHaptic.prepare()
            startDisplayLinkIfNeeded()
            fingerY = location.y - dockView.frame.minY
            updateNearest()
        case .changed:
            fingerY = location.y - dockView.frame.minY
            // Dragging left off the dock = pull back to cancel.
            let translation = gesture.translation(in: self)
            if translation.x * sideSign < -30 {
                progress = max(0, 1 + (translation.x * sideSign + 30) / openThreshold)
            } else {
                progress = 1
            }
            progressTarget = progress
            updateNearest()
            layoutDock()
        case .ended, .cancelled, .failed:
            setGuestInteractionEnabled(true)
            if (side == .left ? location.x < 26
                    : location.x > bounds.width - 26) || progress < 0.5 {
                closeDock(cancelled: true)
            } else if let nearestIndex,
                      allTargets.indices.contains(nearestIndex),
                      nearestDistance() < 72 {
                activate(allTargets[nearestIndex])
            } else {
                phase = .settling
                progressTarget = 1
                fingerY = nil
                nearestIndex = nil
                startDisplayLinkIfNeeded()
            }
        default:
            break
        }
    }

    @objc private func handleTapped(_ gesture: UITapGestureRecognizer) {
        setSide(gesture.location(in: self).x > bounds.width / 2 ? .right : .left)
        BoxLog.write("dock handle tapped side=\(side == .right ? "right" : "left")")
        rebuildItems()
        phase = .settling
        progressTarget = 1
        progressVelocity = 2.2
        impactHaptic.impactOccurred(intensity: 0.5)
        startDisplayLinkIfNeeded()
    }

    @objc private func dimTapped() { closeDock(cancelled: false) }

    @objc private func itemTapped(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view as? ItemView else { return }
        activate(view)
    }

    // MARK: - Actions

    private func nearestDistance() -> CGFloat {
        guard let fingerY, let nearestIndex,
              allTargets.indices.contains(nearestIndex) else { return .greatestFiniteMagnitude }
        return abs(fingerY - allTargets[nearestIndex].centerY0)
    }

    private func updateNearest() {
        guard let fingerY else { return }
        var best: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, view) in allTargets.enumerated() {
            let distance = abs(fingerY - view.centerY0)
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        if best != nearestIndex {
            nearestIndex = best
            // One tick per guest crossed, like the Mac Dock scrub.
            selectionHaptic.selectionChanged()
            selectionHaptic.prepare()
        }
    }

    private func activate(_ view: ItemView) {
        BoxLog.write("dock activate home=\(view.isHome) name=\(view.name)")
        impactHaptic.impactOccurred(intensity: 0.8)
        // Dock springs away while the switch crossfade runs; the
        // action fires immediately so switching never waits on UI.
        phase = .settling
        progressTarget = 0
        progressVelocity = -3
        fingerY = nil
        nearestIndex = nil
        startDisplayLinkIfNeeded()
        if view.isHome {
            onReturnHome?()
        } else if let containerID = view.containerID {
            onSelectGuest?(containerID)
        }
    }

    private func closeDock(cancelled: Bool) {
        if cancelled { lightHaptic.impactOccurred(intensity: 0.5) }
        phase = .settling
        progressTarget = 0
        progressVelocity = min(progressVelocity, -1.5)
        fingerY = nil
        nearestIndex = nil
        startDisplayLinkIfNeeded()
    }

    /// Manager calls this when the guest is hidden/switched away so a
    /// reopened guest never shows a stale half-open dock.
    func resetCollapsed() {
        setGuestInteractionEnabled(true)
        phase = .collapsed
        progress = 0
        progressTarget = 0
        progressVelocity = 0
        fingerY = nil
        nearestIndex = nil
        for view in allTargets { view.scale = 1; view.targetScale = 1 }
        layoutDock()
    }
}

// 1.1.6 packaging retry: build-package runner not acquired
