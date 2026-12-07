//
//  FXFrameCodec.swift
//  AlienMAC
//
//  v4 / v8 协议族的帧构造与解码。刻意不碰 IOKit、不碰 SwiftUI，
//  这样一套逻辑可以同时在 App 里跑、在单元测试里跑、在 Mock 设备里被逐帧解回来。
//
//  证据：
//  - v4（33 字节，无 Report ID，SET_REPORT 0x21/0x09 wValue 0x0202）字节布局取自
//    humanfx（G15 5511，PID 0x0550，实机跑通的组包）；部分命令（单色快写 03 27）
//    只有 alien-tools 的字段注释，没有实机实证，标 tableOnly。
//  - v8（65 字节，Report ID 0x01，先 SET_FEATURE 再 WRITE）字段偏移取自
//    alien-tools 的 AlienFX_SDK：block 落在 5/20/35/50，步长 15，四块一包。
//
//  两种公开实现在 v4 的“灯数”字段上有分歧：alien-tools 是 `0x00 + 1 字节数量`，
//  humanfx 是 `2 字节数量`（高字节恒 0）。这里按 humanfx 落，因为它是实机跑通的版本。
//

import Foundation

// MARK: - 颜色

struct FXRGBA: Equatable {
    var r: UInt8
    var g: UInt8
    var b: UInt8

    static let off = FXRGBA(r: 0, g: 0, b: 0)
    static let white = FXRGBA(r: 255, g: 255, b: 255)

    var hex: String { String(format: "#%02X%02X%02X", r, g, b) }
}

// MARK: - 效果

/// 与两代协议的公共子集对齐的效果类型
enum FXEffectKind: String, CaseIterable {
    case off, steady, pulse, morph, breathing, spectrum

    var title: String {
        switch self {
        case .off:       return "关"
        case .steady:    return "常亮"
        case .pulse:     return "脉冲"
        case .morph:     return "渐变"
        case .breathing: return "呼吸"
        case .spectrum:  return "光谱"
        }
    }

    /// v4 的动作码：0 常亮 / 1 脉冲 / 2 渐变
    var v4Action: UInt8? {
        switch self {
        case .steady:             return 0x00
        case .pulse, .breathing:  return 0x01
        case .morph:              return 0x02
        case .spectrum:           return 0x00
        case .off:                return 0x00
        }
    }

    /// v8 的效果码：80 关 / 81 常亮 / 82 脉冲 / 83 渐变 / 87 呼吸 / 88 光谱
    var v8Opcode: UInt8 {
        switch self {
        case .off:       return 0x80
        case .steady:    return 0x81
        case .pulse:     return 0x82
        case .morph:     return 0x83
        case .breathing: return 0x87
        case .spectrum:  return 0x88
        }
    }
}

// MARK: - 报文

/// 一帧待下发的报文
struct FXPacket: Identifiable {
    enum Transport: String {
        case setReport = "SET_REPORT"
        case setFeature = "SET_FEATURE"
        case write = "WRITE"
    }

    let id = UUID()
    let transport: Transport
    let payload: [UInt8]
    let note: String

    var hex: String { payload.map { String(format: "%02X", $0) }.joined(separator: " ") }
}

// MARK: - v4

enum FXv4Codec {
    /// humanfx 实机口径：33 字节，首字节 0x03 是前导码，不带 Report ID
    static let payloadLength = 33

    enum Animation: UInt16 {
        case configStart = 0x0001
        case configSave  = 0x0002
        case configPlay  = 0x0003
        case remove      = 0x0004
        case play        = 0x0005
        case setDefault  = 0x0006
        case setStartup  = 0x0007
    }

    static func animation(_ kind: Animation, id: UInt16 = 0x0001) -> [UInt8] {
        [0x03, 0x21,
         UInt8((kind.rawValue >> 8) & 0xFF), UInt8(kind.rawValue & 0xFF),
         UInt8((id >> 8) & 0xFF), UInt8(id & 0xFF)]
    }

    /// `03 23 <loop> <count hi> <count lo> <LightID…>`，LightID 是序号不是位掩码
    static func selectLights(loop: Bool, ids: [UInt8]) -> [UInt8]? {
        guard ids.count <= 28 else { return nil }
        var bytes: [UInt8] = [0x03, 0x23, loop ? 0x01 : 0x00,
                              UInt8((ids.count >> 8) & 0xFF), UInt8(ids.count & 0xFF)]
        bytes.append(contentsOf: ids)
        return bytes
    }

    /// `03 24 <action> <duration hi/lo> <tempo hi/lo> <R G B>`
    /// humanfx 只组单色，副色交给下一条 addColor 或走 v5/v8
    static func addColor(_ color: FXRGBA,
                         action: UInt8,
                         duration: UInt16 = 0,
                         tempo: UInt16 = 0x00FA) -> [UInt8] {
        [0x03, 0x24, action,
         UInt8((duration >> 8) & 0xFF), UInt8(duration & 0xFF),
         UInt8((tempo >> 8) & 0xFF), UInt8(tempo & 0xFF),
         color.r, color.g, color.b]
    }

    /// `03 26 <dim> <count hi/lo> <LightID…>`；dim 是“压暗量”，0 = 最亮、0x64 = 全灭
    static func dim(_ dimming: UInt8, ids: [UInt8]) -> [UInt8]? {
        guard ids.count <= 27 else { return nil }
        var bytes: [UInt8] = [0x03, 0x26, min(dimming, 0x64),
                              UInt8((ids.count >> 8) & 0xFF), UInt8(ids.count & 0xFF)]
        bytes.append(contentsOf: ids)
        return bytes
    }

    /// `03 22 <类型>`：电源按钮 / 指示灯专用块。类型 0–0x0F，具体含义随机型，
    /// 只有 alien-tools 的常量表（COMMV4_powerBlock），没有实机实证
    static func powerBlock(_ type: UInt8) -> [UInt8] {
        [0x03, 0x22, type & 0x0F]
    }

    /// `03 27 <R G B> <00> <count> <LightID…>` —— 仅见 alien-tools 字段注释，未实机
    static func oneColor(_ color: FXRGBA, ids: [UInt8]) -> [UInt8]? {
        guard ids.count <= 25 else { return nil }
        var bytes: [UInt8] = [0x03, 0x27, color.r, color.g, color.b, 0x00, UInt8(ids.count)]
        bytes.append(contentsOf: ids)
        return bytes
    }

    /// 亮度百分比 → `03 26` 压暗量。
    /// v4 没有单灯亮度，只能整组压暗；压暗量 0x00 是全亮、0x64 是全灭，
    /// 与 AlienFX 上游一致按 `0x64 - level*0x64/0xFF` 线性换算，不再用 0x50 封顶。
    static func dimming(forPercent percent: Int) -> UInt8 {
        let p = min(100, max(0, percent))
        return UInt8(0x64 * (100 - p) / 100)
    }

    /// 补零到 33 字节；超长直接判失败，绝不静默截断
    static func pad(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count <= payloadLength else { return nil }
        return bytes + Array(repeating: 0x00, count: payloadLength - bytes.count)
    }
}

// MARK: - v3（12 字节，17 R4 实抓）

/// v3 的报文形状全部来自本机 17 R4（`187C:0530` / AW1517）实抓：
///
///     02 07 04                                    复位
///     02 06 00                                    查状态
///     02 08 01                                    写会话开始（DataID 01 = 实时颜色）
///     02 0E 00 64 0B B8                           亮度 100 · 速度 2000
///     02 03 <组> <掩码 3 字节> <R G B> <R2 G2 B2>    颜色帧（组号 02…0C，掩码 24 位）
///     02 04 00                                    每帧颜色后立刻锁存
///     02 08 01 → 02 04 00 → 02 09 00 → 02 05 00    关会话 → 锁存 → 存档 → 提交
///
/// 与 v4 的差别：v3 用「组号 + 24 位掩码」寻址，不是逐颗 LightID；颜色帧自带副色，
/// 效果看首字节操作码（1 渐变/呼吸、2 脉冲、3 常亮）。
enum FXv3Codec {
    /// 载荷长度：SET_REPORT 报告总长 12 字节，首字节是 Report ID 0x02
    static let payloadLength = 11
    static let reportID: UInt8 = 0x02
    /// 颜色帧组号范围（17 R4 是 02…0C；13 灯区机型留到 0D）
    static let groupRange: ClosedRange<UInt8> = 0x01...0x0D
    /// 组内掩码 24 位，17 R4 实际用到 bit0…bit13
    static let maskLimit: UInt32 = 0x003FFF

    static let reset: [UInt8] = [0x07, 0x04]
    static let statusQuery: [UInt8] = [0x06, 0x00]
    static let latch: [UInt8] = [0x04, 0x00]
    static let saveSlot: [UInt8] = [0x09, 0x00]
    static let commit: [UInt8] = [0x05, 0x00]
    static let transition: [UInt8] = [0x1D, 0x03]

    /// 写会话开关，开与关发的是同一帧 `08 01`
    static func writeSession(_ dataID: UInt8 = 0x01) -> [UInt8] { [0x08, dataID] }

    /// `0E 00 64 <tempo lo> <tempo hi>`：亮度 100 + 动画速度
    static func tempo(_ value: UInt16) -> [UInt8] {
        [0x0E, 0x00, 0x64, UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    /// `1C <0–100> <mode>`：mode 01 = 全局亮度
    static func brightness(_ percent: UInt8, mode: UInt8 = 0x01) -> [UInt8] {
        [0x1C, min(percent, 100), mode]
    }

    /// 颜色帧：`<op> <组> <掩码高> <掩码中> <掩码低> <R G B> <R2 G2 B2>`
    /// 组号必须落在 `groupRange`、掩码必须是 1…0x3FFF 的真值，越界直接返回 nil（不静默截断）。
    static func color(op: UInt8, group: UInt8, mask: UInt32,
                      color: FXRGBA, color2: FXRGBA = .off) -> [UInt8]? {
        guard groupRange.contains(group) else { return nil }
        guard mask != 0, mask & ~maskLimit == 0 else { return nil }
        return [op, group,
                UInt8((mask >> 16) & 0xFF), UInt8((mask >> 8) & 0xFF), UInt8(mask & 0xFF),
                color.r, color.g, color.b, color2.r, color2.g, color2.b]
    }

    static func pad(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count <= payloadLength else { return nil }
        return bytes + Array(repeating: UInt8(0), count: payloadLength - bytes.count)
    }
}

// MARK: - v8

enum FXv8Codec {
    /// 65 字节，首字节是 Report ID 0x01
    static let payloadLength = 65
    static let reportID: UInt8 = 0x01
    static let blockStride = 15
    static let blockOffsets = [5, 20, 35, 50]

    /// `05 01 51`：chain 51 = 主键盘；FF 表示复位
    static func ready(chain: UInt8 = 0x51) -> [UInt8] {
        [reportID, 0x05, 0x01, chain]
    }

    /// `0E 01 <count> 00 <seq>`：声明本包要写几颗灯、第几包
    static func colorHeader(count: UInt8, seq: UInt8) -> [UInt8] {
        [reportID, 0x0E, count, 0x00, seq]
    }

    struct LightBlock {
        var id: UInt8
        var effect: UInt8
        var tempo: UInt8
        var duration: UInt8
        var color: FXRGBA
        var color2: FXRGBA
        var colorCount: UInt8 = 0x02
    }

    /// 一包四块，块内 13 字节，块间留 2 字节空位
    static func colorPacket(seq: UInt8, blocks: [LightBlock]) -> [UInt8]? {
        guard blocks.count <= blockOffsets.count else { return nil }
        var bytes = Array(repeating: UInt8(0x00), count: payloadLength)
        let header = colorHeader(count: UInt8(blocks.count), seq: seq)
        for (i, value) in header.enumerated() { bytes[i] = value }

        for (index, block) in blocks.enumerated() {
            let base = blockOffsets[index]
            bytes[base + 0] = block.id
            bytes[base + 1] = block.effect
            bytes[base + 2] = block.tempo
            bytes[base + 3] = 0xA5
            bytes[base + 4] = block.duration
            bytes[base + 5] = 0x0A
            bytes[base + 6] = block.color.r
            bytes[base + 7] = block.color.g
            bytes[base + 8] = block.color.b
            bytes[base + 9] = block.color2.r
            bytes[base + 10] = block.color2.g
            bytes[base + 11] = block.color2.b
            bytes[base + 12] = block.colorCount
        }
        return bytes
    }

    /// `17 <0–A>`：外置键盘亮度是 0–10，不是 0–100
    static func brightness(_ value: UInt8) -> [UInt8] {
        [reportID, 0x17, min(value, 0x0A)]
    }

    /// 0–100% → 0–0x0A；0% 视为关灯，非零最低给 1（0x17 的 0 在部分键盘等于关背光）
    static func brightnessPercent(_ percent: Int) -> UInt8 {
        if percent <= 0 { return 0x00 }
        let p = min(100, max(1, percent))
        let raw = Int((Double(0x0A) * Double(p) / 100.0).rounded(.down))
        return UInt8(min(0x0A, max(1, raw)))
    }
}

// MARK: - 场景（Mock 与真机共用同一套组包）

/// 一盏要下发的灯
struct FXSceneLight: Equatable {
    var id: UInt8
    var color: FXRGBA
    var effect: FXEffectKind = .steady
    var tempo: UInt16 = 0x00FA
}

/// 把“每盏灯的颜色/效果”编成可直接下发的报文序列。
/// Mock 设备与 IOHIDDevice 走的是同一份输出，避免“试跑通过、真机不同”的两套逻辑。
enum FXSceneBuilder {
    /// v4：动画开始 → 逐盏（选灯 + 上色）→ 全选 + 压暗 → 动画结束并播放
    static func v4(lights: [FXSceneLight], dimming: UInt8 = 0x00) -> [FXPacket] {
        guard !lights.isEmpty else { return [] }
        var packets: [FXPacket] = []
        var notes: [String] = []

        func emit(_ bytes: [UInt8]?, _ note: String) {
            guard let raw = bytes, let padded = FXv4Codec.pad(raw) else { return }
            packets.append(FXPacket(transport: .setReport, payload: padded, note: note))
        }

        emit(FXv4Codec.animation(.configStart, id: 0x0001), "动画 1 开始")
        for light in lights {
            emit(FXv4Codec.selectLights(loop: false, ids: [light.id]), "选中灯 \(light.id)")
            emit(FXv4Codec.addColor(light.color,
                                    action: light.effect.v4Action ?? 0x00,
                                    duration: 0,
                                    tempo: light.tempo),
                 "灯 \(light.id) \(light.effect.title) \(light.color.hex)")
        }
        let ids = lights.map { $0.id }
        emit(FXv4Codec.selectLights(loop: false, ids: ids), "选中全部 \(ids.count) 盏")
        emit(FXv4Codec.dim(dimming, ids: ids), "压暗 \(dimming)（0 最亮 / 0x64 全灭）")
        emit(FXv4Codec.animation(.configPlay, id: 0x0001), "动画 1 结束并播放")

        notes.append("v4 场景：\(packets.count) 帧，每帧 33 字节")
        return packets
    }

    /// v8：就绪 → 每四块一包（序号从 1 递增）→ 亮度
    static func v8(lights: [FXSceneLight], brightness: UInt8 = 0x0A) -> [FXPacket] {
        guard !lights.isEmpty else { return [] }
        var packets: [FXPacket] = []

        func emit(_ bytes: [UInt8], _ transport: FXPacket.Transport, _ note: String) {
            var payload = bytes
            if payload.count < FXv8Codec.payloadLength {
                payload += Array(repeating: UInt8(0), count: FXv8Codec.payloadLength - payload.count)
            }
            packets.append(FXPacket(transport: transport, payload: payload, note: note))
        }

        emit(FXv8Codec.ready(), .setFeature, "就绪 05 01 51")

        let chunks = stride(from: 0, to: lights.count, by: FXv8Codec.blockOffsets.count).map {
            Array(lights[$0..<min($0 + FXv8Codec.blockOffsets.count, lights.count)])
        }
        for (index, chunk) in chunks.enumerated() {
            let blocks = chunk.map {
                FXv8Codec.LightBlock(id: $0.id, effect: $0.effect.v8Opcode,
                                     tempo: UInt8(truncatingIfNeeded: $0.tempo >> 8),
                                     duration: 0x00, color: $0.color, color2: .off)
            }
            if let bytes = FXv8Codec.colorPacket(seq: UInt8(index + 1), blocks: blocks) {
                emit(bytes, .write, "上色包 \(index + 1)：\(chunk.count) 块")
            }
        }
        emit(FXv8Codec.brightness(brightness), .setFeature, "亮度 \(String(format: "%02X", min(brightness, 0x0A)))")
        return packets
    }

    /// v3：复位 → 查状态 → 开写会话 → 亮度/速度 → 逐组（颜色 + 锁存）→ 关会话 → 锁存 → 存档 → 提交
    ///
    /// 组号与掩码必须由调用方给真值（17 R4 走 `LightZone.orderedHardware.hardwareAddress`）：
    /// v3 的掩码在组间会重复，不能按「灯序号 → 位」硬算。
    static func v3(zones: [(group: UInt8, mask: UInt32, color: FXRGBA)],
                   tempo: UInt16 = 2000) -> [FXPacket] {
        guard !zones.isEmpty else { return [] }
        var packets: [FXPacket] = []

        func emit(_ bytes: [UInt8], _ note: String) {
            guard let padded = FXv3Codec.pad(bytes) else { return }
            packets.append(FXPacket(transport: .setReport, payload: padded, note: note))
        }

        emit(FXv3Codec.reset, "复位 07 04")
        emit(FXv3Codec.statusQuery, "查状态 06 00")
        emit(FXv3Codec.writeSession(), "开写会话 08 01")
        emit(FXv3Codec.tempo(tempo), "亮度 100 · 速度 \(tempo)")
        for zone in zones {
            if let frame = FXv3Codec.color(op: 0x03, group: zone.group, mask: zone.mask, color: zone.color) {
                emit(frame, String(format: "组 %02X 掩码 %06X → %@", zone.group, zone.mask, zone.color.hex))
            }
            emit(FXv3Codec.latch, "锁存")
        }
        emit(FXv3Codec.writeSession(), "关写会话 08 01")
        emit(FXv3Codec.latch, "锁存")
        emit(FXv3Codec.saveSlot, "存档 09 00")
        emit(FXv3Codec.commit, "提交 05 00")
        return packets
    }
}

// MARK: - 组包失败的显式错误

enum FXCodecError: Error, CustomStringConvertible {
    case tooManyLights(Int, limit: Int)
    case packetOverflow(Int, limit: Int)
    case sequenceExhausted

    var description: String {
        switch self {
        case .tooManyLights(let n, let limit): return "灯数 \(n) 超过单包上限 \(limit)"
        case .packetOverflow(let n, let limit): return "报文 \(n) 字节超过 \(limit) 字节"
        case .sequenceExhausted:               return "分包序号越界"
        }
    }
}
