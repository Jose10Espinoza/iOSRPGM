import SwiftUI
import UIKit

/// Touch-down-guaranteed input (build 101).
///
/// The fix for the build 100 tap bug. Jose: "Tapping won't register
/// unless I slide my finger on it." Build 100's controls used a
/// SwiftUI DragGesture(minimumDistance: 0) whose onChanged was
/// supposed to fire on touch-down. On device it does not — a pure
/// tap (touch-down with zero movement) never calls onChanged, so
/// no key-down is ever sent and only sliding (movement) registers.
/// That is the whole symptom: movement was required because the
/// only thing that could start the gesture was movement.
///
/// Diagnosis (from the code + the device symptom, not from a
/// guess at the gesture). The build 100 press machine itself is
/// sound: updateHeld sends key-down the moment it is called, and
/// the one-frame minimum holds the release. But it is only ever
/// CALLED from DragGesture.onChanged. A DragGesture is a gesture
/// recognizer: it has to "recognize" the touch before onChanged
/// fires, and a stationary touch gives it nothing to recognize
/// with — no movement, no drag. Over a WKWebView (whose own
/// recognizers also compete for the touch) the stationary tap
/// never starts the drag at all. The build 100 harness could not
/// catch this: it mirrors the press machine's logic, not the
/// SwiftUI gesture, so it proved the machine and not the trigger.
///
/// UIKit's touchesBegan fires for EVERY touch that hits the view,
/// movement or not — it is the lowest-level, deterministic touch
/// API, and it cannot miss a stationary tap. So the pad's press
/// handling now goes through a transparent UIView that reports
/// touch-down / move / up / cancel with the touch location, and
/// the SwiftUI visuals only render. The mechanism, so it can be
/// checked without a device:
///  - UIResponder.touchesBegan is called by UIKit the moment a
///    touch lands on the view, before any movement and before
///    any gesture recognizer has to "recognize" anything. A
///    stationary tap therefore always produces a touchesBegan.
///  - The view overrides point(inside:with:) with the control's
///    shape (plus / circle / frame), so touches outside the
///    shape pass through to the web view below instead of
///    starting a press. The D-pad keeps its dead corners; the
///    joystick keeps its circular hit area.
///  - Only the first touch is tracked; a second finger is
///    ignored until the first lifts (a D-pad is a one-thumb
///    control, and a second finger must never hijack it).
///  - touchesCancelled releases the key immediately, so a touch
///    interrupted by the system (incoming call, Control Centre)
///    can never leave a key stuck down.
///  - The touch state (active touch, whether it moved) lives in
///    the Coordinator, which SwiftUI keeps across re-renders, so
///    a re-render mid-press (the held-arm highlight changing)
///    cannot lose the touch. The UIView itself is reused by
///    SwiftUI and only forwards events.
///
/// Logging: every touch-down logs one line, and a touch that
/// ends without ever moving logs a second line — so the device
/// log proves a tap reached the handler even if the game
/// somehow does not move.
struct TouchDownView: UIViewRepresentable {
    /// Which shape accepts the touch. Frame = the whole view
    /// bounds (action buttons, whose current hit area is the
    /// frame). Circle = the joystick's ring. Plus = the D-pad's
    /// cross (corners stay dead, as in build 100).
    enum Shape {
        case frame, circle, plus
    }

    var shape: Shape
    /// Identifies the control in the debug log ("dpad",
    /// "joystick", "ok", "cancel", "menu", ...).
    var label: String
    var onDown: (CGPoint) -> Void
    var onMove: (CGPoint) -> Void
    var onUp: (CGPoint) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> TouchDownUIView {
        let view = TouchDownUIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: TouchDownUIView, context: Context) {
        let c = context.coordinator
        c.shape = shape
        c.label = label
        c.onDown = onDown
        c.onMove = onMove
        c.onUp = onUp
        c.onCancel = onCancel
        uiView.coordinator = c
    }

    final class Coordinator {
        var shape: Shape = .frame
        var label = ""
        var onDown: (CGPoint) -> Void = { _ in }
        var onMove: (CGPoint) -> Void = { _ in }
        var onUp: (CGPoint) -> Void = { _ in }
        var onCancel: () -> Void = {}

        private var activeTouch: UITouch?
        private var didMove = false

        func contains(_ point: CGPoint, in bounds: CGRect) -> Bool {
            switch shape {
            case .frame:
                return bounds.contains(point)
            case .circle:
                let centre = CGPoint(x: bounds.midX, y: bounds.midY)
                let r = min(bounds.width, bounds.height) / 2
                return hypot(point.x - centre.x, point.y - centre.y) <= r
            case .plus:
                return TouchDownView.plusPath(in: bounds).contains(point)
            }
        }

        func touchesBegan(_ touches: Set<UITouch>, in view: UIView) {
            guard activeTouch == nil, let touch = touches.first else { return }
            activeTouch = touch
            didMove = false
            let location = touch.location(in: view)
            DebugLog.log("pad touch down \(label) at (\(Int(location.x)),\(Int(location.y)))")
            onDown(location)
        }

        func touchesMoved(_ touches: Set<UITouch>, in view: UIView) {
            guard let touch = activeTouch, touches.contains(touch) else { return }
            didMove = true
            onMove(touch.location(in: view))
        }

        func touchesEnded(_ touches: Set<UITouch>, in view: UIView) {
            guard let touch = activeTouch, touches.contains(touch) else { return }
            let location = touch.location(in: view)
            if !didMove {
                DebugLog.log("pad touch tap \(label) (zero movement)")
            }
            activeTouch = nil
            onUp(location)
        }

        func touchesCancelled(_ touches: Set<UITouch>, in view: UIView) {
            guard let touch = activeTouch, touches.contains(touch) else { return }
            activeTouch = nil
            onCancel()
        }
    }

    /// The plus/cross outline as a CGPath, in the given rect —
    /// the same 12-point polygon as PlusShape (arm width one
    /// third of the size), so the touch hit area and the drawn
    /// cross can never drift apart. CGPath.contains uses the
    /// nonzero winding rule; the polygon is simple, so it is
    /// exact here.
    static func plusPath(in rect: CGRect) -> CGPath {
        let s = min(rect.width, rect.height)
        let a = s / 6
        let h = s / 2
        let cx = rect.midX, cy = rect.midY
        let pts: [CGPoint] = [
            CGPoint(x: cx - a, y: cy - h), CGPoint(x: cx + a, y: cy - h),
            CGPoint(x: cx + a, y: cy - a), CGPoint(x: cx + h, y: cy - a),
            CGPoint(x: cx + h, y: cy + a), CGPoint(x: cx + a, y: cy + a),
            CGPoint(x: cx + a, y: cy + h), CGPoint(x: cx - a, y: cy + h),
            CGPoint(x: cx - a, y: cy + a), CGPoint(x: cx - h, y: cy + a),
            CGPoint(x: cx - h, y: cy - a), CGPoint(x: cx - a, y: cy - a),
        ]
        let path = CGMutablePath()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }
}

/// The transparent UIView behind TouchDownView. It does no
/// rendering and holds no state of its own — it forwards every
/// touch event to the Coordinator (which owns the active touch)
/// and answers hit-testing from the Coordinator's shape, so a
/// touch outside the shape passes through to the web view below.
final class TouchDownUIView: UIView {
    weak var coordinator: TouchDownView.Coordinator?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard let coordinator else { return super.point(inside: point, with: event) }
        return coordinator.contains(point, in: bounds)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.touchesBegan(touches, in: self)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.touchesMoved(touches, in: self)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.touchesEnded(touches, in: self)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        coordinator?.touchesCancelled(touches, in: self)
    }
}
