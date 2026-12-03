//
//  AW558Capability.swift
//  AlienMAC
//
//  能力体检：把 AWCC 提取时在真机上验过的那几条只读命令，做成界面上一次可跑的体检表。
//  结论只有四类——支持 / 设备不支持 / 通信失败 / 没有回包，
//  对应回包状态字节 41 / E0 / 其它 / 超时，避免再把「E0」显示成「读取失败」。
//

import Foundation

/// 单条命令的体检结论
enum AW558CapabilityStatus: String, Equatable {
    case supported      // 41
    case unsupported    // E0：设备没有这条命令
    case failed         // 其它状态字节
    case noReply        // 设备在，但这条命令没回话
    case notConnected   // 总线上根本没有这台设备

    var title: String {
        switch self {
        case .supported:   return "支持"
        case .unsupported: return "不支持"
        case .failed:      return "失败"
        case .noReply:     return "无回包"
        case .notConnected: return "未连接"
        }
    }

    var symbol: String {
        switch self {
        case .supported:   return "checkmark.circle.fill"
        case .unsupported: return "minus.circle"
        case .failed:      return "exclamationmark.triangle.fill"
        case .noReply:     return "questionmark.circle"
        case .notConnected: return "cable.connector.slash"
        }
    }
}

/// 体检表的一行
struct AW558CapabilityRow: Identifiable, Equatable {
    var id: String { "\(command)/\(subCommand)" }
    var name: String
    var command: UInt8
    var subCommand: UInt8
    var status: AW558CapabilityStatus
    /// 额外信息（当前 DPI 档、原始回包、错误原因）
    var detail: String

    var commandText: String { String(format: "%02X/%02X", command, subCommand) }
}

enum AW558Capability {
    /// 一条要探测的只读命令
    struct Probe {
        var name: String
        var command: UInt8
        var subCommand: UInt8
        var payload: [UInt8]
        /// 回包解析出的附加说明（拿不到就留空）
        var detail: (AW558Reply) -> String = { _ in "" }
    }

    /// AW558 上验过的四条只读命令；都是「不改变设备状态」的查询
    static let probes: [Probe] = [
        Probe(name: "读按键状态", command: 0x17, subCommand: 0x00,
              payload: FXMouseCodec.buttonState(),
              detail: { reply in
                  guard let slot = reply.activeDPISlot else { return "" }
                  return "当前 DPI\(slot)"
              }),
        Probe(name: "读传感器参数", command: 0x14, subCommand: 0x02,
              payload: FXMouseCodec.sensorParamRead()),
        Probe(name: "读宏（前进键）", command: 0x21, subCommand: 0x01,
              payload: FXMouseCodec.macroKeyRead(buttonId: AW558Button.forward.rawValue)),
        Probe(name: "表面校准", command: 0x14, subCommand: 0x00,
              payload: FXMouseCodec.calibration())
    ]

    /// 回包 → 结论
    /// - Parameter devicePresent: 总线上是否枚举到设备；没枚举到就不该说成「设备不回话」
    static func classify(_ reply: AW558Reply?, devicePresent: Bool = true) -> AW558CapabilityStatus {
        guard let reply else { return devicePresent ? .noReply : .notConnected }
        if reply.isOK { return .supported }
        if reply.isUnsupported { return .unsupported }
        return .failed
    }

    /// 体检结果一句话汇总，如「4 项：1 支持 · 2 不支持 · 1 无回包」
    static func summary(_ rows: [AW558CapabilityRow]) -> String {
        guard !rows.isEmpty else { return "未体检" }
        func count(_ status: AW558CapabilityStatus) -> Int {
            rows.filter { $0.status == status }.count
        }
        var parts: [String] = []
        if count(.supported) > 0 { parts.append("\(count(.supported)) 支持") }
        if count(.unsupported) > 0 { parts.append("\(count(.unsupported)) 不支持") }
        if count(.failed) > 0 { parts.append("\(count(.failed)) 失败") }
        if count(.noReply) > 0 { parts.append("\(count(.noReply)) 无回包") }
        if count(.notConnected) > 0 { parts.append("设备未连接") }
        return "\(rows.count) 项：" + parts.joined(separator: " · ")
    }

    /// 已知的「官方不提供」清单：体检回 E0 时用来解释原因，而不是只写不支持
    static let unsupportedNotes: [String: String] = [
        "14/02": "AW558 元数据没有 SensorParameter 能力，LOD/表面参数不可调",
        "21/01": "宏只能由主机侧保存，固件不支持回读",
        "14/00": "官方界面不提供表面校准，仅 Blackhand 系列有"
    ]
}
