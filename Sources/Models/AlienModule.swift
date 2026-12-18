//
//  AlienModule.swift
//  AlienMAC
//
//  灯效页的二级 tab：AlienFX（全局调光/调色）、触摸板、按键、预设。
//  触摸板与按键原先是左侧一级入口，本质是灯效页的三个子集，现并入灯效页；
//  预设原先是左侧一级入口，现搬进灯效页二级 tab 顶掉 Fusion；
//  散热与传感器原先是左侧一级入口，现并入灯效页二级 tab；
//  Fusion / Adrenaline 两个面板已整体移除。
//

import SwiftUI

enum AlienModule: String, CaseIterable, Identifiable {
    case fx
    case touchpad
    case keys
    case presets
    /// 散热与传感器：原左侧一级入口，现并入灯效页二级 tab
    case thermal

    var id: String { rawValue }

    /// 面板顶部的短标签
    var shortTitle: String {
        switch self {
        case .fx:       return "AlienFX"
        case .touchpad: return "触摸板"
        case .keys:     return "按键"
        case .presets:  return "预设"
        case .thermal:  return "散热"
        }
    }

    var icon: String {
        switch self {
        case .fx:       return "lightbulb.fill"
        case .touchpad: return "hand.point.up.left.fill"
        case .keys:     return "keyboard.fill"
        case .presets:  return "square.grid.2x2.fill"
        case .thermal:  return "thermometer"
        }
    }

    /// 模块说明（与 AWCC 的定位对齐）
    var subtitle: String {
        switch self {
        case .fx:       return "灯光"
        case .touchpad: return "灯区"
        case .keys:     return "按键"
        case .presets:  return "主题"
        case .thermal:  return "温度"
        }
    }
}
