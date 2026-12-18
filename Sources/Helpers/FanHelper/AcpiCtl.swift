//
//  AcpiCtl.swift
//  AlienMACFanHelper
//
//  经 AlienACPIProbe.kext 的 IOUserClient 调用 CPL0004 固件方法。
//  本文件只被独立 helper target 编译，不进主 App 二进制。
//
//  selector 协议（与 Kexts/AlienACPIProbe/Sources/AlienACPIProbe.cpp 对齐）：
//    0 = GOPS(0)  只读，回写 CDSP 位图
//    1 = SWUV()   toggle mux（投 SMI，需重启后由新配置引导）
//
//  链路：helper(root) → IOServiceOpen → kext UserClient → evaluateObject → 固件 SMM。
//  kext 未装入 OC / 未加载时，open 失败并给出中性提示，不影响 fan / oc 其它通路。
//

import Foundation
import IOKit

enum AcpiSelector {
    static let gops: UInt32 = 0
    static let swuv: UInt32 = 1
}

enum AcpiCtl {

    struct Result {
        var ok: Bool
        var rc: Int32
        var note: String
        var value: UInt64?
    }

    private static func openConnection() -> io_connect_t? {
        let matching = IOServiceMatching("AlienACPIProbe")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        let service = IOIteratorNext(iterator)
        if service == 0 { return nil }
        defer { IOObjectRelease(service) }

        var connection: io_connect_t = 0
        // 新 SDK（macOS 26 起）不再导入 mach_task_self() 这个函数式宏，直接用变量 mach_task_self_。
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else {
            return nil
        }
        return connection
    }

    /// 只读自检：能否打开 kext 的 IOUserClient。返回 nil 表示通路正常。
    static func availability() -> String? {
        guard let connection = openConnection() else {
            return "未找到 AlienACPIProbe kext（OC 未注入或未加载）"
        }
        IOServiceClose(connection)
        return nil
    }

    private static func call(_ selector: UInt32) -> Result {
        guard let connection = openConnection() else {
            return Result(ok: false, rc: -1, note: "未找到 AlienACPIProbe kext（OC 未注入或未加载）", value: nil)
        }
        defer { IOServiceClose(connection) }

        var output: UInt64 = 0
        var outputCount: UInt32 = 1
        let rc = IOConnectCallScalarMethod(connection, selector, nil, 0, &output, &outputCount)
        if rc == KERN_SUCCESS {
            return Result(ok: true, rc: 0, note: "", value: output)
        }
        return Result(ok: false, rc: Int32(rc), note: "kext 方法调用失败 rc=\(rc)", value: nil)
    }

    /// 只读 GOPS：返回 CDSP 位图（黑苹果下恒 0，仅作链路核对，不作模式判据）。
    static func gops() -> Result { call(AcpiSelector.gops) }

    /// toggle mux：投递 SWUV。返回值为 kext 侧记录的累计次数。
    static func swuv() -> Result { call(AcpiSelector.swuv) }
}
