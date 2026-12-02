import Foundation

/// 临时性能探针：只在 `defaults write com.alienmac.AlienMAC AlienMAC.profile -bool true` 时启用，
/// 每 5 秒把各组件的调用次数写进 /tmp/alienmac-prof.log，用来定位常驻 CPU 热点。
/// 关闭开关后完全不产生开销。
final class PerfProbe {
    static let shared = PerfProbe()

    private let enabled: Bool
    private let lock = NSLock()
    private var counters: [String: Int] = [:]
    private var timings: [String: Double] = [:]
    private var timer: DispatchSourceTimer?
    private let logPath = "/tmp/alienmac-prof.log"

    private init() {
        enabled = UserDefaults.standard.bool(forKey: "AlienMAC.profile")
        guard enabled else { return }
        try? "".write(toFile: logPath, atomically: true, encoding: .utf8)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.dump() }
        t.resume()
        timer = t
        NSLog("[PerfProbe] 已启用，每 5 秒写 \(logPath)")
    }

    func hit(_ key: String) {
        guard enabled else { return }
        lock.lock()
        counters[key, default: 0] += 1
        lock.unlock()
    }

    /// 累计某段代码的耗时（毫秒），用于看「每秒到底花多少毫秒在哪个阶段」
    func add(_ key: String, ms: Double) {
        guard enabled else { return }
        lock.lock()
        timings[key, default: 0] += ms
        lock.unlock()
    }

    func mark() -> UInt64 { enabled ? mach_absolute_time() : 0 }

    func since(_ start: UInt64, _ key: String) {
        guard enabled, start != 0 else { return }
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let ns = Double(mach_absolute_time() - start) * Double(info.numer) / Double(info.denom)
        add(key, ms: ns / 1_000_000.0)
    }

    private func dump() {
        lock.lock()
        let snapshot = counters
        counters.removeAll(keepingCapacity: true)
        let timingSnapshot = timings
        timings.removeAll(keepingCapacity: true)
        lock.unlock()
        guard !snapshot.isEmpty else { return }
        let widest = snapshot.keys.map { $0.count }.max() ?? 10
        var lines = ["[\(Self.stamp())] 5s 内调用次数（≈每秒 = /5）"]
        for (k, v) in snapshot.sorted(by: { $0.key < $1.key }) {
            let padded = k.padding(toLength: widest, withPad: " ", startingAt: 0)
            lines.append("  \(padded)  \(v)   (\(String(format: "%.1f", Double(v) / 5.0))/s)")
        }
        if !timingSnapshot.isEmpty {
            lines.append("  耗时（5s 内累计 / 每秒）：")
            for (k, v) in timingSnapshot.sorted(by: { $0.value > $1.value }) {
                lines.append("    \(k.padding(toLength: widest, withPad: " ", startingAt: 0))  \(String(format: "%.0f ms", v))  (\(String(format: "%.1f", v / 5.0)) ms/s)")
            }
        }
        lines.append("")
        let text = lines.joined(separator: "\n") + "\n"
        if let handle = FileHandle(forWritingAtPath: logPath) {
            handle.seekToEndOfFile()
            handle.write(text.data(using: .utf8) ?? Data())
            try? handle.close()
        }
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}
