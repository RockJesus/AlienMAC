//
//  SendspinLog.swift
//  AlienMAC
//
//  Sendspin 联调诊断落盘日志：~/Library/Application Support/AlienMAC/ss_debug.log
//  unified log 抓不到 ad-hoc 进程的 NSLog，故握手/连接各节点直接追加到文件。
//

import Foundation

enum SendspinLog {
    private static let queue = DispatchQueue(label: "com.alienmac.sslog")

    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AlienMAC", isDirectory: true)
            .appendingPathComponent("ss_debug.log")
    }

    /// 新一次进程启动时清空历史。
    static func reset() {
        queue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    static func write(_ message: String) {
        queue.sync {
            let fm = FileManager.default
            let dir = fileURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date())
            let line = "[\(stamp)] \(message)\n"
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                handle.closeFile()
            } else {
                try? Data(line.utf8).write(to: fileURL)
            }
        }
    }
}
