//
//  AW558Snapshot.swift
//  AlienMAC
//
//  设备实际状态快照：把「能读到的」和「只能看、读不到的」分清楚写在一段文本里。
//  AW558 只有 17/00 可读（档位 + 按键标志），其余全是只写通道——
//  所以快照里每一项都标出处，避免把「配置里存的值」当成「设备现在的值」。
//

import Foundation

struct AW558Snapshot {
    var vidPid: String
    var present: Bool
    /// 设备回读的当前档位（1 基）；nil = 没读到
    var activeSlot: Int?
    /// 17/00 的按键标志字节（含义未公开，按原值展示）
    var buttonFlag: UInt8?
    /// 配置文件里记录的档位与 DPI 值，仅作对照
    var configuredStages: [Int]
    var enabledStages: [Bool]
    var capabilitySummary: String

    /// 快照文本：一行一条，带来源标记 [设备] / [配置]
    func render() -> String {
        var lines: [String] = []
        lines.append("AlienMAC · AW558 状态快照")
        lines.append("VID/PID  \(vidPid)")
        lines.append("连接     \(present ? "[设备] 在线" : "[设备] 未连接（总线上枚举不到）")")

        if let activeSlot {
            let values = stageValues()
            lines.append("当前档位 [设备] 第 \(activeSlot) 档（\(values)）")
        } else {
            lines.append("当前档位 [设备] 读不到（17/00 无回包）")
        }
        if let buttonFlag {
            lines.append("按键标志 [设备] 0x\(String(format: "%02X", buttonFlag))（官方含义未公开，按原值展示）")
        }
        lines.append("档位配置 [配置] \(stageSummary())")
        if let conflict = conflictNote() {
            lines.append("不一致   \(conflict)")
        }
        lines.append("能力体检 \(capabilitySummary)")
        lines.append("说明     灯效/回报率/宏为只写通道，设备不回读；上面的 [配置] 值不等于设备当前值")
        return lines.joined(separator: "\n")
    }

    /// 设备停的这档，配置里写了多少 DPI
    private func stageValues() -> String {
        guard let activeSlot, activeSlot >= 1, activeSlot <= configuredStages.count else { return "配置里没有这一档" }
        return "\(configuredStages[activeSlot - 1]) DPI"
    }

    private func stageSummary() -> String {
        configuredStages.enumerated().map { index, value in
            let on = index < enabledStages.count && enabledStages[index]
            return "DPI\(index + 1)=\(value)\(on ? "" : "(关)")"
        }.joined(separator: " · ")
    }

    /// 设备停在一档、但这一档在配置里是关的——这是个真矛盾，值得写出来
    func conflictNote() -> String? {
        guard let activeSlot, activeSlot >= 1, activeSlot <= enabledStages.count else { return nil }
        guard !enabledStages[activeSlot - 1] else { return nil }
        return "设备停在第 \(activeSlot) 档，但该档在配置里是关闭的；下发 DPI 后设备可能被迫换档"
    }
}
