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
//    独显直连在当前系统上也点不亮；标记只决定下次启动加载哪套 OC 配置，不代表独显会被驱动。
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

    var inverted: GpuMode {
        self == .integrated ? .discrete : .integrated
    }
}

final class GpuModeController: ObservableObject {

    static let shared = GpuModeController()

    private static let nvramKey = "alienmac-gpu-mode"

    /// 当前 NVRAM 里保存的期望模式；nil = 未设置（跟随固件默认）
    @Published private(set) var marked: GpuMode?
    /// F7 触发后等待用户在面板确认的目标模式；确认前不写 NVRAM
    @Published private(set) var pendingTarget: GpuMode?
    /// 已写入标记、等待下次启动由 OpenCore 加载的模式；nil = 无待重启项
    @Published private(set) var pendingReboot: GpuMode?
    /// 写入（提权 helper）进行中；期间禁用档位按钮，避免 toggle 连点
    @Published private(set) var applying: Bool = false
    /// 上次写入 / 自检的人读说明
    @Published private(set) var lastMessage: String?
    /// 写入是否需要提权（普通用户态下为 true）
    @Published private(set) var needsPrivilege = false
    /// OC 当前是否屏蔽独显（true=核显态）；nil=未检测到 OC / 未知
    @Published private(set) var ocShielded: Bool?
    /// OC 是否存在 alienmac 基线备份
    @Published private(set) var ocHasBackup: Bool?
    /// 是否检测到 OpenCore EFI
    @Published private(set) var ocDetected: Bool = false
    /// helper 自检结果逐行文本；nil = 还没跑过
    @Published private(set) var helperCheckLines: [String]?
    /// helper 自检进行中
    @Published private(set) var helperChecking = false

    private init() {
        refresh()
        // 启动时若 NVRAM 已有标记，视为「待重启由 OC 加载」状态回显；
        // macOS 26 读不出独显拓扑，不做方向回滚（见 detectActualIsDiscrete）。
        if let marked { pendingReboot = marked }
        refreshOcStatus()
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
        guard runProcess(p) == 0 else { return nil }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in out.split(separator: "\n") where line.hasPrefix(nvramKey) {
            let parts = line.split(separator: "\t")
            if let value = parts.last { return GpuMode(rawValue: String(value)) }
        }
        return nil
    }

    /// 带 3 秒超时的子进程等待，避免 nvram 卡住主线程；仅供只读读取使用。
    private static func runProcess(_ p: Process) -> Int32 {
        do { try p.run() } catch { return -1 }
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        if p.isRunning {
            p.terminate()
            return -2
        }
        return p.terminationStatus
    }

    /// 异步回读 OC 配置状态：是否屏蔽独显、是否有基线备份。
    func refreshOcStatus() {
        AdminPrivilegeBridge.shared.ocStatus { [weak self] reply in
            guard let self else { return }
            DispatchQueue.main.async {
                self.ocDetected = reply.ok
                self.ocShielded = reply.shielded
                self.ocHasBackup = reply.hasBackup
                if !reply.ok && reply.rc == -1 {
                    self.lastMessage = reply.note
                }
            }
        }
    }

    /// 跑一次 helper 自检：架构 / 身份 / SMC 通路 / kext / OC 状态逐行回报。
    /// 只读、不提权；风扇写档或显卡切换失败时先看这里，能立刻分出是签名、权限还是设备通路。
    func runHelperSelfCheck() {
        guard !helperChecking else { return }
        helperChecking = true
        AdminPrivilegeBridge.shared.selfCheck { [weak self] report in
            guard let self else { return }
            DispatchQueue.main.async {
                self.helperCheckLines = report.lines
                self.helperChecking = false
            }
        }
    }

    // MARK: - 写入
    /// F7 命中后只挂起待确认目标；确认前不写 NVRAM，避免误触 toggle 两次。
    func armPendingToggle() {
        let target = marked?.inverted ?? .integrated
        DispatchQueue.main.async {
            self.pendingTarget = target
            self.lastMessage = "已捕获 F7，下次启动可切换到 \(target.title)；请在面板确认。"
        }
    }

    /// 确认待处理目标并写入 NVRAM 标记。
    @discardableResult
    func confirmPendingToggle() -> Bool {
        guard let target = pendingTarget else { return false }
        let ok = persist(target)
        if ok {
            DispatchQueue.main.async { self.pendingTarget = nil }
        }
        return ok
    }

    /// 取消本次 F7 触发，不改动已有标记。
    func dismissPendingToggle() {
        DispatchQueue.main.async {
            self.pendingTarget = nil
            self.lastMessage = "已取消本次 F7 切换；当前标记未变更"
        }
    }

    /// 写入期望模式标记（需 root）。先改 OC 配置（重启生效），成功后写 NVRAM 记录期望。
    /// 写入进行中禁用重复下发；成功后置位 pendingReboot（待重启由 OC 加载）。
    @discardableResult
    func persist(_ mode: GpuMode) -> Bool {
        guard !applying else { return false }
        applying = true
        needsPrivilege = false
        AdminPrivilegeBridge.shared.setOc(mode: mode.rawValue) { [weak self] reply in
            guard let self else { return }
            DispatchQueue.main.async {
                if reply.ok {
                    self.ocShielded = reply.shielded
                    self.ocHasBackup = reply.hasBackup
                    self.ocDetected = true
                    // OC 配置已落盘；NVRAM 标记作为 App 内期望记录跟随写入
                    self.marked = mode
                    self.pendingTarget = nil
                    self.pendingReboot = mode
                    self.needsPrivilege = false
                    self.lastMessage = "已写入 \(mode.title)，重启后由 OpenCore 加载对应配置"
                    AdminPrivilegeBridge.shared.markGpu(mode: mode.rawValue) { _, _, _, _ in }
                } else {
                    self.needsPrivilege = true
                    self.lastMessage = "写入 OC 配置失败（需要管理员权限）：\(reply.note)"
                }
                self.applying = false
            }
        }
        return true
    }

    /// 恢复 OC 基线并清除期望标记，回到固件默认。经提权 helper 完成。
    func clear() {
        guard !applying else { return }
        applying = true
        AdminPrivilegeBridge.shared.restoreOc { [weak self] reply in
            guard let self else { return }
            DispatchQueue.main.async {
                if reply.ok {
                    self.ocShielded = reply.shielded
                    self.ocHasBackup = reply.hasBackup
                    AdminPrivilegeBridge.shared.clearGpu { _, _, _, _ in }
                    self.marked = nil
                    self.pendingReboot = nil
                    self.needsPrivilege = false
                    self.lastMessage = "已恢复 OC 基线配置并清除标记"
                } else {
                    self.needsPrivilege = true
                    self.lastMessage = "恢复 OC 基线失败（需要管理员权限）：\(reply.note)"
                }
                self.applying = false
            }
        }
    }

    // MARK: - 开机自检回滚

    /// 开机自检：标记与实际拓扑不符时回滚，避免卡在点不亮的状态。
    /// - Parameter actualIsDiscrete: 实测内屏是否挂在独显；读不出（nil）时不做回滚。
    func selfHealIfNeeded(actualIsDiscrete: Bool?) {
        guard let want = marked, let actual = actualIsDiscrete else { return }
        let wantDiscrete = (want == .discrete)
        if wantDiscrete != actual {
            let fallback: GpuMode = actual ? .discrete : .integrated
            AdminPrivilegeBridge.shared.markGpu(mode: fallback.rawValue) { [weak self] ok, _, _, note in
                guard let self else { return }
                DispatchQueue.main.async {
                    if ok {
                        self.marked = fallback
                        self.pendingReboot = fallback
                        self.lastMessage = "自检发现标记与实际不符，已回滚到 \(fallback.title)"
                    } else {
                        self.lastMessage = "自检发现标记与实际不符，但无权限回滚，请在 BIOS/OpenCore 检查：\(note)"
                    }
                }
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
