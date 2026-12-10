//
//  FXMockDevice.swift
//  AlienMAC
//
//  没有真机时用来“接住”v4 / v8 报文的模拟设备：把每一帧解回灯态，
//  同时检查包长、前导码、灯数、序号、常量位这些结构约束。
//  它只做两件事：**回读**（证明 App 想表达的灯态确实被帧带到了设备侧）
//  和**挑错**（错包不会被静默吞掉）。不解 USB、不发 HID。
//

import Foundation

// MARK: - 灯态

struct FXLightState: Equatable {
    var id: UInt8
    var effect: FXEffectKind
    var color: FXRGBA
    var color2: FXRGBA
    var dimming: UInt8 = 0
}

// MARK: - 模拟设备

/// Mock 只覆盖已经能组包的几代协议，不引用 App 的机型枚举，便于单测独立编译
enum FXMockFamily: String {
    case v3, v4, v8, mouse5A

    var title: String { rawValue }
}

final class FXMockDevice {
    let family: FXMockFamily

    private(set) var lights: [UInt8: FXLightState] = [:]
    private(set) var brightness: Int = 100
    private(set) var chain: UInt8 = 0
    private(set) var selectedLights: [UInt8] = []
    private(set) var violations: [String] = []
    private(set) var acceptedFrames: Int = 0
    private(set) var lastSequence: UInt8 = 0
    /// v3 写会话是否打开（`08 01` 开 / 同一帧关）
    private(set) var inSession = false
    /// v3 已下发但还没锁存的颜色帧数
    private(set) var unlatched = 0

    init(family: FXMockFamily) {
        self.family = family
    }

    var hasViolation: Bool { !violations.isEmpty }

    /// 原始载荷入口：USBPcap 抓回来的回读帧、或手写的边界帧可以直接喂，
    /// 不足一包时补 0 到该族载荷长度，超过则截断到一包。
    func consume(raw bytes: [UInt8]) {
        let size: Int
        switch family {
        case .v3: size = FXv3Codec.payloadLength
        case .v4: size = FXv4Codec.payloadLength
        case .v8: size = FXv8Codec.payloadLength
        default: size = bytes.count
        }
        var payload = Array(bytes.prefix(size))
        if payload.count < size { payload += Array(repeating: UInt8(0), count: size - payload.count) }
        consume(FXPacket(transport: .setReport, payload: payload, note: "raw"))
    }

    func consume(_ packet: FXPacket) {
        switch family {
        case .v3: decodeV3(packet.payload)
        case .v4: decodeV4(packet.payload)
        case .v8: decodeV8(packet.payload)
        case .mouse5A: decodeMouse5A(packet.payload)
        default: violations.append("\(family.title) 没有接入 mock 解码")
        }
    }

    private func fail(_ reason: String, packet: [UInt8]) {
        violations.append(reason + "｜" + packet.map { String(format: "%02X", $0) }.joined(separator: " "))
    }

    // MARK: v3

    /// v3 用「组号 + 24 位掩码」寻址，一帧只点亮一个组里的若干位。
    /// 17 R4 的 11 个灯区各占一个组（02…0C），所以 Mock 把**组号**当回读标识，
    /// 这样「回读灯数 = 灯区数」「逐盏颜色一致」两条比对都能落到具体灯区上。
    private func decodeV3(_ bytes: [UInt8]) {
        guard bytes.count == FXv3Codec.payloadLength else {
            return fail("v3 包长应为 \(FXv3Codec.payloadLength)（报告总长 12 含 Report ID 02），实际 \(bytes.count)", packet: bytes)
        }
        let op = bytes[0]

        switch op {
        case 0x01, 0x02, 0x03:
            guard inSession else {
                return fail("v3 颜色帧不在写会话里（缺 08 01）", packet: bytes)
            }
            let group = bytes[1]
            guard FXv3Codec.groupRange.contains(group) else {
                return fail("v3 组号 \(group) 超出 \(FXv3Codec.groupRange.lowerBound)…\(FXv3Codec.groupRange.upperBound)", packet: bytes)
            }
            let mask = UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 8 | UInt32(bytes[4])
            guard mask != 0 else {
                return fail("v3 组 \(group) 掩码为 0，点不亮任何灯", packet: bytes)
            }
            guard mask & ~FXv3Codec.maskLimit == 0 else {
                return fail(String(format: "v3 组 %02X 掩码 %06X 超出 17 R4 的灯位范围", group, mask), packet: bytes)
            }
            let color = FXRGBA(r: bytes[5], g: bytes[6], b: bytes[7])
            let color2 = FXRGBA(r: bytes[8], g: bytes[9], b: bytes[10])
            // 操作码：1 渐变/呼吸（看副色）、2 脉冲、3 常亮
            let effect: FXEffectKind = op == 0x02 ? .pulse
                : (op == 0x01 ? (color2 == .off ? .breathing : .morph) : .steady)
            lights[group] = FXLightState(id: group, effect: effect, color: color,
                                         color2: color2, dimming: lights[group]?.dimming ?? 0)
            if !selectedLights.contains(group) { selectedLights.append(group) }
            unlatched += 1
            acceptedFrames += 1

        case 0x04:      // 锁存：每帧颜色后跟一条；收尾关会话后还会补一条空锁存（AWCC 原样）
            unlatched = 0
            acceptedFrames += 1

        case 0x05, 0x06, 0x09, 0x1D:
            acceptedFrames += 1

        case 0x07:      // 复位
            guard bytes[1] == 0x04 else {
                return fail("v3 复位第三字节应为 04，实际 \(String(format: "%02X", bytes[1]))", packet: bytes)
            }
            inSession = false
            unlatched = 0
            lights.removeAll()
            selectedLights.removeAll()
            acceptedFrames += 1

        case 0x08:      // 写会话开关：开与关是同一帧 08 01
            guard bytes[1] == 0x00 || bytes[1] == 0x01 else {
                return fail("v3 写会话 DataID 应为 00/01，实际 \(String(format: "%02X", bytes[1]))", packet: bytes)
            }
            inSession.toggle()
            acceptedFrames += 1

        case 0x0E:      // 亮度/速度前置帧
            guard bytes[2] == 0x64 else {
                return fail("v3 亮度前置帧的亮度应为 64（100%），实际 \(String(format: "%02X", bytes[2]))", packet: bytes)
            }
            brightness = 100
            acceptedFrames += 1

        case 0x1C:      // 亮度
            guard bytes[1] <= 100 else {
                return fail("v3 亮度 \(bytes[1]) 超出 0…100", packet: bytes)
            }
            brightness = Int(bytes[1])
            acceptedFrames += 1

        default:
            fail("v3 未知命令 \(String(format: "%02X", op))", packet: bytes)
        }
    }

    // MARK: v4

    private func decodeV4(_ bytes: [UInt8]) {
        guard bytes.count == FXv4Codec.payloadLength else {
            return fail("v4 包长应为 \(FXv4Codec.payloadLength)，实际 \(bytes.count)", packet: bytes)
        }
        guard bytes[0] == 0x03 else {
            return fail("v4 前导码应为 03，实际 \(String(format: "%02X", bytes[0]))", packet: bytes)
        }

        switch bytes[1] {
        case 0x21:
            let kind = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
            let animID = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
            if kind == 0x0001 { lights.removeAll(); selectedLights.removeAll() }
            acceptedFrames += 1
            _ = animID

        case 0x23:
            let count = Int(UInt16(bytes[3]) << 8 | UInt16(bytes[4]))
            let ids = Array(bytes[5..<(5 + count)])
            guard count > 0, 5 + count <= bytes.count else {
                return fail("v4 选灯数量 \(count) 与报文长度不符", packet: bytes)
            }
            selectedLights = ids
            for id in ids where lights[id] == nil {
                lights[id] = FXLightState(id: id, effect: .steady, color: .off, color2: .off)
            }
            acceptedFrames += 1

        case 0x24:
            let action = bytes[2]
            let tempo = UInt16(bytes[5]) << 8 | UInt16(bytes[6])
            let color = FXRGBA(r: bytes[7], g: bytes[8], b: bytes[9])
            let effect: FXEffectKind = action == 0x01 ? .pulse : (action == 0x02 ? .morph : .steady)
            guard !selectedLights.isEmpty else {
                return fail("v4 上色前没有选灯（缺 03 23）", packet: bytes)
            }
            for id in selectedLights {
                lights[id] = FXLightState(id: id, effect: effect, color: color,
                                          color2: .off, dimming: lights[id]?.dimming ?? 0)
            }
            acceptedFrames += 1
            _ = tempo

        case 0x26:
            let dimming = min(bytes[2], 0x64)
            let count = Int(UInt16(bytes[3]) << 8 | UInt16(bytes[4]))
            guard count > 0, 5 + count <= bytes.count else {
                return fail("v4 亮度灯数 \(count) 与报文长度不符", packet: bytes)
            }
            for id in bytes[5..<(5 + count)] {
                lights[id, default: FXLightState(id: id, effect: .steady, color: .off, color2: .off)].dimming = dimming
            }
            // dim 是压暗量：0 = 最亮，0x64 = 全灭
            brightness = 100 - Int(dimming)
            acceptedFrames += 1

        case 0x27:
            let color = FXRGBA(r: bytes[2], g: bytes[3], b: bytes[4])
            let count = Int(bytes[6])
            guard bytes[5] == 0x00 else {
                return fail("v4 单色快写第 6 字节应为 00", packet: bytes)
            }
            guard count > 0, 7 + count <= bytes.count else {
                return fail("v4 单色快写灯数 \(count) 与报文长度不符", packet: bytes)
            }
            for id in bytes[7..<(7 + count)] {
                lights[id, default: FXLightState(id: id, effect: .steady, color: .off, color2: .off)].color = color
            }
            acceptedFrames += 1

        default:
            fail("v4 未知命令 \(String(format: "%02X", bytes[1]))", packet: bytes)
        }
    }

    // MARK: v8

    private func decodeV8(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else {
            return fail("v8 空帧", packet: bytes)
        }
        guard bytes[0] == FXv8Codec.reportID else {
            return fail("v8 Report ID 应为 01，实际 \(String(format: "%02X", bytes[0]))", packet: bytes)
        }

        switch bytes[1] {
        case 0x05:      // 就绪握手：4 字节短帧，真机 HID 定长 65B，尾部允许补零
            guard bytes.count >= 4 else {
                return fail("v8 就绪帧至少 4 字节，实际 \(bytes.count)", packet: bytes)
            }
            guard bytes[2] == 0x01 else {
                return fail("v8 就绪帧第 3 字节应为 01", packet: bytes)
            }
            guard bytes.dropFirst(4).allSatisfy({ $0 == 0x00 }) else {
                return fail("v8 就绪帧第 4 字节后应为补零", packet: bytes)
            }
            chain = bytes[3]
            acceptedFrames += 1

        case 0x17:      // 亮度：3 字节短帧，尾部允许补零
            guard bytes.count >= 3 else {
                return fail("v8 亮度帧至少 3 字节，实际 \(bytes.count)", packet: bytes)
            }
            guard bytes.dropFirst(3).allSatisfy({ $0 == 0x00 }) else {
                return fail("v8 亮度帧第 3 字节后应为补零", packet: bytes)
            }
            let value = min(bytes[2], 0x0A)
            brightness = Int(value) * 10
            acceptedFrames += 1

        case 0x0E:
            guard bytes.count == FXv8Codec.payloadLength else {
                return fail("v8 颜色包应为 \(FXv8Codec.payloadLength) 字节，实际 \(bytes.count)", packet: bytes)
            }
            let count = Int(bytes[2])
            let seq = bytes[4]
            guard bytes[3] == 0x00 else {
                return fail("v8 上色头第 4 字节应为 00", packet: bytes)
            }
            guard count > 0, count <= FXv8Codec.blockOffsets.count else {
                return fail("v8 一包最多 \(FXv8Codec.blockOffsets.count) 块，实际 \(count)", packet: bytes)
            }
            if lastSequence != 0, seq != lastSequence + 1 {
                fail("v8 分包序号跳变：上一包 \(lastSequence)，本包 \(seq)", packet: bytes)
            }
            lastSequence = seq

            for index in 0..<count {
                let base = FXv8Codec.blockOffsets[index]
                guard bytes[base + 3] == 0xA5 else {
                    return fail("v8 块 \(index) 的常量位应为 A5，实际 \(String(format: "%02X", bytes[base + 3]))", packet: bytes)
                }
                let id = bytes[base]
                let opcode = bytes[base + 1]
                let color = FXRGBA(r: bytes[base + 6], g: bytes[base + 7], b: bytes[base + 8])
                let color2 = FXRGBA(r: bytes[base + 9], g: bytes[base + 10], b: bytes[base + 11])
                let effect = FXEffectKind.allCases.first { $0.v8Opcode == opcode }
                guard let effect = effect else {
                    return fail("v8 块 \(index) 效果码 \(String(format: "%02X", opcode)) 未知", packet: bytes)
                }
                lights[id] = FXLightState(id: id, effect: effect, color: color,
                                          color2: color2, dimming: lights[id]?.dimming ?? 0)
            }
            selectedLights = Array(lights.keys).sorted()
            acceptedFrames += 1

        default:
            fail("v8 未知命令 \(String(format: "%02X", bytes[1]))", packet: bytes)
        }
    }

    // MARK: 鼠标 0x5A

    /// 鼠标族 64 字节 Output Report：`[len][0x5A][cmd][sub][data…][0xA5]`，尾部补 0。
    /// 回读只挑结构问题：长度字节、5A 头、A5 尾三者必须自洽，不解宏/DPI 语义。
    private func decodeMouse5A(_ bytes: [UInt8]) {
        guard bytes.count == FXMouseCodec.defaultPayloadLength else {
            return fail("鼠标 0x5A 帧应为 \(FXMouseCodec.defaultPayloadLength) 字节，实际 \(bytes.count)", packet: bytes)
        }
        let length = Int(bytes[0])
        guard bytes[1] == 0x5A else {
            return fail("鼠标 0x5A 帧第二字节应为 5A，实际 \(String(format: "%02X", bytes[1]))", packet: bytes)
        }
        // body = index 1 … 长度字节定位的 A5 之前；len = body.count + 1
        let bodyEnd = length
        guard length >= 2, bodyEnd < bytes.count, bytes[bodyEnd] == FXMouseCodec.terminator else {
            return fail("鼠标 0x5A 长度字节 \(length) 与载荷结束位置不符", packet: bytes)
        }
        let cmd = bytes[2]
        guard cmd != 0 else { return fail("鼠标 0x5A 命令字节为 0", packet: bytes) }
        acceptedFrames += 1
    }
}

// MARK: - 试跑场景

struct FXMockRunResult {
    let family: FXMockFamily
    let packets: [FXPacket]
    let lights: [FXLightState]
    let brightness: Int
    let violations: [String]
    let notes: [String]

    var passed: Bool { violations.isEmpty }
}

extension FXMockRunResult: Identifiable {
    var id: String { family.rawValue }
}

enum FXMockScenario {
    /// v3：按真机灯表（17 R4 的 11 个组）逐组上色，组号/掩码必须是抓包真值
    static func runV3(zones: [(group: UInt8, mask: UInt32, color: FXRGBA)]) -> FXMockRunResult {
        let device = FXMockDevice(family: .v3)
        let packets = FXSceneBuilder.v3(zones: zones)
        packets.forEach { device.consume($0) }

        let notes = ["12 字节含 Report ID 02，载荷 11 字节",
                     "一帧一个组：<op> <组> <掩码 3 字节> <R G B> <R2 G2 B2>",
                     "颜色帧必须在 08 01 写会话内，且每帧后跟 04 00 锁存",
                     "首字节 03 常亮 / 02 脉冲 / 01 渐变呼吸"]

        return FXMockRunResult(family: .v3, packets: packets,
                               lights: device.lights.values.sorted { $0.id < $1.id },
                               brightness: device.brightness,
                               violations: device.violations, notes: notes)
    }

    /// v4：四段灯区各上一色，组包完全走 FXSceneBuilder（与真机下发同一份逻辑）
    static func runV4() -> FXMockRunResult {
        let device = FXMockDevice(family: .v4)
        let zones: [(UInt8, FXRGBA)] = [
            (0x00, FXRGBA(r: 0x00, g: 0xC8, b: 0x50)),
            (0x01, FXRGBA(r: 0x00, g: 0x82, b: 0xFF)),
            (0x02, FXRGBA(r: 0xC8, g: 0x32, b: 0xFF)),
            (0x03, FXRGBA(r: 0xFF, g: 0x64, b: 0x00)),
        ]
        let packets = FXSceneBuilder.v4(lights: zones.map { FXSceneLight(id: $0.0, color: $0.1) },
                                        dimming: 0x00)
        packets.forEach { device.consume($0) }

        let notes = ["33 字节无 Report ID，SET_REPORT wValue 0x0202",
                     "选灯传的是 LightID 序号，不是 v3 的位掩码",
                     "亮度是压暗量：dim=0 最亮、dim=0x64 全灭"]

        return FXMockRunResult(family: .v4, packets: packets,
                               lights: device.lights.values.sorted { $0.id < $1.id },
                               brightness: device.brightness,
                               violations: device.violations, notes: notes)
    }

    /// v8：五颗键，一包四块 + 一包一块，同样走 FXSceneBuilder
    static func runV8() -> FXMockRunResult {
        let device = FXMockDevice(family: .v8)
        let keys: [(UInt8, FXRGBA)] = [
            (0x01, FXRGBA(r: 0xFF, g: 0x00, b: 0xD9)),
            (0x02, FXRGBA(r: 0x00, g: 0x82, b: 0xFF)),
            (0x03, FXRGBA(r: 0x00, g: 0xC8, b: 0x50)),
            (0x04, FXRGBA(r: 0xFF, g: 0xC8, b: 0x00)),
            (0x05, FXRGBA(r: 0xC8, g: 0x32, b: 0xFF)),
        ]
        let packets = FXSceneBuilder.v8(lights: keys.map { FXSceneLight(id: $0.0, color: $0.1) },
                                        brightness: 0x0A)
        packets.forEach { device.consume($0) }

        let notes = ["65 字节，Report ID 01 在第一字节",
                     "块落在 5/20/35/50，步长 15，块内第 4 字节恒 A5",
                     "一包最多四块，五颗键要拆两包，序号从 1 递增"]

        return FXMockRunResult(family: .v8, packets: packets,
                               lights: device.lights.values.sorted { $0.id < $1.id },
                               brightness: device.brightness,
                               violations: device.violations, notes: notes)
    }

    static func run(family: FXMockFamily, v3Zones: [(group: UInt8, mask: UInt32, color: FXRGBA)] = []) -> FXMockRunResult? {
        switch family {
        case .v3: return v3Zones.isEmpty ? nil : runV3(zones: v3Zones)
        case .v4: return runV4()
        case .v8: return runV8()
        default: return nil
        }
    }
}
