//
//  FXMouseCodec.swift
//  AlienMAC
//
//  鼠标族 0x5A 帧构造：帧首是长度字节，帧尾 0xA5，其余补 0 到 64 字节。
//  参考 AW558（04CA:00A5）协议说明书，全部帧已在 Windows 侧硬件验证。
//

import Foundation

enum FXMouseCodec {
    static let defaultPayloadLength = 64
    static let terminator: UInt8 = 0xA5

    /// 宏容量硬上限（官方驱动 600 B / 200 事件，超出直接拒绝而不是截断）
    static let macroMaxBytes = 600
    static let macroMaxEvents = 200
    /// 每帧能带的数据字节：64 - len(1) - 5A/CMD/SUB(3) - seq(1) - A5(1)
    static let macroChunkBytes = 57

    /// 组装：[len][0x5A]…[0xA5]，补 0 到 payloadLength
    static func frame(_ body: [UInt8], payloadLength: Int = defaultPayloadLength) -> [UInt8] {
        // body 形状：0x5A, cmd, subcmd, 数据…（不含 len 与 A5）
        let lengthByte = UInt8(body.count + 1)   // +1 是结尾的 A5
        var out = [lengthByte] + body + [terminator]
        if out.count < payloadLength {
            out.append(contentsOf: Array(repeating: 0, count: payloadLength - out.count))
        }
        return Array(out.prefix(payloadLength))
    }

    /// 单色：07 5A 03 01 R G B A5
    static func singleColor(r: Int, g: Int, b: Int, brightness: Int = 100) -> [UInt8] {
        frame([0x5A, 0x03, 0x01] + rgb(r, g, b, brightness: brightness))
    }

    /// 三色：0D 5A 03 00 R1G1B1 R2G2B2 R3G3B3 A5
    static func triColor(_ colors: [(Int, Int, Int)], brightness: Int = 100) -> [UInt8] {
        var data: [UInt8] = []
        for i in 0..<3 {
            let c = i < colors.count ? colors[i] : colors.last ?? (0, 0, 0)
            data += rgb(c.0, c.1, c.2, brightness: brightness)
        }
        return frame([0x5A, 0x03, 0x00] + data)
    }

    /// 双色：0A 5A 03 02 R1G1B1 R2G2B2 A5
    static func dualColor(_ a: (Int, Int, Int), _ b: (Int, Int, Int), brightness: Int = 100) -> [UInt8] {
        frame([0x5A, 0x03, 0x02] + rgb(a.0, a.1, a.2, brightness: brightness)
                              + rgb(b.0, b.1, b.2, brightness: brightness))
    }

    /// 七彩：19 5A 03 03 (7×RGB) A5
    static func sevenColor(_ colors: [(Int, Int, Int)], brightness: Int = 100) -> [UInt8] {
        var data: [UInt8] = []
        for i in 0..<7 {
            let c = i < colors.count ? colors[i] : colors.last ?? (0, 0, 0)
            data += rgb(c.0, c.1, c.2, brightness: brightness)
        }
        return frame([0x5A, 0x03, 0x03] + data)
    }

    /// 静态/动态：0A 5A 03 04 mode type color tempo duration option A5
    static func mode(mode: Int, type: Int, color: Int, tempo: Int, duration: Int, option: Int) -> [UInt8] {
        frame([0x5A, 0x03, 0x04,
               UInt8(clamping: mode), UInt8(clamping: type), UInt8(clamping: color),
               UInt8(clamping: tempo), UInt8(clamping: duration), UInt8(clamping: option)])
    }

    /// 开机灯效（1/0）：05 5A 01 00 option A5
    /// official WelcomeMode：0 Spectrum（彩虹扫过）/ 1 Disable（不上电灯效）/ 2 None（保持固件默认）
    static func bootLight(option: Int = 0) -> [UInt8] {
        frame([0x5A, 0x01, 0x00, UInt8(clamping: option)])
    }

    /// 宏功能码（21/0）：12 5A 15 00 00 [13 个 switchCode] A5
    /// 13 个槽位固定对应 buttonId 0…12，缺省槽位写 0（默认行为）
    static func macroSwitchCodes(_ codes: [Int]) -> [UInt8] {
        var body: [UInt8] = [0x5A, 0x15, 0x00, 0x00]
        for i in 0..<13 {
            body.append(UInt8(clamping: i < codes.count ? codes[i] : 0))
        }
        return frame(body)
    }

    /// 宏序列头（33/0）：08 5A 21 00 00 buttonId lenLo lenHi A5，随后按 59 字节一段发数据帧
    static func macroKeySetHeader(buttonId: Int, byteCount: Int) -> [UInt8] {
        let count = min(max(byteCount, 0), 600)
        return frame([0x5A, 0x21, 0x00, 0x00, UInt8(clamping: buttonId),
                      UInt8(count & 0xFF), UInt8((count >> 8) & 0xFF)])
    }

    /// 宏序列数据帧（33/0 续）：[LEN] 5A 21 00 seq data… A5，单帧最多 57 B
    static func macroKeySetChunk(seq: Int, bytes: [UInt8]) -> [UInt8] {
        var body: [UInt8] = [0x5A, 0x21, 0x00, UInt8(clamping: seq)]
        body += bytes.prefix(macroChunkBytes)
        return frame(body)
    }

    /// 读某键已存的宏（33/1）：06 5A 21 01 00 buttonId A5
    static func macroKeyRead(buttonId: Int) -> [UInt8] {
        frame([0x5A, 0x21, 0x01, 0x00, UInt8(clamping: buttonId)])
    }

    /// 宏模式键落地（33/2）：13 5A 21 02 00 [button3…10 各 1 字节] A5
    static func macroKeySetFinal(buttons: [Int]) -> [UInt8] {
        var body: [UInt8] = [0x5A, 0x21, 0x02, 0x00]
        for i in 3..<11 {
            body.append(buttons.contains(i) ? 1 : 0)
        }
        return frame(body)
    }

    /// 表面校准（20/0）：04 5A 14 00 A5
    /// AW558 官方界面不提供，实测回 0xE0（不支持）；保留帧给 Blackhand 与诊断用
    static func calibration() -> [UInt8] { frame([0x5A, 0x14, 0x00]) }

    /// 传感器参数读（20/2）：04 5A 14 02 A5
    static func sensorParamRead() -> [UInt8] { frame([0x5A, 0x14, 0x02]) }

    /// 传感器参数写（20/1）：08 5A 14 01 rpth rmsq asEn liftNo A5
    /// AW558 官方界面不开放 LOD / 表面校准，保留帧形状备用
    static func sensorParamWrite(rip: Int, rmsq: Int, asEn: Bool, liftNo: Int) -> [UInt8] {
        frame([0x5A, 0x14, 0x01,
               UInt8(clamping: rip), UInt8(clamping: rmsq), asEn ? 1 : 0, UInt8(clamping: liftNo)])
    }

    /// 休眠灯效（2/0）：06 5A 02 00 sleepTimer sleepLighting A5
    /// sleepTimer 0=关 / 1=10 / 2=15 / 3=30 / 4=45 / 5=60 / 6=90 min；sleepLighting 0=熄灭 / 1=呼吸
    static func sleepTimer(index: Int, breathing: Bool = true) -> [UInt8] {
        frame([0x5A, 0x02, 0x00, UInt8(clamping: index), breathing ? 1 : 0])
    }

    /// 恢复默认：09 5A 10 00 "Reset" A5
    static func resetDefault() -> [UInt8] {
        frame([0x5A, 0x10, 0x00] + Array("Reset".utf8))
    }

    /// 回报率：05 5A 11 00 index A5（index 0…7 → 1…8 ms）
    static func reportRate(index: Int) -> [UInt8] {
        frame([0x5A, 0x11, 0x00, UInt8(clamping: index)])
    }

    /// DPI 启用（18/2）：09 5A 12 02 b1..b5 A5
    static func dpiEnable(_ flags: [Bool]) -> [UInt8] {
        var bytes: [UInt8] = []
        for i in 0..<5 { bytes.append(i < flags.count && flags[i] ? 1 : 0) }
        return frame([0x5A, 0x12, 0x02] + bytes)
    }

    /// DPI：07 5A 12 00 DpiNo DpiX DpiY A5
    static func dpi(index: Int, x: Int, y: Int) -> [UInt8] {
        frame([0x5A, 0x12, 0x00, UInt8(clamping: index), UInt8(clamping: x), UInt8(clamping: y)])
    }

    /// 读传感器：04 5A 14 02 A5
    static func sensorRead() -> [UInt8] { frame([0x5A, 0x14, 0x02]) }

    /// 读按键状态：04 5A 17 00 A5
    static func buttonState() -> [UInt8] { frame([0x5A, 0x17, 0x00]) }

    // MARK: - 辅助

    private static func rgb(_ r: Int, _ g: Int, _ b: Int, brightness: Int) -> [UInt8] {
        let k = Double(min(max(brightness, 0), 100)) / 100.0
        func c(_ v: Int) -> UInt8 {
            UInt8(min(max(Int((Double(min(max(v, 0), 255)) * k).rounded()), 0), 255))
        }
        return [c(r), c(g), c(b)]
    }
}
