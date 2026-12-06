import SwiftUI
import UIKit

// Multi-touch twin-stick + action button + dynamic PC mod shortcut overlay
// wired directly into the native XInput + Win32 keyboard bridge.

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
        isaac_bridge_set_key(0x57, v.y < -0.28) // W
        isaac_bridge_set_key(0x53, v.y >  0.28) // S
        isaac_bridge_set_key(0x41, v.x < -0.28) // A
        isaac_bridge_set_key(0x44, v.x >  0.28) // D
        pushPad()
    }

    public func setShoot(_ v: CGPoint, fourWaySnap: Bool) {
        var sv = v
        if fourWaySnap {
            let mag = hypot(v.x, v.y)
            if mag > 0.25 {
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
        // Mirror to Arrow keys (Isaac's native 4-way tear firing & menu confirm)
        isaac_bridge_set_key(0x26, sv.y < -0.25) // VK_UP
        isaac_bridge_set_key(0x28, sv.y >  0.25) // VK_DOWN
        isaac_bridge_set_key(0x25, sv.x < -0.25) // VK_LEFT
        isaac_bridge_set_key(0x27, sv.x >  0.25) // VK_RIGHT
        pushPad()
    }

    public func setAction(_ id: IsaacControlID, pressed: Bool) {
        switch id {
        case .bomb:
            if pressed { buttons |= Self.xLB } else { buttons &= ~Self.xLB }
            isaac_bridge_set_key(0x45, pressed) // E
        case .activeItem:
            lt = pressed ? 255 : 0
            isaac_bridge_set_key(0x20, pressed) // VK_SPACE (also confirms menus!)
            isaac_bridge_set_key(0x0D, pressed) // VK_RETURN (menu start)
        case .cardPill:
            if pressed { buttons |= Self.xRB } else { buttons &= ~Self.xRB }
            isaac_bridge_set_key(0x51, pressed) // Q
        case .dropSwap:
            rt = pressed ? 255 : 0
            isaac_bridge_set_key(0xA2, pressed) // VK_LCONTROL
        case .mapButton:
            if pressed { buttons |= Self.xBack } else { buttons &= ~Self.xBack }
            isaac_bridge_set_key(0x09, pressed) // VK_TAB
        case .pauseButton:
            if pressed { buttons |= Self.xStart } else { buttons &= ~Self.xStart }
            isaac_bridge_set_key(0x1B, pressed) // VK_ESCAPE
        default:
            break
        }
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

struct IsaacJoystickView: View {
    let label: String
    let accent: Color
    let radius: CGFloat
    let editMode: Bool
    let onVectorChanged: (CGPoint) -> Void

    @State private var knobOffset: CGSize = .zero
    @State private var active: Bool = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.32))
                .overlay(
                    Circle()
                        .strokeBorder(active ? accent : Color.white.opacity(0.45), lineWidth: active ? 2.5 : 1.5)
                )
                .frame(width: radius * 2, height: radius * 2)

            // Crosshair ticks
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white.opacity(0.25))
                    .frame(width: i % 2 == 0 ? 2 : 10, height: i % 2 == 0 ? 10 : 2)
                    .offset(
                        x: i == 1 ? radius * 0.65 : (i == 3 ? -radius * 0.65 : 0),
                        y: i == 0 ? -radius * 0.65 : (i == 2 ? radius * 0.65 : 0)
                    )
            }

            Circle()
                .fill(active ? accent.opacity(0.85) : Color.white.opacity(0.42))
                .frame(width: radius * 0.76, height: radius * 0.76)
                .overlay(
                    Text(label)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                )
                .offset(knobOffset)
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !editMode else { return }
                    let dx = value.location.x - radius
                    let dy = value.location.y - radius
                    let dist = hypot(dx, dy)
                    let maxR = radius * 0.85
                    let clamped = min(dist, maxR)
                    let angle = atan2(dy, dx)
                    let ox = cos(angle) * clamped
                    let oy = sin(angle) * clamped
                    knobOffset = CGSize(width: ox, height: oy)
                    active = true
                    onVectorChanged(CGPoint(x: ox / maxR, y: oy / maxR))
                }
                .onEnded { _ in
                    guard !editMode else { return }
                    knobOffset = .zero
                    active = false
                    onVectorChanged(.zero)
                }
        )
    }
}

struct IsaacActionButtonView: View {
    let title: String
    let symbol: String
    let accent: Color
    let diameter: CGFloat
    let editMode: Bool
    let onPressChanged: (Bool) -> Void

    @State private var isPressed = false

    var body: some View {
        ZStack {
            Circle()
                .fill(isPressed ? accent.opacity(0.85) : Color.black.opacity(0.42))
                .overlay(
                    Circle()
                        .strokeBorder(isPressed ? Color.white : accent.opacity(0.75), lineWidth: isPressed ? 2.5 : 1.5)
                )
                .frame(width: diameter, height: diameter)
            VStack(spacing: 1) {
                Image(systemName: symbol)
                    .font(.system(size: diameter * 0.30, weight: .bold))
                Text(title)
                    .font(.system(size: max(9, diameter * 0.17), weight: .semibold))
            }
            .foregroundColor(.white)
        }
        .scaleEffect(isPressed ? 0.92 : 1.0)
        .animation(.easeOut(duration: 0.08), value: isPressed)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !editMode, !isPressed else { return }
                    isPressed = true
                    onPressChanged(true)
                }
                .onEnded { _ in
                    guard !editMode else { return }
                    isPressed = false
                    onPressChanged(false)
                }
        )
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

    @State private var hasPhysicalPad = false
    @State private var selectedSlot: IsaacControlID? = nil
    private let timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                if shouldShowTouchControls {
                    controlView(for: .moveStick, in: geo.size)
                    controlView(for: .shootStick, in: geo.size)
                    controlView(for: .bomb, in: geo.size)
                    controlView(for: .activeItem, in: geo.size)
                    controlView(for: .cardPill, in: geo.size)
                    controlView(for: .dropSwap, in: geo.size)
                    controlView(for: .mapButton, in: geo.size)
                    controlView(for: .pauseButton, in: geo.size)
                }

                // Top floating capsule bar (Mods / Workshop / Co-op / Layout / FPS / Hide)
                VStack {
                    HStack(spacing: 8) {
                        capsuleButton(icon: layout.overlayVisible ? "gamecontroller.fill" : "gamecontroller", label: layout.overlayVisible ? "隐藏键位" : "显示键位") {
                            layout.overlayVisible.toggle()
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
                        capsuleButton(icon: "slider.horizontal.3", label: editMode ? "完成布局" : "调键位") {
                            editMode.toggle()
                            if !editMode { selectedSlot = nil }
                        }
                        capsuleButton(icon: "speedometer", label: "\(targetFPS)f") {
                            targetFPS = (targetFPS == 60) ? 120 : 60
                            isaac_bridge_set_target_fps(Int32(targetFPS))
                        }

                        // Dynamic PC Mod Shortcut Pills (auto-detected by IsaacAutoCompat!)
                        ForEach(modShortcuts.prefix(3)) { sc in
                            Button {
                                isaac_bridge_tap_key(sc.keyCode, 80)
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

                    if editMode {
                        editToolbar
                    }
                    Spacer()
                }
            }
        }
        .onReceive(timer) { _ in
            hasPhysicalPad = isaac_bridge_has_physical_controller()
        }
    }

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
        HStack(spacing: 12) {
            Text(selectedSlot?.displayName ?? "拖动任意按钮调整位置")
                .font(.caption.bold())
                .foregroundColor(.yellow)
            if let sel = selectedSlot {
                Text("大小")
                    .font(.caption)
                    .foregroundColor(.white)
                Slider(value: Binding(
                    get: { layout.config(for: sel).scale },
                    set: { layout.updateScale(sel, scale: $0) }
                ), in: 0.65...1.50)
                .frame(width: 110)
            }
            Text("透明度")
                .font(.caption)
                .foregroundColor(.white)
            Slider(value: $layout.globalOpacity, in: 0.25...1.0)
                .frame(width: 90)
                .onChange(of: layout.globalOpacity) { _ in layout.save() }
            Toggle("4向泪弹吸附", isOn: $layout.fourWayTearSnap)
                .toggleStyle(.button)
                .font(.caption)
                .onChange(of: layout.fourWayTearSnap) { _ in layout.save() }
            Button("重置默认") { layout.resetDefaults() }
                .font(.caption.bold())
                .foregroundColor(.orange)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.75))
        .cornerRadius(12)
    }

    @ViewBuilder
    private func controlView(for id: IsaacControlID, in size: CGSize) -> some View {
        let cfg = layout.config(for: id)
        let pos = CGPoint(x: size.width * cfg.x, y: size.height * cfg.y)
        let sc = CGFloat(cfg.scale)
        let baseOpacity = editMode ? 0.95 : layout.globalOpacity * cfg.opacity

        Group {
            switch id {
            case .moveStick:
                IsaacJoystickView(label: "移动", accent: .cyan, radius: 58 * sc, editMode: editMode) { v in
                    IsaacTouchInputState.shared.setMove(v)
                }
            case .shootStick:
                IsaacJoystickView(label: "泪弹", accent: .pink, radius: 58 * sc, editMode: editMode) { v in
                    IsaacTouchInputState.shared.setShoot(v, fourWaySnap: layout.fourWayTearSnap)
                }
            case .bomb:
                IsaacActionButtonView(title: "炸弹", symbol: "flame.fill", accent: .orange, diameter: 54 * sc, editMode: editMode) { down in
                    IsaacTouchInputState.shared.setAction(.bomb, pressed: down)
                }
            case .activeItem:
                IsaacActionButtonView(title: "主动", symbol: "bolt.fill", accent: .green, diameter: 58 * sc, editMode: editMode) { down in
                    IsaacTouchInputState.shared.setAction(.activeItem, pressed: down)
                }
            case .cardPill:
                IsaacActionButtonView(title: "卡牌", symbol: "suit.spade.fill", accent: .purple, diameter: 48 * sc, editMode: editMode) { down in
                    IsaacTouchInputState.shared.setAction(.cardPill, pressed: down)
                }
            case .dropSwap:
                IsaacActionButtonView(title: "丢弃", symbol: "arrow.triangle.2.circlepath", accent: .yellow, diameter: 48 * sc, editMode: editMode) { down in
                    IsaacTouchInputState.shared.setAction(.dropSwap, pressed: down)
                }
            case .mapButton:
                IsaacActionButtonView(title: "地图", symbol: "map.fill", accent: .blue, diameter: 42 * sc, editMode: editMode) { down in
                    IsaacTouchInputState.shared.setAction(.mapButton, pressed: down)
                }
            case .pauseButton:
                IsaacActionButtonView(title: "暂停", symbol: "pause.fill", accent: .gray, diameter: 42 * sc, editMode: editMode) { down in
                    IsaacTouchInputState.shared.setAction(.pauseButton, pressed: down)
                }
            }
        }
        .opacity(baseOpacity)
        .overlay(
            editMode && selectedSlot == id
                ? RoundedRectangle(cornerRadius: 12).stroke(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: [4]))
                : nil
        )
        .position(pos)
        .gesture(
            editMode ? DragGesture(minimumDistance: 0)
                .onChanged { val in
                    selectedSlot = id
                    layout.updatePosition(id, normalized: CGPoint(x: val.location.x / max(1, size.width), y: val.location.y / max(1, size.height)))
                } : nil
        )
    }
}
