import SwiftUI

// Persistent, draggable, resizable virtual gamepad layout for Isaac-iOS.
// Adapted for Isaac's classic twin-stick / 4-way tear-shooting ergonomics:
//   Left  : Move joystick (analog + WASD digital fallback)
//   Right : Tear Shoot joystick (4-way cardinal tears + optional 360 analog tears)
//   Action: Bomb (E), Active Item (Space), Card/Pill (Q), Drop/Swap (LCtrl), Map (Tab), Pause (Esc)
//   Mods  : Dynamic PC Mod Shortcut buttons (MCM [L], EID [F2], Console [~], etc.)

public enum IsaacKeyBindAction: String, CaseIterable, Codable, Identifiable {
    case bomb
    case activeItem
    case cardPill
    case dropSwap
    case mapButton
    case pauseButton
    case itemDesc
    case quickRestart
    case modConfig
    case dssMenu
    case f1Menu
    case consoleKey
    case enterConfirm
    case backCancel
    case keyJ
    case keyK
    case keyM
    case keyY
    case keyZ
    case keyF3
    case keyF4
    case keyShift

    public var id: String { rawValue }

    public var vkCode: Int32 {
        switch self {
        case .bomb:         return 0x45 // E
        case .activeItem:   return 0x20 // Space
        case .cardPill:     return 0x51 // Q
        case .dropSwap:     return 0xA2 // LCtrl
        case .mapButton:    return 0x09 // Tab
        case .pauseButton:  return 0x1B // Esc
        case .itemDesc:     return 0x71 // F2
        case .quickRestart: return 0x52 // R
        case .modConfig:    return 0x4C // L
        case .dssMenu:      return 0x43 // C
        case .f1Menu:       return 0x70 // F1
        case .consoleKey:   return 0xC0 // ~ / Oem3
        case .enterConfirm: return 0x0D // Enter
        case .backCancel:   return 0x08 // Backspace
        case .keyJ:         return 0x4A // J
        case .keyK:         return 0x4B // K
        case .keyM:         return 0x4D // M
        case .keyY:         return 0x59 // Y
        case .keyZ:         return 0x5A // Z
        case .keyF3:        return 0x72 // F3
        case .keyF4:        return 0x73 // F4
        case .keyShift:     return 0x10 // Shift
        }
    }

    public var shortTitle: String {
        switch self {
        case .bomb:         return "炸弹"
        case .activeItem:   return "主动"
        case .cardPill:     return "卡牌"
        case .dropSwap:     return "丢弃"
        case .mapButton:    return "地图"
        case .pauseButton:  return "暂停"
        case .itemDesc:     return "图鉴"
        case .quickRestart: return "重开"
        case .modConfig:    return "Mod配置"
        case .dssMenu:      return "DSS"
        case .f1Menu:       return "F1"
        case .consoleKey:   return "控制台"
        case .enterConfirm: return "确认"
        case .backCancel:   return "退回"
        case .keyJ:         return "J键"
        case .keyK:         return "K键"
        case .keyM:         return "M键"
        case .keyY:         return "Y键"
        case .keyZ:         return "Z键"
        case .keyF3:        return "F3"
        case .keyF4:        return "F4"
        case .keyShift:     return "Shift"
        }
    }

    public var menuDisplayName: String {
        switch self {
        case .bomb:         return "炸弹 (E)"
        case .activeItem:   return "主动道具 (Space)"
        case .cardPill:     return "卡牌/药丸 (Q)"
        case .dropSwap:     return "丢弃/切换 (Ctrl)"
        case .mapButton:    return "地图切换 (Tab)"
        case .pauseButton:  return "暂停/返回 (Esc)"
        case .itemDesc:     return "道具图鉴 (F2)"
        case .quickRestart: return "快速重开 (R)"
        case .modConfig:    return "Mod配置界面 (L)"
        case .dssMenu:      return "死海古卷菜单 (C)"
        case .f1Menu:       return "Mod副菜单 (F1)"
        case .consoleKey:   return "调试控制台 (~)"
        case .enterConfirm: return "菜单确认 (Enter)"
        case .backCancel:   return "退回上级 (Back)"
        case .keyJ:         return "自定义按键 J"
        case .keyK:         return "自定义按键 K"
        case .keyM:         return "自定义按键 M"
        case .keyY:         return "自定义按键 Y"
        case .keyZ:         return "自定义按键 Z"
        case .keyF3:        return "功能键 F3"
        case .keyF4:        return "功能键 F4"
        case .keyShift:     return "辅助键 Shift"
        }
    }

    public var symbolName: String {
        switch self {
        case .bomb:         return "flame.fill"
        case .activeItem:   return "bolt.fill"
        case .cardPill:     return "suit.spade.fill"
        case .dropSwap:     return "arrow.triangle.2.circlepath"
        case .mapButton:    return "map.fill"
        case .pauseButton:  return "pause.fill"
        case .itemDesc:     return "book.fill"
        case .quickRestart: return "arrow.counterclockwise"
        case .modConfig:    return "slider.horizontal.3"
        case .dssMenu:      return "scroll.fill"
        case .f1Menu:       return "list.bullet.rectangle"
        case .consoleKey:   return "terminal.fill"
        case .enterConfirm: return "checkmark.circle.fill"
        case .backCancel:   return "arrow.uturn.backward"
        case .keyJ:         return "j.circle"
        case .keyK:         return "k.circle"
        case .keyM:         return "m.circle"
        case .keyY:         return "y.circle"
        case .keyZ:         return "z.circle"
        case .keyF3:        return "3.circle"
        case .keyF4:        return "4.circle"
        case .keyShift:     return "shift.fill"
        }
    }

    public var xinputButtonMask: UInt16 {
        switch self {
        case .bomb:         return 0x0100 // LB
        case .cardPill:     return 0x0200 // RB
        case .mapButton:    return 0x0020 // Back
        case .pauseButton:  return 0x0010 // Start
        case .enterConfirm: return 0x1000 // A
        case .backCancel:   return 0x2000 // B
        default:            return 0
        }
    }

    public var isLeftTrigger: Bool  { self == .activeItem }
    public var isRightTrigger: Bool { self == .dropSwap }
}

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
    case modConfig
    case custom1
    case custom2
    case custom3

    public var id: String { rawValue }

    public var isStick: Bool { self == .moveStick || self == .shootStick }

    public var isCustomSlot: Bool { self == .custom1 || self == .custom2 || self == .custom3 }

    public var defaultAction: IsaacKeyBindAction? {
        switch self {
        case .moveStick, .shootStick: return nil
        case .bomb:         return .bomb
        case .activeItem:   return .activeItem
        case .cardPill:     return .cardPill
        case .dropSwap:     return .dropSwap
        case .mapButton:    return .mapButton
        case .pauseButton:  return .pauseButton
        case .itemDesc:     return .itemDesc
        case .quickRestart: return .quickRestart
        case .modConfig:    return .modConfig
        case .custom1:      return .dssMenu
        case .custom2:      return .consoleKey
        case .custom3:      return .keyJ
        }
    }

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
        case .modConfig:    return "Mod配置"
        case .custom1:      return "自定义键1"
        case .custom2:      return "自定义键2"
        case .custom3:      return "自定义键3"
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
        case .itemDesc:     return CGPoint(x: 0.18, y: 0.22)
        case .quickRestart: return CGPoint(x: 0.82, y: 0.22)
        case .modConfig:    return CGPoint(x: 0.71, y: 0.22)
        case .custom1:      return CGPoint(x: 0.50, y: 0.84)
        case .custom2:      return CGPoint(x: 0.61, y: 0.84)
        case .custom3:      return CGPoint(x: 0.39, y: 0.84)
        }
    }

    public var defaultScale: CGFloat {
        switch self {
        case .moveStick, .shootStick:             return 1.0
        case .bomb, .activeItem:                  return 1.0
        case .cardPill, .dropSwap,
             .custom1, .custom2, .custom3:        return 0.92
        case .mapButton, .pauseButton,
             .itemDesc, .quickRestart, .modConfig:return 0.85
        }
    }

    public var defaultHidden: Bool {
        isCustomSlot
    }
}

public struct IsaacControlSlotConfig: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var scale: Double
    public var opacity: Double
    public var hidden: Bool
    public var boundAction: String?

    public init(x: Double, y: Double, scale: Double, opacity: Double, hidden: Bool, boundAction: String? = nil) {
        self.x = x
        self.y = y
        self.scale = scale
        self.opacity = opacity
        self.hidden = hidden
        self.boundAction = boundAction
    }
}

public final class IsaacGamepadLayoutStore: ObservableObject {
    public static let shared = IsaacGamepadLayoutStore()

    @Published public var slots: [IsaacControlID: IsaacControlSlotConfig] = [:]
    @Published public var globalOpacity: Double = 0.72
    @Published public var overlayVisible: Bool = true
    @Published public var autoHideWithController: Bool = true
    @Published public var autoHideSettings: Bool = false
    @Published public var fourWayTearSnap: Bool = true
    @Published public var hudSafeInsetEnabled: Bool = true
    @Published public var hudSafeExtraPx: Double = 10.0
    @Published public var screenTapSelectEnabled: Bool = true

    private let defaultsKey = "isaac.ios.gamepad.layout.v1"

    private init() {
        load()
        syncNativeHUDSettings()
    }

    public func syncNativeHUDSettings() {
        isaac_bridge_set_hud_pad(hudSafeInsetEnabled, Float(hudSafeExtraPx))
    }

    public func config(for id: IsaacControlID) -> IsaacControlSlotConfig {
        if let c = slots[id] { return c }
        let p = id.defaultPosition
        return IsaacControlSlotConfig(
            x: Double(p.x),
            y: Double(p.y),
            scale: Double(id.defaultScale),
            opacity: 1.0,
            hidden: id.defaultHidden,
            boundAction: nil
        )
    }

    public func resolvedAction(for id: IsaacControlID) -> IsaacKeyBindAction? {
        guard !id.isStick else { return nil }
        if let raw = config(for: id).boundAction, let custom = IsaacKeyBindAction(rawValue: raw) {
            return custom
        }
        return id.defaultAction
    }

    public func updateBoundAction(_ id: IsaacControlID, action: IsaacKeyBindAction?) {
        guard !id.isStick else { return }
        var c = config(for: id)
        c.boundAction = (action == id.defaultAction) ? nil : action?.rawValue
        slots[id] = c
        save()
    }

    public func revealNextCustomSlot() -> IsaacControlID? {
        for cid in [IsaacControlID.custom1, .custom2, .custom3] {
            if config(for: cid).hidden {
                updateHidden(cid, hidden: false)
                return cid
            }
        }
        return nil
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
        hudSafeInsetEnabled = true
        hudSafeExtraPx = 10.0
        screenTapSelectEnabled = true
        syncNativeHUDSettings()
        save()
    }

    public func save() {
        syncNativeHUDSettings()
        var raw: [String: IsaacControlSlotConfig] = [:]
        for (k, v) in slots { raw[k.rawValue] = v }
        let payload: [String: Any] = [
            "globalOpacity": globalOpacity,
            "overlayVisible": overlayVisible,
            "autoHideWithController": autoHideWithController,
            "autoHideSettings": autoHideSettings,
            "fourWayTearSnap": fourWayTearSnap,
            "hudSafeInsetEnabled": hudSafeInsetEnabled,
            "hudSafeExtraPx": hudSafeExtraPx,
            "screenTapSelectEnabled": screenTapSelectEnabled,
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
        if let safeOn = payload["hudSafeInsetEnabled"] as? Bool { hudSafeInsetEnabled = safeOn }
        if let extra = payload["hudSafeExtraPx"] as? Double { hudSafeExtraPx = extra }
        if let tapSel = payload["screenTapSelectEnabled"] as? Bool { screenTapSelectEnabled = tapSel }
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
