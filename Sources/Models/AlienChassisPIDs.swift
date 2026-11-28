//
//  AlienChassisPIDs.swift
//  AlienMAC
//
//  AWCC 4.x 的机身/外设 PID 族表
//
//  来源：Windows 版 AWCC 4.8.23 安装目录里的 AlienFX.Communication.PID0x5xx.dll
//  与 AlienLabs.MasterIOBoard.Communication.PID0x5xx.dll，按程序集一一对应。
//  DeviceDiscovery 只认 VID 0x187C（Alienware）与 0x0955（NVIDIA / Graphics Amplifier），
//  认不出 PID 时退回 Generic / Unsupported 两套兜底资源 —— 这里照同一条规则实现。
//
//  传输方式分两派：
//  - HID 直连：模块自己拼报文，直接往 HID 设备写；
//  - remoting：模块只是 .NET remoting 客户端，真正的 IO 在 MasterIOBoard 层
//    （Windows 上走 tcp://localhost:45520），macOS 没有这一层，只能自己开 HID 设备。
//

import Foundation

/// 一个 PID 模块的能力位
enum AlienChassisCapability: String, CaseIterable {
    case light = "灯光"
    case brightness = "亮度"
    case keypad = "小键盘"
    case onboardStore = "板载存档"
    case firmwareUpdate = "固件升级"
    case connection = "连接管理"
    case lowLevel = "底层通道"
}

/// PID 模块属于哪一类
enum AlienChassisKind: String {
    case chassis = "机身灯控"
    case mouse = "鼠标"
    case keyboard = "键盘"
    case ioBoard = "IOBoard 底层"
}

/// PID 模块的传输方式
enum AlienChassisTransport: String {
    case hid = "HID 直连"
    case remoting = "remoting→IOBoard"
}

struct AlienChassisPID: Identifiable, Hashable {
    var pid: UInt16
    var kind: AlienChassisKind
    var transport: AlienChassisTransport
    var capabilities: [AlienChassisCapability]
    /// 模块大小（KB），用来区分「自带报文拼装」的大模块与「只做转发」的小模块
    var moduleKB: Int
    var note: String = ""

    var id: UInt16 { pid }

    var pidText: String { String(format: "0x%04X", pid) }

    var capabilityText: String {
        capabilities.map(\.rawValue).joined(separator: "/")
    }

    var summary: String {
        "\(pidText) · \(kind.rawValue) · \(transport.rawValue) · \(capabilityText)"
    }
}

enum AlienChassisPIDs {

    /// AWCC 4.8 里实际存在的 PID 模块
    static let all: [AlienChassisPID] = [
        .init(pid: 0x0511, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 38),
        .init(pid: 0x0512, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 37),
        .init(pid: 0x0513, kind: .chassis, transport: .remoting, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 21),
        .init(pid: 0x0514, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 38),
        .init(pid: 0x0515, kind: .mouse, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 29,
              note: "灯效在 if#2，板载存储在 if#3"),
        .init(pid: 0x0516, kind: .keyboard, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 29,
              note: "灯效在 if#2，板载存储在 if#3"),
        .init(pid: 0x0518, kind: .chassis, transport: .remoting, capabilities: [.light, .keypad, .onboardStore, .firmwareUpdate, .connection], moduleKB: 21),
        .init(pid: 0x0520, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 38),
        .init(pid: 0x0521, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 38),
        .init(pid: 0x0522, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 38),
        .init(pid: 0x0523, kind: .chassis, transport: .remoting, capabilities: [.light, .keypad, .onboardStore, .firmwareUpdate, .connection], moduleKB: 22),
        .init(pid: 0x0524, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 38),
        .init(pid: 0x0525, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 38),
        .init(pid: 0x0526, kind: .chassis, transport: .hid, capabilities: [.light, .onboardStore, .firmwareUpdate, .connection], moduleKB: 41),
        .init(pid: 0x0528, kind: .ioBoard, transport: .remoting, capabilities: [.lowLevel], moduleKB: 32,
              note: "只在 MasterIOBoard 层出现，没有对应 AlienFX 模块"),
        .init(pid: 0x0529, kind: .chassis, transport: .remoting, capabilities: [.light, .brightness, .onboardStore, .firmwareUpdate, .connection], moduleKB: 22),
        .init(pid: 0x0530, kind: .chassis, transport: .remoting, capabilities: [.light, .brightness, .keypad, .onboardStore, .firmwareUpdate, .connection], moduleKB: 32,
              note: "17 R4 = 0x0530：本 App 唯一经过真机验证的 PID")
    ]

    static func info(pid: UInt16) -> AlienChassisPID? {
        all.first { $0.pid == pid }
    }

    static func info(pid: Int) -> AlienChassisPID? {
        guard pid >= 0, pid <= 0xFFFF else { return nil }
        return info(pid: UInt16(pid))
    }

    /// 是不是机身灯控（含 0x0530 这些老 PID）
    static func isChassisLighting(pid: Int) -> Bool {
        info(pid: pid)?.kind == .chassis
    }

    /// 是不是走外设面板的设备（鼠标/键盘）
    static func isPeripheral(pid: Int) -> Bool {
        guard let kind = info(pid: pid)?.kind else { return false }
        return kind == .mouse || kind == .keyboard
    }

    /// 外设面板里的那一族：VID 0x187C 且落在机身/外设 PID 表里，就算「机身内置」
    static func isBuiltInLighting(vendorID: Int, productID: Int) -> Bool {
        guard vendorID == 0x187C else { return false }
        guard let info = info(pid: productID) else { return false }
        return info.kind == .chassis
    }

    /// 未收录 PID 的兜底说明（对应 AWCC 的 Generic / Unsupported 两套资源）
    static func fallbackNote(vendorID: Int, productID: Int) -> String {
        let vidText = String(format: "%04X", vendorID)
        let pidText = String(format: "%04X", productID)
        if vendorID == 0x187C {
            return "VID \(vidText) 是 Alienware，但 PID \(pidText) 未收录（AWCC 里也没有对应模块），按 Generic 兜底：先识别、不硬控"
        }
        if vendorID == 0x0955 {
            return "VID \(vidText) 是 NVIDIA（Graphics Amplifier），PID \(pidText)，本 App 不做灯光控制"
        }
        return "VID \(vidText):\(pidText) 不在 Alienware 灯控清单里，按 Unsupported 兜底"
    }
}
