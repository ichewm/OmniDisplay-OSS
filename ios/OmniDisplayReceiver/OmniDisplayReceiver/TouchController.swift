// TouchController owns the four supported finger gestures. Keep shortcut
// recognizers out of the display controller so there is only one input path.
// Raw contacts release an active drag when another finger lands or tracking ends.

import UIKit

final class TouchController: NSObject, UIGestureRecognizerDelegate {

    private weak var session: Session?
    private weak var view: UIView?

    /// The video's actual display rect (letterbox); updated by DisplayViewController.
    var contentFrame: CGRect = .zero

    // MARK: - Contact observer state (the "sole owner" of cursor + release)

    /// All currently-active finger touches (Pencil excluded; tracked separately).
    private var activeTouches: Set<UITouch> = []
    /// True while left mouse button is down (managed solely by this controller).
    private var drag = Contact()
    private var pencil = Contact()
    private var isLeftDown: Bool { drag.active }
    /// Last average contact position in view coordinates.
    private var averageContact: CGPoint = .zero
    /// Sub-pixel remainder for scroll accumulation (Blender's computeGestureDelta pattern).
    private var scrollRemainder = CGPoint.zero

    // MARK: - Gesture recognizers

    private lazy var dragRecognizer: UIPanGestureRecognizer = {
        let r = UIPanGestureRecognizer(target: self, action: #selector(dragAction(_:)))
        r.minimumNumberOfTouches = 1
        r.maximumNumberOfTouches = 1
        r.cancelsTouchesInView = false
        r.delegate = self
        return r
    }()

    private lazy var scrollRecognizer: UIPanGestureRecognizer = {
        let r = UIPanGestureRecognizer(target: self, action: #selector(scrollAction(_:)))
        r.minimumNumberOfTouches = 2
        r.maximumNumberOfTouches = 2
        r.cancelsTouchesInView = false
        r.delegate = self
        return r
    }()

    private lazy var tapRecognizer: UITapGestureRecognizer = {
        let r = UITapGestureRecognizer(target: self, action: #selector(tapAction(_:)))
        r.numberOfTapsRequired = 1
        r.numberOfTouchesRequired = 1
        r.cancelsTouchesInView = false
        r.delegate = self
        return r
    }()

    private lazy var rightClickRecognizer: UITapGestureRecognizer = {
        let r = UITapGestureRecognizer(target: self, action: #selector(rightClickAction(_:)))
        r.numberOfTapsRequired = 1
        r.numberOfTouchesRequired = 2
        r.cancelsTouchesInView = false
        r.delegate = self
        return r
    }()

    // MARK: - Init

    init(session: Session?, view: UIView) {
        super.init()
        self.session = session
        self.view = view
        installRecognizers(on: view)
    }

    private func installRecognizers(on v: UIView) {
        let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        for recognizer in [dragRecognizer, scrollRecognizer, tapRecognizer, rightClickRecognizer] {
            recognizer.allowedTouchTypes = direct
        }
        v.addGestureRecognizer(dragRecognizer)
        v.addGestureRecognizer(scrollRecognizer)
        v.addGestureRecognizer(tapRecognizer)
        v.addGestureRecognizer(rightClickRecognizer)
    }

    // MARK: - Delegate: ALL recognizers run simultaneously (Apple Sidecar model)

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        return true
    }

    /// Let 1-finger drag and 2-finger scroll transition smoothly (Blender's BlenderPanRecognizer pattern):
    /// the 1-finger recognizer doesn't fail when a 2nd finger arrives; the scroll takes over.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        // Tap must wait for drag to fail (if you dragged, it's not a tap)
        if gestureRecognizer === tapRecognizer && other === dragRecognizer { return true }
        if gestureRecognizer === rightClickRecognizer && other === scrollRecognizer { return true }
        return false
    }

    // MARK: - Raw touch observer (forwarded by DisplayViewController)

    func began(_ touches: Set<UITouch>, all: Set<UITouch>) {
        // Pencil: separate path (B3, unchanged)
        if let t = touches.first(where: { $0.type == .pencil }) {
            handlePencil(t, phase: "p_down")
            return
        }
        let fingers = all.filter { $0.type != .pencil }
        activeTouches = fingers

        // Blender pattern: going from 1→2+ fingers: release left-click BEFORE moving
        // the cursor to the midpoint. This prevents drag-through when the user intends
        // to scroll (the #1 sensitivity complaint in v3).
        if fingers.count > 1 && isLeftDown {
            releaseLeft()
        }

        guard (1...2).contains(fingers.count) else { return }
        averageContact = centerOf(fingers)

        // Single finger down: don't press yet (wait for drag recognizer or tap)
        // The cursor moves immediately for responsiveness.
        if let n = norm(averageContact) {
            session?.sendInput(kind: "move", x: n.0, y: n.1)
        }
    }

    func moved(_ touches: Set<UITouch>, all: Set<UITouch>) {
        if let t = touches.first(where: { $0.type == .pencil }) {
            handlePencil(t, phase: "p_move")
            return
        }
        let fingers = all.filter { $0.phase != .ended && $0.phase != .cancelled && $0.type != .pencil }
        activeTouches = fingers
        guard (1...2).contains(fingers.count) else { return }
        averageContact = centerOf(fingers)

        // If left is down (dragging) and we still have exactly 1 finger, move cursor.
        // With 2+ fingers, the scroll recognizer handles deltas — we don't move cursor
        // (prevents the cursor fighting with scroll, the #2 sensitivity complaint).
        if fingers.count == 1, let n = drag.move(norm(averageContact)) {
            session?.sendInput(kind: "move", x: n.0, y: n.1)
        }
    }

    func ended(_ touches: Set<UITouch>, all: Set<UITouch>) {
        if let t = touches.first(where: { $0.type == .pencil }) {
            if t.phase == .ended || t.phase == .cancelled {
                handlePencil(t, phase: "p_up")
            }
            return
        }
        let remaining = all.filter { $0.phase != .ended && $0.phase != .cancelled && $0.type != .pencil }
        activeTouches = remaining

        if remaining.isEmpty {
            // ALL fingers lifted: this is the ONLY place left-click is released.
            if isLeftDown { releaseLeft() }
            scrollRemainder = .zero
        } else {
            averageContact = centerOf(remaining)
        }
    }

    func cancelled() {
        if let n = pencil.end() {
            session?.sendPencil(kind: "p_up", x: n.0, y: n.1, pressure: 0, tiltX: 0, tiltY: 0)
        }
        if isLeftDown { releaseLeft() }
        activeTouches.removeAll()
        scrollRemainder = .zero
    }

    // MARK: - Actions (gesture recognizers)

    /// 1-finger drag: press + move (release handled by contact observer).
    @objc private func dragAction(_ r: UIPanGestureRecognizer) {
        if r.state == .cancelled || r.state == .failed {
            releaseLeft()
            return
        }
        guard r.numberOfTouches == 1 else { return }
        switch r.state {
        case .began:
            pressLeft()
            if let n = norm(averageContact) {
                session?.sendInput(kind: "move", x: n.0, y: n.1)
            }
        case .changed:
            // Move cursor to the recognizer's position (more reliable than average
            // for single-finger drag; the average equals the single touch anyway).
            let p = r.location(in: view)
            if let n = drag.move(norm(p)) {
                session?.sendInput(kind: "move", x: n.0, y: n.1)
            }
        default:
            break
        }
    }

    /// 2-finger scroll: sub-pixel delta with remainder (Blender's computeGestureDelta).
    @objc private func scrollAction(_ r: UIPanGestureRecognizer) {
        guard r.state == .changed else {
            if r.state == .began { scrollRemainder = .zero }
            return
        }
        guard r.numberOfTouches == 2 else { return }
        let t = r.translation(in: view)
        r.setTranslation(.zero, in: view)   // reset to get delta per event

        // Scale factor: view points → Mac screen pixels (approximate; refined by remainder)
        let scale: CGFloat = 2.0

        let rawX = Double(t.x * scale) + scrollRemainder.x
        let rawY = Double(t.y * scale) + scrollRemainder.y

        let dx = rawX.rounded(.towardZero)
        let dy = rawY.rounded(.towardZero)
        scrollRemainder.x = rawX - dx
        scrollRemainder.y = rawY - dy

        if dx != 0 || dy != 0 {
            session?.sendInput(kind: "scroll", dx: dx, dy: dy)
        }
    }

    /// 1-finger tap: click (down + up at tap location).
    @objc private func tapAction(_ r: UITapGestureRecognizer) {
        guard r.state == .ended else { return }
        let p = r.location(in: view)
        guard let n = norm(p) else { return }
        session?.sendInput(kind: "down", x: n.0, y: n.1)
        session?.sendInput(kind: "up", x: n.0, y: n.1)
    }

    /// 2-finger tap: right-click (rdown + rup).
    @objc private func rightClickAction(_ r: UITapGestureRecognizer) {
        guard r.state == .ended else { return }
        let p = r.location(in: view)
        guard let n = norm(p) else { return }
        session?.sendInput(kind: "rdown", x: n.0, y: n.1)
        session?.sendInput(kind: "rup", x: n.0, y: n.1)
    }

    // MARK: - Left-click management (sole owner: this controller)

    private func pressLeft() {
        if let n = drag.begin(norm(averageContact)) {
            session?.sendInput(kind: "down", x: n.0, y: n.1)
        }
    }

    private func releaseLeft() {
        if let n = drag.end(norm(averageContact)) {
            session?.sendInput(kind: "up", x: n.0, y: n.1)
        }
    }

    // MARK: - Utilities

    private var bounds: CGRect { view?.bounds ?? .zero }

    /// Normalize into the video rect; nil if in the black-bar area.
    private func norm(_ p: CGPoint) -> (Double, Double)? {
        let f = (contentFrame.width > 0 && contentFrame.height > 0) ? contentFrame : bounds
        return Contact.normalize(p, in: f)
    }

    private func pos(_ t: UITouch) -> CGPoint {
        guard let v = view else { return .zero }
        return t.location(in: v)
    }

    private func centerOf(_ touches: Set<UITouch>) -> CGPoint {
        let pts = touches.prefix(5).map { pos($0) }
        guard !pts.isEmpty else { return .zero }
        return CGPoint(x: pts.map { $0.x }.reduce(0, +) / CGFloat(pts.count),
                       y: pts.map { $0.y }.reduce(0, +) / CGFloat(pts.count))
    }

    // MARK: - Apple Pencil (B3, unchanged from v3)

    private func handlePencil(_ t: UITouch, phase: String) {
        let point = norm(pos(t))
        let accepted: Contact.Point?
        switch phase {
        case "p_down": accepted = pencil.begin(point)
        case "p_move": accepted = pencil.move(point)
        case "p_up": accepted = pencil.end(point)
        default: return
        }
        guard let n = accepted else { return }
        let maxForce = Double(t.maximumPossibleForce)
        let pressure = maxForce > 0 ? min(1.0, Double(t.force) / maxForce) : 0.3
        let alt = t.altitudeAngle
        let azi = t.azimuthAngle(in: view)
        let c = cos(alt)
        let tiltX = Double(c * sin(azi))
        let tiltY = Double(-c * cos(azi))
        session?.sendPencil(kind: phase, x: n.0, y: n.1, pressure: pressure,
                             tiltX: tiltX, tiltY: tiltY)
    }
}
