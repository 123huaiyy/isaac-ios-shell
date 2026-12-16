import SwiftUI

// Persistent, draggable, resizable virtual gamepad layout for Isaac-iOS.
// Adapted for Isaac's classic twin-stick / 4-way tear-shooting ergonomics:
//   Left  : Move joystick (analog + WASD digital fallback)
//   Right : Tear Shoot joystick (4-way cardinal tears + optional 360 analog tears)
//   Action: Bomb (E), Active Item (Space), Card/Pill (Q), Drop/Swap (LCtrl), Map (Tab), Pause (Esc)
//   Mods  : Dynamic PC Mod Shortcut buttons (MCM [L], EID [F2], Console [~], etc.)

public enum IsaacControlID: String, CaseIterable, Codable, Identifiable {
    case moveStick
    case shootStick
    case bomb
    case activeItem
    case cardPill
    case dropSwap
    case mapButton
    case pauseButton
    case itemDesc
    case quickRestart

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .moveStick:    return "移动摇杆"
        case .shootStick:   return "发射摇杆"
        case .bomb:         return "炸弹"
        case .activeItem:   return "主动"
        case .cardPill:     return "卡牌/药丸"
        case .dropSwap:     return "丢弃/切换"
        case .mapButton:    return "地图"
        case .pauseButton:  return "暂停"
        case .itemDesc:     return "道具图鉴"
        case .quickRestart: return "快速重开"
        }
    }

    public var defaultPosition: CGPoint {
        switch self {
        case .moveStick:    return CGPoint(x: 0.14, y: 0.72)
        case .shootStick:   return CGPoint(x: 0.85, y: 0.72)
        case .bomb:         return CGPoint(x: 0.73, y: 0.56)
        case .activeItem:   return CGPoint(x: 0.73, y: 0.84)
        case .cardPill:     return CGPoint(x: 0.92, y: 0.45)
        case .dropSwap:     return CGPoint(x: 0.27, y: 0.85)
        case .mapButton:    return CGPoint(x: 0.93, y: 0.22)
        case .pauseButton:  return CGPoint(x: 0.07, y: 0.22)
        case .itemDesc:     return CGPoint(x: 0.20, y: 0.22)
        case .quickRestart: return CGPoint(x: 0.80, y: 0.22)
        }
    }

    public var defaultScale: CGFloat {
        switch self {
        case .moveStick, .shootStick:             return 1.0
        case .bomb, .activeItem:                  return 1.0
        case .cardPill, .dropSwap:                return 0.92
        case .mapButton, .pauseButton,
             .itemDesc, .quickRestart:            return 0.85
        }
    }
}

public struct IsaacControlSlotConfig: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var scale: Double
    public var opacity: Double
    public var hidden: Bool
}

public final class IsaacGamepadLayoutStore: ObservableObject {
    public static let shared = IsaacGamepadLayoutStore()

    @Published public var slots: [IsaacControlID: IsaacControlSlotConfig] = [:]
    @Published public var globalOpacity: Double = 0.72
    @Published public var overlayVisible: Bool = true
    @Published public var autoHideWithController: Bool = true
    @Published public var autoHideSettings: Bool = false
    @Published public var fourWayTearSnap: Bool = true

    private let defaultsKey = "isaac.ios.gamepad.layout.v1"

    private init() {
        load()
    }

    public func config(for id: IsaacControlID) -> IsaacControlSlotConfig {
        if let c = slots[id] { return c }
        let p = id.defaultPosition
        return IsaacControlSlotConfig(x: Double(p.x), y: Double(p.y), scale: Double(id.defaultScale), opacity: 1.0, hidden: false)
    }

    public func updatePosition(_ id: IsaacControlID, normalized: CGPoint, persist: Bool = true) {
        var c = config(for: id)
        c.x = min(0.96, max(0.04, Double(normalized.x)))
        c.y = min(0.94, max(0.08, Double(normalized.y)))
        slots[id] = c
        if persist { save() }
    }

    public func updateScale(_ id: IsaacControlID, scale: Double) {
        var c = config(for: id)
        c.scale = min(1.55, max(0.65, scale))
        slots[id] = c
        save()
    }

    public func updateOpacity(_ id: IsaacControlID, opacity: Double) {
        var c = config(for: id)
        c.opacity = min(1.0, max(0.10, opacity))
        slots[id] = c
        save()
    }

    public func updateHidden(_ id: IsaacControlID, hidden: Bool) {
        var c = config(for: id)
        c.hidden = hidden
        slots[id] = c
        save()
    }

    public func resetDefaults() {
        slots = [:]
        globalOpacity = 0.72
        fourWayTearSnap = true
        save()
    }

    public func save() {
        var raw: [String: IsaacControlSlotConfig] = [:]
        for (k, v) in slots { raw[k.rawValue] = v }
        let payload: [String: Any] = [
            "globalOpacity": globalOpacity,
            "overlayVisible": overlayVisible,
            "autoHideWithController": autoHideWithController,
            "autoHideSettings": autoHideSettings,
            "fourWayTearSnap": fourWayTearSnap,
            "slots": (try? JSONEncoder().encode(raw).base64EncodedString()) ?? "",
        ]
        UserDefaults.standard.set(payload, forKey: defaultsKey)
    }

    private func load() {
        guard let payload = UserDefaults.standard.dictionary(forKey: defaultsKey) else { return }
        if let op = payload["globalOpacity"] as? Double { globalOpacity = op }
        if let visible = payload["overlayVisible"] as? Bool { overlayVisible = visible }
        if let ah = payload["autoHideWithController"] as? Bool { autoHideWithController = ah }
        if let autohide = payload["autoHideSettings"] as? Bool { autoHideSettings = autohide }
        if let snap = payload["fourWayTearSnap"] as? Bool { fourWayTearSnap = snap }
        if let b64 = payload["slots"] as? String,
           let data = Data(base64Encoded: b64),
           let decoded = try? JSONDecoder().decode([String: IsaacControlSlotConfig].self, from: data) {
            var mapped: [IsaacControlID: IsaacControlSlotConfig] = [:]
            for (k, v) in decoded {
                if let id = IsaacControlID(rawValue: k) { mapped[id] = v }
            }
            slots = mapped
        }
    }
}
