//
//  AlienModule.swift
//  AlienMAC
//
//  模块标签：AlienFX / AlienFusion / AlienAdrenaline
//  （TactX 宏键已并入左侧「按键」页，不再单独占一个 tab）
//

import SwiftUI

enum AlienModule: String, CaseIterable, Identifiable {
    case fx
    case fusion
    case adrenaline

    var id: String { rawValue }

    /// 面板顶部的短标签
    var shortTitle: String {
        switch self {
        case .fx:         return "AlienFX"
        case .fusion:     return "Fusion"
        case .adrenaline: return "Adrenaline"
        }
    }

    var icon: String {
        switch self {
        case .fx:         return "lightbulb.fill"
        case .fusion:     return "bolt.fill"
        case .adrenaline: return "gamecontroller.fill"
        }
    }

    /// 模块说明（与 AWCC 的定位对齐）
    var subtitle: String {
        switch self {
        case .fx:         return "灯光"
        case .fusion:     return "电源"
        case .adrenaline: return "游戏档案"
        }
    }
}
