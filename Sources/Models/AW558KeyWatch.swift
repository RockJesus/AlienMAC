//
//  AW558KeyWatch.swift
//  AlienMAC
//
//  按键标志学习：17/00 的 payload[0] 官方没公开含义。
//  只能靠「按一个键、读一次、看这个字节变成什么」把它反推出来——
//  所以这里只做一件事：把一段时间内出现过的不同取值按次数记下来，交给界面呈现。
//  不做「这个值就是某个键」的推断，除非有足够样本。
//

import Foundation

/// 一次学习窗口的累积结果
struct AW558KeyWatch {
    /// 采样到「有效回包」的次数（没回包不计入，避免把断线算成按键）
    private(set) var samples: Int = 0
    /// 取值 → 出现次数
    private(set) var counts: [UInt8: Int] = [:]
    /// 取值 → 第一次出现的采样序号（用来判断先按的哪个键）
    private(set) var firstSeen: [UInt8: Int] = [:]

    init() {}

    /// 记录一次读到的标志字节；nil（没读到）只增加「无回包」计数，不进入分布
    mutating func record(_ flag: UInt8?) {
        guard let flag else { missed += 1; return }
        samples += 1
        counts[flag, default: 0] += 1
        if firstSeen[flag] == nil { firstSeen[flag] = samples }
        if let last = lastFlag, last != flag {
            transitions.append((from: last, to: flag, at: samples))
        }
        lastFlag = flag
    }

    /// 没读到回包的次数
    private(set) var missed: Int = 0
    /// 取值变化轨迹（旧值 → 新值 @ 第几次采样），用来判断按键是不是真被采到
    private(set) var transitions: [(from: UInt8, to: UInt8, at: Int)] = []
    /// 最近一次的取值，用来比对变化
    private(set) var lastFlag: UInt8?

    /// 出现过的取值，按首次出现顺序排列
    var distinctFlags: [UInt8] {
        firstSeen.keys.sorted { (firstSeen[$0] ?? 0) < (firstSeen[$1] ?? 0) }
    }

    var isEmpty: Bool { counts.isEmpty }

    /// 一行一条，如「0x01  出现 12 次  首次第 1 次采样」
    func table() -> [String] {
        distinctFlags.map { flag in
            let count = counts[flag] ?? 0
            let first = firstSeen[flag] ?? 0
            return "0x\(String(format: "%02X", flag))  出现 \(count) 次  首次第 \(first) 次采样"
        }
    }

    /// 汇总一句话
    func summary() -> String {
        if counts.isEmpty {
            return missed > 0 ? "没读到回包 \(missed) 次（设备没响应）" : "没有采样"
        }
        return "\(distinctFlags.count) 种取值 · 变化 \(transitions.count) 次 · 有效采样 \(samples) 次"
            + (missed > 0 ? " · 无回包 \(missed) 次" : "")
    }

    /// 给用户看的下一步提示：只出现一种值时，说明还没按到不同的键
    func hint() -> String {
        if counts.isEmpty { return "先确认设备在线，再开始学习" }
        if distinctFlags.count == 1 {
            return samples < 300
                ? "只出现一种取值，但采样点太少：样本 \(samples) 次，短按可能整个落在两次采样之间，先用更高频率重跑"
                : "只出现一种取值，\(samples) 次高频采样都没抓到变化：这个字节大概率不随按键变"
        }
        return "出现 \(distinctFlags.count) 种取值，把它们和你按的键对上，就能定出映射"
    }
}
