//
//  SystemSensorReader.swift
//  AlienMAC
//
//  SMC 只肯报温度和少数功耗/电压键，内存压力、交换用量、卷容量这些根本不在 SMC 里，
//  所以这里从内核统计（host_statistics64 / sysctl）和文件系统属性里取，读不到就整行不出，
//  绝不补 0 —— 面板上的每个数都得是机器真正报出来的。
//

import Foundation
import IOKit

enum SystemSensorReader {

    /// 内存 + 存储两类读数。disks 由 DiskTempReader 的缓存传入：
    /// SMART 要跑 smartctl 子进程，不能在 2 秒一次的刷新里同步调用。
    static func hits(disks: [DiskTemp]) -> [SMCReader.KeyHit] {
        memoryHits() + storageHits(disks: disks)
    }

    // MARK: - 内存

    private static func memoryHits() -> [SMCReader.KeyHit] {
        var rows: [SMCReader.KeyHit] = []

        if let used = usedRatio() {
            rows.append(SMCReader.KeyHit(key: "vm_statistics64", label: "已用内存",
                                         value: String(format: "%.0f %%", used * 100),
                                         group: .memory))
        }
        if let level = pressureLevel() {
            rows.append(SMCReader.KeyHit(key: "kern.memorystatus_vm_pressure_level", label: "内存压力",
                                         value: level, group: .memory))
        }
        // 交换用量：total 为 0 也照列一行「未使用」，否则内存类会在没换页的机器上少一项，
        // 同一类在两台机器上行数不一样，用户会以为坏了。
        if let swap = swapUsage() {
            let text = swap.total > 0
                ? String(format: "%.0f MB / %.0f MB", swap.used, swap.total)
                : "未使用"
            rows.append(SMCReader.KeyHit(key: "vm.swapusage", label: "交换用量",
                                         value: text, group: .memory))
        }
        if let compressed = compressedMB() {
            rows.append(SMCReader.KeyHit(key: "vm_statistics64.compressor", label: "压缩内存",
                                         value: String(format: "%.0f MB", compressed),
                                         group: .memory))
        }
        return rows
    }

    private static func pages() -> (vm: vm_statistics64, pageSize: Double, total: Double)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        return (stats, Double(pageSize), total)
    }

    /// 已用占比：active + wired + compressed 是要占用物理内存的三块，
    /// free 里还混着可回收的 inactive，所以不用「总量 − free」那套算法，会把占用算高。
    private static func usedRatio() -> Double? {
        guard let p = pages(), p.total > 0 else { return nil }
        let usedPages = Double(p.vm.active_count) + Double(p.vm.wire_count) + Double(p.vm.compressor_page_count)
        return min(1, usedPages * p.pageSize / p.total)
    }

    private static func compressedMB() -> Double? {
        guard let p = pages() else { return nil }
        return Double(p.vm.compressor_page_count) * p.pageSize / 1024 / 1024
    }

    /// kern.memorystatus_vm_pressure_level：1 正常 / 2 偏高 / 4 紧张，
    /// 这是内核给 jetsam 用的口径，比「剩多少 free」更贴近真实卡顿感受。
    private static func pressureLevel() -> String? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            return nil
        }
        switch level {
        case 1: return "正常"
        case 2: return "偏高"
        case 4: return "紧张"
        default: return "级别 \(level)"
        }
    }

    private static func swapUsage() -> (used: Double, total: Double)? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else {
            return nil
        }
        let mb = 1024.0 * 1024.0
        return (Double(usage.xsu_used) / mb, Double(usage.xsu_total) / mb)
    }

    // MARK: - 存储

    private static func storageHits(disks: [DiskTemp]) -> [SMCReader.KeyHit] {
        var rows: [SMCReader.KeyHit] = []

        if let capacity = volumeCapacity() {
            rows.append(SMCReader.KeyHit(key: "FileSystem.systemFreeSize", label: "系统卷可用",
                                         value: String(format: "%.0f GB", capacity.free),
                                         group: .storage))
            rows.append(SMCReader.KeyHit(key: "FileSystem.systemSize", label: "系统卷总量",
                                         value: String(format: "%.0f GB", capacity.total),
                                         group: .storage))
            rows.append(SMCReader.KeyHit(key: "FileSystem.freeRatio", label: "可用比例",
                                         value: String(format: "%.0f %%", capacity.free / capacity.total * 100),
                                         group: .storage))
        }

        // SMART 健康：smartctl 是外挂工具，没装就照实说缺什么，不编「良好」
        if DiskTempReader.isAvailable {
            let failed = disks.filter { $0.healthy == false }
            let passed = disks.filter { $0.healthy == true }
            let text: String
            if !failed.isEmpty {
                text = "\(failed.count) 块告警"
            } else if !passed.isEmpty {
                text = "全部通过"
            } else {
                text = "读取中"
            }
            rows.append(SMCReader.KeyHit(key: "smart_status.passed", label: "SMART 健康",
                                         value: text, group: .storage))
        } else {
            rows.append(SMCReader.KeyHit(key: "smartctl", label: "SMART 健康",
                                         value: "未装 smartctl",
                                         group: .storage))
        }

        // 通电时长与坏块：只在这块盘真的报了才列，不拿 0 顶替「不知道」
        if let hours = disks.compactMap({ $0.powerOnHours }).max() {
            let text = hours >= 1000
                ? String(format: "%.1f 千小时", Double(hours) / 1000)
                : "\(hours) 小时"
            rows.append(SMCReader.KeyHit(key: "smart.power_on_time", label: "通电时长",
                                         value: text, group: .storage))
        }
        if let bad = disks.compactMap({ $0.reallocated }).max() {
            rows.append(SMCReader.KeyHit(key: "smart.reallocated", label: "重映射扇区",
                                         value: bad == 0 ? "无" : "\(bad)", group: .storage))
        }

        // 磁盘吞吐：IOBlockStorageDriver 的累计字节数做差分。第一次只记基线，
        // 所以面板刚打开时这一行是「采样中」，两秒后才出数，不能拿累计量冒充速率。
        if let io = diskThroughput() {
            rows.append(SMCReader.KeyHit(key: "IOBlockStorageDriver.BytesRead", label: "磁盘读取",
                                         value: formatRate(io.read), group: .storage))
            rows.append(SMCReader.KeyHit(key: "IOBlockStorageDriver.BytesWritten", label: "磁盘写入",
                                         value: formatRate(io.write), group: .storage))
        } else if ioBaselineExists {
            rows.append(SMCReader.KeyHit(key: "IOBlockStorageDriver.sample", label: "磁盘吞吐",
                                         value: "采样中", group: .storage))
        }

        for (index, disk) in disks.enumerated() {
            rows.append(SMCReader.KeyHit(key: "smartctl.\(disk.device)", label: "硬盘 \(index + 1) 温度",
                                         value: String(format: "%.0f ℃ · %@", disk.celsius, disk.model),
                                         group: .storage))
        }
        return rows
    }

    // MARK: - 磁盘吞吐

    /// 上一次的累计字节与时间戳：速率只能靠两次采样的差算，单次读数没有意义
    private static var lastIO: (read: Double, write: Double, at: Date)?
    private static var ioBaselineExists: Bool { lastIO != nil }

    private static func diskThroughput() -> (read: Double, write: Double)? {
        guard let bytes = ioBytes() else { return nil }
        let now = Date()
        defer { lastIO = (bytes.read, bytes.write, now) }
        guard let last = lastIO else { return nil }
        let dt = now.timeIntervalSince(last.at)
        guard dt > 0.4 else { return nil }
        let read = (bytes.read - last.read) / dt
        let write = (bytes.write - last.write) / dt
        // 整机睡眠唤醒、驱动重载都会让累计值回退，这时只更新基线不报负速率
        guard read >= 0, write >= 0 else { return nil }
        return (read, write)
    }

    /// 累加所有块设备驱动的 Statistics：每块盘各有一份，取总量就是整机吞吐
    private static func ioBytes() -> (read: Double, write: Double)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMasterPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var read: Double = 0
        var write: Double = 0
        var found = false
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let property = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString,
                                                              kCFAllocatorDefault, 0),
               let stats = property.takeRetainedValue() as? [String: Any] {
                if let value = (stats["Bytes (Read)"] as? NSNumber)?.doubleValue {
                    read += value
                    found = true
                }
                if let value = (stats["Bytes (Write)"] as? NSNumber)?.doubleValue {
                    write += value
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return found ? (read, write) : nil
    }

    /// 速率文案：低于 1 KB/s 直接写 0，避免一串 0.0x MB/s 的噪声
    private static func formatRate(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1024 / 1024)
        }
        if bytesPerSecond >= 1024 {
            return String(format: "%.0f KB/s", bytesPerSecond / 1024)
        }
        return "0 B/s"
    }

    private static func volumeCapacity() -> (free: Double, total: Double)? {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
              let free = (attributes[.systemFreeSize] as? NSNumber)?.doubleValue,
              let total = (attributes[.systemSize] as? NSNumber)?.doubleValue,
              total > 0 else { return nil }
        let gb = 1024.0 * 1024.0 * 1024.0
        return (free / gb, total / gb)
    }
}
