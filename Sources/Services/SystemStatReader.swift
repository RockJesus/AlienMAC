//
//  SystemStatReader.swift
//  AlienMAC
//
//  iStat Menus 里属于「系统运行状态」、但既不在 SMC 也不在电池节点的几项：
//  CPU 占用（总 + 每核）、网络上下行速率、进程占用 Top、运行时间/机型/系统版本。
//  全部走用户态公开接口（host_processor_info / getifaddrs / proc_pidinfo / sysctl），
//  读不到就不出数，不补 0。速率与 CPU 占用都依赖两次采样差分，首拍只建基线。
//

import Foundation
import AppKit
import Darwin

/// 单个进程的占用快照
struct ProcStat: Identifiable {
    let pid: Int
    let name: String
    /// 两次采样间的 CPU 占用，相对单核 0–100%
    let cpuPercent: Double
    /// 常驻内存 MB
    let memoryMB: Double
    var id: Int { pid }
}

/// 一次系统状态快照
struct SystemStat {
    /// 总占用三块：用户态 / 内核态 / 空闲，0–100
    var cpuUser: Double?
    var cpuSys: Double?
    var cpuIdle: Double?
    /// 每核繁忙占比 0–100
    var perCore: [Double] = []
    /// 网络上下行字节速率 B/s
    var netUp: Double = 0
    var netDown: Double = 0
    var topProcesses: [ProcStat] = []
    var uptimeText: String?
    var model: String?
    var macosVersion: String?
    /// 各路温度里的最高值 °C（CPU/GPU/内存邻近等）
    var maxTemp: Double?
    /// 内存占用 0–100%
    var memoryUsedPercent: Double?
    /// 内核内存压力等级：1 正常 / 2 偏高 / 4 紧张，读不到为 nil
    var memoryPressure: Int?
    /// 电池电量 0–100，台式机/无电池为 nil
    var batteryPercent: Int?
    var batteryCharging: Bool = false
}

final class SystemStatReader {
    static let shared = SystemStatReader()
    private init() {}

    private let lock = NSLock()

    private struct CpuSample {
        var user: UInt64
        var system: UInt64
        var idle: UInt64
        var nice: UInt64
        var busy: [UInt64]
        var total: [UInt64]
    }
    private struct NetSample { var up: UInt64, down: UInt64, at: Date }

    private var prevCpu: CpuSample?
    private var prevNet: NetSample?
    private var prevProc: [Int: (user: UInt64, system: UInt64)] = [:]
    private var prevProcTime: Date?

    /// 电池走 pmset 子进程，15 秒缓存一次，避免菜单栏 2.5s 轮询反复 fork。
    /// 缓存由独立锁保护；子进程在后台队列执行，绝不在采样锁内等待。
    private let batteryLock = NSLock()
    private var cachedBattery: (percent: Int?, charging: Bool, at: Date)?
    private var batteryRefreshInFlight = false
    private let batteryQueue = DispatchQueue(label: "com.alienmac.systemstat.battery", qos: .utility)

    /// 取一次快照。面板与菜单栏都会调，内部加锁避免基线互相污染。
    func snapshot() -> SystemStat {
        lock.lock()
        defer { lock.unlock() }
        var stat = SystemStat()
        fillCpu(&stat)
        fillNet(&stat)
        fillProcesses(&stat)
        fillSystem(&stat)
        fillExtra(&stat)
        return stat
    }

    // MARK: - CPU 占用

    private func fillCpu(_ stat: inout SystemStat) {
        var numCpu: natural_t = 0
        var info: processor_info_array_t?
        var numMsg: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                     &numCpu, &info, &numMsg)
        guard kr == KERN_SUCCESS, let info else { return }
        defer {
            let byteCount = vm_size_t(numMsg * UInt32(MemoryLayout<integer_t>.size))
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
        }

        var user: UInt64 = 0, system: UInt64 = 0, idle: UInt64 = 0, nice: UInt64 = 0
        var busy: [UInt64] = []
        var total: [UInt64] = []
        let cores = Int(numCpu)
        let stateWidth = Int(CPU_STATE_MAX)

        for i in 0..<cores {
            let base = stateWidth * i
            let u = UInt64(info[base + Int(CPU_STATE_USER)])
            let s = UInt64(info[base + Int(CPU_STATE_SYSTEM)])
            let id = UInt64(info[base + Int(CPU_STATE_IDLE)])
            let n = UInt64(info[base + Int(CPU_STATE_NICE)])
            user += u; system += s; idle += id; nice += n
            busy.append(u + s + n)
            total.append(u + s + id + n)
        }

        if let prev = prevCpu {
            let dUser = user &- prev.user
            let dSys = system &- prev.system
            let dIdle = idle &- prev.idle
            let dNice = nice &- prev.nice
            let totalDelta = dUser + dSys + dIdle + dNice
            if totalDelta > 0 {
                stat.cpuUser = 100 * Double(dUser) / Double(totalDelta)
                stat.cpuSys = 100 * Double(dSys) / Double(totalDelta)
                stat.cpuIdle = 100 * Double(dIdle) / Double(totalDelta)
            }
            for i in 0..<min(busy.count, prev.busy.count) {
                let db = busy[i] &- prev.busy[i]
                let dt = total[i] &- prev.total[i]
                stat.perCore.append(dt > 0 ? min(100, 100 * Double(db) / Double(dt)) : 0)
            }
        }
        prevCpu = CpuSample(user: user, system: system, idle: idle, nice: nice,
                            busy: busy, total: total)
    }

    // MARK: - 网络速率

    private func fillNet(_ stat: inout SystemStat) {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let head = addrs else { return }
        defer { freeifaddrs(addrs) }

        var up: UInt64 = 0, down: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let ifa = cursor?.pointee {
            defer { cursor = ifa.ifa_next }
            // 回环、未拉起的接口不计入；虚拟隧道/ AWDL 由名字前缀排除，避免虚高
            if ifa.ifa_flags & UInt32(IFF_LOOPBACK) != 0 { continue }
            guard let name = ifa.ifa_name.flatMap({ String(cString: $0) }) else { continue }
            if ["utun", "gif", "stf", "awdl", "llw", "bridge", "ap", "anpi"].contains(where: { name.hasPrefix($0) }) { continue }
            guard let data = ifa.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
            down += UInt64(data.ifi_ibytes)
            up += UInt64(data.ifi_obytes)
        }

        let now = Date()
        if let prev = prevNet {
            let dt = now.timeIntervalSince(prev.at)
            if dt > 0.4 {
                stat.netDown = max(0, Double(down &- prev.down) / dt)
                stat.netUp = max(0, Double(up &- prev.up) / dt)
            }
        }
        prevNet = NetSample(up: up, down: down, at: now)
    }

    // MARK: - 进程 Top

    private func fillProcesses(_ stat: inout SystemStat) {
        // sysctl KERN_PROC_ALL 遍历全部进程（不只 GUI 应用），后台高占用守护进程也能进 Top
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0 else { return }

        var current: [Int: (user: UInt64, system: UInt64)] = [:]
        var rows: [ProcStat] = []
        let now = Date()
        let dt = prevProcTime.map { now.timeIntervalSince($0) } ?? 0
        let stride = MemoryLayout<kinfo_proc>.stride
        var i = 0
        while i + stride <= size {
            let kp = data.withUnsafeBytes {
                $0.baseAddress!.advanced(by: i).assumingMemoryBound(to: kinfo_proc.self).pointee
            }
            i += stride
            let pidT = kp.kp_proc.p_pid
            guard pidT > 1 else { continue }
            let pid = Int(pidT)

            var task = proc_taskinfo()
            let tsize = Int32(MemoryLayout<proc_taskinfo>.size)
            guard proc_pidinfo(pidT, PROC_PIDTASKINFO, 0, &task, tsize) == tsize else { continue }
            let memMB = Double(task.pti_resident_size) / 1024 / 1024
            let u = task.pti_total_user
            let s = task.pti_total_system

            var cpu: Double = 0
            if let prev = prevProc[pid], dt > 0.4 {
                let du = Double(u &- prev.user)
                let ds = Double(s &- prev.system)
                cpu = min(999.0, (du + ds) / 1_000_000_000 / dt * 100)
            }
            current[pid] = (u, s)
            let fallback = Self.commName(kp)
            rows.append(ProcStat(pid: pid, name: Self.procName(pidT, fallback: fallback),
                                 cpuPercent: cpu, memoryMB: memMB))
        }

        prevProc = current
        prevProcTime = now
        // 保留 CPU 前 16，面板可在 CPU / 内存两种口径间切换排序，切内存时不至于只剩 CPU 高的那几个
        stat.topProcesses = Array(rows.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(16))
    }

    /// 取 kinfo_proc.p_comm（16 字节进程名）作为兜底显示名
    private static func commName(_ kp: kinfo_proc) -> String {
        withUnsafeBytes(of: kp.kp_proc.p_comm) { buf in
            String(cString: buf.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    /// 进程显示名：优先可执行文件路径末段，兜底 p_comm，再兜底 PID
    private static func procName(_ pid: pid_t, fallback comm: String) -> String {
        var path = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            let p = String(cString: path)
            if let last = p.split(separator: "/").last, !last.isEmpty { return String(last) }
        }
        return comm.isEmpty ? "PID \(pid)" : comm
    }

    // MARK: - 系统信息

    private func fillSystem(_ stat: inout SystemStat) {
        stat.model = sysctlString("hw.model")
        stat.macosVersion = ProcessInfo.processInfo.operatingSystemVersionString

        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 {
            let bootSec = Double(boot.tv_sec)
            let up = Date().timeIntervalSince1970 - bootSec
            if up > 0 { stat.uptimeText = Self.formatUptime(up) }
        }
    }

    private func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    // MARK: - 温度 / 内存 / 电池（菜单栏指标与阈值告警用）

    private func fillExtra(_ stat: inout SystemStat) {
        fillTemp(&stat)
        fillMemory(&stat)
        fillBattery(&stat)
    }

    private func fillTemp(_ stat: inout SystemStat) {
        let snap = SMCReader.shared.snapshot()
        let vals = [snap.cpuTemp, snap.gpuTemp, snap.memoryTemp, snap.hotTemp].compactMap { $0 }
        stat.maxTemp = vals.max()
    }

    private func fillMemory(_ stat: inout SystemStat) {
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let pageSize = UInt64(vm_kernel_page_size)
        let totalPages = ProcessInfo.processInfo.physicalMemory / pageSize
        // 口径对齐 SystemSensorReader：active + wired + 压缩内存；不含 internal（混入可回收缓存会算高）
        let usedPages = UInt64(info.active_count) + UInt64(info.wire_count) + UInt64(info.compressor_page_count)
        guard totalPages > 0 else { return }
        stat.memoryUsedPercent = min(100, 100 * Double(usedPages) / Double(totalPages))

        // 内核内存压力：1 正常 / 2 偏高 / 4 紧张，比剩余 free 更贴近真实卡顿感受
        var level: Int32 = 0
        var levelSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0) == 0 {
            stat.memoryPressure = Int(level)
        }
    }

    private func fillBattery(_ stat: inout SystemStat) {
        batteryLock.lock()
        let cached = cachedBattery
        let stale = cached.map { Date().timeIntervalSince($0.at) >= 15 } ?? true
        let shouldRefresh = stale && !batteryRefreshInFlight
        if shouldRefresh { batteryRefreshInFlight = true }
        batteryLock.unlock()

        // 刷新期间继续显示上一次的值；首次读取完成前留空，不阻塞菜单栏。
        if let cached {
            stat.batteryPercent = cached.percent
            stat.batteryCharging = cached.charging
        }
        guard shouldRefresh else { return }

        batteryQueue.async { [weak self] in
            let info = PowerInfo.read()
            self?.batteryLock.lock()
            self?.cachedBattery = (info.batteryPercent, info.batteryCharging, Date())
            self?.batteryRefreshInFlight = false
            self?.batteryLock.unlock()
        }
    }

    private static func formatUptime(_ seconds: Double) -> String {
        let total = Int(seconds)
        let d = total / 86400
        let h = (total % 86400) / 3600
        let m = (total % 3600) / 60
        if d > 0 { return "\(d) 天 \(h) 小时" }
        if h > 0 { return "\(h) 小时 \(m) 分" }
        return "\(m) 分"
    }
}

// MARK: - 文案格式化

extension SystemStatReader {
    /// 字节速率 → 文案
    static func formatRate(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1024 / 1024)
        }
        if bytesPerSecond >= 1024 {
            return String(format: "%.0f KB/s", bytesPerSecond / 1024)
        }
        return "0 B/s"
    }
}
