//
//  AlienModule.swift
//  AlienMAC
//
//  灯效页的二级 tab：AlienFX（调光/调色）与 预设（主题与官方预设）。
//  预设原先是左侧一级入口，现搬进灯效页二级 tab 顶掉 Fusion；
//  Fusion / Adrenaline 两个面板已整体移除。
//

import SwiftUI

enum AlienModule: String, CaseIterable, Identifiable {
    case fx
    case presets

    var id: String { rawValue }

    /// 面板顶部的短标签
    var shortTitle: String {
        switch self {
        case .fx:      return "AlienFX"
        case .presets: return "预设"
        }
    }

    var icon: String {
        switch self {
        case .fx:      return "lightbulb.fill"
        case .presets: return "square.grid.2x2.fill"
        }
    }

    /// 模块说明（与 AWCC 的定位对齐）
    var subtitle: String {
        switch self {
        case .fx:      return "灯光"
        case .presets: return "主题"
        }
    }
}
