//
//  KVMService.swift
//  AlienMAC
//
//  两台 Mac 拼成一块桌面：
//  1) 键鼠共享：鼠标顶到屏幕某一侧边缘就"过界"到另一台，键盘跟着走；回来时再从对侧边缘滑回来。
//  2) 共享剪切板：文本 / 图片 / 文件自动互传，任一机器复制，另一台 cmd+V 直接粘。
//  传输入走独立 TCP（8898，行分隔 JSON），剪贴板大对象走已有 8899 的 /api/kvm/clip。
//

import AppKit
import Network
import SwiftUI
import Carbon.HIToolbox

enum ShareSide: String, CaseIterable, Identifiable {
    case right, left, up, down
    var id: String { rawValue }
    var title: String {
        switch self {
        case .right: return "右"
        case .left: return "左"
        case .up: return "上"
        case .down: return "下"
        }
    }
}

final class KVMService: ObservableObject {

    static let shared = KVMService()

    private let port: UInt16 = 8898
    private let queue = DispatchQueue(label: "alienmac.kvm")
    private let defaults = UserDefaults.standard

    // MARK: 开关

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: "kvm.enabled"); applyEnabled() }
    }
    @Published var clipboardEnabled: Bool {
        didSet { defaults.set(clipboardEnabled, forKey: "kvm.clipboard") }
    }
    @Published var side: ShareSide {
        didSet { defaults.set(side.rawValue, forKey: "kvm.side") }
    }

    @Published private(set) var capturing = false
    @Published private(set) var receiving = false
    @Published private(set) var axTrusted = false
    @Published private(set) var status = "未启动"
    @Published private(set) var lastClipSummary = ""
    @Published private(set) var latencyMs = 0
    @Published private(set) var eventsSent = 0

    // MARK: 运行时

    private var listener: NWListener?
    private var inbound: NWConnection?
    private var outbound: NWConnection?
    private var outboundHost: String?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var clipTimer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var suppressNextPaste = false
    private var remotePos = CGPoint.zero
    private var recvScale = CGSize(width: 1, height: 1)
    private var pendingEnterAt: TimeInterval = 0
    private var lastLocalPos = CGPoint.zero
    private var suppressUntil: TimeInterval = 0
    private var edgeArmed = true
    private var enteredAt: TimeInterval = 0
    private let rearmDistance: CGFloat = 60

    private init() {
        enabled = defaults.object(forKey: "kvm.enabled") as? Bool ?? true
        clipboardEnabled = defaults.object(forKey: "kvm.clipboard") as? Bool ?? true
        side = ShareSide(rawValue: defaults.string(forKey: "kvm.side") ?? "right") ?? .right
        axTrusted = AXIsProcessTrusted()
    }

    // MARK: 生命周期

    private var trustTimer: Timer?

    func start() {
        refreshTrust()
        startTrustWatch()
        startListener()
        if enabled { installTap() }
        startClipboardWatch()
        applyEnabled()
    }

    private func startTrustWatch() {
        guard trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = AXIsProcessTrusted()
            if now != self.axTrusted {
                self.axTrusted = now
                self.status = now ? (self.enabled ? "已就绪" : "已关闭") : "需要在系统设置里允许辅助功能"
            }
            if now, self.tap == nil, self.enabled { self.installTap() }
        }
        RunLoop.main.add(trustTimer!, forMode: .common)
    }

    func refreshTrust() {
        axTrusted = AXIsProcessTrusted()
        status = axTrusted ? (enabled ? "已就绪" : "已关闭") : "需要在系统设置里允许辅助功能"
    }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        axTrusted = AXIsProcessTrustedWithOptions(opts)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func applyEnabled() {
        if enabled {
            startListener()
            installTap()
            status = axTrusted ? "已就绪" : "需要在系统设置里允许辅助功能"
        } else {
            stopTap()
            releaseCapture()
            listener?.cancel(); listener = nil
            outbound?.cancel(); outbound = nil
            status = "已关闭"
        }
    }

    // MARK: 监听（接收对端的输入事件）

    private func startListener() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            l.newConnectionHandler = { [weak self] conn in
                guard let self else { return }
                self.inbound?.cancel()
                self.inbound = conn
                conn.start(queue: self.queue)
                self.receiveLoop(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.listener = nil }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            status = "输入端口启动失败：\(error.localizedDescription)"
        }
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    guard let d = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    DispatchQueue.main.async { self.handleInbound(obj) }
                }
            }
            if done || err != nil {
                self.inbound = nil
                DispatchQueue.main.async { self.receiving = false; self.status = self.axTrusted ? "已就绪" : "未授权" }
            } else { self.receiveLoop(conn) }
        }
    }

    // MARK: 发送

    private func connectOutbound(to host: String) {
        if outboundHost == host, let c = outbound, c.state == .ready { return }
        outbound?.cancel()
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed = state {
                self.outbound = nil; self.outboundHost = nil
                DispatchQueue.main.async {
                    if self.capturing { self.capturing = false; self.status = "对端连接失败，已退出跨屏" }
                }
            }
        }
        conn.start(queue: queue)
        outbound = conn
        outboundHost = host
    }

    private func send(_ obj: [String: Any]) {
        guard let peerHost else { return }
        connectOutbound(to: peerHost)
        guard let conn = outbound,
              let data = (try? JSONSerialization.data(withJSONObject: obj)).map({ $0 + Data("\n".utf8) }) else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    var peerHost: String? {
        LanPeerService.shared.peers.first(where: { $0.reachable && !$0.manual })?.host
    }

    // MARK: 事件捕获

    private func installTap() {
        guard tap == nil, enabled else { return }
        let mask = (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.rightMouseUp.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                        place: .headInsertEventTap,
                                        options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask),
                                        callback: { proxy, type, event, ref in
            let svc = Unmanaged<KVMService>.fromOpaque(ref!).takeUnretainedValue()
            return svc.handleTap(type: type, event: event)
        },
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            axTrusted = false
            status = "未获辅助功能权限，键鼠共享暂不可用"
            return
        }
        tap = t
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func stopTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil
        runLoopSource = nil
    }

    private let magic: Int64 = 0x414C49454E // "ALIEN"，标记本程序注入的合成事件，避免自己再吃一遍

    private func handleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if event.getIntegerValueField(.eventSourceUserData) == magic { return Unmanaged.passUnretained(event) }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let loc = NSEvent.mouseLocation
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)

        if capturing {
            switch type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
                let dx = loc.x - lastLocalPos.x, dy = loc.y - lastLocalPos.y
                lastLocalPos = loc
                if abs(dx) < 400, abs(dy) < 400 {
                    send(["t": "m", "dx": dx, "dy": -dy])
                    eventsSent += 1
                }
                // 鼠标钉在边缘，不让它真的跑到屏幕外
                pinCursor(to: screen)
                return nil
            case .scrollWheel:
                send(["t": "s", "dy": Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
                      "dx": Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))])
                return nil
            case .leftMouseDown, .leftMouseUp:
                send(["t": "b", "btn": 0, "down": type == .leftMouseDown])
                return nil
            case .rightMouseDown, .rightMouseUp:
                send(["t": "b", "btn": 1, "down": type == .rightMouseDown])
                return nil
            case .keyDown:
                sendKey(event, down: true)
                return nil
            case .keyUp:
                sendKey(event, down: false)
                return nil
            case .flagsChanged:
                send(["t": "f", "flags": Int(event.flags.rawValue)])
                return nil
            default:
                return nil
            }
        }

        // 没在捕获：先看指针是否已离开那条边足够远，再允许重新接管
        if type == .mouseMoved {
            let dist: CGFloat
            switch side {
            case .right: dist = screen.maxX - loc.x
            case .left: dist = loc.x - screen.minX
            case .up: dist = screen.maxY - loc.y
            case .down: dist = loc.y - screen.minY
            }
            if dist > rearmDistance { edgeArmed = true }
            if edgeArmed, !receiving, enabled, Date().timeIntervalSince1970 > suppressUntil,
               let host = peerHost, !host.isEmpty {
                switch side {
                case .right where loc.x >= screen.maxX - 1.5: beginCapture(host)
                case .left where loc.x <= screen.minX + 1.5: beginCapture(host)
                case .up where loc.y >= screen.maxY - 1.5: beginCapture(host)
                case .down where loc.y <= screen.minY + 1.5: beginCapture(host)
                default: break
                }
            }
        }
        return Unmanaged.passUnretained(event)
    }

    private func pinCursor(to screen: CGRect) {
        let p: CGPoint
        switch side {
        case .right: p = CGPoint(x: screen.maxX - 2, y: min(max(NSEvent.mouseLocation.y, screen.minY + 2), screen.maxY - 2))
        case .left: p = CGPoint(x: screen.minX + 2, y: min(max(NSEvent.mouseLocation.y, screen.minY + 2), screen.maxY - 2))
        case .up: p = CGPoint(x: min(max(NSEvent.mouseLocation.x, screen.minX + 2), screen.maxX - 2), y: screen.maxY - 2)
        case .down: p = CGPoint(x: min(max(NSEvent.mouseLocation.x, screen.minX + 2), screen.maxX - 2), y: screen.minY + 2)
        }
        if axTrusted {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        } else {
            CGWarpMouseCursorPosition(p)
        }
    }

    private func sendKey(_ event: CGEvent, down: Bool) {
        var payload: [String: Any] = ["t": "k", "down": down,
                                     "code": Int(event.getIntegerValueField(.keyboardEventKeycode)),
                                     "flags": Int(event.flags.rawValue)]
        if let chars = NSEvent(cgEvent: event)?.characters, !chars.isEmpty { payload["text"] = chars }
        send(payload)
    }

    private func beginCapture(_ host: String) {
        guard edgeArmed else { return }
        capturing = true
        receiving = false
        status = "正在控制对端"
        lastLocalPos = NSEvent.mouseLocation
        connectOutbound(to: host)
        let screen = NSScreen.main?.frame ?? .zero
        // 交接位置按边缘比例给，对端据此把指针放到同一相对高度，屏幕尺寸不同也不会跳
        var norm = 0.5
        switch side {
        case .right, .left: norm = (lastLocalPos.y - screen.minY) / max(1, screen.height)
        case .up, .down: norm = (lastLocalPos.x - screen.minX) / max(1, screen.width)
        }
        pendingEnterAt = Date().timeIntervalSince1970
        send(["t": "enter", "side": side.rawValue, "nx": Double(norm),
              "w": Double(screen.width), "h": Double(screen.height)])
    }

    private func releaseCapture() {
        guard capturing else { return }
        capturing = false
        send(["t": "leave"])
        suppressUntil = Date().timeIntervalSince1970 + 0.6
        status = axTrusted ? "已就绪" : "未授权"
    }

    // MARK: 接收对端事件

    private func handleInbound(_ obj: [String: Any]) {
        guard enabled, let t = obj["t"] as? String else { return }
        switch t {
        case "enter":
            receiving = true
            enteredAt = Date().timeIntervalSince1970
            let screen = NSScreen.main?.frame ?? .zero
            let peerW = obj["w"] as? Double ?? Double(screen.width)
            let peerH = obj["h"] as? Double ?? Double(screen.height)
            recvScale = CGSize(width: screen.width / max(1, peerW), height: screen.height / max(1, peerH))
            let norm = obj["nx"] as? Double ?? 0.5
            switch side {
            case .right:   // 对端在我右边：指针从我的右边缘进来
                remotePos = CGPoint(x: screen.maxX - 2, y: screen.minY + screen.height * norm)
            case .left:    // 对端在我左边：指针从我的左边缘进来
                remotePos = CGPoint(x: screen.minX + 2, y: screen.minY + screen.height * norm)
            case .up:
                remotePos = CGPoint(x: screen.minX + screen.width * norm, y: screen.maxY - 2)
            case .down:
                remotePos = CGPoint(x: screen.minX + screen.width * norm, y: screen.minY + 2)
            }
            status = "对端正在控制本机"
            postMouse(.mouseMoved, remotePos)
            let opp: ShareSide = { switch side { case .right: return .left; case .left: return .right; case .up: return .down; case .down: return .up } }()
            send(["t": "ack", "side": opp.rawValue,
                  "w": Double(screen.width), "h": Double(screen.height)])
        case "ack":
            if pendingEnterAt > 0 {
                latencyMs = Int((Date().timeIntervalSince1970 - pendingEnterAt) * 1000)
                pendingEnterAt = 0
                if capturing { status = "正在控制对端 · 延迟 \(latencyMs) ms" }
            }
        case "leave":
            if capturing {
                // 对端在它那边把指针滑回去了，本机要收回控制权
                capturing = false
                edgeArmed = false
                suppressUntil = Date().timeIntervalSince1970 + 0.6
            }
            receiving = false
            status = axTrusted ? "已就绪" : "未授权"
        case "m":
            let dx = (obj["dx"] as? Double ?? 0) * recvScale.width
            let dy = (obj["dy"] as? Double ?? 0) * recvScale.height
            let screen = NSScreen.main?.frame ?? .zero
            remotePos.x = min(max(remotePos.x + dx, screen.minX), screen.maxX - 1)
            remotePos.y = min(max(remotePos.y + dy, screen.minY), screen.maxY - 1)
            postMouse(.mouseMoved, remotePos)
            // 沿进来的那条边滑出，就交还控制权（与进入边一致，避免落点即触发出局）
            if Date().timeIntervalSince1970 > enteredAt + 0.15 {
                if remotePos.x >= screen.maxX - 1.5, side == .right { finishReceiving() }
                if remotePos.x <= screen.minX + 1.5, side == .left { finishReceiving() }
                if remotePos.y >= screen.maxY - 1.5, side == .up { finishReceiving() }
                if remotePos.y <= screen.minY + 1.5, side == .down { finishReceiving() }
            }
        case "b":
            let btn = obj["btn"] as? Int ?? 0
            let down = obj["down"] as? Bool ?? false
            postMouse(btn == 0 ? (down ? .leftMouseDown : .leftMouseUp) : (down ? .rightMouseDown : .rightMouseUp),
                      remotePos, button: btn == 0 ? .left : .right)
        case "s":
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                            wheelCount: 2, wheel1: Int32(obj["dy"] as? Double ?? 0), wheel2: Int32(obj["dx"] as? Double ?? 0), wheel3: 0)
            e?.setIntegerValueField(.eventSourceUserData, value: magic)
            e?.post(tap: .cghidEventTap)
        case "k":
            postKey(obj)
        case "f":
            // 修饰键状态：跟随后续按键的 flags 一起用，这里不单独注入
            break
        default:
            break
        }
    }

    private func finishReceiving() {
        receiving = false
        edgeArmed = false
        status = axTrusted ? "已就绪" : "未授权"
        send(["t": "leave"])
        suppressUntil = Date().timeIntervalSince1970 + 0.4
    }

    private func postMouse(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left) {
        if type == .mouseMoved {
            // 无辅助功能权限时 post 会被系统静默丢弃，warp 不需要授权，先保证跨屏移动可见
            CGWarpMouseCursorPosition(p)
        }
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.setIntegerValueField(.eventSourceUserData, value: magic)
        e?.post(tap: .cghidEventTap)
    }

    private func postKey(_ obj: [String: Any]) {
        let down = obj["down"] as? Bool ?? true
        let code = CGKeyCode(obj["code"] as? Int ?? 0)
        let flags = CGEventFlags(rawValue: UInt64(obj["flags"] as? Int ?? 0))
        if let text = obj["text"] as? String, !text.isEmpty {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            var chars = Array(text.utf16)
            e?.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
            e?.flags = flags
            e?.setIntegerValueField(.eventSourceUserData, value: magic)
            e?.post(tap: .cghidEventTap)
        } else {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.setIntegerValueField(.eventSourceUserData, value: magic)
            e?.post(tap: .cghidEventTap)
        }
    }

    // MARK: 共享剪切板

    private func startClipboardWatch() {
        clipTimer?.invalidate()
        clipTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollClipboard()
        }
        RunLoop.main.add(clipTimer!, forMode: .common)
    }

    private func pollClipboard() {
        guard enabled, clipboardEnabled else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        if suppressNextPaste {
            suppressNextPaste = false
            return
        }
        // 只搬"实实在在的类型"，避免把私有拖拽类型也当成内容
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            sendFiles(urls)
            return
        }
        if let png = pb.data(forType: .png) ?? pb.data(forType: .tiff) {
            pushClip(["kind": "image", "png": png.base64EncodedString()])
            lastClipSummary = "图片"
            return
        }
        if let s = pb.string(forType: .string), !s.isEmpty, s.count < 200_000 {
            pushClip(["kind": "text", "text": s])
            lastClipSummary = "文本 \(s.count) 字"
        }
    }

    private func pushClip(_ payload: [String: Any]) {
        var body: [String: Any] = payload
        body["from"] = LanPeerService.shared.localIP
        guard let peers = peerTargets(), !peers.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        for host in peers {
            var req = URLRequest(url: URL(string: "http://\(host):8899/api/kvm/clip")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = data
            req.timeoutInterval = 8
            URLSession.shared.dataTask(with: req).resume()
        }
    }

    private func sendFiles(_ urls: [URL]) {
        var items: [[String: Any]] = []
        for url in urls.prefix(8) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0, size <= 20_000_000,
                  let data = try? Data(contentsOf: url) else { continue }
            items.append(["name": url.lastPathComponent, "data": data.base64EncodedString()])
        }
        guard !items.isEmpty else {
            lastClipSummary = "文件过大（>20MB）未传"
            return
        }
        pushClip(["kind": "files", "items": items])
        lastClipSummary = "文件 \(items.count) 个"
    }

    /// 对端 8899 的 host 列表（取已发现且可达的设备）
    private func peerTargets() -> [String]? {
        let hosts = LanPeerService.shared.peers.filter { $0.reachable }.map { $0.host }
        return hosts.isEmpty ? nil : hosts
    }

    /// WebBridge 收到对端发来的剪贴板
    func applyClip(_ body: [String: Any]) {
        guard enabled, clipboardEnabled, let kind = body["kind"] as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        switch kind {
        case "text":
            if let s = body["text"] as? String { pb.setString(s, forType: .string) }
            lastClipSummary = "收到文本"
        case "image":
            if let b64 = body["png"] as? String, let d = Data(base64Encoded: b64), let img = NSImage(data: d) {
                pb.writeObjects([img])
            }
            lastClipSummary = "收到图片"
        case "files":
            let list = body["items"] as? [[String: Any]] ?? []
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
                .appendingPathComponent("AlienMAC/clip", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var urls: [URL] = []
            for it in list {
                guard let name = it["name"] as? String, let b64 = it["data"] as? String,
                      let d = Data(base64Encoded: b64) else { continue }
                let dst = dir.appendingPathComponent(name)
                try? d.write(to: dst)
                urls.append(dst)
            }
            if !urls.isEmpty { pb.writeObjects(urls as [NSURL]) }
            lastClipSummary = "收到文件 \(urls.count) 个"
        default:
            break
        }
        suppressNextPaste = true
        lastChangeCount = pb.changeCount
    }
}
