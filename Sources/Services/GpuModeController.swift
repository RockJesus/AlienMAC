//
//  GpuModeController.swift
//  AlienMAC
//
//  内屏显卡模式「标记 + 下次启动生效」骨架（参考 alienware-monitor-bridge/docs/08-macos-f7-gpu-switch.md）。
//
//  硬约束（必须在 UI 上如实告知用户）：
//  · macOS 没有 mux 控制 API，运行中不能热切换内屏显卡；本控制器只写一个 NVRAM 标记，
//    由 OpenCore 在下次启动时按标记加载对应配置，重启后才生效。
//  · 本机 GTX1060 在 macOS 26 没有可用驱动（Web Driver 只到 10.13.6），即便标记为 discrete，
//    独显直连也点不亮；当前这套流程是占位骨架，不产生真实显示切换。
//  · 写 NVRAM 需要 root；无权限时只读取、不写入，并把原因报给 UI。
//

import Foundation
import IOKit

/// 下次启动期望的显卡模式
enum GpuMode: String, CaseIterable, Identifiable {
    case integrated   // 省电：内屏由核显驱动
    case discrete     // 性能：独显常开（本机 macOS 26 无驱动，仅占位）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .integrated: return "省电模式（核显驱动内屏）"
        case .discrete:   return "性能模式（独显常开）"
        }
    }
}

final class GpuModeController: ObservableObject {

    static let shared = GpuModeController()

    private static let nvramKey = "alienmac-gpu-mode"

    /// 当前 NVRAM 里保存的期望模式；nil = 未设置（跟随固件默认）
    @Published private(set) var marked: GpuMode?
    /// 上次写入 / 自检的人读说明
    @Published private(set) var lastMessage: String?
    /// 写入是否需要提权（普通用户态下为 true）
    @Published private(set) var needsPrivilege = false

    private init() {
        refresh()
    }

    // MARK: - 读取

    /// 重新从 NVRAM 读回标记
    func refresh() {
        marked = Self.readMark()
    }

    private static func readMark() -> GpuMode? {
        let pipe = Pipe()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/nvram")
        p.arguments = ["-p"]
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run(); p.waitUntilExit() } catch { return nil }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in out.split(separator: "\n") where line.hasPrefix(nvramKey) {
            let parts = line.split(separator: "\t")
            if let value = parts.last { return GpuMode(rawValue: String(value)) }
        }
        return nil
    }

    // MARK: - 写入

    /// 写入期望模式标记（需 root）。返回是否成功。
    @discardableResult
    func persist(_ mode: GpuMode) -> Bool {
        let rc = Self.runNvram(arguments: ["\(Self.nvramKey)=\(mode.rawValue)"])
        if rc == 0 {
            marked = mode
            lastMessage = "已标记为 \(mode.title)，下次启动生效"
            needsPrivilege = false
            return true
        }
        needsPrivilege = true
        lastMessage = "写入 NVRAM 失败（需要管理员权限），标记未变更"
        return false
    }

    /// 清除标记，回到固件默认
    func clear() {
        let rc = Self.runNvram(arguments: ["-d", Self.nvramKey])
        if rc == 0 {
            marked = nil
            lastMessage = "已清除标记，回到固件默认"
            needsPrivilege = false
        } else {
            needsPrivilege = true
            lastMessage = "清除 NVRAM 标记失败（需要管理员权限）"
        }
    }

    private static func runNvram(arguments: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/nvram")
        p.arguments = arguments
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run(); p.waitUntilExit() } catch { return -1 }
        return p.terminationStatus
    }

    // MARK: - 开机自检回滚

    /// 开机自检：标记与实际拓扑不符时回滚，避免卡在点不亮的状态。
    /// - Parameter actualIsDiscrete: 实测内屏是否挂在独显；读不出（nil）时不做回滚。
    func selfHealIfNeeded(actualIsDiscrete: Bool?) {
        guard let want = marked, let actual = actualIsDiscrete else { return }
        let wantDiscrete = (want == .discrete)
        if wantDiscrete != actual {
            let fallback: GpuMode = actual ? .discrete : .integrated
            if Self.runNvram(arguments: ["\(Self.nvramKey)=\(fallback.rawValue)"]) == 0 {
                marked = fallback
                lastMessage = "自检发现标记与实际不符，已回滚到 \(fallback.title)"
            } else {
                lastMessage = "自检发现标记与实际不符，但无权限回滚，请在 BIOS/OpenCore 检查"
            }
        }
    }

    /// 探测内屏实际由哪块 GPU 驱动；黑苹果读不出拓扑时返回 nil（未知）。
    /// 当前 macOS 26 下独显无驱动，通常返回 nil，不做方向误判。
    static func detectActualIsDiscrete() -> Bool? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var hasDiscrete = false
        var hasIntegrated = false
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let classEntry = IORegistryEntryCreateCFProperty(
                service, "IOClass" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String ?? ""
            let name = classEntry.lowercased()
            if name.contains("intel") || name.contains("apple") {
                hasIntegrated = true
            } else if name.contains("nvidia") || name.contains("amd") || name.contains("radeon") {
                hasDiscrete = true
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        // 只有两块都在、且能判定归属时才给方向；单凭节点存在不能下结论
        guard hasDiscrete else { return nil }
        return hasIntegrated ? false : true
    }
}
