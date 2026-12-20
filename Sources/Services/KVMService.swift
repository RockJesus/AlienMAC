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
import Security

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
    /// 抓取期间是否守住前台（2.43.6 起可在界面上关掉）。
    /// 开：失焦那段时间 CGDisplayHideCursor 会失效、指针显形，所以必须守住前台；
    /// 关：允许抓取中切去看别的 App，代价是那段时间本机指针会露出来。
    @Published var keepFocusEnabled: Bool {
        didSet { defaults.set(keepFocusEnabled, forKey: "kvm.keepFocus") }
    }

    // capturing / receiving 仅作 UI 镜像（@Published 必须主线程写）。
    // 逻辑判断一律用 _cap / _rcv：接收事件在独立串行队列处理，
    // 若移动事件也 main.async，主线程被 SwiftUI/3D 渲染堵住时指针就一卡一卡。
    @Published private(set) var capturing = false
    @Published private(set) var receiving = false
    private var _cap = false
    private var _rcv = false
    // 主线程屏幕缓存：后台队列/事件 tap 线程不再直接碰 NSScreen（AppKit 非线程安全）
    private var cachedScreen: CGRect = .zero
    private var cachedPrimaryHeight: CGFloat = 0
    // 接收看门狗时间戳：m 路径只写一个 Double，不再每条事件都重启主线程 Timer
    private var lastRecvAt: TimeInterval = 0
    @Published private(set) var axTrusted = false
    /// 辅助功能授权的三种实况。系统设置里的开关只说「用户想给」，
    /// 不保证当前二进制真的被认可：重签证书后 TCC 里存的旧 csreq 对不上，
    /// 开关照样是蓝的、AXIsProcessTrusted 照样是 false。这两种情况必须分开告诉用户，
    /// 否则「明明开着怎么还不行」会被当成 App 的 bug。
    enum AXState: String {
        case ok      // 当前二进制已被系统认可
        case never   // 一次都没授过
        case stale   // 授过，但签名变过，旧授权失效
    }
    @Published private(set) var axState: AXState = .never
    @Published private(set) var axHint = ""
    private var axEverTrusted: Bool
    /// 最近一次从对端收到的剪贴板文件落在哪个目录（空串表示最近一次收到的不是文件）
    @Published private(set) var lastClipDir = ""
    @Published private(set) var status = "未启动"
    @Published private(set) var lastClipSummary = ""
    @Published private(set) var latencyMs = 0
    @Published private(set) var eventsSent = 0   // 只在主线程发布，供 UI 读
    private let eventsLock = NSLock()
    private var eventsSentRaw = 0                 // 后台计数，120Hz 累加，不触发 Combine
    private var eventsFlushPending = false

    // MARK: 运行时

    private var listener: NWListener?
    private var inbound: NWConnection?
    private var outbound: NWConnection?
    private var outboundHost: String?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var clipTimer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var remotePos = CGPoint.zero
    private var cursorDecoupled = false
    private var recvScale = CGSize(width: 1, height: 1)
    private var pendingEnterAt: TimeInterval = 0
    private var lastLocalPos = CGPoint.zero
    private var frozenPoint = CGPoint.zero   // 抓取期间本机指针应保持不动的落点
    // 垂直方向系数：硬件事件 deltaY 的正方向在不同设备/系统上不一致，
    // 这里在「未抓取」阶段用真实的「硬件增量 vs 光标位移」自动标定，默认 +1
    private var dyFactor: Double = (UserDefaults.standard.object(forKey: "kvm.dyFactor") as? Double) ?? 1
    private var dyVotes: [Double] = []
    private var dyVotesSaved = 0.0
    private var lastWarpAt: TimeInterval = 0   // 最近一次人工 warp 的时刻，标定要跳过这之后的位移
    private(set) var cursorHidden = false
    private var hasHiddenOnce = false    // 这次运行里是否真藏过光标：没有就不去复位 App 光标，免得顶掉 I 形光标
    private var appHideCalls = 0         // NSCursor.hide 的真实调用次数：hide/unhide 必须严格 1:1，App 级计数漏一次就永久没指针
    private(set) var hideDrains = 0      // 隐藏计数磨到上限后「先等量还回去再重压」的次数（诊断用）
    private var reassertDecoupleTick = 0
    private var pinSource: DispatchSourceTimer?
    private(set) var captureMoves = 0     // 抓取期间真实收到的移动事件数（诊断用）
    private(set) var maxDrift: Double = 0 // 抓取期间指针离冻结点的最大偏离（诊断用）
    private(set) var driftLeaks = 0      // 抓取期间发现光标真被推动的次数（>3px 才算）
    private var preFreezeAt: TimeInterval = 0
    private var hideApplied = 0          // 累计压了几次隐藏：CGDisplay 隐藏是计数式的，show 必须等量还
    private var hideRetry = 0            // 本轮会话补压次数（有上限，绝不再无限磨计数）
    private(set) var cursorGlobalShows = 0 // 交还后系统仍判不可见、补过一次 show 的次数（同一进程上限 6）
    private(set) var appCursorRestores = 0 // 回到前台时把 App 光标复位回箭头的次数（诊断用）
    private var cursorGuard: Timer?
    private(set) var cursorGuardFixes = 0 // 透明光标残留被换回箭头的次数（诊断用）

    /// 系统光标此刻到底可不可见。
    /// CGCursorIsVisible 在 15.x SDK 头文件里已移除，但符号还在，dlsym 拿得到；
    /// 「藏没藏住」是「两边一起动」里唯一无法靠逻辑推断的一环，必须直接问系统。
    private typealias CGCursorVisibleFn = @convention(c) () -> Bool
    private static let cursorVisibleFn: CGCursorVisibleFn? = {
        guard let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let s = dlsym(h, "CGCursorIsVisible") else { return nil }
        return unsafeBitCast(s, to: CGCursorVisibleFn.self)
    }()
    var cursorVisibleNow: Bool { KVMService.cursorVisibleFn?() ?? false }
    private(set) var pinnedWarpCount = 0
    private(set) var tapDisabledCount = 0
    private(set) var dragPosts = 0      // 接收端还原出的 dragged 事件数
    private(set) var dblClicks = 0      // 接收端识别出的连击（>=2）次数
    private(set) var cursorRehides = 0  // 抓取期间压回隐藏的次数
    private(set) var cursorLeakFixes = 0 // 重压前抓到「光标其实还看得见」的次数（藏不住的硬证据）
    private(set) var focusReasserts = 0 // 焦点切走后重申抓取的次数（App 没焦点时两边一起动的对策）
    private var appFocused = true        // 主线程维护的前台标志：后台态补压要加密，后台队列不能直接问 NSApp
    private var focusBurstUntil: TimeInterval = 0 // 焦点切换后的密集补压窗口
    private(set) var bgRehides = 0       // 后台态补压次数（诊断用）
    private(set) var refocuses = 0       // 抓取期间把前台抢回来的次数
    private var lastRefocusAt: TimeInterval = 0
    private(set) var tapDecoupleReasserts = 0 // 事件当拍把「鼠标/光标关联」按回解耦的次数（诊断用）
    // 交还原因（2.43.6）：对端只说一句 leave，实测时根本分不清「指针撞回边缘」和「对端主动退出」，
    // 量测被撞边打断也看不出来。这里把原因随 leave 一起发、并分门别类记数。
    private(set) var leaveByEdge = 0    // 指针滑回对侧边缘而交还
    private(set) var leaveByEsc = 0     // 对端按 Esc×2 逃生退回
    private(set) var leaveByAbort = 0   // 对端因异常（漂移安全阀 / tap 失效等）退回
    private(set) var leaveByRelease = 0 // 对端正常结束控制
    private(set) var leaveByTimeout = 0 // 会话静默超时收尾
    private(set) var lastLeaveWhy = ""  // 最近一次收到的 leave 原因（edge / esc / abort / release / timeout）
    private(set) var lastHandbackWhy = "" // 最近一次「本机把控制权还回去」的原因
    private var lastTapDecoupleAt: CFTimeInterval = 0 // 上一次在 tap 里重申解耦的时刻，节流用（tap 线程独占）
    private var napActivity: NSObjectProtocol? // 抓取期间压住 App Nap：退到后台后定时源被合并，补压就断档
    private(set) var tapLayer = "none"  // 事件 tap 实际装在哪一层：hid（能吞）/ session（吞不掉光标）
    private var pinStreak = 0           // 连续出现漂移的 tick 数，用于升级为硬钉
    private(set) var hardPin = false    // 解耦没生效时的兜底：每 tick 强制把指针钉回去
    private var escAt: TimeInterval = 0 // 上一次按 Esc 的时刻（1.2s 内连按两次 = 逃生退回）
    private(set) var escExits = 0       // 用 Esc×2 手动退回的次数（诊断用）
    // 拖拽/单击语义（2.29.7）：采集端记按住哪个键，接收端还原 dragged 与连击数
    private var heldBtn = -1            // -1 无，0 左，1 右，2 中（accLock 保护）
    private var remoteHeld = -1
    private var lastDownBtn = -1   // 上一次按下的是哪个键（判连击必须用它，不能用 remoteHeld——抬起后它已被清零）
    private var lastDownAt: TimeInterval = 0
    private var lastDownPos = CGPoint.zero
    private var clickCount = 1
    private var syncedFlags: UInt64 = 0
    private let flagLock = NSLock()
    private var prevTapLoc = CGPoint.zero
    private var suppressUntil: TimeInterval = 0
    private(set) var lastHopMs = 0        // 边沿命中 → 接管真正开始，中间排了多久队
    private var captureHost: String?
    private var edgeArmed = true
    private var enteredAt: TimeInterval = 0
    private let rearmDistance: CGFloat = 60
    // 连接与握手状态（2.16.9）：事件必须真的送到对端，不能只涨计数
    private var outboundReady = false
    private var sendQueue: [Data] = []
    private var awaitingAck = false
    private var enterWatchdogSrc: DispatchSourceTimer?
    private var sid: Int = Int.random(in: 100_000...999_999)
    private var captureSid = 0   // 本机这次「推出去」用的会话号，对端回 leave 时要认它   // 会话号随机起，避免两端都从 1 开始撞号
    private var inSid: Int = 0        // 正在接收的对端会话号
    // 诊断（跨屏调不通时看这几项就知道卡在哪一步）
    private(set) var lastIn = ""
    private(set) var inEnter = 0, inAck = 0, inLeave = 0, outEnter = 0, outLeave = 0, outAck = 0
    private var debugLines: [String] = []
    private var captureRetry = 0
    private var inOvershoot = 0.0
    private var overCount = 0
    private var recvWatchdog: Timer?
    private var idleStrikes = 0
    private var lastReplyConn: NWConnection?

    // MARK: 状态镜像与线程辅助

    /// 逻辑值立即生效（任意线程），@Published 镜像回主线程（只供 UI）
    private func setCap(_ v: Bool) {
        _cap = v
        DispatchQueue.main.async { self.capturing = v }
    }
    private func setRcv(_ v: Bool) {
        _rcv = v
        DispatchQueue.main.async { self.receiving = v }
    }
    private func pub(_ block: @escaping () -> Void) { DispatchQueue.main.async(execute: block) }

    private func refreshScreenCache() {
        cachedScreen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
        cachedPrimaryHeight = NSScreen.screens.first?.frame.height ?? cachedScreen.height
    }

    /// 接收看门狗（主线程 1s）：m 路径只写 lastRecvAt + 一次 nil 检查，
    /// 不再每条事件都重启主线程 Timer（120Hz 的 Timer 重建也是卡顿源之一）
    private func bumpRecvWatchdog() {
        lastRecvAt = Date().timeIntervalSince1970
        guard recvWatchdog == nil else { return }
        DispatchQueue.main.async {
            guard self.recvWatchdog == nil else { return }
            let t = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self, self._rcv else { return }
                guard Date().timeIntervalSince1970 - self.lastRecvAt > 3 else { return }
                let peerAlive = (self.lastReplyConn?.state == .ready)
                if peerAlive, self.idleStrikes < 400 {
                    self.idleStrikes += 1
                    return
                }
                self.dbg("recv timeout 空闲\(self.idleStrikes)轮")
                self.finishReceiving(reason: "timeout")
            }
            self.recvWatchdog = t
            RunLoop.main.add(t, forMode: .common)
        }
    }

    private func stopRecvWatchdog() {
        recvWatchdog?.invalidate(); recvWatchdog = nil
    }

    private func oppSide() -> ShareSide {
        switch side { case .right: return .left; case .left: return .right; case .up: return .down; case .down: return .up }
    }

    private init() {
        enabled = defaults.object(forKey: "kvm.enabled") as? Bool ?? true
        clipboardEnabled = defaults.object(forKey: "kvm.clipboard") as? Bool ?? true
        side = ShareSide(rawValue: defaults.string(forKey: "kvm.side") ?? "right") ?? .right
        keepFocusEnabled = defaults.object(forKey: "kvm.keepFocus") as? Bool ?? true
        axEverTrusted = defaults.bool(forKey: "kvm.axCredited")
        axTrusted = AXIsProcessTrusted()
        if axTrusted {
            axEverTrusted = true
            defaults.set(true, forKey: "kvm.axCredited")
        }
    }

    // MARK: 生命周期

    private var trustTimer: Timer?

    func start() {
        refreshScreenCache()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.refreshScreenCache() }
        refreshTrust()
        startTrustWatch()
        startListener()
        if enabled { installTap() }
        startClipboardWatch()
        startCursorGuard()
        applyEnabled()
    }

    private func startTrustWatch() {
        guard trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = AXIsProcessTrusted()
            if now != self.axTrusted {
                self.refreshAX()
            }
            if now, self.tap == nil, self.enabled { self.installTap() }
        }
        RunLoop.main.add(trustTimer!, forMode: .common)
    }

    /// 未授权时状态栏该说的话（stale 与 never 必须分开，见 AXState 注释）
    private var notTrustedText: String {
        axState == .stale ? "辅助功能授权已失效，点「重置授权」重建" : "需要在系统设置里允许辅助功能"
    }

    /// 唯一一处把「系统怎么说」翻译成「UI 该怎么讲」的地方
    func refreshAX() {
        let now = AXIsProcessTrusted()
        if now {
            if !axEverTrusted {
                axEverTrusted = true
                defaults.set(true, forKey: "kvm.axCredited")
                dbg("ax 首次授权")
            }
            axState = .ok
            axHint = ""
        } else {
            axState = axEverTrusted ? .stale : .never
            // 升级到这一版之前授过的权没有留下标记（旧版不记），所以「从未授权」这一档
            // 也要把「列表里明明开着却失效」的情况一起讲清楚，否则用户会卡在开关上反复点。
            axHint = axEverTrusted
                ? "这个程序以前授过权，现在失效了（签名变过，系统里的旧授权对不上它）：点「重置授权」，把旧条目清掉、重新申请一次，再在设置页把开关打开即可。"
                : "如果列表里 AlienMAC 已经在、开关也是开的，说明系统里的授权对不上当前这个程序：先点「重置授权」再开启；不行就按「−」删掉，再点「去授权」重新加回来。"
        }
        axTrusted = now
        status = now ? (enabled ? "已就绪" : "已关闭")
                     : (axState == .stale ? "辅助功能授权已失效，点「重置授权」重建" : "需要在系统设置里允许辅助功能")
    }

    func refreshTrust() { refreshAX() }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        refreshAX()
    }

    /// 当前这版程序自己的签名指纹。
    /// TCC 记的就是它：重签之后 cdhash 变了，系统里那条旧记录就对不上了，
    /// 于是「开关还亮着但 App 报未授权」——体检里把这串指纹写出来，方便对照。
    func selfSigningDigest() -> (cdhash: String, identifier: String) {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(rawValue: 0), &code) == errSecSuccess, let code else {
            return ("", "")
        }
        // 签名信息挂在静态代码对象上，运行中的 SecCode 要先转过去
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &staticCode) == errSecSuccess,
              let staticCode else { return ("", "") }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return ("", "") }
        let unique = (dict["unique"] as? Data) ?? Data()
        let hex = unique.map { String(format: "%02x", $0) }.joined()
        let ident = (dict["identifier"] as? String) ?? ""
        return (hex, ident)
    }

    /// 签名变了以后，系统里那条旧授权记录指向的是上一版二进制的签名，
    /// 列表里的开关通常还亮着、点也点不动，用户只能靠「−」删掉再手动加回来。
    /// 这里直接让 tccutil 把本 App 的辅助功能条目清掉，再重新申请一次，
    /// 新条目就会绑定到当前签名，用户只需要在设置页把开关拨一次。
    @discardableResult
    func resetAXGrant() -> Bool {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.alienmac.AlienMAC"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", "Accessibility", bundleID]
        do {
            try p.run()
            p.waitUntilExit()
            let ok = p.terminationStatus == 0
            dbg("ax 重置授权：" + (ok ? "已清除旧条目" : "tccutil 退出码 \(p.terminationStatus)"))
            // 旧条目的「授过权」标记一并作废，否则界面还会按 stale 讲故事
            if ok {
                axEverTrusted = false
                defaults.set(false, forKey: "kvm.axCredited")
            }
            refreshAX()
            return ok
        } catch {
            dbg("ax 重置授权失败：" + error.localizedDescription)
            refreshAX()
            return false
        }
    }

    /// 键鼠共享自检：把「通道是否通、权限是否真生效」压成一段人能看懂的话。
    /// 传输层和权限层经常被混为一谈（能收到事件 ≠ 能把事件打进系统），
    /// 分开列出来，排查时不用再靠猜。
    func selfTestReport() -> [String: Any] {
        refreshAX()
        var lines: [String] = []
        let axOK = axTrusted
        lines.append("辅助功能：" + (axOK ? "已生效" : (axState == .stale ? "已失效（签名变更，需重勾）" : "未授权")))
        let tapOK = (tapLayer != "none")
        lines.append("键盘事件监听：" + (tapOK ? "已挂上（\(tapLayer)）" : "未挂上（没权限时挂不上，属正常）"))
        // 系统那条授权记录认的是「当前这版二进制的 cdhash」，重签一次就会对不上。
        // 把指纹写进体检，出问题时能一眼分清是没授权、还是旧记录没清掉。
        let sign = selfSigningDigest()
        lines.append("签名指纹：" + (sign.cdhash.isEmpty
            ? "取不到（ad-hoc 或未签名时正常）"
            : String(sign.cdhash.prefix(12)) + "…（" + sign.identifier + "）"))
        if axState == .stale {
            lines.append("授权对不上：系统里那条记录记的是上一版签名，点「重置授权」重建即可")
        }
        let listenOK = (listener != nil)
        lines.append("输入端口 8898：" + (listenOK ? "在监听" : "没起来"))
        let peer = peerHost ?? ""
        lines.append("对端：" + (peer.isEmpty ? "还没连上任何一台" : peer + (latencyMs > 0 ? "（\(latencyMs)ms）" : "")))
        lines.append("剪贴板：" + (clipboardEnabled ? "开启，最近 \(lastClipSummary.isEmpty ? "无收发" : lastClipSummary)" : "关闭"))
        // 光标这一行是「两台鼠标一起动」的现场读数：抓取中必须藏住 + 解耦 + 不漏
        if capturing {
            let hide = cursorHidden ? "已隐藏" : "❌还没藏住"
            let dec = cursorDecoupledNow ? "已解耦" : "❌未解耦"
            lines.append("本机光标：抓取中（\(hide) / \(dec)，被带走 \(driftLeaks) 次）")
        } else {
            lines.append("本机光标：未抓取，正常显示")
        }
        // 交还原因：以前只有一句 leave，撞边交还和对端异常退出在读数上完全一样，没法据此定位
        if inLeave > 0 {
            lines.append("对端还给我：撞边 \(leaveByEdge) / Esc \(leaveByEsc) / 中断 \(leaveByAbort) / 主动结束 \(leaveByRelease) / 超时 \(leaveByTimeout)")
        }
        if !lastHandbackWhy.isEmpty {
            let back = ["edge": "指针滑回边缘", "esc": "按 Esc 退回", "timeout": "对端静默超时", "release": "正常结束"][lastHandbackWhy] ?? lastHandbackWhy
            lines.append("上次本机交还：" + back)
        }
        if !lastCursorTest.isEmpty {
            let drift = (lastCursorTest["drift"] as? Double) ?? -1
            let settled = (lastCursorTest["driftSettled"] as? Double) ?? -1
            let consumed = (lastCursorTest["consumed"] as? Int) ?? 0
            let steps = (lastCursorTest["steps"] as? Int) ?? 0
            lines.append("光标自测：" + (drift <= 1 && settled <= 1
                ? "通过（吞 \(consumed)/\(steps)，本机没被带走）"
                : "有漏（即时 \(drift)px / 300ms 后 \(settled)px，吞 \(consumed)/\(steps)）"))
        }
        let verdict: String
        if axOK && listenOK {
            verdict = "两台都授权后即可跨屏键鼠"
        } else if !listenOK {
            verdict = "端口没起来，先看防火墙或端口占用"
        } else if axState == .stale {
            verdict = "通道正常，系统里的旧授权对不上当前签名，点「重置授权」重建"
        } else {
            verdict = "通道正常，缺辅助功能授权，只能用剪贴板"
        }
        lines.append("结论：" + verdict)
        return [
            "trusted": axOK,
            "axState": axState.rawValue,
            "axHint": axHint,
            "tapLayer": tapLayer,
            "listening": listenOK,
            "peer": peer,
            "clip": clipboardEnabled,
            "curtest": lastCursorTest,
            "curHidden": cursorHidden,
            "curDecoupled": cursorDecoupledNow,
            "driftLeaks": driftLeaks,
            "escExits": escExits,
            "cdhash": sign.cdhash,
            "signID": sign.identifier,
            "report": lines.joined(separator: "\n")
        ]
    }

    /// 在访达里选中对端刚发过来的文件
    func revealLastClip() {
        guard !lastClipDir.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: lastClipDir)])
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 对端体检结果：只读，不带任何控制意图
    struct PeerHealth {
        var host: String = ""
        var trusted: Bool = false
        var axState: String = ""
        var tapLayer: String = ""
        var cdhash: String = ""
    }

    /// 键鼠不通最常见的两种情形——本机好了但对端没授权、或对端记的是旧签名——
    /// 以前只能跑到对端那台电脑上翻一遍。这里直接问对端的 /api/kvm/selftest，
    /// 把「它对不对、跟本机是不是同一份签名」一次拿回来。全程只读。
    func probePeer(completion: @escaping (PeerHealth?) -> Void) {
        let targets = peerTargets() ?? (peerHost.map { [$0] } ?? [])
        guard let host = targets.first, !host.isEmpty else { completion(nil); return }
        guard let url = URL(string: "http://\(host):8899/api/kvm/selftest") else { completion(nil); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4
        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            guard let self else { return }
            if let err {
                self.dbg("peer 体检→\(host) 失败：\(err.localizedDescription)")
                completion(nil)
                return
            }
            guard let data,
                  let js = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                completion(nil)
                return
            }
            var h = PeerHealth(host: host)
            h.trusted = (js["trusted"] as? Bool) ?? false
            h.axState = (js["axState"] as? String) ?? ""
            h.tapLayer = (js["tapLayer"] as? String) ?? ""
            h.cdhash = (js["cdhash"] as? String) ?? ""
            completion(h)
        }.resume()
    }

    deinit {
        pinSource?.cancel()
        if cursorHidden { CGDisplayShowCursor(CGMainDisplayID()) }
        if cursorDecoupled { CGAssociateMouseAndMouseCursorPosition(1) }
    }

    private func applyEnabled() {
        if enabled {
            startListener()
            installTap()
            status = axTrusted ? "已就绪" : notTrustedText
        } else {
            stopTap()
            releaseCapture()
            recoupleCursor(at: nil)
            showCursor()
            listener?.cancel(); listener = nil
            outbound?.cancel(); outbound = nil
            status = "已关闭"
        }
    }

    // MARK: 监听（接收对端的输入事件）

    /// 键鼠小包必须禁 Nagle：默认开启时 120Hz 的移动包会被攒着合并，
    /// 对端看到的是一顿一顿的批量位移，而不是连续轨迹。
    private func tcpParams() -> NWParameters {
        let opt = NWProtocolTCP.Options()
        opt.noDelay = true
        let p = NWParameters(tls: nil, tcp: opt)
        p.allowLocalEndpointReuse = true
        return p
    }

    private func startListener() {
        guard listener == nil else { return }
        do {
            let l = try NWListener(using: tcpParams(), on: NWEndpoint.Port(rawValue: port)!)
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

    private func receiveLoop(_ conn: NWConnection, isInbound: Bool = true) {
        // 出站连接也要读：ack / leave 是沿「发出去的那条连接」回来的，
        // 旧代码只读 inbound，ack 永远收不到，延迟和握手全都失效
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lastDataAt = CACurrentMediaTime()
                self.dbg("raw \(data.count)b in=\(isInbound)")
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    guard let d = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    // 直接在本串行队列处理：移动事件不再绕道主线程，
                    // 主线程渲染再忙，对端指针也能 120Hz 连续落地
                    self.handleInbound(obj, reply: conn)
                }
            }
            if done || err != nil {
                conn.cancel()
                if isInbound {
                    self.inbound = nil
                    self.flushRecvPost()
                    self.stopRecvPost()
                    self.setRcv(false)
                    self.pub { if !self._cap { self.status = self.axTrusted ? "已就绪" : self.notTrustedText } }
                }
            } else { self.receiveLoop(conn, isInbound: isInbound) }
        }
    }

    // MARK: 发送

    private func connectOutbound(to host: String) {
        // 关键修复：只有「换了目标」或「上一次真失败」才重建连接。
        // 旧写法在连接还没 ready 时每来一个鼠标事件就 cancel 重建，
        // 结果是 events 疯涨、对端一条都收不到（用户看到的边缘闪烁就是这个）
        if let old = outbound, outboundHost != host {
            old.stateUpdateHandler = nil
            old.cancel()
            outbound = nil; outboundReady = false
        }
        if outboundHost == host, let c = outbound {
            switch c.state {
            case .ready, .preparing, .waiting: return
            default: break
            }
        }
        outbound?.cancel()
        outboundReady = false
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: tcpParams())
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.outboundReady = true
                self.flushSendQueue()
            case .failed, .cancelled:
                // 只处理「当前这条」连接的失败：旧会话的连接被对端 cancel 掉时，
                // 它的回调晚到一步会把刚开始的新会话直接 abort（表现为一进边缘就弹回、来回闪）
                guard self.outbound === conn else { return }
                self.outbound = nil; self.outboundHost = nil; self.outboundReady = false
                // 已在串行队列 q 上，直接重试/退出，不再绕主线程
                if self._cap {
                    self.captureRetry += 1
                    if self.captureRetry <= 1, let host = self.captureHost {
                        self.dbg("retry connect #\(self.captureRetry)")
                        self.connectOutbound(to: host)
                    } else {
                        self.abortCapture("对端连接失败，已退出跨屏")
                    }
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
        outbound = conn
        outboundHost = host
        // 立刻挂读循环：连接长期停在 preparing 时数据照样送到，但没人读，
        // ack/leave 就永远收不到（表现为「正在连接对端…」卡死、指针回不来）
        receiveLoop(conn, isInbound: false)
    }

    private func flushSendQueue() {
        guard let conn = outbound, outboundReady else { return }
        let items = sendQueue
        sendQueue.removeAll()
        for d in items { conn.send(content: d, completion: .contentProcessed { _ in }) }
    }

    private func rawSend(_ data: Data, to host: String) {
        connectOutbound(to: host)
        guard let conn = outbound else { return }
        if outboundReady {
            conn.send(content: data, completion: .contentProcessed { _ in })
        } else {
            sendQueue.append(data)
            if sendQueue.count > 600 { sendQueue.removeFirst(sendQueue.count - 600) }
            // .ready 与 append 之间有竞态：enter 可能排在 flush 之后，永远卡在队列里发不出去
            queue.asyncAfter(deadline: .now() + 0.06) { [weak self] in self?.flushSendQueue() }
        }
    }

    private func send(_ obj: [String: Any]) {
        // 所有网络写统一进串行队列：tap 线程 / 主线程 / pin timer 都从这里过，
        // sendQueue、outboundReady 等共享状态只在 q 上访问，彻底去掉竞态
        queue.async { self.sendOnQueue(obj) }
    }

    private func sendOnQueue(_ obj: [String: Any]) {
        // 抓取期间固定发到当初接管的那台，别因为对端列表刷新中途换了目标
        let target = _cap ? (captureHost ?? peerHost) : peerHost
        guard let target else { return }
        switch obj["t"] as? String {
        case "enter": outEnter += 1; dbg("→ enter sid=\(sid) to=\(target)")
        case "leave": outLeave += 1; dbg("→ leave sid=\(obj["sid"] ?? 0)")
        default: break
        }
        guard let data = (try? JSONSerialization.data(withJSONObject: obj)).map({ $0 + Data("\n".utf8) }) else { return }
        rawSend(data, to: target)
    }

    var peerHost: String? {
        let svc = LanPeerService.shared
        // 本机所有网卡地址：一台机器同时开 Wi‑Fi 和有线时，扫描会把这些地址当成「三台设备」，
        // 其中就有它自己。必须先把本机地址全部剔除，否则事件会发给自己（表现为只到边缘过不去）
        let own = WebBridge.allIPv4s()
        let online = svc.peers.filter { $0.reachable && !$0.manual && !own.contains($0.host) }
        // 同一台机器多网卡只算一台：按 deviceID 去重，没有 deviceID 的按 host 去重
        var unique: [LanPeer] = []
        for peer in online {
            if !peer.peerDeviceID.isEmpty {
                guard !unique.contains(where: { $0.peerDeviceID == peer.peerDeviceID }) else { continue }
            } else {
                guard !unique.contains(where: { $0.host == peer.host }) else { continue }
            }
            unique.append(peer)
        }
        guard !unique.isEmpty else { return nil }
        // 优先做过双向同步的那台（多网卡合并后，同步标记可能还挂在旧地址上，按 deviceID 认回来）
        let syncedDevices = Set(unique.filter { svc.syncIDs.contains($0.id) }.map { $0.peerDeviceID })
        if let p = unique.first(where: { !$0.peerDeviceID.isEmpty && syncedDevices.contains($0.peerDeviceID) }) { return p.host }
        if let p = unique.first(where: { svc.syncIDs.contains($0.id) }) { return p.host }
        // 其次优先版本可识别（真 AlienMAC）的，最后才退回任意可达项
        if let p = unique.first(where: { !$0.version.isEmpty && !$0.paused }) { return p.host }
        return unique.first(where: { !$0.paused })?.host
    }


    // 回 ack / leave 必须走「对端连进来的那条连接」。
    // 旧写法用 send() 另开一条出站连接，会把对端的 inbound 顶掉（listener 收到新连接就 cancel 旧的），
    // 于是 receiving 被瞬间清成 false，跨屏当场断掉。
    private let dbgLock = NSLock()
    private func dbg(_ s: String) {
        let line = "\(Int(Date().timeIntervalSince1970 * 1000)) \(s)"
        dbgLock.lock()
        debugLines.append(line)
        if debugLines.count > 120 { debugLines.removeFirst(debugLines.count - 120) }
        dbgLock.unlock()
    }

    var debugLog: String {
        dbgLock.lock(); defer { dbgLock.unlock() }
        return debugLines.joined(separator: "\n")
    }

    // 回包一律沿「送进请求的那条连接」回。旧代码只看 self.inbound，
    // 一旦 inbound 被后到的连接顶替（或已关闭），ack/leave 就静默发不出去，
    // 发送端永远「正在连接对端…」，指针再也回不来
    private func sendOnInbound(_ obj: [String: Any], on conn: NWConnection? = nil) {
        if obj["t"] as? String == "ack" { outAck += 1 }
        dbg("→ \(obj["t"] ?? "?") reply conn=\((conn ?? inbound) != nil) inbound=\(inbound != nil)")
        guard let conn = conn ?? inbound,
              let data = (try? JSONSerialization.data(withJSONObject: obj)).map({ $0 + Data("\n".utf8) }) else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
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
        let tapCallback: CGEventTapCallBack = { _, type, event, ref in
            let svc = Unmanaged<KVMService>.fromOpaque(ref!).takeUnretainedValue()
            return svc.handleTap(type: type, event: event)
        }
        // 必须装在 HID 层（cghidEventTap）：只有这一层吞掉事件，WindowServer 才不会先挪动硬件光标。
        // 之前装在 session 层，光标其实一直在跟着鼠标跑，只能靠 120Hz 把它拽回来 → 肉眼看到抖动/飘移。
        // 两层行为差别极大，所以把「实际拿到哪一层」记下来暴露给 /api/kvm/status，
        // 排查「两边指针同时动」时第一眼就能看出是不是退到了 session 层。
        var layer = "hid"
        var t = CGEvent.tapCreate(tap: .cghidEventTap,
                                  place: .headInsertEventTap,
                                  options: .defaultTap,
                                  eventsOfInterest: CGEventMask(mask),
                                  callback: tapCallback,
                                  userInfo: Unmanaged.passUnretained(self).toOpaque())
        if t == nil {
            layer = "session"
            t = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                  place: .headInsertEventTap,
                                  options: .defaultTap,
                                  eventsOfInterest: CGEventMask(mask),
                                  callback: tapCallback,
                                  userInfo: Unmanaged.passUnretained(self).toOpaque())
        }
        guard let t else {
            axTrusted = false
            status = "未获辅助功能权限，键鼠共享暂不可用"
            return
        }
        tapLayer = layer
        dbg("tap layer=\(layer)")
        tap = t
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        // tap 放独立高优先级线程的 RunLoop，不再挂在主线程：
        // 主线程被 SwiftUI/3D 渲染占住时，采集一样 120Hz 出包，不会整段丢帧
        let sem = DispatchSemaphore(value: 0)
        let th = Thread { [weak self] in
            guard let self else { sem.signal(); return }
            let rl = CFRunLoopGetCurrent()
            self.tapRunLoop = rl
            if let src = self.runLoopSource { CFRunLoopAddSource(rl, src, .commonModes) }
            CGEvent.tapEnable(tap: t, enable: true)
            sem.signal()
            while self.tap != nil {
                CFRunLoopRunInMode(.defaultMode, 0.5, false)
            }
        }
        th.name = "alienmac.kvm.tap"
        th.qualityOfService = .userInteractive
        tapThread = th
        th.start()
        sem.wait()
    }

    private func stopTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        tap = nil                       // 通知 tap 线程退出 runloop
        if let rl = tapRunLoop { CFRunLoopWakeUp(rl) }
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
    }

    private let magic: Int64 = 0x414C49454E // "ALIEN"，标记本程序注入的合成事件，避免自己再吃一遍

    private func handleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if event.getIntegerValueField(.eventSourceUserData) == magic { return Unmanaged.passUnretained(event) }
        // 兜底：没在抓取却还解耦着，说明上一场异常退出，立刻恢复，否则本机鼠标会「动不了」。
        // 但预冻结后的 1 秒内不能撤：那 1 秒正是 beginCapture 在主线程排队的窗口。
        if !_cap, cursorDecoupled,
           Date().timeIntervalSince1970 - preFreezeAt > 1.0 { recoupleCursor(at: nil) }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapDisabledCount += 1
            dbg("tap disabled by system (#\(tapDisabledCount))，已重新启用")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            // 被禁用那段漏出去的硬件位移已经把光标推走了，这里立刻复位并行把累积位移发出去，
            // 否则用户会看到本机指针跟着动一下（「两边同时动」的另一半来源）
            if _cap {
                pinToFrozen()
                hideCursor()
                flushMoves()
                // tap 被停期间漏过去的抬起事件会直接落到本机，对端就一直卡在「拖拽中」，
                // 这里补一条抬起把状态收干净（宁可少拖一下，不能拖不动）
                accLock.lock(); let hb = heldBtn; heldBtn = -1; accLock.unlock()
                if hb >= 0 { queueSend(["t": "b", "btn": hb, "down": false]) }
            }
            return Unmanaged.passUnretained(event)
        }
        // NSEvent.mouseLocation 要经 IPC 问 WindowServer，一条鼠标事件就是一次往返。
        // AW558 开到 1000Hz 时这里每秒问 1000 次，tap 回调必然超预算，
        // 系统就发 tapDisabledByTimeout 把整个 tap 停掉——那段时间事件全漏给本机，
        // 指针就跟着物理鼠标跑（「两边一起动」的元凶）。
        // 抓取期间根本用不到它（位移只取事件自带的 delta），所以只在未抓取分支里算。
        let screen = cachedScreen

        if _cap {
            switch type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
                let hdx = event.getDoubleValueField(.mouseEventDeltaX)
                let hdy = event.getDoubleValueField(.mouseEventDeltaY)
                captureMoves += 1
                // 本 App 一失去前台，新前台的 AppKit 就会把「鼠标/光标关联」重置回 1
                // （它那边要正常画指针）。只靠 4ms 的补压定时源挡不住：后台态被 App Nap
                // 合并后可能只剩几 Hz，空窗里物理鼠标直接推动本机光标 —— 用户看到的就是
                // 「App 没有焦点时，两边的鼠标同时动」。所以事件到手这一拍就自己按回去，
                // 节流到最短 10ms 一次，避免 1000Hz 鼠标把 tap 回调拖到超预算被系统停用。
                let nowTick = CACurrentMediaTime()
                if nowTick - lastTapDecoupleAt > 0.010 {
                    lastTapDecoupleAt = nowTick
                    CGAssociateMouseAndMouseCursorPosition(0)
                    tapDecoupleReasserts += 1
                }
                // CG 事件增量的 y 已经是「屏幕坐标向下为正」，必须原样转发；
                // 之前取反导致对端垂直方向颠倒（上推变下移）
                if abs(hdx) < 400, abs(hdy) < 400 {
                    // 只做累加，绝不在 tap 回调里做 JSON/网络：鼠标 1000Hz 时回调一慢，
                    // 系统就会把整个 tap 禁用（tapDisabledByTimeout），事件全部漏出去，指针就乱跑
                    accLock.lock(); accDX += hdx; accDY += hdy; accLock.unlock()
                }
                // 抓取期间光标已与硬件解耦（见 decoupleCursor），它不会再跑出去，
                // 这里绝不能再 warp：warp 产生的合成移动会被自己吃回去，表现为对端指针「闪、乱跳」
                return nil
            case .scrollWheel:
                send(["t": "s", "dy": Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
                      "dx": Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))])
                return nil
            case .leftMouseDown, .leftMouseUp:
                let dn = type == .leftMouseDown
                accLock.lock(); heldBtn = dn ? 0 : -1; accLock.unlock()
                var o: [String: Any] = ["t": "b", "btn": 0, "down": dn]
                if dn { o["cc"] = Int(event.getIntegerValueField(.mouseEventClickState)) }
                queueSend(o)
                return nil
            case .rightMouseDown, .rightMouseUp:
                let dn = type == .rightMouseDown
                accLock.lock(); heldBtn = dn ? 1 : -1; accLock.unlock()
                var o: [String: Any] = ["t": "b", "btn": 1, "down": dn]
                if dn { o["cc"] = Int(event.getIntegerValueField(.mouseEventClickState)) }
                queueSend(o)
                return nil
            case .keyDown:
                // Esc 连按两次 = 本地强制退回（逃生口）。
                // 抓取期间本机吞掉了全部输入：远端的连接没断、但指针又顶不到返回边缘时，
                // 用户会被困在这台机器上，什么都点不了。单按 Esc 照旧转发给对端
                // （远端可能正拿它关弹窗），只有 1.2 秒内连按两次才算逃生。
                if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
                    let now = Date().timeIntervalSince1970
                    accLock.lock(); let prev = escAt; escAt = now; accLock.unlock()
                    if now - prev < 1.2 {
                        accLock.lock(); escAt = 0; escExits += 1; accLock.unlock()
                        let existed = self._cap
                        self.queue.async { self.abortCapture("已按 Esc×2 手动退回本机", why: "esc") }
                        // 第二次 Esc 连对端都不发：它已经被当成逃生指令用掉了
                        return existed ? nil : Unmanaged.passUnretained(event)
                    }
                }
                sendKey(event, down: true)
                return nil
            case .keyUp:
                sendKey(event, down: false)
                return nil
            case .flagsChanged:
                queueSend(["t": "f", "flags": Int(event.flags.rawValue)])
                return nil
            default:
                return nil
            }
        }

        // 没在捕获：先看指针是否已离开那条边足够远，再允许重新接管
        if type == .mouseMoved {
            // 坐标直接用事件自带的 location（CG 坐标，原点左上），换算成 NS 坐标（原点左下）。
            // 绝不能再调 NSEvent.mouseLocation：那是每个事件一次 WindowServer 往返，
            // 1000Hz 鼠标就是每秒 1000 次 IPC，tap 回调必然超预算，系统直接
            // tapDisabledByTimeout 把整个 tap 停掉 —— 停掉的那段时间事件全部漏给
            // WindowServer，物理鼠标把本机指针推着走，用户看到的就是「两台鼠标同时动」。
            let loc = CGPoint(x: event.location.x, y: cachedPrimaryHeight - event.location.y)
            // 只认「正朝这条边推过去」的动作：停在边缘不动不该反复触发接管，
            // 这是之前「来回闪、指针冻住」的直接来源
            let dx = loc.x - prevTapLoc.x, dy = loc.y - prevTapLoc.y
            prevTapLoc = loc
            let movingIn: Bool
            switch side {
            case .right: movingIn = dx > 0
            case .left: movingIn = dx < 0
            case .up: movingIn = dy > 0
            case .down: movingIn = dy < 0
            }
            let dist: CGFloat
            switch side {
            case .right: dist = screen.maxX - loc.x
            case .left: dist = loc.x - screen.minX
            case .up: dist = screen.maxY - loc.y
            case .down: dist = loc.y - screen.minY
            }
            if dist > rearmDistance { edgeArmed = true }
            if edgeArmed, movingIn, abs(dx) < 200, abs(dy) < 200,
               !_rcv, enabled, Date().timeIntervalSince1970 > suppressUntil,
               let host = peerHost, !host.isEmpty {
                var hit = false
                switch side {
                case .right where loc.x >= screen.maxX - 1.5: hit = true
                case .left where loc.x <= screen.minX + 1.5: hit = true
                case .up where loc.y >= screen.maxY - 1.5: hit = true
                case .down where loc.y <= screen.minY + 1.5: hit = true
                default: break
                }
                if hit {
                    // 先在 tap 线程就地冻结光标，再把接管交给主线程。
                    // 主线程可能正被 SwiftUI / 3D 渲染占住几十毫秒，那段空窗里 _cap 还是 false，
                    // 事件会原样放行、硬件照样推着本机光标跑 —— 用户看到的就是「两边一起动」。
                    // 解耦是全局纯 C 调用，在 tap 里只要微秒级，光标当场停住。
                    preFreezeFromTap()
                    // 接管直接进 KVM 串行队列，不再绕主线程：
                    // SwiftUI / 3D 渲染一占住主线程，这一步就要等几十毫秒，
                    // 那段时间事件没人收、enter 也没发出去 —— 就是「进到另一台会卡一下」。
                    self.queue.async { self.beginCapture(host) }
                    // 吞掉这一条：光标不会被推到屏幕外再拽回来（边缘闪一下的来源）
                    return nil
                }
            }
        }
        return Unmanaged.passUnretained(event)
    }

    // 用硬件增量而不是「上次坐标差」：抓取期间指针被钉在屏幕内，位置差会被钉住归零，
    // 于是横向永远算不出位移（对端只能上下动、一到边缘就来回闪）
    // tap 回调里绝不做 JSON 编码和网络发送：鼠标 1000Hz 时回调一超时，系统就发
    // tapDisabledByTimeout 把整个 tap 停掉，那段时间的事件全部漏给 WindowServer，
    // 本机指针就会跟着鼠标动一下——用户看到的就是「两边同时在动」。
    // 除鼠标增量以外的其他事件（滚轮/按键/修饰键）一律先入队，由 120Hz 定时器统一发。
    private var pendingOut: [[String: Any]] = []

    private var accDX: Double = 0
    private var accDY: Double = 0
    private let accLock = NSLock()

    /// 把这一小段时间里累积的硬件位移合成一条发出去（鼠标 1000Hz 也只发 120Hz）
    private func flushMoves() {
        accLock.lock()
        let dx = accDX, dy = accDY
        // 关键：不足阈值时**不能清零**，要留着下一拍继续累。
        // 旧写法每 4ms 无条件清零再判 0.3px，慢速移动时每拍的 0.05px 全被丢掉，
        // 指针就一段一段地跳（用户说的「不够流畅」就是这个）。
        let hit = abs(dx) >= 0.02 || abs(dy) >= 0.02
        if hit { accDX = 0; accDY = 0 }
        accLock.unlock()
        guard hit else { return }
        forwardMove(dx: dx, dy: dy)
    }

    private func queueSend(_ obj: [String: Any]) {
        accLock.lock()
        pendingOut.append(obj)
        if pendingOut.count > 256 { pendingOut.removeFirst(pendingOut.count - 256) }
        accLock.unlock()
    }

    private func flushOut() {
        accLock.lock()
        let items = pendingOut
        pendingOut.removeAll(keepingCapacity: true)
        accLock.unlock()
        for item in items { send(item) }
    }

    private func forwardMove(dx rawDX: Double, dy rawDY: Double) {
        // 单条位移夹在 ±200：一次 warp / 一次事件合并异常就能攒出几百像素，
        // 对端会把指针直接甩出屏幕、当场判定「用户往反方向推了」而交还控制权 ——
        // 这就是「进去一眨眼就弹回、两边指针看起来都在动」的机械原因。
        let dx = max(-200, min(200, rawDX))
        let dy = max(-200, min(200, rawDY))
        guard abs(dx) >= 0.01 || abs(dy) >= 0.01 else { return }
        fwdSeq += 1
        if fwdSeq <= 10 || abs(rawDX) > 60 || abs(rawDY) > 60 {
            dbg("fwd#\(fwdSeq) dx=\(Int(rawDX)) dy=\(Int(rawDY))")
        }
        accLock.lock(); let hb = heldBtn; accLock.unlock()
        // ts 是发送时刻的墙钟毫秒。绝不能用 CACurrentMediaTime：它是「开机以来」的单调时钟，
        // 两台机器零点不同，相减只会得到负数或天文数字，延迟永远统计不出来（2.30.0 实测踩到）。
        // 两台都走 NTP，墙钟差在 1ms 内，用来判断手感足够。
        var p: [String: Any] = ["t": "m", "dx": dx, "dy": dy, "ts": Date().timeIntervalSince1970 * 1000]
        // 按住键时的移动必须让对端还原成 *MouseDragged，否则窗口根本不会跟着走
        if hb >= 0 { p["bd"] = hb }
        send(p)
        bumpEventsSent()
    }

    // MARK: 移动链路遥测（接收端统计，供 /api/kvm/status 与真机手感对照）

    private let moveStatLock = NSLock()
    private var mMoveCount = 0            // 本统计窗口内收到的 m 消息数
    private var mMoveWindowStart = CACurrentMediaTime()
    private var mMoveRate = 0.0           // 每秒消息数
    private var mLatEma = 0.0             // 延迟指数平均（ms）
    private var mLatMax = 0.0             // 最大延迟（ms）
    private var mLatBase = Double.nan       // 一轮会话内 (接收端墙钟 - 发送端时间戳) 的最小值 = 钟差 + 最小传输耗时

    // MARK: 接收端投递（把「投合成事件」从收包路径上摘出去，并且不留一拍量化）
    //
    // 2.30.4 把投递从收包路径上摘到 4ms 定时源上，收包不再被顶住；可定时源本身带来
    // 0~4ms 的量化等待，再和发送端 4ms 的汇总拍叠在一起，真机上剩下的就是那「一点点停顿」。
    // 现在改成「脏了就立刻投」：收包只把最新坐标塞进邮箱，投递专线已经在跑就只置脏，
    // 跑完再看一眼邮箱、有更新的接着投。投递次数天然等于收包次数，也不再落后半拍。
    private let postQ = DispatchQueue(label: "alienmac.kvm.post")
    private let postLock = NSLock()
    private var mailPos = CGPoint.zero
    private var mailDrag = -1
    private var mailDirty = false
    private var mailGen = 0
    private var postRunning = false
    private var postGen = 0                 // 每轮接收会话自增：投递专线据此丢弃上一轮残留的位置
    private var fwdSeq = 0                  // 本轮会话已转发的位移条数（诊断用）
    private var lastDataAt: Double = 0       // 本批数据到达的时刻（CACurrentMediaTime 单调时钟）
    private var recvPostMaxMs = 0.0         // 单次投递最长耗时（ms），用来判断投递是不是瓶颈
    private var rxEma = 0.0                  // 收包→入邮箱 的耗时（ms）：解析 + 抢锁 + 叫醒专线
    private var rxMax = 0.0
    private var latRing = [Double](repeating: -1, count: 256)  // 最近 256 条额外延迟，算 p95
    private var latRingIdx = 0

    private func noteMoveReceived(rawMs: Double?) {
        moveStatLock.lock()
        mMoveCount += 1
        if let raw = rawMs, raw > -2000, raw < 2000 {
            // 两台机的墙钟不可能完全一致（实测差 40ms 上下），所以绝对值没有意义。
            // 取「本轮最小值」当基准：它吃掉钟差 + 最小单程耗时，剩下的就是额外延迟（排队/抖动）。
            if mLatBase.isNaN || raw < mLatBase { mLatBase = raw }
            let lat = raw - mLatBase
            mLatEma = mLatEma == 0 ? lat : mLatEma * 0.85 + lat * 0.15
            if lat > mLatMax { mLatMax = lat }
            latRing[latRingIdx % latRing.count] = lat
            latRingIdx += 1
        }
        let now = CACurrentMediaTime()
        let dt = now - mMoveWindowStart
        if dt >= 1.0 {
            mMoveRate = Double(mMoveCount) / dt
            mMoveCount = 0
            mMoveWindowStart = now
        }
        moveStatLock.unlock()
    }

    private func noteRxMs(_ ms: Double) {
        moveStatLock.lock()
        rxEma = rxEma == 0 ? ms : rxEma * 0.8 + ms * 0.2
        if ms > rxMax { rxMax = ms }
        moveStatLock.unlock()
    }

    /// rxMs/rxMax：数据到达 → 塞进邮箱 的耗时；postMs：邮箱 → CGEvent 落地 的耗时。
    /// 两段加起来才是接收端处理耗时，跟网络无关，出问题能直接指到是哪一段。
    var recvRxEma: Double { moveStatLock.lock(); defer { moveStatLock.unlock() }; return rxEma }
    var recvRxMax: Double { moveStatLock.lock(); defer { moveStatLock.unlock() }; return rxMax }
    var moveLatencyP95: Double {
        moveStatLock.lock(); defer { moveStatLock.unlock() }
        let v = Array(latRing.prefix(min(latRingIdx, latRing.count))).filter { $0 >= 0 }.sorted()
        guard !v.isEmpty else { return 0 }
        return v[min(v.count - 1, Int(Double(v.count) * 0.95))]
    }

    /// mrate: 对端每秒推来多少条移动；mlat/mlatMax: 相对本轮的额外延迟（ms）
    var moveLatencyEma: Double { moveStatLock.lock(); defer { moveStatLock.unlock() }; return mLatEma }
    var moveLatencyMax: Double { moveStatLock.lock(); defer { moveStatLock.unlock() }; return mLatMax }
    var moveRate: Double { moveStatLock.lock(); defer { moveStatLock.unlock() }; return mMoveRate }
    var recvPostMax: Double { moveStatLock.lock(); defer { moveStatLock.unlock() }; return recvPostMaxMs }

    private func startRecvPost() {
        // 投递专线常驻，不需要另起定时源；这里只清掉上一轮可能残留的脏标记
        postLock.lock(); mailDirty = false; mailGen = postGen; postLock.unlock()
    }

    private func stopRecvPost() {
        // 轮次号 +1：专线上若还有一拍没走完，它会看到轮次变了直接丢掉，
        // 免得会话结束后又把指针往边线上拽一下（交还后指针被拽回边缘的老毛病）
        postLock.lock(); mailDirty = false; postGen += 1; postLock.unlock()
    }

    /// 收包路径只做这一件事：把最新位置塞进邮箱，必要时叫醒投递专线。
    /// 绝不能在这里直接投递——投递一旦变慢（合成事件管线阻塞），收包就被顶住，
    /// TCP 里排队的后续消息一起变晚，真机上就是指针「顿一下」。
    private func enqueuePost(_ p: CGPoint, drag: Int) {
        postLock.lock()
        mailPos = p
        mailDrag = drag
        mailGen = postGen
        mailDirty = true
        let need = !postRunning
        if need { postRunning = true }
        postLock.unlock()
        if need { postQ.async { [weak self] in self?.drainPost() } }
    }

    /// 投递专线：邮箱里有更新的位置就一直投；只投最新值，中间过期的位置直接丢——
    /// 指针要的是「现在在哪」，不是把每一条消息都重放一遍。
    private func drainPost() {
        while true {
            postLock.lock()
            if !mailDirty { postRunning = false; postLock.unlock(); return }
            mailDirty = false
            let p = mailPos
            let drag = mailDrag
            let gen = mailGen
            let stale = (gen != postGen)
            postLock.unlock()
            if stale { continue }
            let t0 = CACurrentMediaTime()
            switch drag {
            case 0: postMouse(.leftMouseDragged, p, button: .left)
            case 1: postMouse(.rightMouseDragged, p, button: .right)
            case 2: postMouse(.otherMouseDragged, p, button: .center)
            default: postMouse(.mouseMoved, p)
            }
            let ms = (CACurrentMediaTime() - t0) * 1000
            moveStatLock.lock()
            if ms > recvPostMaxMs { recvPostMaxMs = ms }
            moveStatLock.unlock()
        }
    }

    /// 有序屏障：投按下/抬起、收尾之前，先把积压的位置投完，保证「移动 → 按下」的先后不乱
    private func flushRecvPost() {
        postLock.lock()
        let dirty = mailDirty
        postLock.unlock()
        guard dirty else { return }
        postQ.sync { [weak self] in self?.drainPost() }
    }

    func resetMoveStats() {
        moveStatLock.lock()
        mMoveCount = 0; mMoveWindowStart = CACurrentMediaTime()
        mMoveRate = 0; mLatEma = 0; mLatMax = 0; mLatBase = Double.nan
        recvPostMaxMs = 0
        rxEma = 0; rxMax = 0; latRingIdx = 0; latRing = [Double](repeating: -1, count: 256)
        moveStatLock.unlock()
    }

    /// 120Hz 的 pin 队列不能直接改 @Published：Combine 会在该队列上同步求值
    /// SwiftUI 的 body（ContentView 体量很大），一路递归到爆栈。
    /// 所以后台只累加裸计数，每 0.25 秒回主线程合并发布一次。
    var eventsSentTotal: Int {
        eventsLock.lock(); defer { eventsLock.unlock() }
        return eventsSentRaw
    }

    private func bumpEventsSent() {
        eventsLock.lock()
        eventsSentRaw += 1
        let needSchedule = !eventsFlushPending
        if needSchedule { eventsFlushPending = true }
        eventsLock.unlock()
        guard needSchedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.eventsLock.lock()
            self.eventsFlushPending = false
            let v = self.eventsSentRaw
            self.eventsLock.unlock()
            if v != self.eventsSent { self.eventsSent = v }
        }
    }

    func simulateCapture() {
        guard enabled, !_cap else { return }
        queue.async {
            guard let host = self.peerHost else { return }
            // 脚本连跑时上一场可能还停在「接收」态，先收尾再开始，否则 capture 被 guard 吃掉
            if self._rcv { self.finishReceiving(reason: "release") }
            self.edgeArmed = true
            self.beginCapture(host)
        }
    }

    func armEdge() { edgeArmed = true }

    var cursorPoint: CGPoint { NSEvent.mouseLocation }
    var armed: Bool { edgeArmed }

    func simulateMove(dx: Double, dy: Double) {
        guard _cap else { return }
        forwardMove(dx: dx, dy: dy)
    }

    func simulateRelease() {
        releaseCapture()
    }

    /// 测试钩子：把一次按键走和真实抓取同一条 send 路径发出去
    func simulateKey(code: Int, down: Bool, flags: Int, text: String?) {
        guard _cap else { return }
        var obj: [String: Any] = ["t": "k", "down": down, "code": code, "flags": flags]
        if let text, !text.isEmpty { obj["text"] = text }
        send(obj)
    }

    /// 测试钩子：一次请求打一整串字（内部仍是 down + up 两条 key 事件）
    func simulateType(_ text: String) {
        guard _cap, !text.isEmpty else { return }
        send(["t": "k", "down": true, "code": 0, "flags": 0, "text": text])
        send(["t": "k", "down": false, "code": 0, "flags": 0])
    }

    /// 测试钩子：把一次鼠标按下/抬起走真实路径发出去（0=左键 1=右键）
    func simulateButton(btn: Int, down: Bool) {
        guard _cap else { return }
        accLock.lock(); heldBtn = down ? btn : -1; accLock.unlock()
        send(["t": "b", "btn": btn, "down": down])
    }

    // MARK: - 光标被带动的硬测量

    /// 上一次 `/api/kvm/cursortest` 的结果（给 status 读）
    private(set) var lastCursorTest: [String: Any] = [:]

    /// 抓取期间从 HID 层注入一段「长得像真实鼠标」的移动，用系统真实位移量出
    /// 本机光标到底有没有被带走。这是「两边一起动」唯一能落地的证据：
    ///  - consumed  == steps ：事件确实被 HID 层的 tap 吞掉了
    ///  - drift     ≈ 0      ：吞掉之后 WindowServer 没再挪光标
    ///  - drift     > 3      ：漏了，本机指针在跟着动（就是用户看到的「同步动」）
    ///  - tapDisabled > 0    ：回调超时被系统停过，那段时间必漏
    /// - Parameter bounce: 每 8 步把方向翻一次（净位移始终压在 ±8 步内）。
    ///   实测踩过的坑：单向推满 150 步 = 把对端光标推进返回边，对端会按设计交还，
    ///   会话当场结束、量测只吃到 13~23 条。翻向之后既能持续给事件，又不会撞边。
    func runCursorLeakTest(steps: Int, dx: Double, dy: Double, bounce: Bool = true) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self._cap else {
                self.lastCursorTest = ["error": "未在抓取态，请先进入控制对端"]
                return
            }
            let before = NSEvent.mouseLocation
            let mv0 = self.captureMoves
            let td0 = self.tapDisabledCount
            let leak0 = self.driftLeaks
            var p = self.cgPoint(fromNS: before)
            let src = CGEventSource(stateID: .hidSystemState)
            let n = max(1, min(200, steps))
            var sx: Double = 1, sy: Double = 1
            for i in 0..<n {
                // 翻向（默认开）：净位移不累积，对端光标就不会被推到返回边把会话交还
                if bounce, i % 8 == 0 { sx = (i / 8) % 2 == 0 ? 1 : -1; sy = sx }
                // 关键：位置字段固定不动，位移只放进 delta —— 这才是真实鼠标的形态。
                // 若每条事件都自带「往前走一格」的坐标，post 本身就把光标挪了，量出来必是假的漏。
                if let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved,
                                   mouseCursorPosition: p, mouseButton: .left) {
                    e.setIntegerValueField(.mouseEventDeltaX, value: Int64((dx * sx).rounded()))
                    e.setIntegerValueField(.mouseEventDeltaY, value: Int64((dy * sy).rounded()))
                    e.post(tap: .cghidEventTap)
                }
                usleep(2000)
            }
            // 先立刻量一次（这一下才是「有没有漏」，晚了就被 250Hz 的钉子拽回去了），
            // 再等一拍量一次（这一下证明钉子能把漏掉的拽回来）
            let after = NSEvent.mouseLocation
            let driftNow = hypot(after.x - before.x, after.y - before.y)
            usleep(300_000)
            let settled = NSEvent.mouseLocation
            let driftSettled = hypot(settled.x - before.x, settled.y - before.y)
            self.lastCursorTest = [
                "steps": n,
                "consumed": self.captureMoves - mv0,
                "tapDisabled": self.tapDisabledCount - td0,
                "drift": (driftNow * 10).rounded() / 10,
                "driftSettled": (driftSettled * 10).rounded() / 10,
                "leaks": self.driftLeaks - leak0,
                "maxDrift": (self.maxDrift * 10).rounded() / 10,
                "visible": self.cursorVisibleNow,
                "hidden": self.cursorHidden,
                "decoupled": self.cursorDecoupled,
                "stillCapturing": self._cap,
                "bounce": bounce
            ]
            self.dbg("cursortest steps=\(n) consumed=\(self.captureMoves - mv0) drift=\(Int(driftNow))px settled=\(Int(driftSettled))px tapOff=\(self.tapDisabledCount - td0)")
        }
    }

    /// 抓取期间把光标和鼠标硬件解耦：不动光标、不产生合成移动事件，只从事件里取原始增量。
    /// 早先是每来一条移动就 warp 一次把光标钉在边缘，warp 本身又会生成新的移动事件，
    /// 那个「钉回去」的位移被当成用户移动发给对端，指针就在两边来回闪。
    private func decoupleCursor() {
        guard !cursorDecoupled else { return }
        CGAssociateMouseAndMouseCursorPosition(0)
        cursorDecoupled = true
        dbg("cursor decoupled")
    }

    /// 边沿判定的同一帧里就地冻结（在 tap 线程执行，不等主线程）。
    /// 目的只有一个：接管还排在主队列上时，本机光标已经彻底停住，
    /// 不再跟着物理鼠标一起动。
    private func preFreezeFromTap() {
        preFreezeAt = Date().timeIntervalSince1970
        // 先把冻结点定在这一帧的真实位置：等主线程跑 beginCapture 再取，
        // 中间那几十毫秒的漂移会被算成 leaks。
        frozenPoint = NSEvent.mouseLocation
        if !cursorDecoupled {
            CGAssociateMouseAndMouseCursorPosition(0)
            cursorDecoupled = true
        }
        // 接管这一帧起累加器从 0 开始：边缘判定之前攒下的位移不能算到对端头上，
        // 否则第一拍就一次性推几十上百像素，对端会判「往反方向猛推」并立刻交还。
        accLock.lock(); accDX = 0; accDY = 0; accLock.unlock()
        if !cursorHidden {
            CGDisplayHideCursor(CGMainDisplayID())
            hideApplied = 1
            cursorHidden = true
            hasHiddenOnce = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.cursorHidden else { return }
                self.appHide()
            }
        }
    }

    /// NSEvent / NSScreen 用左下原点（y 向上），CGWarpMouseCursorPosition 用左上原点（y 向下）。
    /// 混用会让指针垂直方向镜像，交还时落到屏幕另一头。
    private func cgPoint(fromNS p: CGPoint) -> CGPoint {
        let h = cachedPrimaryHeight
        return CGPoint(x: p.x, y: h - p.y)
    }

    /// 把指针「按」回冻结点。
    /// 绝不能在这里投合成 mouseMoved：任何带坐标的鼠标事件都会把
    /// CGAssociateMouseAndMouseCursorPosition 重置回 1，硬件立刻重新接管光标；
    /// 于是每钉一针就把解耦打掉一次，物理鼠标一动本机指针就跟着动，
    /// 用户看到的就是「B 的鼠标到 A 后，A 和 B 的指针同时动」。
    /// 改用 CGWarpMouseCursorPosition：只改位置、不进事件流；warp 自身也会短暂恢复关联，
    /// 所以紧接着必须再解耦一次。
    private func pinToFrozen() {
        guard _cap, frozenPoint != .zero else { return }
        let cg = cgPoint(fromNS: frozenPoint)
        CGWarpMouseCursorPosition(cg)
        CGAssociateMouseAndMouseCursorPosition(0)
        pinnedWarpCount += 1
    }

    /// 抓取期间压住 App Nap：一旦本 App 退到后台，系统会把它的定时源合并/降频，
    /// 4ms 的补压与 48ms 的重压就会断档，光标藏不住、解耦也会被顶掉。
    /// userInitiated + latencyCritical 让这段时间内的定时源保持高精度，抓取一结束立刻还回去。
    private func beginNapGuard() {
        guard napActivity == nil else { return }
        napActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "跨屏键鼠抓取：保持光标压制与解耦定时源精度")
        dbg("App Nap 已压住（抓取期间）")
    }

    private func endNapGuard() {
        guard let a = napActivity else { return }
        ProcessInfo.processInfo.endActivity(a)
        napActivity = nil
        dbg("App Nap 已恢复")
    }

    private func startPinTimer() {
        stopPinTimer()
        // Timer 会被系统合并成 ~7Hz，钉不住；用 GCD 定时源才能真的跑到 120Hz。
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            guard let self, self._cap else { return }
            self.flushMoves()
            self.flushOut()
            // 每个 tick 都重申一次解耦：warp 与外部 app 都会把 association 改回 1，
            // 一旦回到关联状态，物理鼠标就直接驱动本机光标（「两边同时动」）。
            // 这一句是纯 C 调用，成本可以忽略，必须每拍都喊。
            CGAssociateMouseAndMouseCursorPosition(0)
            self.reassertDecoupleTick += 1
            // 光标位置不再每拍都查：NSEvent.mouseLocation 要问 WindowServer，
            // 250Hz 地查会把串行队列（同时也是收包队列）拖出抖动，指针就一卡一卡。
            // 改成每 25 拍（100ms）对一次真实位置——tap 已经不漏事件，不需要 32ms 那么密。
            if self.reassertDecoupleTick % 8 == 0 {
                let cur = NSEvent.mouseLocation
                let d = hypot(cur.x - self.frozenPoint.x, cur.y - self.frozenPoint.y)
                if d > self.maxDrift { self.maxDrift = d }
                // 正常情况下（HID 层已吞事件 + 已解耦）光标一步都不动，d 只会在 1px 噪声内。
                // 一旦超过 3px 就说明真有事件漏过去了：立刻拽回并重新解耦，
                // 并且这一下必须记账——leaks 只要不是 0，就说明 tap 还在被系统停用。
                if d > 3.0 {
                    self.driftLeaks += 1
                    self.pinToFrozen()
                    self.pinStreak += 1
                    if self.pinStreak == 5 {
                        self.dbg("⚠️ 指针漂移 drift=\(Int(d))px leaks=\(self.driftLeaks) tapOff=\(self.tapDisabledCount) layer=\(self.tapLayer)")
                    }
                    // 安全阀：连续 30 次抓到「光标真被推动」，说明这台机器的 tap 已经吞不住了
                    // （系统把 tap 停用、或者别的程序在抢事件）。这时继续控制对端，
                    // 用户看到的就是「两台指针一起动」—— 宁可退回本机也不留这个状态。
                    if self.driftLeaks >= 30 {
                        self.abortCapture("本机光标被系统带动，已退回本机（可重新试一次）")
                        return
                    }
                } else {
                    self.pinStreak = 0
                }
                if self.pinStreak >= 5 { self.hardPin = true }
            }
            // 抓取期间本机光标必须不可见：有东西（别的 app、AppKit 重画）把它重新显示出来，
            // 用户就会看见两个指针。CGCursorIsVisible 已从 SDK 移除，这里靠 dlsym 自查（见 cursorVisibleNow）。
            // 只在「确实又被显示出来」时才补压一次，且上限 40 次、每次都在 hideApplied 里记账，
            // showCursor 里等量还回去，不会把隐藏计数磨爆。
            // 两条路都要：CGDisplayHideCursor 是全局的（与前台是谁无关），
            // App 级 NSCursor.hide 只在「本 App 前台」时有效，但能挡住 AppKit 重画自己那只指针。
            // App 级 hide 一律走 appHide()：那里有严格 1:1 的账本，
            // 历史 bug（补压几十次只还一次 → 交还后本 App 里永久没指针）就是没记账造成的，
            // 只要每次 hide 都记账、交还时按账本等量 unhide，这条泄漏就不可能再发生。
            // 失焦态要更密：别的 App 当了前台，它的 AppKit 会周期性把自己的光标画回来，
            // 48ms 才查一次，足够让指针闪出来一下——用户看到的就是「App 没焦点时两只指针一起动」。
            // 后台态把间隔压到 12ms（2.43.5 是 32ms，实测切前台瞬间仍能闪出约 30ms 的指针）；
            // 焦点刚切过来的 0.4 秒内更密（每 8ms 直接压，不查可见性，省 IPC）。
            if !self.appFocused { self.keepCaptureFocus() }
            let focusing = Date().timeIntervalSince1970 < self.focusBurstUntil
            let rehideEvery = focusing ? 2 : (self.appFocused ? 12 : 3)
            if self.reassertDecoupleTick % rehideEvery == 0,
               self.cursorHidden, focusing || self.cursorVisibleNow {
                // 旧版这里有个「最多补压 40 次」的硬上限：iMac 上 AppKit 每秒把光标重新显示 7 次，
                // 40 次只够撑 4 秒，之后本机指针就重新出现、跟着物理鼠标动 —— 用户看到的正是
                // 「用一会儿，两边的鼠标又开始一起动」。计数本身有精确账本，不存在磨爆，
                // 所以上限改成「磨到 120 就先把这 120 次等量还回去、再重压一次」：
                // 同一拍内 show→hide，WindowServer 还没提交这一帧，肉眼看不到闪。
                if self.hideApplied >= 120 {
                    let n = self.hideApplied
                    for _ in 0..<n { CGDisplayShowCursor(CGMainDisplayID()) }
                    self.hideApplied = 0
                    self.hideDrains += 1
                }
                self.hideApplied += 1
                self.cursorLeakFixes += 1
                self.cursorRehides += 1
                if !self.appFocused { self.bgRehides += 1 }
                CGDisplayHideCursor(CGMainDisplayID())
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.cursorHidden else { return }
                    self.appHide()
                }
                CGAssociateMouseAndMouseCursorPosition(0)
            }
        }
        t.resume()
        pinSource = t
    }

    private func stopPinTimer() {
        pinSource?.cancel()
        pinSource = nil
    }

    /// 抓取期间把本机指针藏起来：肉眼看不到它，就不可能「还在动」；
    /// 交还时再显形并挪到边线内。
    /// App 级藏光标的唯一入口：每喊一次 NSCursor.hide 必定记一笔，
    /// 交还时按这笔账等量 unhide —— hide/unhide 是计数式的，
    /// 只要有一处漏账，本 App 窗口里就会永久没有指针（2.43.1 之前的老 bug）。
    private func appHide() {
        appHideCalls += 1
        NSCursor.hide()
        KVMService.invisibleCursor.set()
    }

    /// 把 App 级的隐藏全部还回去，然后强制回到箭头。
    private func appUnhideAll(force: Bool = false) {
        let n = appHideCalls
        appHideCalls = 0
        for _ in 0..<n { NSCursor.unhide() }
        if force || n > 0 {
            NSCursor.arrow.set()
            NSCursor.setHiddenUntilMouseMoves(false)
        }
    }

    /// 1x1 全透明光标。CGDisplayHideCursor 的隐藏会被 AppKit 的 NSCursor.set() 顶掉
    /// （iMac 上实测每秒被重新显示 7 次），所以再套一层「把光标本身换成透明图」，
    /// AppKit 怎么重画都还是看不见。
    private static let invisibleCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 16, height: 16))
        img.lockFocus()
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        img.unlockFocus()
        return NSCursor(image: img, hotSpot: .zero)
    }()

    private func hideCursor() {
        guard !cursorHidden else { return }
        hideRetry = 0
        CGDisplayHideCursor(CGMainDisplayID())
        hideApplied = 1
        cursorHidden = true
        hasHiddenOnce = true
        DispatchQueue.main.async { [weak self] in
            // 抓取可能在这一帧之前就被 Esc／异常退出了：再设透明光标就是“交还后光标消失”的元凶
            guard let self, self.cursorHidden else { return }
            self.appHide()
        }
        // CGDisplayHideCursor 自己就会把 association 打回 1，藏完必须马上再解耦
        if _cap { CGAssociateMouseAndMouseCursorPosition(0) }
        dbg("cursor hidden")
    }

    /// 点回本 App 时光标「消失」在 macOS 里有两条完全独立的路：
    /// ① 隐藏计数：NSCursor.hide 与 unhide 必须严格配对，计数没还完，App 窗口内就永久不画指针（出了 App 又正常）。
    /// ② 光标图像被换成 1×1 全透明图（App 级状态，画得出来但看不见）。
    /// 2.43.1 只堵了 ②。真正的元凶是 ①：抓取期间每 100ms 的补压分支直接喊 NSCursor.hide()，
    /// 却只给 CGDisplay 那侧记账（nsHideCount 永远是 1），一次抓取就能把 AppKit 计数堆到几十，
    /// 交还时只 unhide 一次 —— 从此本 App 里再也没有指针。所以这一版：
    /// 彻底不再调 NSCursor.hide()/unhide()，藏光标的活由 CGDisplayHideCursor（全局、与前台无关、有精确账本）
    /// 和透明图（App 级、可重复、不计数）分担；退出时把图像换回箭头并清掉「鼠标不动就藏着」这个标志。
    private func startCursorGuard() {
        guard cursorGuard == nil else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.appFocused = true
            self?.restoreAppCursor(reason: "回到前台")
        }
        // 失焦/换前台这两件事发生时，接手的新 App 会做一轮光标管理（show 光标 + 关联复位），
        // 抓取状态必须在当拍重申一次，否则下一次移动就同时推动两台。
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.appFocused = false
            self?.reassertCaptureForFocus(reason: "本 App 失焦")
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let mine = app?.bundleIdentifier == Bundle.main.bundleIdentifier
                self.appFocused = mine
                if !mine { self.reassertCaptureForFocus(reason: "其他 App 激活") }
            }
        let t = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.fixStuckInvisibleCursor()
        }
        RunLoop.main.add(t, forMode: .common)
        cursorGuard = t
    }

    /// 交还之后复核一次「系统到底认不认光标可见」。
    /// CGDisplay 的隐藏是全局计数：万一账本和系统实际计数对不上（外部程序也在 hide/show），
    /// 光标会在整块屏幕上都不画。这里补 show 有严格上限，绝不再无限磨计数。
    private func ensureCursorVisible(tag: String) {
        guard KVMService.cursorVisibleFn != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !self.cursorHidden else { return }
            guard !self.cursorVisibleNow, self.cursorGlobalShows < 6 else { return }
            CGDisplayShowCursor(CGMainDisplayID())
            self.cursorGlobalShows += 1
            self.dbg("光标可见性复核：系统仍判不可见，补一次 show（\(tag)）")
        }
    }

    /// 焦点变化后重申一次抓取：把「鼠标/光标关联」按回解耦、把系统光标重新藏起来。
    /// 这两件事都能被新前台的 AppKit 撤销，撤销后本机指针立刻跟着物理鼠标走。
    private func reassertCaptureForFocus(reason: String) {
        // 切换后的 0.4 秒内密集补压（每 8ms 一次），把新前台 AppKit 连串的 show 直接按掉
        focusBurstUntil = Date().timeIntervalSince1970 + 0.4
        keepCaptureFocus()
        guard _cap, cursorHidden else { return }
        focusReasserts += 1
        CGAssociateMouseAndMouseCursorPosition(0)
        CGDisplayHideCursor(CGMainDisplayID())
        hideApplied += 1
        DispatchQueue.main.async { [weak self] in
            guard let self, self.cursorHidden else { return }
            self.appHide()
        }
        dbg("焦点变化后重申抓取（\(reason)）")
    }

    /// 抓取期间守住前台。
    /// 2.43.5 双机实测：抓取中一旦把前台让给别的 App，`CGDisplayHideCursor` 在这套系统上就不再生效——
    /// curVis 恒为 true，每秒重压 50 次也压不下去；而本 App 在前台时，1×1 透明光标立刻生效、curVis 变 false。
    /// 所以抓取期间必须自己留住前台：被别的 App 抢走就抢回来（吞输入的那段时间本来也点不到别处）。
    private func keepCaptureFocus() {
        guard _cap, keepFocusEnabled else { return }
        let now = Date().timeIntervalSince1970
        if now - lastRefocusAt < 0.6 { return }
        lastRefocusAt = now
        DispatchQueue.main.async { [weak self] in
            guard let self, self._cap else { return }
            if !NSApp.isActive {
                self.refocuses += 1
                NSApp.activate(ignoringOtherApps: true)
                self.dbg("抓取期间抢回前台（第 \(self.refocuses) 次）")
            }
            self.appFocused = NSApp.isActive
        }
    }

    /// 把 App 级光标状态清零：换回箭头，并撤掉「鼠标不动就一直藏着」的标志。
    /// 只在这一次运行真的藏过光标之后才做，免得平白顶掉文本框的 I 形光标。
    private func restoreAppCursor(reason: String) {
        guard !cursorHidden, hasHiddenOnce else { return }
        appUnhideAll()
        appCursorRestores += 1
        dbg("光标复位（\(reason)）")
        ensureCursorVisible(tag: reason)
    }

    /// 手动救回光标：诊断区那个「恢复光标」按钮直接调它。
    /// 卡住的常见两种——透明光标还挂在本 App 上（只影响本 App 窗口内）、
    /// 或者隐藏计数没还完（整块屏幕都没有指针）。两条都清一遍。
    func restoreCursorNow() {
        if cursorHidden { showCursor() }
        for _ in 0..<3 {
            if KVMService.cursorVisibleFn == nil || cursorVisibleNow { break }
            CGDisplayShowCursor(CGMainDisplayID())
            cursorGlobalShows += 1
        }
        hasHiddenOnce = false
        DispatchQueue.main.async { self.appUnhideAll(force: true) }
        dbg("手动恢复光标")
    }

    private func fixStuckInvisibleCursor() {
        guard !cursorHidden, NSApp.isActive, hasHiddenOnce else { return }
        // 这一句零风险（没有计数），每 1.5 秒撤一次「鼠标不动就隐藏」的残留
        NSCursor.setHiddenUntilMouseMoves(false)
        guard NSCursor.current === KVMService.invisibleCursor else { return }
        NSCursor.arrow.set()
        cursorGuardFixes += 1
        dbg("光标守卫：透明光标残留，已换回箭头（第 \(cursorGuardFixes) 次）")
    }

    private func showCursor() {
        guard cursorHidden else { return }
        // 隐藏是计数式的：压过几次就还几次，一次不多一次不少。
        // 绝不在这里多喊 show —— 多喊会把「系统要求隐藏」的状态打穿，光标反过来永久可见。
        let n = max(1, hideApplied)
        for _ in 0..<n { CGDisplayShowCursor(CGMainDisplayID()) }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 交还之后可能已经有新一轮抓取又藏起来了，这时候不能强行换箭头
            if !self.cursorHidden { self.appUnhideAll() }
        }
        hideApplied = 0
        hideRetry = 0
        cursorHidden = false
        dbg("cursor shown (x\(n))")
        ensureCursorVisible(tag: "交还")
    }

    /// 解耦状态：为 true 时硬件鼠标不再推动本机光标，这是「本机指针钉住」的硬保证。
    var cursorDecoupledNow: Bool { cursorDecoupled }

    /// 端到端双击自检：绝不走 HTTP 往返（每条模拟请求 0.3~1s，量不出 450ms 的双击时序）。
    /// 在服务内部按 70ms 间隔连发两套 down/up，接收端的 dbl 计数就是硬证据。
    func simulateDoubleClick() {
        guard _cap else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            for _ in 0..<2 {
                self.simulateButton(btn: 0, down: true)
                usleep(70_000)
                self.simulateButton(btn: 0, down: false)
                usleep(70_000)
            }
        }
    }

    private func recoupleCursor(at p: CGPoint?) {
        showCursor()
        guard cursorDecoupled else { return }
        CGAssociateMouseAndMouseCursorPosition(1)
        cursorDecoupled = false
        lastWarpAt = CACurrentMediaTime()
        if let p { CGWarpMouseCursorPosition(cgPoint(fromNS: p)) }
        dbg("cursor recoupled")
    }

    private func pinCursor(to screen: CGRect) {
        let p: CGPoint
        switch side {
        case .right: p = CGPoint(x: screen.maxX - 80, y: min(max(NSEvent.mouseLocation.y, screen.minY + 2), screen.maxY - 2))
        case .left: p = CGPoint(x: screen.minX + 80, y: min(max(NSEvent.mouseLocation.y, screen.minY + 2), screen.maxY - 2))
        case .up: p = CGPoint(x: min(max(NSEvent.mouseLocation.x, screen.minX + 2), screen.maxX - 2), y: screen.maxY - 80)
        case .down: p = CGPoint(x: min(max(NSEvent.mouseLocation.x, screen.minX + 2), screen.maxX - 2), y: screen.minY + 80)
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
        // 带 Cmd/Ctrl 的组合键不能附 unicode 字符：附了之后对端会当成「插入文本」，
        // Cmd+C / Cmd+V 这类快捷键就整条失效
        let isShortcut = event.flags.contains(.maskCommand) || event.flags.contains(.maskControl)
        if !isShortcut {
            // 绝不能在 tap 线程用 NSEvent(cgEvent:)?.characters：
            // 它内部经 GetDeadKeyState 查 HIToolbox 输入源，非主线程直接
            // dispatch_assert_queue → SIGILL（v2.29.5 两次崩溃、键鼠失灵的根因）。
            // CGEventKeyboardGetUnicodeString 是纯 CoreGraphics 调用，tap 线程安全。
            var buf = [UniChar](repeating: 0, count: 32)
            var len = 0
            event.keyboardGetUnicodeString(maxStringLength: buf.count, actualStringLength: &len, unicodeString: &buf)
            if len > 0 {
                let s = String(utf16CodeUnits: buf, count: len)
                if !s.isEmpty { payload["text"] = s }
            }
        }
        queueSend(payload)
    }

    private func beginCapture(_ host: String) {
        guard !_cap else { return }                    // tap 线程可能连续触发，主线程只接管一次
        guard edgeArmed else { dbg("begin denied: not armed"); return }
        // hop 只统计「边沿命中 → 真正接管」这一小段。preFreezeAt 用完立刻清掉：
        // 上一版不清，一次异常（比如 sim 抢了抓取、begin 被 guard 吃掉）之后
        // preFreezeAt 就永远停在很久以前，hop 报出十几万毫秒的假数字，把真正的瓶颈盖掉。
        lastHopMs = preFreezeAt > 0 ? Int((Date().timeIntervalSince1970 - preFreezeAt) * 1000) : 0
        preFreezeAt = 0
        if lastHopMs < 0 || lastHopMs > 2000 { lastHopMs = 0 }
        dbg("begin capture host=\(host) side=\(side.rawValue) hop=\(lastHopMs)ms")
        setCap(true)
        beginNapGuard()
        setRcv(false)
        flushRecvPost()
        stopRecvPost()
        pub { self.status = "正在连接对端…" }
        captureHost = host
        captureRetry = 0
        sid += 1
        captureSid = sid
        awaitingAck = true
        lastLocalPos = NSEvent.mouseLocation
        frozenPoint = lastLocalPos
        accLock.lock(); accDX = 0; accDY = 0; accLock.unlock()
        if !cursorDecoupled { CGAssociateMouseAndMouseCursorPosition(0); cursorDecoupled = true }
        prevTapLoc = lastLocalPos
        connectOutbound(to: host)
        startCaptureWatchdog()
        startEnterWatchdog()
        // 接管开始时把本机此刻的修饰键状态同步给对端，别带着「上次按住的 Cmd」过去
        send(["t": "f", "flags": Int(CGEventSource.flagsState(.combinedSessionState).rawValue)])
        let screen = cachedScreen
        // 交接位置按边缘比例给，对端据此把指针放到同一相对高度，屏幕尺寸不同也不会跳
        var norm = 0.5
        switch side {
        case .right, .left: norm = (lastLocalPos.y - screen.minY) / max(1, screen.height)
        case .up, .down: norm = (lastLocalPos.x - screen.minX) / max(1, screen.width)
        }
        decoupleCursor()
        hideCursor()
        captureMoves = 0
        fwdSeq = 0
        accLock.lock(); accDX = 0; accDY = 0; accLock.unlock()
        maxDrift = 0
        driftLeaks = 0
        cursorLeakFixes = 0
        pinnedWarpCount = 0
        pinStreak = 0
        hardPin = false
        reassertDecoupleTick = 0
        resetMoveStats()
        pinnedWarpCount = 0
        pinStreak = 0
        hardPin = false
        pinToFrozen()
        startPinTimer()
        pendingEnterAt = Date().timeIntervalSince1970
        // ts 用墙钟毫秒：对端拿它和本机时钟比一次，就算出两台机的钟差（两台各自 NTP，差几十毫秒很正常）
        send(["t": "enter", "side": side.rawValue, "sid": sid, "nx": Double(norm),
              "w": Double(screen.width), "h": Double(screen.height),
              "ts": Date().timeIntervalSince1970 * 1000])
    }

    // 对端在 1.2 秒内没有回 ack，说明这条边其实没接通：立刻退回本机，不留一个假抓取状态
    // 看门狗改用 GCD 定时源：接管整段现在跑在 KVM 串行队列上，
    // Timer 得挂 RunLoop，主线程一忙就不响（表现为「正在连接对端…」卡住）。
    private func startEnterWatchdog() {
        stopEnterWatchdog()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1.2)
        t.setEventHandler { [weak self] in
            guard let self, self._cap, self.awaitingAck else { return }
            self.dbg("enter watchdog fired")
            self.abortCapture("对端未响应，已退回本机")
        }
        t.resume()
        enterWatchdogSrc = t
    }

    private func stopEnterWatchdog() {
        enterWatchdogSrc?.cancel()
        enterWatchdogSrc = nil
        awaitingAck = false
    }

    private func abortCapture(_ message: String, why: String = "abort") {
        dbg("abort: \(message)")
        guard _cap else { return }
        flushOut()
        setCap(false)
        awaitingAck = false
        stopEnterWatchdog()
        stopCaptureWatchdog()
        stopPinTimer()
        endNapGuard()
        if let host = captureHost {
            if outboundHost == host, outboundReady, let conn = outbound,
               let data = (try? JSONSerialization.data(withJSONObject: ["t": "leave", "sid": sid, "why": why])).map({ $0 + Data("\n".utf8) }) {
                conn.send(content: data, completion: .contentProcessed { _ in })
            }
        }
        captureHost = nil
        pendingEnterAt = 0
        sendFlagsToPeer()
        recoupleCursor(at: innerPoint(defaultsTo: NSEvent.mouseLocation))
        frozenPoint = .zero
        suppressUntil = Date().timeIntervalSince1970 + 0.12
        // 结束时若还按着键，补一条抬起，避免对端停在拖拽态
        accLock.lock(); let hb = heldBtn; heldBtn = -1; accLock.unlock()
        if hb >= 0 { queueSend(["t": "b", "btn": hb, "down": false]) }
        flushOut()
        pub { self.status = message }
        // 把指针从边缘收回屏内，避免卡在边缘反复触发
        if cachedScreen != .zero {
            let screen = cachedScreen
            let p: CGPoint
            switch side {
            case .right: p = CGPoint(x: screen.maxX - 40, y: NSEvent.mouseLocation.y)
            case .left: p = CGPoint(x: screen.minX + 40, y: NSEvent.mouseLocation.y)
            case .up: p = CGPoint(x: NSEvent.mouseLocation.x, y: screen.maxY - 40)
            case .down: p = CGPoint(x: NSEvent.mouseLocation.x, y: screen.minY + 40)
            }
            lastWarpAt = CACurrentMediaTime()
            CGWarpMouseCursorPosition(cgPoint(fromNS: p))
        }
    }

    private func releaseCapture() {
        dbg("release capture")
        guard _cap else { return }
        // 结束时若还按着键，补一条抬起，避免对端停在拖拽态
        accLock.lock(); let hb = heldBtn; heldBtn = -1; accLock.unlock()
        if hb >= 0 { queueSend(["t": "b", "btn": hb, "down": false]) }
        flushOut()
        setCap(false)
        awaitingAck = false
        stopEnterWatchdog()
        stopCaptureWatchdog()
        stopPinTimer()
        endNapGuard()
        if let host = captureHost {
            connectOutbound(to: host)
            if outboundReady, let conn = outbound,
               let data = (try? JSONSerialization.data(withJSONObject: ["t": "leave", "sid": sid, "why": "release"])).map({ $0 + Data("\n".utf8) }) {
                conn.send(content: data, completion: .contentProcessed { _ in })
            }
        }
        captureHost = nil
        sendFlagsToPeer()
        recoupleCursor(at: innerPoint(defaultsTo: NSEvent.mouseLocation))
        frozenPoint = .zero
        suppressUntil = Date().timeIntervalSince1970 + 0.12
        status = axTrusted ? "已就绪" : notTrustedText
    }

    /// 交还后指针落点：沿离开的那条边往屏内退 40pt，避免停在边线又立刻被抓回去
    private func innerPoint(defaultsTo p: CGPoint) -> CGPoint {
        let screen = cachedScreen
        var q = p
        switch side {
        case .right: q.x = screen.maxX - 40
        case .left: q.x = screen.minX + 40
        case .up: q.y = screen.maxY - 40
        case .down: q.y = screen.minY + 40
        }
        return q
    }

    /// 交还控制权时把对端修饰键清干净，避免它那边「Cmd 一直按着」
    private func sendFlagsToPeer() {
        send(["t": "f", "flags": 0])
    }

    // 抓取期间盯住「对端还在不在」：对端掉线就立刻交还控制权并把指针收回屏幕内，
    // 否则指针会被一直钉在边缘动不了（用户说的「冻住」）
    private var captureWatchdogSrc: DispatchSourceTimer?
    private var captureLostCount = 0

    private func startCaptureWatchdog() {
        stopCaptureWatchdog()
        captureLostCount = 0
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            PerfProbe.shared.hit("kvm.1.5s")
            guard let self else { return }
            guard self._cap else { self.stopCaptureWatchdog(); return }
            // 只要真实的回包连接还 ready，就不能判对端离线：
            // mDNS 广播抖动会让 peerHost 短暂为 nil，之前据此判离线，
            // 结果抓取被反复中断 → 本机指针时隐时现、时动时停（用户说的「没钉住」）
            let connAlive = self.lastReplyConn?.state == .ready || self.outbound?.state == .ready
            let hostKnown = self.peerHost != nil || self.captureHost != nil
            if !hostKnown, !connAlive {
                self.dbg("capture watchdog: 对端无广播且连接非 ready")
                self.captureLostCount += 1
                if self.captureLostCount >= 2 {
                    self.abortCapture("对端已离线，跨屏已退出")
                }
            } else {
                self.captureLostCount = 0
            }
        }
        t.resume()
        captureWatchdogSrc = t
    }

    private func stopCaptureWatchdog() {
        captureWatchdogSrc?.cancel()
        captureWatchdogSrc = nil
    }

    // MARK: 接收对端事件

    private func handleInbound(_ obj: [String: Any], reply: NWConnection? = nil) {
        guard enabled, let t = obj["t"] as? String else { return }
        if let reply { lastReplyConn = reply }
        switch t {
        case "enter":
            inEnter += 1
            dbg("← enter sid=\(obj["sid"] ?? 0) side=\(obj["side"] ?? "")")
            // 收到 enter 就以「接收方」为优先：先把本机可能残留的抓取状态掐掉，
            // 否则两端同时 capturing，enter 被 guard 丢掉，谁都不动（边缘反复闪的根因）
            if _cap { abortCapture("已切到接收模式") }
            let incomingSid = obj["sid"] as? Int ?? 0
            if _rcv, inSid != 0, incomingSid == inSid,
               Date().timeIntervalSince1970 - enteredAt < 3 {
                // 同一会话重复 enter：只补 ack，绝不把指针重置回边缘（那正是「闪」的来源）
                let sc = cachedScreen
                sendOnInbound(["t": "ack", "side": oppSide().rawValue, "sid": incomingSid,
                               "w": Double(sc.width), "h": Double(sc.height)], on: reply)
                return
            }
            inOvershoot = 0
            overCount = 0
            resetMoveStats()
            // 每轮会话重新取基准：两台机墙钟差几十毫秒很正常，绝对值没意义，
            // 只统计相对本轮最小值的额外延迟（排队/抖动）
            inSid = incomingSid
            setRcv(true)
            idleStrikes = 0
            edgeArmed = false
            enteredAt = Date().timeIntervalSince1970
            let screen = cachedScreen
            // 增量必须 1:1：真实双屏就是像素对像素。之前按屏幕宽度比缩放
            // （3440 → 1920 系数 0.56，反过来 1.79），等于对侧指针只走到一半速度、
            // 回来又冲得飞快 —— 手感上就是「进去以后推不动 / 有点顿」。
            // 跨屏位置只由入屏那一帧的归一化坐标 nx 决定，之后全是相对位移。
            recvScale = CGSize(width: 1, height: 1)
            let norm = obj["nx"] as? Double ?? 0.5
            // 入屏位置必须贴着这条边：原来内缩 90px，指针会在越界那一帧凭空往前跳一大格，
            // 手感上就是「先顿一下再出现在里面」，而且用户越界那一下的位移被整段丢掉。
            // 现在从边线内 2px 开始，后续增量 1:1 接上，看起来是连续穿过去的。
            let inline = 2.0
            switch side {
            case .right:   // 对端在我右边：指针从我的右边缘进来
                remotePos = CGPoint(x: screen.maxX - inline, y: screen.minY + screen.height * norm)
            case .left:    // 对端在我左边：指针从我的左边缘进来
                remotePos = CGPoint(x: screen.minX + inline, y: screen.minY + screen.height * norm)
            case .up:
                remotePos = CGPoint(x: screen.minX + screen.width * norm, y: screen.maxY - inline)
            case .down:
                remotePos = CGPoint(x: screen.minX + screen.width * norm, y: screen.minY + inline)
            }
            pub { self.status = "对端正在控制本机" }
            bumpRecvWatchdog()
            postMouse(.mouseMoved, remotePos)
            startRecvPost()
            let opp: ShareSide = { switch side { case .right: return .left; case .left: return .right; case .up: return .down; case .down: return .up } }()
            sendOnInbound(["t": "ack", "side": opp.rawValue, "sid": incomingSid,
                           "w": Double(screen.width), "h": Double(screen.height)], on: reply)
        case "ack":
            inAck += 1
            dbg("← ack sid=\(obj["sid"] ?? 0)")
            awaitingAck = false
            stopEnterWatchdog()
            if pendingEnterAt > 0 {
                let ms = Int((Date().timeIntervalSince1970 - pendingEnterAt) * 1000)
                pendingEnterAt = 0
                pub {
                    self.latencyMs = ms
                    if self._cap { self.status = "正在控制对端 · 延迟 \(ms) ms" }
                }
            }
        case "leave":
            inLeave += 1
            let why = obj["why"] as? String ?? ""
            lastLeaveWhy = why
            switch why {
            case "edge": leaveByEdge += 1
            case "esc": leaveByEsc += 1
            case "release": leaveByRelease += 1
            case "timeout": leaveByTimeout += 1
            default: leaveByAbort += 1
            }
            dbg("← leave sid=\(obj["sid"] ?? 0) why=\(why.isEmpty ? "未标注" : why) capturing=\(_cap) receiving=\(_rcv)")
            // leave 的 sid 是「对端那次接收会话」的号，等于本机发送时用的 captureSid。
            // 旧写法只比对 inSid（本机上一次被别人控制的号），对不上就把 leave 扔掉，
            // 结果发送端永远停在「正在控制对端」，指针再也回不来
            let leaveSid = obj["sid"] as? Int ?? 0
            if leaveSid != 0, !_rcv, leaveSid != captureSid, leaveSid != inSid { return }
            if _cap {
                // 对端在它那边把指针滑回去了，本机要收回控制权
                setCap(false)
                awaitingAck = false
                stopEnterWatchdog()
                stopCaptureWatchdog()
                captureHost = nil
                pendingEnterAt = 0
                edgeArmed = false
                recoupleCursor(at: innerPoint(defaultsTo: NSEvent.mouseLocation))
                frozenPoint = .zero
                suppressUntil = Date().timeIntervalSince1970 + 0.12
            }
            flushRecvPost()
            stopRecvPost()
            setRcv(false)
            // 交还原因直接写进状态行：以前只回一句「已就绪」，用户分不清是撞边交还还是对端自己退了
            let whyText: String
            switch why {
            case "edge": whyText = "对端指针滑回它那侧边缘，控制权在本机"
            case "esc": whyText = "对端按 Esc×2 退回，控制权在本机"
            case "release": whyText = "对端结束控制，控制权在本机"
            case "timeout": whyText = "对端会话超时收尾，控制权在本机"
            default: whyText = "对端中断了控制（可能是漂移安全阀或权限丢失），控制权在本机"
            }
            pub { self.status = whyText }
        case "m":
            guard _rcv else { return }
            idleStrikes = 0
            // 单程延迟：发送端写 ts（单调时钟），这里减出「采集→落地」的真实耗时
            noteMoveReceived(rawMs: (obj["ts"] as? Double).map { Date().timeIntervalSince1970 * 1000 - $0 })
            let dx = (obj["dx"] as? Double ?? 0) * recvScale.width
            let dy = (obj["dy"] as? Double ?? 0) * recvScale.height
            let screen = cachedScreen
            // remotePos 用 NSEvent 坐标（y 向上），dx/dy 来自 CG 事件（y 向下为正）。
            // 横向同号，纵向必须取反：直接相加就是用户看到的「上下颠倒」
            let rawX = remotePos.x + dx, rawY = remotePos.y - dy
            remotePos.x = min(max(rawX, screen.minX + 2), screen.maxX - 2)
            remotePos.y = min(max(rawY, screen.minY + 2), screen.maxY - 2)
            bumpRecvWatchdog()
            // 按住键时的移动必须还原成 dragged，否则只有指针在动、窗口/选区不跟着走
            let drag: Int
            switch obj["bd"] as? Int ?? -1 {
            case 0, 1, 2: dragPosts += 1; drag = obj["bd"] as? Int ?? -1
            default: drag = -1
            }
            if lastDataAt > 0 {
                noteRxMs((CACurrentMediaTime() - lastDataAt) * 1000)
            }
            // 塞进邮箱就叫醒投递专线，不再等下一拍定时器（那半拍就是停顿的来源）
            enqueuePost(remotePos, drag: drag)
            // 交还要「真往外推出去」才算：把越界量累加到 30px 才退出，
            // 旧写法 12px 阈值 + 起点就在边上 = 抖两下就弹回，用户看到的就是边缘闪烁
            var over = 0.0
            switch side {
            case .right: over = rawX - screen.maxX
            case .left: over = screen.minX - rawX
            case .up: over = rawY - screen.maxY
            case .down: over = screen.minY - rawY
            }
            if over > 0 { inOvershoot += over } else { inOvershoot = max(0, inOvershoot - 6) }
            // 双判据：连续 8 个事件都真的越到边外（约 0.1 秒持续外推），或累计越界 >=30px。
            // 单靠像素累计时高 DPI 对端一次只送 1~2px，永远够不到阈值，用户怎么推都回不去
            if over > 6 { overCount += 1 } else { overCount = 0 }
            if (overCount >= 8 || inOvershoot >= 30), Date().timeIntervalSince1970 > enteredAt + 0.08 {
                dbg("handback over=\(Int(over)) cnt=\(overCount) acc=\(Int(inOvershoot))")
                finishReceiving(reason: "edge")
            }
        case "b":
            let btn = obj["btn"] as? Int ?? 0
            let down = obj["down"] as? Bool ?? false
            let now = Date().timeIntervalSince1970
            // 双击必须由接收端算连击数：采集时光标是冻结的，每条都按 1 发过去，
            // 系统永远认不出双击（双击打开文件、双击选词全失效）
            if down {
                let near = abs(remotePos.x - lastDownPos.x) <= 6 && abs(remotePos.y - lastDownPos.y) <= 6
                // 2.29.9 的关键修正：这里原来比的是 remoteHeld，而抬起时它已被置 -1，
                // 于是第二次按下永远判不到「同一个键」，clickCount 恒为 1 —— 双击彻底失效的根因。
                // 连击必须跟「上一次按下的键」比，它是跨按下/抬起保持不变的状态。
                if btn == lastDownBtn, now - lastDownAt < 0.45, near {
                    clickCount += 1
                } else {
                    clickCount = 1
                }
                // 采集端系统算出的连击数更权威（双击时它一定是 2），取两者较大值
                let cc = obj["cc"] as? Int ?? 0
                if cc > clickCount { clickCount = min(cc, 3) }
                lastDownAt = now
                lastDownPos = remotePos
                lastDownBtn = btn
                remoteHeld = btn
                if clickCount >= 2 { dblClicks += 1 }
            } else {
                remoteHeld = -1
            }
            dbg("← b btn=\(btn) down=\(down) cc=\(clickCount)")
            // 按键必须落在最新位置：先把这一拍的移动投出去，再投按下/抬起
            flushRecvPost()
            postMouse(btn == 0 ? (down ? .leftMouseDown : .leftMouseUp) : (down ? .rightMouseDown : .rightMouseUp),
                      remotePos, button: btn == 0 ? .left : .right, click: clickCount)
        case "s":
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                            wheelCount: 2, wheel1: Int32(obj["dy"] as? Double ?? 0), wheel2: Int32(obj["dx"] as? Double ?? 0), wheel3: 0)
            e?.setIntegerValueField(.eventSourceUserData, value: magic)
            e?.post(tap: .cghidEventTap)
        case "k":
            dbg("← k code=\(obj["code"] ?? 0) down=\(obj["down"] ?? false) text=\(obj["text"] ?? "")")
            postKey(obj)
        case "f":
            // 修饰键状态：会话开始对齐一次、结束清一次，避免跨机出现「粘键」
            postFlags(UInt64(obj["flags"] as? Int ?? 0))
        default:
            break
        }
    }

    private func finishReceiving(reason: String = "edge") {
        // 本机把控制权还回去的原因单独记（leaveBy* 那一组是「对端为什么还给我」，两边别混）
        lastHandbackWhy = reason
        dbg("交还本机控制权（\(reason)）")
        flushRecvPost()
        stopRecvPost()
        setRcv(false)
        idleStrikes = 0
        // 交还时若对端还按着键，先补一条抬起，避免本机留一个「一直按着」的假状态
        if remoteHeld >= 0 {
            postMouse(remoteHeld == 0 ? .leftMouseUp : .rightMouseUp, remotePos,
                      button: remoteHeld == 0 ? .left : .right, click: clickCount)
            remoteHeld = -1
        }
        clickCount = 1
        postFlags(0)
        edgeArmed = true
        stopRecvWatchdog()
        if cachedScreen != .zero {
            let screen = cachedScreen
            var p = remotePos
            switch side {
            case .right: p.x = screen.maxX - 80
            case .left: p.x = screen.minX + 80
            case .up: p.y = screen.maxY - 80
            case .down: p.y = screen.minY + 80
            }
            CGWarpMouseCursorPosition(p)
            // 已排队的合成事件可能晚于 warp 落地，再补两次归位，确保指针真的离开边线
            let pin = p
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { CGWarpMouseCursorPosition(pin) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { CGWarpMouseCursorPosition(pin) }
        }
        // 交还时说清楚「是谁交还给谁」：接收端把指针推到返回边缘那一刻，
        // 用户最需要知道的是控制权已经在本机了，而不是又看到一句「已就绪」
        let backText: String
        switch reason {
        case "esc": backText = "已按 Esc 退回本机"
        case "timeout": backText = "对端静默超时，控制权已收回本机"
        case "release": backText = "控制权已收回本机"
        default: backText = "指针滑回边缘，控制权已在本机"
        }
        pub { self.status = backText }
        sendOnInbound(["t": "leave", "sid": inSid, "why": reason], on: lastReplyConn)
        suppressUntil = Date().timeIntervalSince1970 + 0.12
    }

    private func postMouse(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, click: Int = 0) {
        // p 是 NSEvent 坐标（左下原点、y 向上），CGWarp / CGEvent 要左上原点（y 向下）。
        // 之前直接把 p 传下去，整块屏幕的纵向全被镜像 —— 也是「上下颠倒」的元凶之一
        let cg = cgPoint(fromNS: p)
        let moving = type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged
        if moving, !axTrusted {
            // 有权限时 CGEvent.post 本身就移动指针，warp 纯属多一次系统调用；
            // 只给无权限的降级路径保留 warp（那时 post 会被系统丢弃）
            CGWarpMouseCursorPosition(cg)
        }
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: cg, mouseButton: button)
        if click > 0 { e?.setIntegerValueField(.mouseEventClickState, value: Int64(click)) }
        e?.setIntegerValueField(.eventSourceUserData, value: magic)
        e?.post(tap: .cghidEventTap)
    }

    private func postFlags(_ raw: UInt64) {
        // 修饰键必须按「真实按下/抬起」逐颗同步：早先只发一条 keycode=0x38（shift）
        // 的 flagsChanged 冒充所有修饰键，对端修饰状态机是乱的，
        // Cmd+C / Cmd+V 到对端拿不到 command，复制粘贴整条失效
        flagLock.lock()
        var cur = syncedFlags
        let target = raw & Self.modMask
        var list: [(CGKeyCode, Bool, UInt64)] = []
        for (mask, key) in Self.modKeys {
            let want = (target & mask) != 0
            let have = (cur & mask) != 0
            guard want != have else { continue }
            cur = want ? (cur | mask) : (cur & ~mask)
            list.append((key, want, cur))
        }
        syncedFlags = cur
        flagLock.unlock()
        for (key, down, flags) in list {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { continue }
            e.type = .flagsChanged
            e.flags = CGEventFlags(rawValue: flags)
            e.setIntegerValueField(.eventSourceUserData, value: magic)
            e.post(tap: .cghidEventTap)
        }
    }

    private static let modMask: UInt64 = CGEventFlags.maskCommand.rawValue
        | CGEventFlags.maskShift.rawValue
        | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskControl.rawValue
        | CGEventFlags.maskAlphaShift.rawValue
    private static let modKeys: [(UInt64, CGKeyCode)] = [
        (CGEventFlags.maskControl.rawValue, 0x3B),
        (CGEventFlags.maskAlternate.rawValue, 0x3A),
        (CGEventFlags.maskShift.rawValue, 0x38),
        (CGEventFlags.maskCommand.rawValue, 0x37),
        (CGEventFlags.maskAlphaShift.rawValue, 0x39)
    ]

    private func postKey(_ obj: [String: Any]) {
        let down = obj["down"] as? Bool ?? true
        let code = CGKeyCode(obj["code"] as? Int ?? 0)
        let flags = CGEventFlags(rawValue: UInt64(obj["flags"] as? Int ?? 0))
        // 先把修饰键真实同步过去（Cmd 真的按下），否则 Cmd+C 只是普通字母
        postFlags(flags.rawValue)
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
            PerfProbe.shared.hit("kvm.clip")
            self?.pollClipboard()
        }
        RunLoop.main.add(clipTimer!, forMode: .common)
    }

    private func pollClipboard() {
        guard enabled, clipboardEnabled else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        // 防回环只靠 lastChangeCount 对齐：applyClip 与本方法同在主线程，
        // 它写完剪贴板后已把 lastChangeCount 对齐到最新值，poll 永远看不到那次变化。
        // 旧写法另设 suppressNextPaste，标志位在那次变化里根本不会被消费，
        // 结果把用户「收到对端剪贴板后的第一次复制」吞掉不外发（实测复现）。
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
            // 回执要读回来：对端若判「缺 kind」会回 200 + 错误串，旧写法连结果都不看，
            // 复制后粘不出来时完全无从判断是没发到还是被拒
            URLSession.shared.dataTask(with: req) { [weak self] resp, _, err in
                guard let self else { return }
                if let err {
                    self.clipsOutFailed += 1
                    self.lastClipError = "发往 \(host) 失败：\(err.localizedDescription)"
                    self.dbg("clip→\(host) err=\(err.localizedDescription)")
                    return
                }
                if let d = resp as? Data, let s = String(data: d, encoding: .utf8), !s.isEmpty, s != "ok" {
                    self.lastClipError = "对端拒收：\(s.prefix(80))"
                    self.dbg("clip→\(host) rejected=\(s.prefix(80))")
                } else {
                    self.clipsOutOK += 1
                }
            }.resume()
        }
    }

    private(set) var clipsOutOK = 0
    private(set) var clipsOutFailed = 0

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

    /// WebBridge 收到对端发来的剪贴板。
    /// 返回一句结果描述：ok 的空串表示已落地，非空表示被拒（WebBridge 会把它回给调用方，
    /// 排查时不用再猜「为什么粘不出来」——旧版缺 kind 就静默 return，谁也看不出发生了什么）。
    @discardableResult
    func applyClip(_ body: [String: Any]) -> String {
        guard enabled else { return "本机 KVM 未开启" }
        guard clipboardEnabled else { return "剪贴板同步已关闭" }
        // 兼容旧客户端/手工调试：只给 text 不给 kind 时按文本处理
        var kind = body["kind"] as? String
        if kind == nil, body["text"] is String { kind = "text" }
        guard let kind else {
            lastClipError = "缺少 kind，且不含 text 字段，已丢弃"
            dbg("clip 拒收：keys=\(Array(body.keys))")
            return lastClipError
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        var applied = false
        switch kind {
        case "text":
            if let s = body["text"] as? String { applied = pb.setString(s, forType: .string) }
            lastClipSummary = applied ? "收到文本" : "文本为空"
            lastClipDir = ""
        case "image":
            if let b64 = body["png"] as? String, let d = Data(base64Encoded: b64), let img = NSImage(data: d) {
                applied = pb.writeObjects([img])
            }
            lastClipSummary = applied ? "收到图片" : "图片数据无法解析"
            lastClipDir = ""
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
            if !urls.isEmpty { applied = pb.writeObjects(urls as [NSURL]) }
            lastClipSummary = applied ? "收到文件 \(urls.count) 个" : "文件写入失败"
            // 记下落地目录：文件在 Caches 深处，不给个「在访达中显示」用户根本找不到
            lastClipDir = applied ? (urls.first?.path ?? "") : ""
        default:
            lastClipError = "未知 kind=\(kind)，已丢弃"
            dbg("clip 拒收：kind=\(kind)")
            return lastClipError
        }
        lastChangeCount = pb.changeCount
        lastClipError = applied ? "" : lastClipSummary
        return applied ? "" : lastClipError
    }

    /// 最近一次剪贴板接收的失败原因（成功时为空串）
    private(set) var lastClipError = ""
    private(set) var clipsIn = 0
    func noteClipReceived() { clipsIn += 1 }
}
