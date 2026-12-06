//
//  LightingViewModel+Web.swift
//  AlienMAC
//
//  手机网页 ↔ 主界面：同一套状态、同一套下发逻辑，只做一层数据映射
//

import Foundation
import SwiftUI
import AppKit

extension LightingViewModel {

    // MARK: - 状态快照（推给手机）

    func webSnapshot() -> [String: Any] {
        var zones: [[String: Any]] = []
        for zone in LightZone.allIndividual {
            zones.append([
                "id": Int(zone.rawValue),
                "name": zone.displayName,
                "selected": selectedZones.contains(zone),
                "color": Self.hexString(zoneDisplayColor(zone))
            ])
        }

        let effects = LightEffect.allCases.map { ["code": $0.code, "name": $0.rawValue] }
        let presets = LightingPreset.allCases.map {
            ["name": $0.rawValue, "color": Self.hexString($0.primaryColor)]
        }
        let customs = customPresets.map {
            ["id": $0.id.uuidString, "name": $0.name, "color": Self.hexString($0.color)]
        }

        let swatches = ["#0080FF", "#00E5FF", "#7A5CFF", "#FF33CC",
                        "#FF3B30", "#FF9500", "#35D94A", "#FFFFFF"].map { ["hex": $0] }

        let touchpadState: [String: Any] = [
            "padFollowsZone": touchpad.padFollowsZone,
            "padBrightness": Int(touchpad.padBrightness.rounded()),
            "edgeFollowsZone": touchpad.edgeFollowsZone,
            "edgeEnabled": touchpad.edgeEnabled,
            "edgeBrightness": Int(touchpad.edgeBrightness.rounded())
        ]

        let zoneActionPayload: [[String: Any]] = zoneActionList.map {
            ["zone": Int($0.zoneRaw),
             "name": $0.zone.displayName,
             "summary": $0.summary,
             "loop": $0.loop,
             "color": Self.hexString($0.primary.swiftUIColor)]
        }

        return [
            "deviceID": LanPeerService.shared.localID,
            "hostName": Host.current().localizedName ?? "AlienMAC",
            "version": AppInfo.shortVersion,
            "seq": LanPeerService.shared.localSeq,
            "modelName": controller.model.name,
            "swatches": swatches,
            "subtitle": "\(controller.model.shortName) · 手机遥控",
            "connected": isConnected,
            "hardware": controller.hardwareControllable,
            "writes": writeCount,
            "lastWriteAgeMs": lastWriteAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1,
            "hwWrites": AlienFXController.hwWriteCount,
            "hwFails": AlienFXController.hwFailCount,
            "hwAgeMs": AlienFXController.lastHWWrite.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1,
            "awWrites": AW558Console.writeCount,
            "awFails": AW558Console.failCount,
            "awAgeMs": AW558Console.lastWrite.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1,
            "brightness": Int(brightness.rounded()),
            "lightsOff": isLightsOff,
            "primary": Self.hexString(currentColor),
            "secondary": Self.hexString(secondaryColor),
            "effect": currentEffect.code,
            "effectName": currentEffect.rawValue,
            "needsSecondary": currentEffect.needsSecondaryColor,
            "tempo": Int(tempo.rounded()),
            "zones": zones,
            "effects": effects,
            "presets": presets,
            "customPresets": customs,
            "touchpad": touchpadState,
            "canUndo": canUndo,
            "canRedo": canRedo,
            "hasUnappliedEdits": hasUnappliedEdits,
            "zoneActions": zoneActionPayload,
            "aw558": AW558Sync.shared.payload() ?? [:]
        ]
    }

    // MARK: - 手机端操作

    func handleWebAction(_ action: [String: Any]) {
        guard let type = action["type"] as? String else { return }

        switch type {
        case "toggleZone":
            // 网页已经把选中状态翻过来了，这里只做写入，避免二次取反
            if let raw = action["id"] as? Int {
                let zone = LightZone(rawValue: UInt32(raw))
                if selectedZones.contains(zone) {
                    selectedZones.remove(zone)
                } else {
                    selectedZones.insert(zone)
                    selectedKeys.removeAll()
                }
            }

        case "select":
            switch action["mode"] as? String {
            case "all":      selectedZones = Set(LightZone.allIndividual)
            case "keyboard": selectKeyboard()
            case "touchpad": selectTouchpadOnly()
            case "power":    selectPowerButtonOnly()
            case "clear":    selectedZones.removeAll()
            default: break
            }

        case "color":
            if let hex = action["hex"] as? String {
                currentColor = Self.color(fromHex: hex)
                liveApply()
            }

        case "brightness":
            if let value = action["value"] as? Double {
                brightness = min(100, max(0, value))
                onBrightnessChanged()
            } else if let value = action["value"] as? Int {
                brightness = Double(min(100, max(0, value)))
                onBrightnessChanged()
            }

        case "effect":
            if let code = action["code"] as? String {
                currentEffect = LightEffect(code: code)
                liveApply()
            }

        case "tempo":
            if let value = action["value"] as? Double {
                tempo = min(8000, max(500, value))
                liveApply()
            } else if let value = action["value"] as? Int {
                tempo = Double(min(8000, max(500, value)))
                liveApply()
            }

        case "preset":
            if let name = action["name"] as? String,
               let preset = LightingPreset(rawValue: name) {
                applyPreset(preset)
            }

        case "customPreset":
            if let id = action["id"] as? String,
               let uuid = UUID(uuidString: id),
               let preset = customPresets.first(where: { $0.id == uuid }) {
                applyCustomPreset(preset)
            }

        case "toggleLights":
            toggleLights()

        case "apply":
            applyToSelected()

        case "cancel":
            cancelEdits()

        case "touchpad":
            var next = touchpad
            if let v = action["padFollowsZone"] as? Bool { next.padFollowsZone = v }
            if let v = action["edgeFollowsZone"] as? Bool { next.edgeFollowsZone = v }
            if let v = action["edgeEnabled"] as? Bool { next.edgeEnabled = v }
            if let v = Self.doubleValue(action["padBrightness"]) { next.padBrightness = min(100, max(0, v)) }
            if let v = Self.doubleValue(action["edgeBrightness"]) { next.edgeBrightness = min(100, max(0, v)) }
            touchpad = next

        case "undo":
            undo()

        case "redo":
            redo()

        case "assignAction":
            assignActionToSelected()

        case "clearActions":
            clearAllActions()

        case "loopAction":
            if let raw = action["zone"] as? Int {
                toggleActionLoop(for: LightZone(rawValue: UInt32(raw)))
            }

        case "sync":
            // 局域网互控：一次性套用对端的整套灯效组合，并强制全灯区重新下发
            if let code = action["effect"] as? String { currentEffect = LightEffect(code: code) }
            if let hex = action["primary"] as? String { currentColor = Self.color(fromHex: hex) }
            if let v = Self.doubleValue(action["brightness"]) { brightness = min(100, max(0, v)) }
            if let v = Self.doubleValue(action["tempo"]) { tempo = min(8000, max(500, v)) }
            if let aw = action["aw558"] as? [String: Any] { AW558Sync.shared.applyRemote(aw) }
            // 对端是整机状态，不能只刷选中区或只改亮度：清掉局部选择与每区动作，整机重刷
            selectedZones = []
            keyColors.removeAll()
            selectedKeys.removeAll()
            if let off = action["lightsOff"] as? Bool, off {
                turnOffAll()
            } else {
                applyToAll()
            }

        case "savePreset":
            if let name = action["name"] as? String {
                _ = saveCurrentAsPreset(name: name)
            }

        default:
            break
        }
    }

    /// 单个灯区下发（HA 里每个灯区一个实体走这里）。
    ///
    /// 关键约束：只刷这一区，绝不顺手 applyToAll。否则 HA 上调一个键盘段，
    /// 顶盖头像、屏下灯条会跟着一起变色，用户会以为是遥控串了台机器。
    func applyZoneFromRemote(
        _ zone: LightZone, color: Color?, effect: LightEffect?, on: Bool?, tempo tempoMs: Double? = nil
    ) {
        // 节奏在 AlienFX 里是全局寄存器，没有分区速度；HA 给某一区调快慢时
        // 如实同步全局值，免得下拉显示的档位和实际动画对不上。
        if let tempoMs, tempoMs >= 100 {
            tempo = min(max(tempoMs, 100), 20000)
        }
        // 效果按灯区记，而不是改全局 currentEffect：
        // HA 里只给顶盖设呼吸，App 主界面的全局效果不该跟着变，
        // 否则用户下一次点「应用」会把 13 个区一起换成呼吸。
        if let effect {
            rememberZoneEffect(zone, effect: effect, color: color, tempo: UInt16(tempo))
        }
        if let color { zoneColors[zone] = color }

        if on == false {
            let off = ZoneSnapshot(primary: .off, secondary: .off,
                                   effectCode: LightEffect.color.code, tempo: UInt16(tempo))
            apply(zones: zone, snapshot: off, persist: false)
            return
        }

        // 开灯但没给颜色：优先用这一区上次的颜色；上次是关掉的（颜色已被写成黑）
        // 就退回全局当前色，否则 HA 里点「开」会亮出个黑灯，看着像没反应。
        let stored = zoneColors[zone]
        let primary = color ?? (stored.flatMap { Self.isDark($0) ? nil : $0 } ?? currentColor)
        // 这一区如果记着自己的效果，重开时要按它的效果亮起来，别退回全局效果
        let resolvedEffect = effect ?? zoneActions[zone]?.effect ?? currentEffect
        let snapshot = ZoneSnapshot(primary: RGBColor(color: primary),
                                    secondary: RGBColor(color: secondaryColor),
                                    effectCode: resolvedEffect.code,
                                    tempo: UInt16(tempo))
        apply(zones: zone, snapshot: snapshot, persist: false)
        isLightsOff = false
    }

    /// 和灯区灭灯判定同一套阈值：三通道和接近 0 就算黑
    private static func isDark(_ color: Color) -> Bool {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return true }
        return ns.redComponent + ns.greenComponent + ns.blueComponent <= 0.08
    }

    /// JSON 里的数字可能是 Double / Int / NSNumber，统一取值
    static func doubleValue(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber { return n.doubleValue }
        return nil
    }

    // MARK: - 颜色转换

    static func hexString(_ color: Color) -> String {
        guard let ns = NSColor(color).usingColorSpace(.deviceRGB) else { return "#FFFFFF" }
        let r = Int((ns.redComponent * 255).rounded())
        let g = Int((ns.greenComponent * 255).rounded())
        let b = Int((ns.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", min(255, max(0, r)), min(255, max(0, g)), min(255, max(0, b)))
    }

    static func color(fromHex hex: String) -> Color {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if text.hasPrefix("#") { text.removeFirst() }
        if text.count == 3 {
            let expanded = text.map { "\($0)\($0)" }.joined()
            text = expanded
        }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return .white }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}
