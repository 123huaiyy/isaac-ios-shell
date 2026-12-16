import SwiftUI
import UIKit
import GameController

// Native UIKit multi-touch twin-stick + action button + dynamic PC mod shortcut overlay
// wired directly into the native XInput + Win32 keyboard bridge.
//
// Gameplay controls run on a dedicated UIKit UIView (`IsaacMultiTouchPadView`) with
// `isMultipleTouchEnabled = true` and direct `touchesBegan/Moved/Ended/Cancelled`
// ownership per UITouch — eliminating SwiftUI DragGesture multi-touch conflicts and
// giving instant 0 ms touch-down response across all 10 fingers simultaneously.

public final class IsaacTouchInputState {
    public static let shared = IsaacTouchInputState()
    private init() {}

    private var moveVec: CGPoint = .zero
    private var shootVec: CGPoint = .zero
    private var buttons: UInt16 = 0
    private var lt: UInt8 = 0
    private var rt: UInt8 = 0

    // XInput bitmask constants matching host_shims_win.c
    public static let xStart: UInt16     = 0x0010
    public static let xBack: UInt16      = 0x0020
    public static let xLB: UInt16        = 0x0100
    public static let xRB: UInt16        = 0x0200
    public static let xA: UInt16         = 0x1000
    public static let xB: UInt16         = 0x2000
    public static let xX: UInt16         = 0x4000
    public static let xY: UInt16         = 0x8000

    public func setMove(_ v: CGPoint) {
        moveVec = v
        // Also mirror to WASD so menus & keyboard-bound mods respond instantly
        isaac_bridge_set_key(0x57, v.y < -0.18) // W
        isaac_bridge_set_key(0x53, v.y >  0.18) // S
        isaac_bridge_set_key(0x41, v.x < -0.18) // A
        isaac_bridge_set_key(0x44, v.x >  0.18) // D
        pushPad()
    }

    public func setShoot(_ v: CGPoint, fourWaySnap: Bool) {
        var sv = v
        if fourWaySnap {
            let mag = hypot(v.x, v.y)
            if mag > 0.18 {
                if abs(v.x) >= abs(v.y) {
                    sv = CGPoint(x: v.x >= 0 ? 1.0 : -1.0, y: 0)
                } else {
                    sv = CGPoint(x: 0, y: v.y >= 0 ? 1.0 : -1.0)
                }
            } else {
                sv = .zero
            }
        }
        shootVec = sv
        // Mirror to Arrow keys (Isaac's native 4-way tear firing & menu navigation)
        isaac_bridge_set_key(0x26, sv.y < -0.18) // VK_UP
        isaac_bridge_set_key(0x28, sv.y >  0.18) // VK_DOWN
        isaac_bridge_set_key(0x25, sv.x < -0.18) // VK_LEFT
        isaac_bridge_set_key(0x27, sv.x >  0.18) // VK_RIGHT
        pushPad()
    }

    private var activeActions: [IsaacControlID: IsaacKeyBindAction] = [:]

    private func recomputePadActions() {
        var newButtons: UInt16 = buttons & ~(Self.xLB | Self.xRB | Self.xBack | Self.xStart | 0x3000)
        var newLT: UInt8 = 0
        var newRT: UInt8 = 0
        for act in activeActions.values {
            newButtons |= act.xinputButtonMask
            if act.isLeftTrigger { newLT = 255 }
            if act.isRightTrigger { newRT = 255 }
        }
        buttons = newButtons
        lt = newLT
        rt = newRT
    }

    public func setAction(_ id: IsaacControlID, action: IsaacKeyBindAction? = nil, pressed: Bool) {
        if pressed {
            guard let act = action ?? id.defaultAction else { return }
            if let prev = activeActions[id], prev != act {
                isaac_bridge_set_key(prev.vkCode, false)
            }
            activeActions[id] = act
            isaac_bridge_set_key(act.vkCode, true)
        } else {
            let act = activeActions.removeValue(forKey: id) ?? action ?? id.defaultAction
            if let act {
                let stillUsedByOther = activeActions.values.contains(where: { $0.vkCode == act.vkCode })
                if !stillUsedByOther {
                    isaac_bridge_set_key(act.vkCode, false)
                }
            }
        }
        recomputePadActions()
        pushPad()
    }

    public func releaseAll() {
        setMove(.zero)
        setShoot(.zero, fourWaySnap: false)
        for id in Array(activeActions.keys) {
            setAction(id, pressed: false)
        }
        for id in IsaacControlID.allCases where !id.isStick {
            if let act = IsaacGamepadLayoutStore.shared.resolvedAction(for: id) {
                isaac_bridge_set_key(act.vkCode, false)
            }
        }
        activeActions.removeAll()
        recomputePadActions()
        pushPad()
    }

    private func pushPad() {
        let clamp = { (v: CGFloat) -> Int16 in
            let s = max(-1.0, min(1.0, v)) * 32767.0
            return Int16(max(-32767, min(32767, Int(s))))
        }
        // XInput Y axis is positive UP (screen Y is positive DOWN)
        isaac_bridge_set_touch_pad(
            buttons, lt, rt,
            clamp(moveVec.x), clamp(-moveVec.y),
            clamp(shootVec.x), clamp(-shootVec.y)
        )
    }
}

// MARK: - Native UIKit Multi-Touch Gameplay Surface

private struct IsaacControlVisualSpec {
    let id: IsaacControlID
    let isStick: Bool
    let title: String
    let symbol: String
    let accent: UIColor
    let baseRadius: CGFloat
}

private let kIsaacControlSpecs: [IsaacControlVisualSpec] = [
    IsaacControlVisualSpec(id: .moveStick,   isStick: true,  title: "移动", symbol: "",                           accent: .systemCyan,   baseRadius: 58),
    IsaacControlVisualSpec(id: .shootStick,  isStick: true,  title: "泪弹", symbol: "",                           accent: .systemPink,   baseRadius: 58),
    IsaacControlVisualSpec(id: .bomb,        isStick: false, title: "炸弹", symbol: "flame.fill",                 accent: .systemOrange, baseRadius: 27),
    IsaacControlVisualSpec(id: .activeItem,  isStick: false, title: "主动", symbol: "bolt.fill",                  accent: .systemGreen,  baseRadius: 29),
    IsaacControlVisualSpec(id: .cardPill,    isStick: false, title: "卡牌", symbol: "suit.spade.fill",            accent: .systemPurple, baseRadius: 24),
    IsaacControlVisualSpec(id: .dropSwap,    isStick: false, title: "丢弃", symbol: "arrow.triangle.2.circlepath", accent: .systemYellow, baseRadius: 24),
    IsaacControlVisualSpec(id: .mapButton,    isStick: false, title: "地图", symbol: "map.fill",                   accent: .systemBlue,   baseRadius: 21),
    IsaacControlVisualSpec(id: .pauseButton,  isStick: false, title: "暂停", symbol: "pause.fill",                 accent: .systemGray,   baseRadius: 21),
    IsaacControlVisualSpec(id: .itemDesc,     isStick: false, title: "图鉴", symbol: "book.closed.fill",           accent: .systemTeal,   baseRadius: 21),
    IsaacControlVisualSpec(id: .quickRestart, isStick: false, title: "重开", symbol: "arrow.clockwise",            accent: .systemRed,    baseRadius: 21),
    IsaacControlVisualSpec(id: .modConfig,    isStick: false, title: "Mod配置", symbol: "slider.horizontal.3",     accent: .systemIndigo, baseRadius: 21),
    IsaacControlVisualSpec(id: .custom1,      isStick: false, title: "DSS",  symbol: "scroll.fill",                accent: .systemMint,   baseRadius: 23),
    IsaacControlVisualSpec(id: .custom2,      isStick: false, title: "控制台", symbol: "terminal.fill",            accent: .systemTeal,   baseRadius: 23),
    IsaacControlVisualSpec(id: .custom3,      isStick: false, title: "J键",  symbol: "j.circle",                   accent: .systemOrange, baseRadius: 23),
]

final class IsaacMultiTouchPadView: UIView {
    struct SlotSnapshot: Equatable {
        let x: Double
        let y: Double
        let scale: Double
        let opacity: Double
        let hidden: Bool
        let title: String
        let symbol: String
        let action: IsaacKeyBindAction?
    }

    var snapshots: [IsaacControlID: SlotSnapshot] = [:] {
        didSet {
            if snapshots != oldValue { setNeedsDisplay() }
        }
    }
    var globalOpacity: Double = 0.72 {
        didSet {
            if globalOpacity != oldValue { setNeedsDisplay() }
        }
    }
    var fourWayTearSnap: Bool = true

    private var touchOwners: [UITouch: IsaacControlID] = [:]
    private var pressedControls: Set<IsaacControlID> = []
    private var stickKnobs: [IsaacControlID: CGPoint] = [:]
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        haptic.prepare()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func geometry(for spec: IsaacControlVisualSpec) -> (center: CGPoint, radius: CGFloat, alpha: CGFloat) {
        let cfg = snapshots[spec.id]
        let nx = cfg?.x ?? Double(spec.id.defaultPosition.x)
        let ny = cfg?.y ?? Double(spec.id.defaultPosition.y)
        let sc = CGFloat(cfg?.scale ?? Double(spec.id.defaultScale))
        let op = CGFloat((cfg?.opacity ?? 1.0) * globalOpacity)
        let center = CGPoint(x: bounds.width * CGFloat(nx), y: bounds.height * CGFloat(ny))
        return (center, spec.baseRadius * sc, max(0.05, min(1.0, op)))
    }

    private func hitControl(at point: CGPoint, excluding owned: Set<IsaacControlID>) -> IsaacControlVisualSpec? {
        var best: IsaacControlVisualSpec? = nil
        var bestDist = CGFloat.greatestFiniteMagnitude
        for spec in kIsaacControlSpecs {
            if owned.contains(spec.id) { continue }
            if snapshots[spec.id]?.hidden == true { continue }
            let g = geometry(for: spec)
            let forgiveness: CGFloat = spec.isStick ? 22.0 : 14.0
            let hitR = g.radius + forgiveness
            let d = hypot(point.x - g.center.x, point.y - g.center.y)
            if d <= hitR && d < bestDist {
                bestDist = d
                best = spec
            }
        }
        return best
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Only capture touches that land on a gameplay control; pass top capsule bar & empty space through
        return hitControl(at: point, excluding: []) != nil
    }

    private func updateStick(_ spec: IsaacControlVisualSpec, touchPoint: CGPoint) {
        let g = geometry(for: spec)
        let dx = touchPoint.x - g.center.x
        let dy = touchPoint.y - g.center.y
        let dist = hypot(dx, dy)
        let maxR = max(1.0, g.radius * 0.85)
        let clamped = min(dist, maxR)
        let angle = atan2(dy, dx)
        let ox = cos(angle) * clamped
        let oy = sin(angle) * clamped
        stickKnobs[spec.id] = CGPoint(x: ox, y: oy)
        let norm = CGPoint(x: ox / maxR, y: oy / maxR)
        if spec.id == .moveStick {
            IsaacTouchInputState.shared.setMove(norm)
        } else {
            IsaacTouchInputState.shared.setShoot(norm, fourWaySnap: fourWayTearSnap)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        var changed = false
        for touch in touches {
            let pt = touch.location(in: self)
            let owned = Set(touchOwners.values)
            guard let spec = hitControl(at: pt, excluding: owned) else { continue }
            touchOwners[touch] = spec.id
            pressedControls.insert(spec.id)
            changed = true
            if spec.isStick {
                updateStick(spec, touchPoint: pt)
            } else {
                haptic.impactOccurred(intensity: 0.55)
                haptic.prepare()
                let act = snapshots[spec.id]?.action ?? spec.id.defaultAction
                IsaacTouchInputState.shared.setAction(spec.id, action: act, pressed: true)
            }
        }
        if changed { setNeedsDisplay() }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var changed = false
        for touch in touches {
            guard let id = touchOwners[touch] else { continue }
            if id == .moveStick || id == .shootStick {
                if let spec = kIsaacControlSpecs.first(where: { $0.id == id }) {
                    updateStick(spec, touchPoint: touch.location(in: self))
                    changed = true
                }
            }
        }
        if changed { setNeedsDisplay() }
    }

    private func finishTouches(_ touches: Set<UITouch>) {
        var changed = false
        for touch in touches {
            guard let id = touchOwners.removeValue(forKey: touch) else { continue }
            pressedControls.remove(id)
            changed = true
            if id == .moveStick {
                stickKnobs[id] = .zero
                IsaacTouchInputState.shared.setMove(.zero)
            } else if id == .shootStick {
                stickKnobs[id] = .zero
                IsaacTouchInputState.shared.setShoot(.zero, fourWaySnap: fourWayTearSnap)
            } else {
                let act = snapshots[id]?.action ?? id.defaultAction
                IsaacTouchInputState.shared.setAction(id, action: act, pressed: false)
            }
        }
        if changed { setNeedsDisplay() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches)
    }

    func resetAllTouches() {
        guard !touchOwners.isEmpty || !pressedControls.isEmpty else { return }
        touchOwners.removeAll()
        pressedControls.removeAll()
        stickKnobs.removeAll()
        IsaacTouchInputState.shared.releaseAll()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 1, bounds.height > 1 else { return }

        for spec in kIsaacControlSpecs {
            if snapshots[spec.id]?.hidden == true { continue }
            let g = geometry(for: spec)
            let active = pressedControls.contains(spec.id)
            ctx.saveGState()
            ctx.setAlpha(g.alpha)

            if spec.isStick {
                drawStick(ctx: ctx, spec: spec, center: g.center, radius: g.radius, active: active)
            } else {
                drawActionButton(ctx: ctx, spec: spec, center: g.center, radius: g.radius, active: active)
            }

            ctx.restoreGState()
        }
    }

    private func drawStick(ctx: CGContext, spec: IsaacControlVisualSpec, center: CGPoint, radius: CGFloat, active: Bool) {
        let outerRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.32).cgColor)
        ctx.fillEllipse(in: outerRect)

        ctx.setStrokeColor((active ? spec.accent : UIColor.white.withAlphaComponent(0.45)).cgColor)
        ctx.setLineWidth(active ? 2.5 : 1.5)
        ctx.strokeEllipse(in: outerRect.insetBy(dx: 1, dy: 1))

        // Crosshair ticks
        ctx.setFillColor(UIColor.white.withAlphaComponent(0.25).cgColor)
        let tickDist = radius * 0.65
        ctx.fill(CGRect(x: center.x - 1, y: center.y - tickDist - 5, width: 2, height: 10))
        ctx.fill(CGRect(x: center.x - 1, y: center.y + tickDist - 5, width: 2, height: 10))
        ctx.fill(CGRect(x: center.x - tickDist - 5, y: center.y - 1, width: 10, height: 2))
        ctx.fill(CGRect(x: center.x + tickDist - 5, y: center.y - 1, width: 10, height: 2))

        // Knob
        let knobOff = stickKnobs[spec.id] ?? .zero
        let knobR = radius * 0.38
        let kc = CGPoint(x: center.x + knobOff.x, y: center.y + knobOff.y)
        let knobRect = CGRect(x: kc.x - knobR, y: kc.y - knobR, width: knobR * 2, height: knobR * 2)
        ctx.setFillColor((active ? spec.accent.withAlphaComponent(0.85) : UIColor.white.withAlphaComponent(0.42)).cgColor)
        ctx.fillEllipse(in: knobRect)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: UIColor.white,
        ]
        let ns = spec.title as NSString
        let tsz = ns.size(withAttributes: attrs)
        ns.draw(at: CGPoint(x: kc.x - tsz.width * 0.5, y: kc.y - tsz.height * 0.5), withAttributes: attrs)
    }

    private func drawActionButton(ctx: CGContext, spec: IsaacControlVisualSpec, center: CGPoint, radius: CGFloat, active: Bool) {
        let r = active ? radius * 0.92 : radius
        let circleRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)

        ctx.setFillColor((active ? spec.accent.withAlphaComponent(0.85) : UIColor.black.withAlphaComponent(0.42)).cgColor)
        ctx.fillEllipse(in: circleRect)

        ctx.setStrokeColor((active ? UIColor.white : spec.accent.withAlphaComponent(0.78)).cgColor)
        ctx.setLineWidth(active ? 2.5 : 1.5)
        ctx.strokeEllipse(in: circleRect.insetBy(dx: 1, dy: 1))

        let snap = snapshots[spec.id]
        let labelText = snap?.title ?? spec.title
        let symbolName = snap?.symbol ?? spec.symbol

        let diam = r * 2
        let symCfg = UIImage.SymbolConfiguration(pointSize: diam * 0.28, weight: .bold)
        let symImg = UIImage(systemName: symbolName, withConfiguration: symCfg)?.withTintColor(.white, renderingMode: .alwaysOriginal)

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: max(9, diam * 0.17), weight: .semibold),
            .foregroundColor: UIColor.white,
        ]
        let ns = labelText as NSString
        let tsz = ns.size(withAttributes: titleAttrs)

        if let img = symImg {
            let isz = img.size
            let totalH = isz.height + 1 + tsz.height
            let topY = center.y - totalH * 0.5
            img.draw(in: CGRect(x: center.x - isz.width * 0.5, y: topY, width: isz.width, height: isz.height))
            ns.draw(at: CGPoint(x: center.x - tsz.width * 0.5, y: topY + isz.height + 1), withAttributes: titleAttrs)
        } else {
            ns.draw(at: CGPoint(x: center.x - tsz.width * 0.5, y: center.y - tsz.height * 0.5), withAttributes: titleAttrs)
        }
    }
}

private struct IsaacMultiTouchPadRepresentable: UIViewRepresentable {
    let snapshots: [IsaacControlID: IsaacMultiTouchPadView.SlotSnapshot]
    let globalOpacity: Double
    let fourWayTearSnap: Bool

    func makeUIView(context: Context) -> IsaacMultiTouchPadView {
        let v = IsaacMultiTouchPadView(frame: .zero)
        v.snapshots = snapshots
        v.globalOpacity = globalOpacity
        v.fourWayTearSnap = fourWayTearSnap
        return v
    }

    func updateUIView(_ uiView: IsaacMultiTouchPadView, context: Context) {
        uiView.snapshots = snapshots
        uiView.globalOpacity = globalOpacity
        uiView.fourWayTearSnap = fourWayTearSnap
    }

    static func dismantleUIView(_ uiView: IsaacMultiTouchPadView, coordinator: ()) {
        uiView.resetAllTouches()
    }
}

private final class IsaacSettingsTapView: UIView, UIGestureRecognizerDelegate {
    var onTap: (() -> Void)?
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    private weak var observedWindow: UIWindow?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.requiresExclusiveTouchType = false
        tap.delegate = self
        window?.addGestureRecognizer(tap)
        observedWindow = window
    }

    func detach() {
        observedWindow?.removeGestureRecognizer(tap)
        observedWindow = nil
    }

    @objc private func tapped() { onTap?() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}

private struct IsaacSettingsTapObserver: UIViewRepresentable {
    let onTap: () -> Void

    func makeUIView(context: Context) -> IsaacSettingsTapView {
        let view = IsaacSettingsTapView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.onTap = onTap
        return view
    }

    func updateUIView(_ uiView: IsaacSettingsTapView, context: Context) { uiView.onTap = onTap }

    static func dismantleUIView(_ uiView: IsaacSettingsTapView, coordinator: ()) { uiView.detach() }
}

private final class IsaacScreenTapView: UIView {
    var tapEnabled: Bool = true
    private var activeTouch: UITouch?
    private var startPoint: CGPoint = .zero
    private var lastStepPoint: CGPoint = .zero
    private var startTime: TimeInterval = 0
    private var movedTooFarForTap: Bool = false

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        return tapEnabled
    }

    private func normalized(_ pt: CGPoint) -> (Double, Double) {
        let w = max(1.0, bounds.width)
        let h = max(1.0, bounds.height)
        return (Double(min(max(0.0, pt.x / w), 1.0)),
                Double(min(max(0.0, pt.y / h), 1.0)))
    }

    private func showTapRipple(at pt: CGPoint, color: UIColor) {
        let r: CGFloat = 14
        let v = UIView(frame: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
        v.isUserInteractionEnabled = false
        v.layer.cornerRadius = r
        v.layer.borderWidth = 2.0
        v.layer.borderColor = color.withAlphaComponent(0.88).cgColor
        v.backgroundColor = color.withAlphaComponent(0.20)
        v.transform = CGAffineTransform(scaleX: 0.45, y: 0.45)
        addSubview(v)
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut]) {
            v.transform = CGAffineTransform(scaleX: 1.5, y: 1.5)
            v.alpha = 0
        } completion: { _ in
            v.removeFromSuperview()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard tapEnabled else { return }
        if (event?.allTouches?.count ?? 0) == 2 && isaac_bridge_get_menu_state() != 0 {
            isaac_bridge_screen_tap(0.5, 0.5, 5)
        }
        guard activeTouch == nil, let t = touches.first else { return }
        activeTouch = t
        let pt = t.location(in: self)
        startPoint = pt
        lastStepPoint = pt
        startTime = t.timestamp
        movedTooFarForTap = false
        let (nx, ny) = normalized(pt)
        isaac_bridge_mouse_move_norm(nx, ny)
        isaac_bridge_mouse_button(0, true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        let pt = t.location(in: self)
        let (nx, ny) = normalized(pt)
        isaac_bridge_mouse_move_norm(nx, ny)

        if hypot(pt.x - startPoint.x, pt.y - startPoint.y) > 15.0 {
            movedTooFarForTap = true
        }
        if isaac_bridge_get_menu_state() != 0 {
            let dy = pt.y - lastStepPoint.y
            let dx = pt.x - lastStepPoint.x
            if abs(dy) >= 26.0 && abs(dy) >= abs(dx) {
                isaac_bridge_screen_tap(nx, ny, dy < 0 ? 1 : 2)
                lastStepPoint = pt
            } else if abs(dx) >= 32.0 && abs(dx) > abs(dy) {
                isaac_bridge_screen_tap(nx, ny, dx < 0 ? 3 : 4)
                lastStepPoint = pt
            }
        }
    }

    private func endActive(_ touches: Set<UITouch>, cancelled: Bool) {
        guard let t = activeTouch, touches.contains(t) else { return }
        let pt = t.location(in: self)
        let (nx, ny) = normalized(pt)
        activeTouch = nil
        isaac_bridge_mouse_move_norm(nx, ny)
        isaac_bridge_mouse_button(0, false)
        if !cancelled && !movedTooFarForTap && (t.timestamp - startTime) < 0.50 {
            let inMenu = isaac_bridge_get_menu_state() != 0
            showTapRipple(at: pt, color: inMenu ? .systemYellow : UIColor.white.withAlphaComponent(0.65))
            isaac_bridge_screen_tap(nx, ny, 0)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        endActive(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        endActive(touches, cancelled: true)
    }
}

private struct IsaacScreenTapRepresentable: UIViewRepresentable {
    let tapEnabled: Bool

    func makeUIView(context: Context) -> IsaacScreenTapView {
        let v = IsaacScreenTapView(frame: .zero)
        v.backgroundColor = .clear
        v.isMultipleTouchEnabled = true
        v.tapEnabled = tapEnabled
        return v
    }

    func updateUIView(_ uiView: IsaacScreenTapView, context: Context) {
        uiView.tapEnabled = tapEnabled
    }
}

// MARK: - SwiftUI Edit-Mode Previews (used only while repositioning/resizing controls)

struct IsaacJoystickPreview: View {
    let label: String
    let accent: Color
    let radius: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.32))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.55), lineWidth: 1.5))
                .frame(width: radius * 2, height: radius * 2)
            Circle()
                .fill(accent.opacity(0.55))
                .frame(width: radius * 0.76, height: radius * 0.76)
                .overlay(
                    Text(label)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                )
        }
    }
}

struct IsaacActionButtonPreview: View {
    let title: String
    let symbol: String
    let accent: Color
    let diameter: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.42))
                .overlay(Circle().strokeBorder(accent.opacity(0.85), lineWidth: 1.5))
                .frame(width: diameter, height: diameter)
            VStack(spacing: 1) {
                Image(systemName: symbol)
                    .font(.system(size: diameter * 0.30, weight: .bold))
                Text(title)
                    .font(.system(size: max(9, diameter * 0.17), weight: .semibold))
            }
            .foregroundColor(.white)
        }
    }
}

private struct IsaacFPSView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var fps: Int?

    var body: some View {
        Text(fps.map { "\($0) FPS" } ?? "– FPS")
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.65), in: Capsule())
            .accessibilityLabel("实时帧率")
            .accessibilityValue(fps.map { "\($0) FPS" } ?? "正在采样")
            .allowsHitTesting(false)
            .task(id: scenePhase) { await sampleFPS() }
    }

    @MainActor
    private func sampleFPS() async {
        fps = nil
        guard scenePhase == .active else { return }

        let clock = ContinuousClock()
        var lastTime = clock.now
        var lastCount = isaac_bridge_presented_frame_count()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let time = clock.now
            let count = isaac_bridge_presented_frame_count()
            let elapsed = (time - lastTime).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            if seconds > 0, count >= lastCount {
                let rate = Int((Double(count - lastCount) / seconds).rounded())
                if rate != fps { fps = rate }
            }
            lastTime = time
            lastCount = count
        }
    }
}

public struct IsaacTouchOverlayView: View {
    @ObservedObject var layout = IsaacGamepadLayoutStore.shared
    let modShortcuts: [IsaacModShortcut]
    @Binding var editMode: Bool
    let onOpenMods: () -> Void
    let onOpenWorkshop: () -> Void
    let onOpenCoop: () -> Void
    @Binding var targetFPS: Int
    @AppStorage("isaac.ios.showFPS") private var showFPS = false

    @State private var hasPhysicalPad = false
    @State private var selectedSlot: IsaacControlID? = nil
    @State private var dragOrigin: CGPoint?
    @State private var settingsOpen = false
    @State private var gearRevealed = false
    @State private var hideGearTask: Task<Void, Never>?

    private var layoutSnapshots: [IsaacControlID: IsaacMultiTouchPadView.SlotSnapshot] {
        var map: [IsaacControlID: IsaacMultiTouchPadView.SlotSnapshot] = [:]
        for id in IsaacControlID.allCases {
            let c = layout.config(for: id)
            let act = layout.resolvedAction(for: id)
            map[id] = IsaacMultiTouchPadView.SlotSnapshot(
                x: c.x,
                y: c.y,
                scale: c.scale,
                opacity: c.opacity,
                hidden: c.hidden,
                title: act?.shortTitle ?? id.displayName,
                symbol: act?.symbolName ?? "circle.fill",
                action: act
            )
        }
        return map
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                if !editMode {
                    IsaacScreenTapRepresentable(tapEnabled: layout.screenTapSelectEnabled)
                        .frame(width: geo.size.width, height: geo.size.height)
                }

                if shouldShowTouchControls {
                    if editMode {
                        ForEach(IsaacControlID.allCases) { id in
                            editControlView(for: id, in: geo.size)
                        }
                    } else {
                        IsaacMultiTouchPadRepresentable(
                            snapshots: layoutSnapshots,
                            globalOpacity: layout.globalOpacity,
                            fourWayTearSnap: layout.fourWayTearSnap
                        )
                        .frame(width: geo.size.width, height: geo.size.height)
                    }
                }

                VStack {
                    if settingsOpen || editMode {
                        settingsToolbar
                    } else {
                        HStack(spacing: 8) {
                            Spacer()
                            if hasPhysicalPad {
                                let keysShown = layout.overlayVisible && !layout.autoHideWithController
                                Button {
                                    if keysShown {
                                        layout.autoHideWithController = true
                                    } else {
                                        layout.overlayVisible = true
                                        layout.autoHideWithController = false
                                    }
                                    layout.save()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: keysShown ? "hand.tap.fill" : "hand.tap")
                                            .font(.system(size: 11, weight: .semibold))
                                        Text(keysShown ? "虚拟键:开" : "虚拟键:关")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    .foregroundColor(keysShown ? .black : .white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(keysShown ? Color.yellow.opacity(0.90) : Color.black.opacity(0.52))
                                    .clipShape(Capsule())
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
                                }
                            }
                            if !layout.autoHideSettings || gearRevealed {
                                capsuleButton(icon: "gearshape.fill", label: "设置") {
                                    hideGear()
                                    settingsOpen = true
                                }
                            }
                        }
                        .padding(8)
                    }

                    if editMode {
                        editToolbar
                    }
                    Spacer()
                }
            }
            .coordinateSpace(name: "IsaacTouchLayout")
        }
        .background {
            if layout.autoHideSettings && !editMode && !settingsOpen {
                IsaacSettingsTapObserver(onTap: revealGear)
            }
        }
        .overlay(alignment: .topLeading) {
            if showFPS && !settingsOpen && !editMode {
                IsaacFPSView().padding(8)
            }
        }
        .onAppear {
            updatePhysicalController()
            layout.syncNativeHUDSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in updatePhysicalController() }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in updatePhysicalController() }
        .onChange(of: editMode) { editing in
            hideGear()
            if !editing { dragOrigin = nil; layout.save() }
        }
        .onDisappear { hideGear(); layout.save() }
    }

    private var settingsToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if !editMode {
                    capsuleButton(icon: "xmark", label: "关闭设置") {
                        settingsOpen = false
                    }
                    Toggle("设置键自动隐藏", isOn: $layout.autoHideSettings)
                        .toggleStyle(.button)
                        .font(.caption)
                        .onChange(of: layout.autoHideSettings) { _ in
                            hideGear()
                            layout.save()
                        }
                    Toggle("显示实时帧率", isOn: $showFPS)
                        .toggleStyle(.button)
                        .font(.caption)
                }
                capsuleButton(icon: shouldShowTouchControls ? "gamecontroller.fill" : "gamecontroller",
                              label: shouldShowTouchControls ? "隐藏键位" : "显示键位") {
                    if !shouldShowTouchControls {
                        layout.overlayVisible = true
                        if hasPhysicalPad { layout.autoHideWithController = false }
                    } else {
                        layout.overlayVisible = false
                    }
                    layout.save()
                }
                Toggle("连手柄隐键", isOn: $layout.autoHideWithController)
                    .toggleStyle(.button)
                    .font(.caption)
                    .onChange(of: layout.autoHideWithController) { _ in layout.save() }
                Toggle("屏幕直点", isOn: $layout.screenTapSelectEnabled)
                    .toggleStyle(.button)
                    .font(.caption)
                    .onChange(of: layout.screenTapSelectEnabled) { _ in layout.save() }
                Toggle("防灵动岛", isOn: $layout.hudSafeInsetEnabled)
                    .toggleStyle(.button)
                    .font(.caption)
                    .onChange(of: layout.hudSafeInsetEnabled) { _ in layout.save() }
                capsuleButton(icon: "slider.horizontal.3", label: "Mod配置(L)") {
                    isaac_bridge_tap_key(0x4C, 90)
                }
                capsuleButton(icon: "scroll.fill", label: "DSS(C)") {
                    isaac_bridge_tap_key(0x43, 90)
                }
                capsuleButton(icon: "wrench.and.screwdriver.fill", label: "Mod适配") {
                    onOpenMods()
                }
                capsuleButton(icon: "square.and.arrow.down.fill", label: "工坊/N网") {
                    onOpenWorkshop()
                }
                capsuleButton(icon: "person.2.wave.2.fill", label: "联机") {
                    onOpenCoop()
                }
                capsuleButton(icon: "keyboard", label: editMode ? "完成布局" : "调键位") {
                    editMode.toggle()
                    if !editMode { selectedSlot = nil }
                }
                if UIScreen.main.maximumFramesPerSecond >= 120 {
                    capsuleButton(icon: "speedometer", label: "\(targetFPS) FPS") {
                        targetFPS = (targetFPS == 60) ? 120 : 60
                        isaac_bridge_set_target_fps(Int32(targetFPS))
                    }
                }

                // Dynamic PC Mod Shortcut Pills (auto-detected by IsaacAutoCompat!)
                ForEach(modShortcuts.prefix(3)) { sc in
                    Button {
                        isaac_bridge_tap_key(sc.keyCode, 90)
                    } label: {
                        Text(sc.label)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.yellow)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Capsule())
                            .overlay(Capsule().strokeBorder(Color.yellow.opacity(0.6), lineWidth: 1))
                    }
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, 12)
        }
    }

    private func revealGear() {
        guard !editMode && !settingsOpen && layout.autoHideSettings else { return }
        hideGearTask?.cancel()
        gearRevealed = true
        hideGearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            gearRevealed = false
        }
    }

    private func hideGear() {
        hideGearTask?.cancel()
        hideGearTask = nil
        gearRevealed = false
    }

    private func updatePhysicalController() { hasPhysicalPad = isaac_bridge_has_physical_controller() }

    private var shouldShowTouchControls: Bool {
        if editMode { return true }
        if !layout.overlayVisible { return false }
        if layout.autoHideWithController && hasPhysicalPad { return false }
        return true
    }

    private func capsuleButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(label).font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.52))
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
        }
    }

    private var editToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                Text(selectedSlot?.displayName ?? "点击或拖动任意按钮")
                    .font(.caption.bold())
                    .foregroundColor(.yellow)
                if let sel = selectedSlot {
                    if !sel.isStick {
                        let currentAct = layout.resolvedAction(for: sel)
                        Menu {
                            ForEach(IsaacKeyBindAction.allCases) { act in
                                Button {
                                    layout.updateBoundAction(sel, action: act)
                                } label: {
                                    if currentAct == act {
                                        Label(act.menuDisplayName, systemImage: "checkmark")
                                    } else {
                                        Text(act.menuDisplayName)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "keyboard")
                                Text("改键:\(currentAct?.shortTitle ?? "默认")")
                            }
                            .font(.caption.bold())
                            .foregroundColor(.cyan)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.14))
                            .clipShape(Capsule())
                        }
                    }
                    Text("大小")
                        .font(.caption)
                        .foregroundColor(.white)
                    Slider(value: Binding(
                        get: { layout.config(for: sel).scale },
                        set: { layout.updateScale(sel, scale: $0) }
                    ), in: 0.65...1.50)
                    .frame(width: 96)
                    Text("透明度").font(.caption)
                    Slider(value: Binding(
                        get: { layout.config(for: sel).opacity },
                        set: { layout.updateOpacity(sel, opacity: $0) }
                    ), in: 0.10...1.0)
                    .frame(width: 80)
                    Toggle("显示", isOn: Binding(
                        get: { !layout.config(for: sel).hidden },
                        set: { layout.updateHidden(sel, hidden: !$0) }
                    ))
                    .toggleStyle(.button)
                    .font(.caption)
                }
                Button("+自定义键") {
                    if let cid = layout.revealNextCustomSlot() {
                        selectedSlot = cid
                    } else if let firstCustom = [IsaacControlID.custom1, .custom2, .custom3].first {
                        selectedSlot = firstCustom
                    }
                }
                .font(.caption.bold())
                .foregroundColor(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.12))
                .clipShape(Capsule())

                Text("整体透明")
                    .font(.caption)
                    .foregroundColor(.white)
                Slider(value: $layout.globalOpacity, in: 0.25...1.0)
                    .frame(width: 80)
                    .onChange(of: layout.globalOpacity) { _ in layout.save() }

                Text("HUD内缩")
                    .font(.caption)
                    .foregroundColor(.white)
                Slider(value: $layout.hudSafeExtraPx, in: 0...36)
                    .frame(width: 86)
                    .onChange(of: layout.hudSafeExtraPx) { _ in layout.save() }

                Toggle("4向吸附", isOn: $layout.fourWayTearSnap)
                    .toggleStyle(.button)
                    .font(.caption)
                    .onChange(of: layout.fourWayTearSnap) { _ in layout.save() }
                Button("重置默认") { layout.resetDefaults() }
                    .font(.caption.bold())
                    .foregroundColor(.orange)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .background(Color.black.opacity(0.78))
        .cornerRadius(12)
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func editControlView(for id: IsaacControlID, in size: CGSize) -> some View {
        let cfg = layout.config(for: id)
        let pos = CGPoint(x: size.width * cfg.x, y: size.height * cfg.y)
        let sc = CGFloat(cfg.scale)
        let act = layout.resolvedAction(for: id)

        Group {
            if let spec = kIsaacControlSpecs.first(where: { $0.id == id }) {
                if spec.isStick {
                    IsaacJoystickPreview(label: spec.title, accent: Color(uiColor: spec.accent), radius: spec.baseRadius * sc)
                } else {
                    IsaacActionButtonPreview(title: act?.shortTitle ?? spec.title,
                                             symbol: act?.symbolName ?? spec.symbol,
                                             accent: Color(uiColor: spec.accent),
                                             diameter: spec.baseRadius * sc * 2)
                }
            }
        }
        .opacity(cfg.hidden ? 0.22 : (cfg.opacity * layout.globalOpacity))
        .overlay(
            selectedSlot == id
                ? RoundedRectangle(cornerRadius: 12).stroke(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: [4]))
                : (cfg.hidden ? RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.65), style: StrokeStyle(lineWidth: 1.5, dash: [3])) : nil)
        )
        .position(pos)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("IsaacTouchLayout"))
                .onChanged { val in
                    selectedSlot = id
                    if dragOrigin == nil { dragOrigin = pos }
                    let origin = dragOrigin ?? pos
                    layout.updatePosition(id, normalized: CGPoint(
                        x: (origin.x + val.translation.width) / max(1, size.width),
                        y: (origin.y + val.translation.height) / max(1, size.height)
                    ), persist: false)
                }
                .onEnded { _ in
                    dragOrigin = nil
                    layout.save()
                }
        )
    }
}
