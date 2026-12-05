//
//  LaunchAtLogin.swift
//  AlienMAC
//
//  登录项管理：优先使用 macOS 13+ 的 SMAppService，
//  在 Ad-hoc 签名 / 未放入 /Applications / 系统未登记的情况下回退到 LaunchAgent。
//

import Foundation
import AppKit
import ServiceManagement

enum LaunchAtLogin {

    static let agentLabel = "com.alienmac.AlienMAC.launcher"

    /// LaunchAgent 描述文件位置
    static var agentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }

    /// 登录项状态：把 SMAppService 的四种状态与「本系统没有这个 API」统一成一个枚举。
    /// 不能直接把 SMAppService.Status 写进签名 —— 那是 13.0 才有的类型，
    /// 一旦出现在非 @available 的声明里，12.0 目标就编不过。
    private enum LoginItemState { case enabled, requiresApproval, notRegistered, notFound, unavailable }

    private static var smStatus: LoginItemState {
        if #available(macOS 13.0, *) {
            switch SMAppService.mainApp.status {
            case .enabled:          return .enabled
            case .requiresApproval: return .requiresApproval
            case .notRegistered:    return .notRegistered
            case .notFound:         return .notFound
            @unknown default:       return .notFound
            }
        }
        return .unavailable
    }

    /// 是否已设置为登录自启（系统登录项或 LaunchAgent 任一成立即视为已启用）
    static var isEnabled: Bool {
        if smStatus == .enabled { return true }
        return FileManager.default.fileExists(atPath: agentURL.path)
    }

    /// 系统登录项是否需要用户在「系统设置」里批准
    static var requiresApproval: Bool {
        smStatus == .requiresApproval
    }

    /// 界面展示用的状态描述。
    /// 查一次 `SMAppService.mainApp.status` 就是一次 XPC，放进 SwiftUI body 里会被每秒重算，
    /// 日志里能看到「SMAppService status」每 20 秒刷一条。这里缓存住，只在设置变更和 App 重新激活时刷新。
    static var statusDescription: String {
        if let cached = cachedStatusDescription { return cached }
        let value = computeStatusDescription()
        cachedStatusDescription = value
        return value
    }

    private static var cachedStatusDescription: String?

    /// App 重新激活（比如刚从「系统设置 → 登录项」回来）时刷新缓存
    static func refreshStatusCache() {
        cachedStatusDescription = computeStatusDescription()
    }

    private static func computeStatusDescription() -> String {
        if FileManager.default.fileExists(atPath: agentURL.path) {
            return "已启用（LaunchAgent）"
        }
        switch smStatus {
        case .enabled:          return "已启用"
        case .requiresApproval: return "需要在系统设置里批准"
        case .notRegistered:    return "未启用"
        case .notFound:         return "未启用"
        case .unavailable:      return "未启用（macOS 12 走 LaunchAgent）"
        }
    }

    /// 打开「系统设置 → 通用 → 登录项」
    /// 12.x 没有 SMAppService，只能打开「用户与群组」里的登录项面板
    static func openSystemSettings() {
        if #available(macOS 13.0, *) {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        let url = URL(string: "x-apple.systempreferences:com.apple.preferences.users")!
        NSWorkspace.shared.open(url)
    }

    /// 设置登录自启，返回错误描述（nil 表示成功）
    @discardableResult
    static func set(_ enabled: Bool) -> String? {
        let result = enabled ? enable() : disable()
        refreshStatusCache()
        return result
    }

    private static func enable() -> String? {
        if isEnabled { return nil }

        // 已经登记过、只等用户在系统设置里点允许：这时再补一条 LaunchAgent，
        // 登录时会同时被 launchd 和 SMAppService 各拉一次，等于起两份进程。直接提示等批准即可。
        if smStatus == .requiresApproval {
            return "登录项已登记，需要在「系统设置 → 通用 → 登录项」里允许 AlienMAC 后才生效"
        }

        // 1) 首选系统原生登录项（13+）
        if #available(macOS 13.0, *), smStatus != .enabled {
            do {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .enabled { return nil }
            } catch {
                // 签名不完整或不在 /Applications 时会走到这里，继续回退
            }
        }

        // 2) 回退：写入用户级 LaunchAgent，下次登录由 launchd 读取
        return installAgent()
    }

    private static func disable() -> String? {
        var errorText: String?

        if #available(macOS 13.0, *), SMAppService.mainApp.status != .notRegistered {
            try? SMAppService.mainApp.unregister()
        }

        if FileManager.default.fileExists(atPath: agentURL.path) {
            let uid = String(getuid())
            runLaunchctl(["bootout", "gui/\(uid)/\(agentLabel)"])
            do {
                try FileManager.default.removeItem(at: agentURL)
            } catch {
                errorText = "无法删除 LaunchAgent：\(error.localizedDescription)"
            }
        }
        return errorText
    }

    private static func installAgent() -> String? {
        let plist: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": [Bundle.main.bundlePath + "/Contents/MacOS/AlienMAC"],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive"
        ]

        let dir = agentURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: agentURL, options: .atomic)
            return nil
        } catch {
            return "写入登录项失败：\(error.localizedDescription)。可手动在「系统设置 → 通用 → 登录项」添加 AlienMAC。"
        }
    }

    private static func runLaunchctl(_ args: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        try? process.run()
        process.waitUntilExit()
    }
}
