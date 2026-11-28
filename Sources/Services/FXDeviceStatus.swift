//
//  FXDeviceStatus.swift
//  AlienMAC
//
//  控制器状态码与"等就绪"策略（v2.8.3）。
//
//  来源：Windows 侧反编译 AlienFX.Communication.PID0x530.dll（4.8.23.0）得到的
//  GET_STATUS 返回码表。设备的 12 字节 input report 首字节就是状态码：
//    0x10 Ready / 0x11 Busy / 0x12 UnsupportedCommand
//    0x98 NoFirmwarePresent / 0x99 Error / 0xF0 WaitingForPowerState
//
//  以前是发完 02 06 再硬等 80 ms 就灌帧；设备还在 Busy 或等电源状态时会静默丢帧。
//  现在按码表轮询到 Ready，读不通或超时则退回原来的定时等待——只加信息，不阻断下发。
//

import Foundation

enum FXDeviceStatus: UInt8, CaseIterable {
    case ready = 0x10
    case busy = 0x11
    case unsupportedCommand = 0x12
    case noFirmwarePresent = 0x98
    case error = 0x99
    case waitingForPowerState = 0xF0

    var title: String {
        switch self {
        case .ready:                 return "Ready"
        case .busy:                  return "Busy"
        case .unsupportedCommand:    return "UnsupportedCommand"
        case .noFirmwarePresent:     return "NoFirmwarePresent"
        case .error:                 return "Error"
        case .waitingForPowerState:  return "WaitingForPowerState"
        }
    }

    var codeText: String { String(format: "0x%02X", rawValue) }

    var isReady: Bool { self == .ready }

    /// 设备自己会恢复的两种状态：值得继续等
    var isRetryable: Bool {
        self == .busy || self == .waitingForPowerState
    }

    /// 设备明确说这条命令不行 / 没固件 / 报错：等也等不来
    var isTerminal: Bool {
        self == .unsupportedCommand || self == .noFirmwarePresent || self == .error
    }

    var advice: String {
        switch self {
        case .ready:                return "控制器就绪"
        case .busy:                 return "控制器在忙，稍等再发"
        case .unsupportedCommand:   return "设备不认这条命令（报文或命令字对不上）"
        case .noFirmwarePresent:    return "控制器里没有固件"
        case .error:                return "控制器报错"
        case .waitingForPowerState: return "等电源状态（刚开机 / 刚唤醒常见）"
        }
    }

    /// 供日志用的一行：已知码给名字，未知码原样打出来
    static func describe(_ raw: UInt8) -> String {
        guard let status = FXDeviceStatus(rawValue: raw) else {
            return String(format: "0x%02X（未知状态码）", raw)
        }
        return "\(status.codeText) \(status.title)（\(status.advice)）"
    }
}

/// 一轮轮询之后的结论
enum FXReadyDecision: Equatable {
    /// 设备回报 Ready，可以灌帧
    case ready
    /// 设备在忙 / 等电源，继续轮询
    case wait
    /// 不再等：读不通、超时、或者设备报了一个等不来的状态——照常下发，但把原因说清楚
    case proceed(String)

    var isReady: Bool { self == .ready }
}

enum FXReadyPolicy {
    /// 最久等多久（反编译源码里是 2 s）
    static let timeout: Double = 2.0
    /// 两次轮询之间
    static let interval: Double = 0.02

    /// - Parameters:
    ///   - raw: input report 首字节；nil 表示没读到（GetReport 失败或返回空）
    ///   - elapsed: 已经等了多久（秒）
    static func decide(raw: UInt8?, elapsed: Double, timeout: Double = timeout) -> FXReadyDecision {
        // 0x00 不是有效状态码：设备没回或读到了空包
        guard let raw, raw != 0 else {
            return .proceed("状态读回不可用，按定时等待继续")
        }
        guard let status = FXDeviceStatus(rawValue: raw) else {
            // 码表之外的字节：不拿它决定节奏，免得白等两秒
            return .proceed("设备回报未知状态 \(String(format: "0x%02X", raw))，照常下发")
        }
        if status.isReady { return .ready }
        if status.isRetryable {
            return elapsed >= timeout
                ? .proceed(String(format: "等了 %.0f ms 仍是 %@（%@），照常下发", timeout * 1000, status.codeText, status.title))
                : .wait
        }
        // 等不来的状态：不再耗时间
        return .proceed("设备回报 \(status.codeText) \(status.title)（\(status.advice)），照常下发并留意灯是否变化")
    }

    /// 成功等到 Ready 时的一行日志（含等了多久，便于判断设备是不是变慢了）
    static func readySummary(waited: Double) -> String {
        let ms = Int((waited * 1000).rounded())
        return ms <= 1 ? "控制器就绪" : "控制器就绪（等了 \(ms) ms）"
    }
}

/// 固件版本：GET_VERSION 返回的前 8 字节是 ASCII 版本串
enum FXFirmwareVersion {
    static let fieldLength = 8

    /// 只接受"8 字节内、可打印 ASCII、至少含一个数字"的串；读回垃圾就返回 nil，不硬编一个假的
    static func decode(_ bytes: [UInt8]) -> String? {
        var chars: [Character] = []
        for byte in bytes.prefix(fieldLength) {
            if byte == 0 { break }
            guard byte >= 0x20, byte < 0x7F else { return nil }
            chars.append(Character(UnicodeScalar(byte)))
        }
        let text = String(chars).trimmingCharacters(in: .whitespaces)
        guard text.count >= 2, text.contains(where: { $0.isNumber }) else { return nil }
        return text
    }
}
