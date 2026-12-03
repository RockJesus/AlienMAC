//
//  AW558Reply.swift
//  AlienMAC
//
//  Guldan（AW558）回包解析：取自 AWCC 5.10.2.0 的
//  Guldan_VID_04CA_PID_00A5_21.dll 反编译结论，并在真机上验证过形状。
//
//  回包：00 [LEN] A5 [CMD] [SUB] [STATUS] … A5
//    · [0]   report id（IOHID 回调里可能不出现，所以解析按 A5 定位，不硬扣下标）
//    · [1]   LEN   从 CMD 数到结尾 A5（含）
//    · [2]   A5    上报方向标记（下发是 5A）
//    · [3]   CMD
//    · [4]   SUB
//    · [5]   STATUS：41 = 成功，E0 = 设备不支持该命令
//
//  实测样例：
//    23/0 → 00 09 A5 17 00 41 01 01 …（成功，当前 DPI 第 1 档）
//    20/2 → 00 05 A5 14 02 E0 …      （AW558 无此命令）
//    33/1 → 00 05 A5 21 01 E0 …      （宏读回不支持）
//

import Foundation

/// 一条 AW558 回包
struct AW558Reply: Equatable {
    /// 方向标记 0xA5 在原始字节里的位置
    var markIndex: Int
    var command: UInt8
    var subCommand: UInt8
    /// 41 成功 / E0 不支持 / 其它按失败处理；回包太短时为 nil
    var status: UInt8?
    /// STATUS 之后的载荷（不含结尾 A5）
    var payload: [UInt8]
    var raw: [UInt8]

    static let directionMark: UInt8 = 0xA5
    static let statusOK: UInt8 = 0x41
    static let statusUnsupported: UInt8 = 0xE0

    var isOK: Bool { status == AW558Reply.statusOK }
    var isUnsupported: Bool { status == AW558Reply.statusUnsupported }

    /// 给人看的一句话
    var statusText: String {
        guard let status else { return "回包太短，缺状态字节" }
        switch status {
        case AW558Reply.statusOK:          return "成功 41"
        case AW558Reply.statusUnsupported: return "设备不支持 E0"
        default:                           return String(format: "失败 %02X", status)
        }
    }

    /// 解析一条回包；给了 expectCommand/expectSub 时不做模糊匹配，直接返回 nil。
    /// - Note: 适配 IOHID 回调「可能带 report id、也可能不带」的两种长度。
    static func parse(_ bytes: [UInt8],
                      expectCommand: UInt8? = nil,
                      expectSub: UInt8? = nil) -> AW558Reply? {
        guard bytes.count >= 5 else { return nil }
        // A5 只可能出现在 2 或 3：带 report id 时在 2，被剥掉时在 1…3 之间浮动，逐位找最稳
        var mark: Int?
        for index in 1..<min(bytes.count, 5) where bytes[index] == directionMark {
            let cmdIndex = index + 1
            guard cmdIndex + 1 < bytes.count else { continue }
            if let expectCommand, bytes[cmdIndex] != expectCommand { continue }
            if let expectSub, bytes[cmdIndex + 1] != expectSub { continue }
            mark = index
            break
        }
        guard let mark else { return nil }

        let command = bytes[mark + 1]
        let subCommand = bytes[mark + 2]
        let statusIndex = mark + 3
        let status: UInt8? = statusIndex < bytes.count ? bytes[statusIndex] : nil

        // 载荷从状态字节之后开始，到下一个 A5 为止（没有就取到末尾）
        var end = bytes.count
        if statusIndex + 1 < bytes.count,
           let next = bytes[(statusIndex + 1)...].firstIndex(of: directionMark) {
            end = next
        }
        let start = min(statusIndex + 1, bytes.count)
        let payload = start < end ? Array(bytes[start..<end]) : []

        return AW558Reply(markIndex: mark,
                          command: command,
                          subCommand: subCommand,
                          status: status,
                          payload: payload,
                          raw: bytes)
    }

    /// 23/0 回包里的「当前 DPI 档」（1 基）；没有则为 nil
    var activeDPISlot: Int? {
        guard command == 0x17, subCommand == 0x00 else { return nil }
        // 实测 00 09 A5 17 00 41 01 01 → payload = [01, 01]
        // payload[1] 是 0 基档位索引：两台机器（Windows AWCC 机、本机 iMac）都回 01 → 第 2 档；
        // 待用鼠标 DPI 键切换后复读做交叉验证（Tools/aw558probe --watch 就是为此留的）
        guard payload.count >= 2 else { return nil }
        return Int(payload[1]) + 1
    }

    /// 23/0 回包里的按键标志字节（官方含义未公开，只按原值展示，不做「几键版」的推断）
    var buttonFlag: UInt8? {
        guard command == 0x17, subCommand == 0x00, payload.count >= 1 else { return nil }
        return payload[0]
    }

    /// 原始字节的十六进制串，日志用
    var hex: String { raw.map { String(format: "%02X", $0) }.joined(separator: " ") }
}
