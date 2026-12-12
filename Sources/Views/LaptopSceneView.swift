//
//  LaptopSceneView.swift
//  AlienMAC
//
//  Alienware 17 R4 真实比例三维模型（424 × 332 × 30 mm，17.3" 屏）
//  灯区直接可点，支持自由旋转、缩放、开合盖与视角切换
//

import SwiftUI
import AVFoundation
import SceneKit
import SpriteKit
import AppKit
import QuartzCore
import CoreImage
import Metal
import CoreVideo
import Accelerate
import simd

// MARK: - 视角

enum ScenePose: String, CaseIterable, Identifiable {
    case hero, top, rear

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hero: return "正面"
        case .top:  return "俯视"
        case .rear: return "后视"
        }
    }

    var icon: String {
        switch self {
        case .hero: return "laptopcomputer"
        case .top:  return "square.on.square.dashed"
        case .rear: return "rectangle.portrait.and.arrow.right"
        }
    }

    /// 相机轨道参数：theta 绕 Y 的方位角，phi 俯仰角，targetY 观察点高度
    var orbit: (theta: CGFloat, phi: CGFloat, targetY: CGFloat) {
        switch self {
        case .hero: return (0.56, 0.22, 15.2)
        case .top:  return (0.08, 1.00, 8.0)
        case .rear: return (.pi + 0.08, 0.26, 11.6)
        }
    }
}

// MARK: - SwiftUI 封装

struct LaptopSceneView: NSViewRepresentable {

    @ObservedObject var viewModel: LightingViewModel
    @Binding var lidOpen: Bool
    var pose: ScenePose = .hero
    /// 3D 拆解（爆炸视图）
    var exploded: Bool = false
    /// 鼠标悬停在屏幕区域时回调（坐标为 SwiftUI 坐标系，原点左上）
    var onScreenHover: ((CGPoint?) -> Void)? = nil
    /// 机身底座中线在视图宽度上的归一化位置（0…1），窗口缩放时底部控制条按比例跟随
    var onModelCenterRatio: ((CGFloat) -> Void)? = nil
    /// 点击鼠标模型：跳到「外设」一级页面
    var onMouseTap: (() -> Void)? = nil
    /// 是否处于「单键映射」模式：仅当按键面板打开时点键帽才选单个按键，
    /// 其余时候点键盘应当选灯区，否则键盘四盏灯永远选不上。
    var keyPick: Bool = false

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel, lidOpen: $lidOpen)
    }

    func makeNSView(context: Context) -> LaptopSceneNSView {
        let view = LaptopSceneNSView()
        view.viewModel = viewModel
        view.keyPickEnabled = keyPick
        view.onZoneTap = { zone in
            // 点击空白区域保持当前选中与视角，不清空选择
            guard let zone = zone else { return }
            viewModel.toggleZone(zone)
        }
        view.onZoneHover = { zone in
            viewModel.hoveredZone = zone
        }
        view.onKeyTap = { id in
            if let id = id { viewModel.toggleKey(id) }
        }
        view.onKeyHover = { id in
            viewModel.hoveredKey = id
        }
        view.onModelCenterRatio = onModelCenterRatio
        view.onMouseTap = onMouseTap
        view.onScreenHover = { [weak view] point in
            guard let view = view else { return }
            guard let point = point else { onScreenHover?(nil); return }
            onScreenHover?(CGPoint(x: point.x, y: view.bounds.height - point.y))
        }
        context.coordinator.view = view
        LaptopSceneNSView.shared = view
        HandGestureController.shared.onOrbit = { [weak view] dTheta, dPhi in
            view?.applyGestureOrbit(dTheta: dTheta, dPhi: dPhi)
        }
        view.setLid(open: lidOpen, animated: false)
        if let camera = LaptopSceneNSView.lastCamera {
            view.restoreCamera(camera)
        } else {
            view.setPose(pose, animated: false)
        }
        context.coordinator.appliedPose = pose
        view.setExploded(exploded, animated: false)
        context.coordinator.startTimer()
        return view
    }

    func updateNSView(_ view: LaptopSceneNSView, context: Context) {
        view.setLid(open: lidOpen, animated: true)
        // 仅在视角项真的切换时才重新摆位，避免刷新时把用户拖出来的角度弹回去
        if context.coordinator.appliedPose != pose {
            context.coordinator.appliedPose = pose
            view.setPose(pose, animated: true)
        }
        view.setExploded(exploded, animated: true)
        view.keyPickEnabled = keyPick
        view.onModelCenterRatio = onModelCenterRatio
        view.onMouseTap = onMouseTap
    }

    static func dismantleNSView(_ nsView: LaptopSceneNSView, coordinator: Coordinator) {
        coordinator.stopTimer()
    }

    final class Coordinator {
        /// 已应用的视角项，用于区分「用户切换视角」与「普通刷新」
        var appliedPose: ScenePose?
        let viewModel: LightingViewModel
        let lidOpen: Binding<Bool>
        weak var view: LaptopSceneNSView?
        private var timer: Timer?
        private var frameTick = 0

        init(viewModel: LightingViewModel, lidOpen: Binding<Bool>) {
            self.viewModel = viewModel
            self.lidOpen = lidOpen
        }

        func startTimer() {
            timer?.invalidate()
            let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                guard let self, let view = self.view else { return }
                // 窗口不可见 / 不在前台时，SceneKit 该停机：
                // 不能只依赖通知（hide / occlusion 有漏发的场景），这里再兜一次底
                if view.isRenderSuspended {
                    view.enforceSuspension()
                    return
                }
                view.resumeIfSuspended()
                self.frameTick += 1
                // 描边淡入 / 镜头飞行：满帧；持续软件动画：15fps 分频（每 2 个 30fps 节拍出 1 帧）；
                // 静态灯效：5fps。分频只降低主线程 refreshLighting 调用频率与渲染线程 buffer 上传次数，不改灯色算法。
                if view.needsHighFrameRate {
                    if view.preferredFramesPerSecond < 30 { view.preferredFramesPerSecond = 30 }
                    view.tick()
                } else if view.needsFastTick {
                    if self.frameTick % 2 == 0 { view.tick() }
                } else if self.frameTick % 6 == 0 {
                    view.tick()
                }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func stopTimer() {
            timer?.invalidate()
            timer = nil
        }
    }
}

// MARK: - 调试输出


// MARK: - 交互视图

final class LaptopSceneNSView: SCNView {

    var onModelCenterRatio: ((CGFloat) -> Void)?
    /// 上一次把模型中线比例回传给底栏的时间，用于动画期间节流
    private var lastReportTime: CFTimeInterval = 0
    private var lastReportedWidth: CGFloat = -1

    /// 全局弱引用，供手机网页截取「app 同一套建模」的画面
    static weak var shared: LaptopSceneNSView?

    var onZoneTap: ((LightZone?) -> Void)?
    /// 点击 AW558 鼠标模型：跳到「外设」页
    var onMouseTap: (() -> Void)?
    var onZoneHover: ((LightZone?) -> Void)?
    /// 单个按键点击（nil 表示点在空白处）
    var onKeyTap: ((String?) -> Void)?
    /// 只有按键面板打开时才允许「点键帽选单键」，否则键盘区的点击要落到灯区选择上
    var keyPickEnabled: Bool = false
    /// 单个按键悬停
    var onKeyHover: ((String?) -> Void)?
    /// 屏幕区域悬停回调，参数为视图坐标（原点左下），离开时为 nil
    var onScreenHover: ((NSPoint?) -> Void)?
    private var hoveringScreen = false
    weak var viewModel: LightingViewModel?

    // 相机
    private var cameraNode = SCNNode()
    private var theta: CGFloat = 0.58
    private var phi: CGFloat = 0.24
    private var targetY: CGFloat = 15.2
    private var zoomScale: CGFloat = 1.0
    private var baseRadius: CGFloat = 70
    private var cameraReady = false
    /// 拆解态里各层的垂直抬升倍率：俯视看下去时把层间距拉开，否则整摞零件会压成一张平面
    private var explodeLiftBoost: CGFloat = 1.0
    private var currentPose: ScenePose = .hero

    /// 反向旋转开关（设置页「视角操作」里控制）。
    /// 有人习惯「往右推、机身往左转」，翻一下符号就能把拖动和双指一起反向，
    /// 不用在两处手势代码里各改一遍。每次读 UserDefaults，改完立刻生效。
    private var orbitInvertSign: CGFloat {
        UserDefaults.standard.bool(forKey: "AlienMAC.invertOrbit") ? -1 : 1
    }

    // 动画
    private var animFrom: (theta: CGFloat, phi: CGFloat, targetY: CGFloat)?
    private var animTo: (theta: CGFloat, phi: CGFloat, targetY: CGFloat)?
    private var animStart: CFTimeInterval = 0
    private var animDuration: CFTimeInterval = 0.85

    // 模型
    private var lidPivot: SCNNode!
    /// A 面银色面板的背面 z（用于贴装饰与头标）
    private var lidAFaceZ: CGFloat = -0.70
    private var lidIsOpen = false
    /// 顶盖外星人头标节点（用于点击命中修正：盖合状态下点 logo 应选中灯区，而不是开合盖）
    private weak var lidLogoNode: SCNNode?
    private var wallpaperPlayer: AVQueuePlayer?
    /// 原生 AVPlayer 材质模式：交给 SceneKit 自己出帧，不再跑泵帧定时器
    private var nativeWallpaperMode = false
    private var wallpaperLooper: AVPlayerLooper?
    private var wallpaperOutput: AVPlayerItemVideoOutput?
    private var wallpaperImageGenerator: AVAssetImageGenerator?
    private var freezeToken = 0
    private var screenMaterial: SCNMaterial?
    private var wallpaperTimer: Timer?
    private var wallpaperOutputOwner: AVPlayerItem?
    private var lastWallpaperFrame: NSImage?
    private var seamFromImage: CGImage?
    private var seamStartedAt: CFTimeInterval?


    /// 手机网页截图用：屏幕材质 + 一帧静态壁纸（SKVideoNode 在 snapshot 里常常是黑的）
    var screenMaterialForPreview: SCNMaterial? { screenMaterial }
    private var previewStill: NSImage?
    private var zoneEntries: [LightZone: ZoneVisual] = [:]
    /// 描边淡入淡出进度（0 = 收起，1 = 完全显示）。鼠标飞快掠过时不再整条线瞬间闪现又消失。
    private var outlineAlphas: [LightZone: CGFloat] = [:]

    /// 灯区描边当前状态（供交界共用线合并亮度用）
    private struct ZoneOutlineState {
        let alpha: CGFloat
        let selected: Bool
        let hovered: Bool
        var rank: Int { selected ? 2 : (hovered ? 1 : 0) }
    }
    private var outlineStates: [LightZone: ZoneOutlineState] = [:]
    /// 键盘分界处「只画一次」的共用竖线，记录左右相邻灯区
    private var seamLines: [(node: SCNNode, left: LightZone, right: LightZone)] = []
    private var outlineLastTick: CFTimeInterval = 0
    /// 描边这一帧是否仍在淡入淡出（有过渡就不能停渲染）
    private var outlineFadeMoving = false
    /// 已经因为「完全静止」关掉了 SceneKit 的连续出帧
    private var idleRenderingStopped = false
    /// 单帧耗时探针的时间戳（仅探针开启时有值）
    private var frameMark: UInt64 = 0
    /// 地面反射结点的引用：反射每帧要把场景再渲染一遍，静置时关掉能省一大半
    private var floorNode: SCNNode?
    private static let floorReflectivity: CGFloat = 0.0
    /// 每个灯区上次真正写进材质的颜色 / 强度，用来判断这一帧到底要不要重绘
    /// 深静置定格：抓一张静态快照盖在视图上，再把 3D 场景整个摘掉，
    /// SceneKit 连 1 fps 的出帧都没有了
    private var freezeImageView: NSImageView?
    private var isFrozen3D = false
    private var freezeEventMonitor: Any?
    /// 深静置定格总开关（设置页可关），默认开；阈值 8 秒
    private var idleFreezeEnabled: Bool {
        let d = UserDefaults.standard
        if d.object(forKey: "AlienMAC.idleFreeze") == nil { return true }
        return d.bool(forKey: "AlienMAC.idleFreeze")
    }
    private static let deepIdleThreshold: TimeInterval = 8

    private var zoneMaterialKeys: [LightZone: ZoneMaterialKey] = [:]
    /// 单键材质上次写入的颜色/强度/选中态：未变就跳过该键，避免 SceneKit 重复标脏
    private var keyMaterialKeys: [String: ZoneMaterialKey] = [:]
    /// 描边结点的 opacity / isHidden 上次写入值：写重复值也会把结点标脏，触发整场景重绘
    private var outlineAppliedOpacity: [LightZone: CGFloat] = [:]
    private var outlineAppliedHidden: [LightZone: Bool] = [:]
    private var seamAppliedOpacity: [Int: CGFloat] = [:]
    private var seamAppliedHidden: [Int: Bool] = [:]
    private var seamAppliedColor: [Int: Int] = [:]
    private var outlineFadeActive = false

    // 拆解（爆炸视图）
    private struct ExplodePart {
        let node: SCNNode
        let base: SCNVector3
        let zoneRaw: Int
    }
    private var explodeParts: [ExplodePart] = []
    private var isExploded = false
    private var lidBasePosition = SCNVector3Zero
    private var lidBeforeExplode = false
    private var zoomBeforeExplode: CGFloat = 1.0
    private var thetaBeforeExplode: CGFloat = 0
    private var phiBeforeExplode: CGFloat = 0
    private var targetYBeforeExplode: CGFloat = 0

    // 交互
    private var dragOrigin: NSPoint = .zero
    private var lastDrag: NSPoint = .zero
    private var didDrag = false
    private var trackingArea: NSTrackingArea?
    private var hovered: LightZone?
    private var hoveredKey: String?

    private struct ZoneVisual {
        let node: SCNNode
        let materials: [SCNMaterial]
        let outline: SCNNode
        var glowIntensity: CGFloat
    }

    // MARK: - 渲染调度（后台不空转）

    private var renderObservers: [NSObjectProtocol] = []
    private var isSuspendedForHidden = false
    private var lastInteraction: CFTimeInterval = 0
    private var idleWorkItem: DispatchWorkItem?
    private var videoIdleTask: DispatchWorkItem?
    private var videoFrozenForIdle = false

    var needsFastTick: Bool {
        // 描边淡入淡出期间需要 30fps，否则会一格一格跳
        if outlineFadeActive { return true }
        // 镜头飞行期间也要 30fps，否则特写推进是一格一格蹦过去的
        if cameraFlight != nil { return true }
        guard let vm = viewModel else { return false }
        if vm.isSoftwareEffect { return true }
        for zone in LightZone.allIndividual {
            switch vm.effect(for: zone) {
            case .pulse, .breathing, .morph, .spectrum, .wave, .scanner:
                return true
            case .color:
                continue
            }
        }
        return false
    }

    /// 仅短暂持续、必须满帧才顺滑的阶段：描边淡入 / 镜头飞行。
    /// 其余持续软件动画（光谱、呼吸、脉冲…）走分频节拍，压低主线程材质提交与颜色转换压力。
    var needsHighFrameRate: Bool {
        outlineFadeActive || cameraFlight != nil
    }

    private var isWindowHidden: Bool {
        guard let win = window else { return true }
        return win.isMiniaturized
            || !win.occlusionState.contains(.visible)
            || NSApp.isHidden
    }

    var isRenderSuspended: Bool { shouldSuspendRendering }

    /// App 是不是真的在最前面。NSApp.isActive 在这台机器上偶尔不跟着别的 App 激活而变，
    /// 所以再用 frontmostApplication 兜一层，后台空转基本都出在这里
    private var appIsFrontmost: Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return NSApp.isActive }
        return front.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    /// 窗口不在前台也停机：切走冻结，回来恢复，避免后台按 30fps 空转
    private var shouldSuspendRendering: Bool {
        // 失焦即停机：窗口不是 key，或 App 不在最前面（点了别的 app、系统弹窗抢焦点）
        // 通知 + 主动轮询 App 激活状态双保险：个别会话里 resignActive 通知不会送到
        isWindowHidden || focusLost || !NSApp.isActive
    }

    /// 焦点态：窗口在最前且未最小化。此时壁纸视频必须一直循环且流畅，任何静置都不许定格；
    /// 失焦后视频与光效一起暂停（见 applyRenderPolicy）。
    private var isFocused: Bool {
        window != nil && !shouldSuspendRendering
    }

    /// 「失焦后暂停视频与光效」开关（默认开）。关闭后失焦也会继续渲染与播放，仅用于对比。
    private var pauseOnUnfocus: Bool {
        (UserDefaults.standard.object(forKey: "AlienMAC.pauseOnUnfocus") as? Bool) ?? true
    }

    /// 真正需要停机的情况：失焦且用户允许失焦停机
    private var focusedRenderSuspended: Bool { shouldSuspendRendering && pauseOnUnfocus }

    /// 焦点状态由系统通知维护：resignKey / resignActive 记失焦，becomeKey / becomeActive 记回焦。
    /// 不轮询 frontmostApplication —— 在无头会话里它会一直报告自己是前台，永远停不下来。
    private var focusLost = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        renderObservers.forEach { NotificationCenter.default.removeObserver($0) }
        renderObservers.removeAll()

        guard let win = window else { return }
        let targets: [(Notification.Name, Any?)] = [
            (NSWindow.didChangeOcclusionStateNotification, win),
            (NSWindow.didMiniaturizeNotification, win),
            (NSWindow.didDeminiaturizeNotification, win),
            (NSWindow.didBecomeKeyNotification, win),
            (NSWindow.didResignKeyNotification, win),
            (NSApplication.didHideNotification, nil),
            (NSApplication.didUnhideNotification, nil),
            (NSApplication.didBecomeActiveNotification, nil),
            (NSApplication.didResignActiveNotification, nil),
            (Self.wallpaperCacheReady, nil)
        ]
        for (name, object) in targets {
            let token = NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                guard let self else { return }
                switch name {
                case NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification:
                    self.focusLost = true
                case NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification:
                    self.focusLost = false
                case Self.wallpaperCacheReady:
                    self.wallpaperCacheBecameAvailable()
                default:
                    break
                }
                self.applyRenderPolicy()
            }
            renderObservers.append(token)
        }
        applyRenderPolicy()
    }

    deinit {
        renderObservers.forEach { NotificationCenter.default.removeObserver($0) }
        idleWorkItem?.cancel()
        videoIdleTask?.cancel()
    }

    /// 屏内视频：不再用 SpriteKit 的 SKVideoNode。
    /// SKScene 挂在材质上时，任何一次重光栅化（换节点、改 alpha、摘节点）都会让视频层黑几百毫秒，
    /// 之前的「闪一下」就是它。改成把播放器输出的每一帧 CGImage 直接贴到材质：
    /// 没有视频层可掉，picture 永远停在上一帧，截图也能拍到真实画面。
    /// 屏内材质只有 640px 宽，却按 1080p 逐帧解码，VideoToolbox 的解码 + YUV→BGRA
    /// 转换是全进程最大的一笔 CPU（采样里 VTDecompressionSession 与
    /// VTPixelTransferSession 合计占大头）。启动时后台把壁纸转一份 960×540 的缓存，
    /// 下次（以及本次转好后）就按小尺寸播放，解码量约为原来的 1/4。
    static let wallpaperCacheReady = Notification.Name("AlienMACWallpaperCacheReady")
    private static let wallpaperCacheName = "wallpaper-960.mp4"
    private nonisolated(unsafe) static var wallpaperTranscodeStarted = false

    private static func wallpaperCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AlienMAC", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func wallpaperVideoURL() -> URL? {
        guard let bundled = Bundle.main.url(forResource: "alien_wallpaper", withExtension: "mp4") else { return nil }
        if UserDefaults.standard.bool(forKey: "AlienMAC.noWallpaperCache") { return bundled }
        let cached = wallpaperCacheDirectory().appendingPathComponent(wallpaperCacheName)
        if FileManager.default.fileExists(atPath: cached.path) { return cached }
        transcodeWallpaper(from: bundled, to: cached)
        return bundled
    }

    /// 一次性后台转码：AVAssetExportSession 的 960×540 预设本身就带硬件编码，
    /// 23 秒的片子几秒就完；失败就删掉半成品，下次启动重试，绝不影响正常播放。
    private static func transcodeWallpaper(from src: URL, to dst: URL) {
        guard !wallpaperTranscodeStarted else { return }
        wallpaperTranscodeStarted = true
        let asset = AVURLAsset(url: src)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset960x540) else { return }
        session.outputURL = dst
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = false
        session.exportAsynchronously {
            DispatchQueue.main.async {
                if session.status == .completed, FileManager.default.fileExists(atPath: dst.path) {
                    PerfProbe.shared.hit("wallpaperCacheReady")
                    NotificationCenter.default.post(name: wallpaperCacheReady, object: nil)
                } else {
                    try? FileManager.default.removeItem(at: dst)
                }
            }
        }
    }

    /// 缓存转好后在不停机的情况下换源：老播放器整个丢掉，用缓存文件重建一条
    @objc private func wallpaperCacheBecameAvailable() {
        guard let mat = screenMaterial,
              let url = Self.wallpaperVideoURL(),
              url.lastPathComponent == Self.wallpaperCacheName else { return }
        let wasPlaying = wallpaperTimer != nil
        wallpaperTimer?.invalidate()
        wallpaperTimer = nil
        wallpaperPlayer?.pause()
        wallpaperPlayer?.replaceCurrentItem(with: nil)
        wallpaperPlayer = nil
        wallpaperLooper = nil
        wallpaperOutput = nil
        wallpaperOutputOwner = nil
        nativeWallpaperMode = false
        mat.diffuse.contents = NSColor.black
        startWallpaperProvider(mat: mat)
        if !wasPlaying { setWallpaperPlaying(false) }
    }

    private func startWallpaperProvider(mat: SCNMaterial) {
        guard let videoURL = Self.wallpaperVideoURL() else { return }
        let item = AVPlayerItem(url: videoURL)
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        wallpaperPlayer = player
        wallpaperOutput = output
        wallpaperOutputOwner = nil
        player.replaceCurrentItem(with: item)
        // 只放原始壁纸视频，从头到尾完整循环。
        // 不再垫静态壁纸——那张静态图就是之前看着「闪一下」的东西
        // 直接把 AVPlayer 交给材质：SceneKit 内部用视频层出帧，
        // 不再需要每帧 copyPixelBuffer → vImage 缩放 → CGImage → 纹理上传这条重链路
        // 实测：把 AVPlayer 直接塞进材质后画面会停在首帧不推进，默认关掉，
        // 仅保留开关供后续兼容性排查（AlienMAC.nativeVideo=true 可试）
        let nativeVideo = UserDefaults.standard.bool(forKey: "AlienMAC.nativeVideo")
        if nativeVideo {
            nativeWallpaperMode = true
            mat.diffuse.contents = player
            player.play()
            PerfProbe.shared.hit("nativeVideo")
        } else {
            mat.diffuse.contents = NSColor.black
            player.play()
            startWallpaperTicker()
        }
    }

    private func startWallpaperTicker() {
        wallpaperTimer?.invalidate()
        // 120Hz 轮询、由 hasNewPixelBuffer 决定真正贴帧：
        // 视频是 25fps（40ms 一帧），60Hz 采样点会和帧边界错相，实测每 10 帧漏 1 帧；
        // 8.3ms 采样一次就能稳定落在每个帧边界内，轮询本身只是取一次时间戳，开销可忽略。
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.pumpWallpaperFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        wallpaperTimer = timer
        pumpWallpaperFrame()
    }

    private func stopWallpaperTicker() {
        wallpaperTimer?.invalidate()
        wallpaperTimer = nil
    }

    private static let selectedOutlineColor = NSColor(calibratedRed: 0.3, green: 0.95, blue: 1.0, alpha: 1)
    private static let normalOutlineColor = NSColor(calibratedWhite: 0.8, alpha: 1)
    /// 每盏灯描边上次真正应用的状态，用于跳过无变化的重复遍历
    private var outlineApplied: [LightZone: (alpha: CGFloat, selected: Bool)] = [:]

    private var lastWallpaperPump: CFTimeInterval = 0
    /// 按视频原始 ~25fps 泵帧
    private static let wallpaperPumpActive: CFTimeInterval = 1.0 / 40.0
    /// 屏幕材质在建模里只占几百像素宽，1080p 全尺寸贴图纯属浪费（仅探针静帧缩到这个宽）
    private static let wallpaperTextureWidth: CGFloat = 640

    /// 按当前活跃度把播放器最新一帧贴到屏幕材质
    private func pumpWallpaperFrame() {
        guard screenMaterial != nil, let player = wallpaperPlayer, let output = wallpaperOutput else { return }
        // 失焦 / 最小化 / 被遮挡 / App 隐藏：立刻停泵，解码与纹理上传一并停下，不空转
        guard !shouldSuspendRendering else { return }
        let now = CACurrentMediaTime()
        guard now - lastWallpaperPump >= Self.wallpaperPumpActive else { return }
        lastWallpaperPump = now
        PerfProbe.shared.hit("wallpaperPump")
        if let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 1,
           let t = player.currentTime().seconds as Double?, t.isFinite, t >= duration - 0.06 {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        // AVPlayerLooper 每循环一次都会换 currentItem，输出必须挂在真正在播的那条上
        if let current = player.currentItem, current !== wallpaperOutputOwner {
            current.add(output)
            wallpaperOutputOwner = current
        }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isValid,
              output.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else { return }
        // 120Hz 轮询会在同一帧的有效窗口里多次命中；itemTime 由 hostTime 内插而来，
        // 同一帧之间会有毫秒级抖动，所以按 20ms 阈值判重，重复命中不再重复转换（白烧 CPU）
        let itemSeconds = CMTimeGetSeconds(itemTime)
        if itemSeconds.isFinite, abs(itemSeconds - lastPumpedItemSeconds) < 0.02 { return }
        lastPumpedItemSeconds = itemSeconds

        // 帧像素经 CVMetalTextureCache 在 GPU 侧映射成纹理，不在 CPU 上跑 vImage 缩放/来回拷贝；
        // 缩小与采样交给 GPU 线性过滤，SceneKit 直接吃 MTLTexture，只在真正出新帧时上传。
        guard let (mtl, cv) = metalTexture(from: pixelBuffer) else {
            PerfProbe.shared.hit("wp.mtlFail"); return
        }
        currentWallpaperCVMetalTexture = cv
        screenMaterial?.diffuse.minificationFilter = .linear
        screenMaterial?.diffuse.magnificationFilter = .linear
        screenMaterial?.diffuse.contents = mtl
        PerfProbe.shared.hit("wp.painted")

        // 网页截图 / 探针用的静帧：0.5s 节流一份 NSImage，不参与实时贴帧链路
        let now2 = CACurrentMediaTime()
        if lastWallpaperFrame == nil || now2 - lastWallpaperFrameAt >= 0.5 {
            lastWallpaperFrameAt = now2
            if let cgImage = Self.scaledCGImage(from: pixelBuffer, maxWidth: Self.wallpaperTextureWidth) {
                lastWallpaperFrame = NSImage(cgImage: cgImage,
                                              size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }
    }

    private var metalCache: CVMetalTextureCache?
    private var currentWallpaperCVMetalTexture: CVMetalTexture?

    /// CVPixelBuffer → MTLTexture，走 CVMetalTextureCache，纯 GPU 侧映射，没有 CPU 拷贝
    private func metalTexture(from pixelBuffer: CVPixelBuffer) -> (MTLTexture, CVMetalTexture)? {
        if metalCache == nil {
            guard let device = MTLCreateSystemDefaultDevice() else { return nil }
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
            metalCache = cache
        }
        guard let cache = metalCache else { return nil }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer,
                                                              nil, .bgra8Unorm, w, h, 0, &cvTexture)
        guard status == kCVReturnSuccess, let cv = cvTexture, let mtl = CVMetalTextureGetTexture(cv) else { return nil }
        return (mtl, cv)
    }

    /// 把 32BGRA 的 CVPixelBuffer 缩到指定宽度并转 CGImage（纯 CPU，无 GPU readback）
    /// 缩放用双线性（kvImageNoFlags），结果包成 CFData 交给 CGDataProvider
    /// （SceneKit 异步持有 contents，缓冲必须活到图像释放）；屏幕材质在场景里只有几百像素宽，
    /// 高质重采样（kvImageHighQualityResampling）多出的开销换不来肉眼可见的收益，实测却是泵帧掉到 21fps 的主因之一。
    private static func scaledCGImage(from pixelBuffer: CVPixelBuffer, maxWidth: CGFloat) -> CGImage? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0, let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        var src = vImage_Buffer(data: base, height: vImagePixelCount(srcH),
                                width: vImagePixelCount(srcW),
                                rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
        let dstW = Int(min(maxWidth, CGFloat(srcW)))
        let dstH = max(1, Int((CGFloat(srcH) * CGFloat(dstW) / CGFloat(srcW)).rounded()))
        let bytesPerRow = dstW * 4
        let byteCount = bytesPerRow * dstH
        guard let raw = malloc(byteCount) else { return nil }
        var dst = vImage_Buffer(data: raw, height: vImagePixelCount(dstH),
                                width: vImagePixelCount(dstW), rowBytes: bytesPerRow)
        let ok: Bool
        if dstW == srcW {
            ok = vImageCopyBuffer(&src, &dst, 4, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        } else {
            ok = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        guard ok else { free(raw); PerfProbe.shared.hit("wp.scaleFail"); return nil }
        // 交给 CFData 托管：SceneKit 会异步持有 contents，不能让像素缓冲挂在可能提前释放的裸指针上
        let data = Data(bytes: raw, count: byteCount)
        free(raw)
        guard let provider = CGDataProvider(data: data as CFData) else { PerfProbe.shared.hit("wp.providerFail"); return nil }
        guard let image = CGImage(width: dstW, height: dstH, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                                | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { PerfProbe.shared.hit("wp.imageFail"); return nil }
        return image
    }

    private func setWallpaperPlaying(_ playing: Bool) {
        if playing {
            if wallpaperPlayer == nil, let mat = screenMaterial {
                startWallpaperProvider(mat: mat)
            } else {
                wallpaperPlayer?.play()
                if !nativeWallpaperMode { startWallpaperTicker() }
            }
        } else {
            // 材质里留着的就是最后一帧，暂停后画面自然定格，不用另外截图替换
            wallpaperPlayer?.pause()
            stopWallpaperTicker()
        }
    }

    /// 从壁纸视频里取一帧静态图，供手机网页截图用（只取一次，之后复用）
    func previewWallpaperStill() -> NSImage? {
        if let previewStill { return previewStill }
        guard let url = Bundle.main.url(forResource: "alien_wallpaper", withExtension: "mp4") else { return nil }
        let asset = AVAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let cg = try? generator.copyCGImage(at: CMTime(seconds: 7.0, preferredTimescale: 600), actualTime: nil) else {
            return nil
        }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        previewStill = image
        return image
    }

    /// 屏内现在显示的那一帧（材质里贴的就是它），给网页截图用
    func currentWallpaperFrame() -> NSImage? {
        // 屏幕材质现在贴的是 GPU 纹理，没有现成的 NSImage；
        // 网页截图用预览静帧顶上，保证截图里屏内不是空的
        lastWallpaperFrame ?? previewStill
    }

    private var lastWallpaperFrameAt: CFTimeInterval = 0
    /// 上一次真正贴出去的帧时间（秒），用于在同帧多次命中时去重
    private var lastPumpedItemSeconds: Double = -1
    /// 壁纸视频的亮段（0~6.4s 是黑场淡入，13s 之后又黑回去）
    static let wallpaperLoopStart = CMTime(seconds: 7.4, preferredTimescale: 600)
    static let wallpaperLoopEnd: Double = 12.05
    static let wallpaperSeamFade: CFTimeInterval = 0.45

    /// 两帧之间按 fraction 做线性交叉（0 = 全是 from，1 = 全是 to）
    private static func blend(_ from: CGImage, _ to: CGImage, fraction: CGFloat) -> CGImage? {
        let width = to.width, height = to.height
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(to, in: CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setAlpha(1 - fraction)
        ctx.draw(from, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// 静置 6 秒后暂停屏内视频（保留最后一帧），有交互再恢复
    private func scheduleVideoIdleFreeze() {
        // 壁纸改为「有焦点就无限循环」：不再因为静置暂停，只随窗口焦点起停（见 applyRenderPolicy）
        videoIdleTask?.cancel()
    }

    private func resumeVideoIfFrozen() {
        guard videoFrozenForIdle else { return }
        videoFrozenForIdle = false
        if lidIsOpen, !shouldSuspendRendering { setWallpaperPlaying(true) }
        updateFrameRate()
    }

    private func applyRenderPolicy() {
        guard window != nil else { return }

        PerfProbe.shared.hit(focusedRenderSuspended ? "policySuspend" : "policyResume")
        if focusedRenderSuspended {
            viewModel?.isPlaybackPaused = true
            if isPlaying {
                isPlaying = false
                isSuspendedForHidden = true
            }
            // rendersContinuously 仍会驱动 CVDisplayLink 出帧，后台必须一起关掉
            rendersContinuously = false
            preferredFramesPerSecond = 1
            setWallpaperPlaying(false)
            NSLog("AlienMAC video pause, rate=\(wallpaperPlayer?.rate ?? -1)")
            return
        }

        viewModel?.isPlaybackPaused = false
        if isSuspendedForHidden || idleRenderingStopped || !isPlaying {
            isSuspendedForHidden = false
            idleRenderingStopped = false
            rendersContinuously = true
            isPlaying = true
            if lidIsOpen { setWallpaperPlaying(true) }
            setPlaybackQuality(true)
            videoFrozenForIdle = false
            scheduleVideoIdleFreeze()
        }
        updateFrameRate()
    }

    /// 静置且没有任何动效时的保底帧率：静态画面不需要 30fps
    private static let idleFramesPerSecond = 8

    private func updateFrameRate() {
        guard let win = window, !isWindowHidden else { return }
        let now = CACurrentMediaTime()
        let recentlyActive = now - lastInteraction < 1.5
        if win.isKeyWindow && recentlyActive {
            preferredFramesPerSecond = 60
        } else if isFocused {
            // 焦点态：临时高帧率阶段（描边/飞行）30fps；持续软件动画 15fps，
            // 核显机器上少渲一半帧，渲染线程材质 buffer 上传与主线程颜色转换同步下降。
            preferredFramesPerSecond = needsHighFrameRate ? 30 : 15
        } else if !needsFastTick && now - lastInteraction > 2.0 {
            // 常亮 / 纯色 / 静态预设：画面上什么都不动，8fps 就够，CPU 降到原来的四分之一
            preferredFramesPerSecond = Self.idleFramesPerSecond
        } else {
            preferredFramesPerSecond = needsHighFrameRate ? 30 : 15
        }
    }

    /// 任何鼠标操作/动画入口调用：短暂升到 60fps，静置后自动回落 30fps
    private func noteInteraction() {
        lastInteraction = CACurrentMediaTime()
        resumeVideoIfFrozen()
        scheduleVideoIdleFreeze()
        tick()
        if !isWindowHidden {
            if !isPlaying && !shouldSuspendRendering {
                isPlaying = true
                isSuspendedForHidden = false
            }
            if !shouldSuspendRendering { preferredFramesPerSecond = 60 }
        }
        idleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.updateFrameRate()
        }
        idleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: item)
    }

    // MARK: 初始化

    init() {
        super.init(frame: .zero, options: nil)
        build()
    }

    required init?(coder: NSCoder) { fatalError("未实现") }

    // MARK: 场景构建

    private func build() {
        let scene = SCNScene()
        self.scene = scene
        self.backgroundColor = .clear
        self.wantsLayer = true
        self.layer?.isOpaque = false
        self.antialiasingMode = .multisampling4X
        self.isPlaying = true
        self.rendersContinuously = true
        self.preferredFramesPerSecond = 30
        self.allowsCameraControl = false
        self.delegate = self

        scene.background.contents = nil
        scene.lightingEnvironment.contents = Self.environmentImage()
        scene.lightingEnvironment.intensity = 1.15

        let root = SCNNode()
        scene.rootNode.addChildNode(root)

        buildContactShadow(root)
        buildMouse(root)
        buildChassis(root)
        buildKeyboard(root)
        buildZones(root)
        buildLights(scene)
        buildCamera(scene)
        prepareExplode()
    }

    private let bodyWidth: CGFloat = 42.4
    private let bodyDepth: CGFloat = 33.2
    private let deckTop: CGFloat = 2.00
    /// 键帽顶面高度（keyY 2.05 + 键帽半高 0.12），键盘灯区描边贴在这个高度之上
    private let keyTopY: CGFloat = 2.17

    /// 触控板几何：官方 100 mm × 56 mm；中心相对键盘中线左偏，与 AWCC 热区图一致
    /// （AWCC 17 R4 热区图里触控板中心在键盘中线左侧约 4.3 个模型单位）
    private let touchpadWidth: CGFloat = 10.0
    private let touchpadDepth: CGFloat = 5.6
    private let touchpadCenterX: CGFloat = -4.4
    private let touchpadCenterZ: CGFloat = 9.7

    private func buildFloor(_ root: SCNNode) {
        let floor = SCNFloor()
        floor.reflectivity = Self.floorReflectivity
        floor.reflectionFalloffEnd = 70
        floor.reflectionFalloffStart = 6
        let mat = SCNMaterial()
        mat.diffuse.contents = NSColor(calibratedRed: 0.018, green: 0.022, blue: 0.03, alpha: 1)
        mat.metalness.contents = 0.15
        mat.roughness.contents = 0.42
        floor.materials = [mat]
        let node = SCNNode(geometry: floor)
        node.position = SCNVector3(0, -1.4, 0)
        node.categoryBitMask = 2
        root.addChildNode(node)
        floorNode = node
    }

    private func buildContactShadow(_ root: SCNNode) {
        let size = NSSize(width: 512, height: 512)
        let image = NSImage(size: size)
        image.lockFocus()
        let gradient = NSGradient(colorsAndLocations:
            (NSColor(calibratedWhite: 0.0, alpha: 0.85), 0.0),
            (NSColor(calibratedWhite: 0.0, alpha: 0.45), 0.35),
            (NSColor(calibratedWhite: 0.0, alpha: 0.0), 1.0)
        )
        gradient?.draw(in: NSRect(origin: .zero, size: size), relativeCenterPosition: .zero)
        image.unlockFocus()

        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = image
        mat.blendMode = .multiply
        mat.writesToDepthBuffer = false
        mat.isDoubleSided = true
        let plane = SCNPlane(width: 58, height: 50)
        plane.materials = [mat]
        let node = SCNNode(geometry: plane)
        node.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        node.position = SCNVector3(0.5, -0.35, 2.0)
        node.categoryBitMask = 2
        node.renderingOrder = -10
        root.addChildNode(node)
    }

    // MARK: - 外设模型：AW558 鼠标（官方 130 × 93 × 40 mm）

    private var mouseNode: SCNNode?
    private var mouseGlowMaterials: [SCNMaterial] = []
    /// 鼠标灯条所在节点（拆解时单独浮起）
    private var mouseGlowNodes: [(node: SCNNode, base: SCNVector3)] = []
    private let mouseBaseY: CGFloat = -1.36
    private let mouseBaseX: CGFloat = 33.2
    private let mouseExplodeX: CGFloat = 34.6
    private var cameraLookX: CGFloat = 0
    /// 镜头注视点的 Z（整机取景时为 0，触控板特写时压到触控板上）
    private var cameraLookZ: CGFloat = 0
    /// 是否处于「局部特写」机位（触控板 / 键盘）
    private var isDetailFocus = false
    /// 进入局部特写前的机位，退出时原样飞回
    private var detailFocusSaved: CameraState?
    /// 镜头飞行动画（触控板特写进出都用它做平滑过渡）
    private var cameraFlight: (from: CameraState, to: CameraState, start: TimeInterval, duration: TimeInterval)?
    /// 鼠标灯条缓存：颜色 / 副色 / 亮度 / 光效 / 节奏，0.1s 轮询保持实时
    private var mouseColorCache = NSColor(calibratedRed: 0.15, green: 0.9, blue: 1.0, alpha: 1)
    private var mouseColor2Cache = NSColor(calibratedRed: 0.94, green: 0.13, blue: 0.94, alpha: 1)
    private var mouseBrightnessCache: CGFloat = 1
    private var mouseEffectCache: AW558Profile.Effect = .color
    private var mouseTempoCache: Int = 1
    private var lastAW558Poll: TimeInterval = -10


    /// 十六进制 → NSColor（AW558 官方色值格式）
    private static func hexNSColor(_ hex: String) -> NSColor {
        let rgb = AW558Profile.rgb(hex)
        return NSColor(srgbRed: CGFloat(rgb.0) / 255.0,
                       green: CGFloat(rgb.1) / 255.0,
                       blue: CGFloat(rgb.2) / 255.0,
                       alpha: 1)
    }

    /// 颜色按亮度系数压暗（.constant 材质靠 diffuse 显色，需要自己乘亮度）
    private static func scaled(_ color: NSColor, _ k: CGFloat) -> NSColor {
        guard let c = color.usingColorSpace(.sRGB) else { return color }
        return NSColor(srgbRed: c.redComponent * k, green: c.greenComponent * k,
                       blue: c.blueComponent * k, alpha: 1)
    }

    private static func blend(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        guard let ca = a.usingColorSpace(.sRGB), let cb = b.usingColorSpace(.sRGB) else { return a }
        return NSColor(srgbRed: ca.redComponent + (cb.redComponent - ca.redComponent) * t,
                       green: ca.greenComponent + (cb.greenComponent - ca.greenComponent) * t,
                       blue: ca.blueComponent + (cb.blueComponent - ca.blueComponent) * t,
                       alpha: 1)
    }

    private func buildMouse(_ root: SCNNode) {
        // 优先用 Blender 导出的 AW558.glb（真实尺寸硬表面模型），读不到再退回程序化模型
        let rig = AW558GLB.load() ?? AW558Mouse.build()
        // 垂直翻转 180°：鼠标朝向屏幕（前后对调），并整体右移离开机身
        rig.node.position = SCNVector3(mouseBaseX, mouseBaseY, 6.2)
        rig.node.eulerAngles = SCNVector3(0, -0.20 + CGFloat.pi, 0)
        root.addChildNode(rig.node)
        mouseNode = rig.node
        mouseGlowMaterials = rig.glow

        var glowNodes: [(SCNNode, SCNVector3)] = []
        rig.node.enumerateChildNodes { node, _ in
            guard let mats = node.geometry?.materials, !mats.isEmpty else { return }
            if mats.contains(where: { m in rig.glow.contains { $0 === m } }) {
                glowNodes.append((node, node.position))
            }
        }
        mouseGlowNodes = glowNodes
    }

    // MARK: 机身

    private func shellMaterial(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat,
                               metal: CGFloat, rough: CGFloat) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = NSColor(calibratedRed: r, green: g, blue: b, alpha: 1)
        m.metalness.contents = metal
        m.roughness.contents = rough
        return m
    }

    private func buildChassis(_ root: SCNNode) {
        // 对齐官方渲染：机身是偏浅的石墨灰（官方样张 palm rest 约 #5E~#67），不是纯黑
        let bodyMat = shellMaterial(0.300, 0.302, 0.305, metal: 0.58, rough: 0.42)
        let deckMat = shellMaterial(0.340, 0.342, 0.345, metal: 0.62, rough: 0.38)
        let darkMat = shellMaterial(0.036, 0.036, 0.037, metal: 0.28, rough: 0.66)

        // 底座
        let base = SCNBox(width: bodyWidth, height: 1.45, length: bodyDepth, chamferRadius: 0.72)
        base.materials = [bodyMat]
        let baseNode = SCNNode(geometry: base)
        baseNode.name = "chassisBase"
        baseNode.position = SCNVector3(0, 0.72, 0)
        baseNode.categoryBitMask = 2
        root.addChildNode(baseNode)

        // 后部散热罩：整块黑色底座 + 中间带台阶的凸台（官方是分层罩体，不是一块方砖）
        let shroudMat = shellMaterial(0.055, 0.058, 0.062, metal: 0.15, rough: 0.62)
        let rearBase = SCNBox(width: bodyWidth - 0.5, height: 1.30, length: 6.0, chamferRadius: 0.88)
        rearBase.materials = [shroudMat]
        let rearNode = SCNNode(geometry: rearBase)
        rearNode.position = SCNVector3(0, 0.84, -13.6)
        rearNode.categoryBitMask = 2
        root.addChildNode(rearNode)

        // 中间凸台：截面为「前低台阶 + 后高台面」的梯形，沿 x 拉伸
        do {
            let profile = NSBezierPath()
            profile.move(to: NSPoint(x: -2.75, y: 0))
            profile.line(to: NSPoint(x: -2.75, y: 0.34))
            profile.line(to: NSPoint(x: -1.55, y: 0.40))
            profile.line(to: NSPoint(x: -1.55, y: 0.98))
            profile.line(to: NSPoint(x: 0.55, y: 1.12))
            // 面板上沿靠后一侧做 20° 倒角压边，官方实拍这里是斜切过渡，不是硬直角
            profile.line(to: NSPoint(x: 2.40, y: 1.12))
            profile.line(to: NSPoint(x: 2.75, y: 0.92))
            profile.line(to: NSPoint(x: 2.75, y: 0))
            profile.close()
            let hump = SCNShape(path: profile, extrusionDepth: 25.6)
            hump.chamferRadius = 0.10
            hump.materials = [shroudMat]
            let humpNode = SCNNode(geometry: hump)
            humpNode.eulerAngles = SCNVector3(0, CGFloat.pi / 2, 0)
            // 官方后部特写：接口面板比两侧散热鳍片区矮一档，形成明显台阶
            humpNode.position = SCNVector3(0, 0.82, -13.35)
            humpNode.categoryBitMask = 2
            root.addChildNode(humpNode)
        }

        // 左右两翼：比中间凸台低一档，托住外侧散热鳍片
        for side in [CGFloat(-1), CGFloat(1)] {
            let wing = SCNBox(width: 6.4, height: 0.95, length: 5.6, chamferRadius: 0.22)
            wing.materials = [shroudMat]
            let node = SCNNode(geometry: wing)
            node.position = SCNVector3(side * 17.4, 1.52, -13.6)
            node.categoryBitMask = 2
            root.addChildNode(node)
        }

        // 前缘字标
        let wordMat = SCNMaterial()
        wordMat.lightingModel = .constant
        wordMat.diffuse.contents = NSColor(calibratedWhite: 0.55, alpha: 0.9)
        let word = SCNText(string: "ALIENWARE", extrusionDepth: 0.01)
        word.font = NSFont.systemFont(ofSize: 1.0, weight: .semibold)
        word.flatness = 0.1
        word.materials = [wordMat]
        let wordNode = SCNNode(geometry: word)
        let (wMin, wMax) = wordNode.boundingBox
        wordNode.pivot = SCNMatrix4MakeTranslation((wMin.x + wMax.x) / 2, (wMin.y + wMax.y) / 2, 0)
        wordNode.scale = SCNVector3(0.32, 0.32, 1)
        wordNode.position = SCNVector3(0, 0.78, bodyDepth / 2 + 0.055)
        wordNode.categoryBitMask = 2
        root.addChildNode(wordNode)

        // 掌托面板
        let deck = SCNBox(width: bodyWidth - 0.8, height: 0.38, length: bodyDepth - 2.6, chamferRadius: 0.30)
        deck.materials = [deckMat]
        let deckNode = SCNNode(geometry: deck)
        deckNode.position = SCNVector3(0, 1.82, 0.9)
        deckNode.categoryBitMask = 2
        root.addChildNode(deckNode)

        // 键盘凹槽（官方是深灰凹槽，不是纯黑，凹槽比掌托深一档）
        let well = SCNBox(width: 37.4, height: 0.24, length: 11.6, chamferRadius: 0.32)
        well.materials = [shellMaterial(0.168, 0.170, 0.176, metal: 0.45, rough: 0.55)]
        let wellNode = SCNNode(geometry: well)
        // 官方顶视图：键盘区是往下凹约 3mm 的槽，槽顶低于掌托面；中心按宏键列到数字键盘右缘的实际跨度微调到 +0.17
        wellNode.position = SCNVector3(0.17, 1.86, -1.85)
        wellNode.categoryBitMask = 2
        root.addChildNode(wellNode)

        // 官方俯视实拍：键盘凹槽四周有一圈很细的浅色收边，四角圆润，槽沿不是硬切边
        let kbRimMat = shellMaterial(0.30, 0.305, 0.32, metal: 0.35, rough: 0.55)
        let rimW: CGFloat = 37.70, rimL: CGFloat = 11.90, rimT: CGFloat = 0.14
        for (rw, rl, px, pz) in [(rimW, rimT, 0.17, -7.72), (rimW, rimT, 0.17, 4.02),
                                 (rimT, rimL, -18.62 + 0.17, -1.85), (rimT, rimL, 18.62 + 0.17, -1.85)] {
            let rim = SCNBox(width: rw, height: 0.035, length: rl, chamferRadius: 0.05)
            rim.materials = [kbRimMat]
            let rn = SCNNode(geometry: rim)
            rn.position = SCNVector3(px, 1.992, pz)
            rn.categoryBitMask = 2
            root.addChildNode(rn)
        }

        // 触控板（深色玻璃面）
        let padGlass = SCNMaterial()
        padGlass.lightingModel = .physicallyBased
        padGlass.diffuse.contents = NSColor(calibratedWhite: 0.085, alpha: 1)
        padGlass.metalness.contents = 0.1
        padGlass.roughness.contents = 0.18
        // 官方规格：触控板 100 mm × 56 mm（尺寸与位置统一取 touchpad* 常量）
        let pad = SCNBox(width: touchpadWidth, height: 0.08, length: touchpadDepth, chamferRadius: 0.35)
        pad.materials = [padGlass]
        let padNode = SCNNode(geometry: pad)
        padNode.position = SCNVector3(touchpadCenterX, deckTop, touchpadCenterZ)
        padNode.categoryBitMask = 1
        padNode.name = "zone-\(LightZone.touchpad.rawValue)"
        root.addChildNode(padNode)

        // 底盖：官方 17 R4 后半段是几道横向长散热槽，中间贴服务编号标签
        do {
            let bottomVent = SCNMaterial()
            bottomVent.lightingModel = .physicallyBased
            bottomVent.diffuse.contents = NSColor(calibratedWhite: 0.015, alpha: 1)
            bottomVent.roughness.contents = 0.9
            // 官方底壳（UsRlxV1VZ3）：不是 5 道通长细缝，而是横向排开的 6 块矩形格栅，每块内是竖向鳍片
            let ribMat = shellMaterial(0.16, 0.162, 0.17, metal: 0.3, rough: 0.7)
            for b in 0..<6 {
                let panel = SCNBox(width: 6.10, height: 0.07, length: 5.00, chamferRadius: 0.10)
                panel.materials = [bottomVent]
                let pn = SCNNode(geometry: panel)
                pn.position = SCNVector3(-16.30 + CGFloat(b) * 6.52, -0.02, -11.60)
                pn.categoryBitMask = 2
                root.addChildNode(pn)

                for i in 0..<9 {
                    let rib = SCNBox(width: 0.10, height: 0.05, length: 4.70, chamferRadius: 0.02)
                    rib.materials = [ribMat]
                    let rn = SCNNode(geometry: rib)
                    rn.position = SCNVector3(-16.30 + CGFloat(b) * 6.52 - 2.55 + CGFloat(i) * 0.64,
                                             -0.012, -11.60)
                    rn.categoryBitMask = 2
                    root.addChildNode(rn)
                }
            }

            let tag = SCNPlane(width: 4.2, height: 1.05)
            tag.cornerRadius = 0.06
            let tm = SCNMaterial()
            tm.lightingModel = .physicallyBased
            tm.diffuse.contents = NSColor(calibratedWhite: 0.62, alpha: 1)
            tm.roughness.contents = 0.5
            tag.materials = [tm]
            let tagNode = SCNNode(geometry: tag)
            tagNode.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
            tagNode.position = SCNVector3(0, -0.026, -4.6)
            tagNode.categoryBitMask = 2
            root.addChildNode(tagNode)
        }

        // 掌托前缘圆润收边：官方正面/侧面看掌托最前端是一道向内收的圆弧，不是直切边
        do {
            let fillet = SCNBox(width: bodyWidth - 1.2, height: 0.56, length: 1.05, chamferRadius: 0.46)
            fillet.materials = [bodyMat]
            let fn = SCNNode(geometry: fillet)
            fn.position = SCNVector3(0, deckTop - 0.15, bodyDepth / 2 - 0.44)
            fn.categoryBitMask = 2
            root.addChildNode(fn)
        }

        // 前缘斜面（楔形感）
        let lipWedge = SCNBox(width: bodyWidth - 1.4, height: 0.72, length: 3.2, chamferRadius: 0.34)
        lipWedge.materials = [bodyMat]
        let lipWedgeNode = SCNNode(geometry: lipWedge)
        lipWedgeNode.eulerAngles = SCNVector3(-0.32, 0, 0)
        lipWedgeNode.position = SCNVector3(0, 0.95, bodyDepth / 2 - 1.3)
        lipWedgeNode.categoryBitMask = 2
        root.addChildNode(lipWedgeNode)

        // 底座与掌托之间的分缝
        let groove = SCNBox(width: bodyWidth - 1.0, height: 0.12, length: bodyDepth - 1.2, chamferRadius: 0.05)
        groove.materials = [darkMat]
        let grooveNode = SCNNode(geometry: groove)
        grooveNode.position = SCNVector3(0, 1.52, 0.2)
        grooveNode.categoryBitMask = 2
        root.addChildNode(grooveNode)

        // 前缘装饰条
        // 前端银灰楔形面（官方正面图：底座前脸是一段浅银灰斜面，两端各有一组散热槽）
        do {
            let face = SCNBox(width: bodyWidth - 2.2, height: 0.34, length: 0.16, chamferRadius: 0.08)
            face.materials = [shellMaterial(0.80, 0.802, 0.805, metal: 0.20, rough: 0.34)]
            let node = SCNNode(geometry: face)
            node.position = SCNVector3(0, 1.16, bodyDepth / 2 - 0.06)
            node.eulerAngles = SCNVector3(-0.30, 0, 0)
            node.categoryBitMask = 2
            root.addChildNode(node)
        }
        // 前脸两端不是几道小缝，而是两组长条格栅（官方正面照 BdFPesaqfg / kHQFY3ibnf 各一侧一整段）
        for side in [CGFloat(-1), CGFloat(1)] {
            let grille = SCNBox(width: 7.6, height: 0.30, length: 0.07, chamferRadius: 0.04)
            grille.materials = [darkMat]
            let g = SCNNode(geometry: grille)
            g.position = SCNVector3(side * 13.6, 1.36, bodyDepth / 2 - 0.03)
            g.categoryBitMask = 2
            root.addChildNode(g)

            let ribMat = shellMaterial(0.22, 0.222, 0.23, metal: 0.25, rough: 0.6)
            for i in 0..<11 {
                let rib = SCNBox(width: 0.09, height: 0.26, length: 0.05, chamferRadius: 0.02)
                rib.materials = [ribMat]
                let rn = SCNNode(geometry: rib)
                rn.position = SCNVector3(side * 13.6 - 3.4 + CGFloat(i) * 0.68,
                                         1.36, bodyDepth / 2 - 0.005)
                rn.categoryBitMask = 2
                root.addChildNode(rn)
            }
        }

        let trim = SCNBox(width: bodyWidth - 3.4, height: 0.38, length: 1.8, chamferRadius: 0.20)
        trim.materials = [darkMat]
        let trimNode = SCNNode(geometry: trim)
        trimNode.position = SCNVector3(0, 0.42, bodyDepth / 2 - 0.6)
        trimNode.categoryBitMask = 2
        root.addChildNode(trimNode)

        // 键盘上方的抬高台面：官方是贯穿全宽的钢琴黑亮面，电源键头标就嵌在这条台面上
        let ledgeMat = shellMaterial(0.034, 0.036, 0.042, metal: 0.12, rough: 0.12)
        let ledge = SCNBox(width: bodyWidth - 1.4, height: 0.24, length: 4.35,
                           chamferRadius: 0.10)
        ledge.materials = [ledgeMat]
        let ledgeNode = SCNNode(geometry: ledge)
        ledgeNode.position = SCNVector3(0, deckTop + 0.12, -11.85)
        ledgeNode.categoryBitMask = 2
        root.addChildNode(ledgeNode)

        // 铰链
        let hingeMat = shellMaterial(0.07, 0.07, 0.08, metal: 0.8, rough: 0.35)
        let hinge = SCNCylinder(radius: 0.62, height: bodyWidth - 3.2)
        hinge.materials = [hingeMat]
        let hingeNode = SCNNode(geometry: hinge)
        hingeNode.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2)
        hingeNode.position = SCNVector3(0, 2.40, -bodyDepth / 2 + 1.4)
        hingeNode.categoryBitMask = 2
        root.addChildNode(hingeNode)

        // 官方实拍（UEnlbIC0uu / jksyDUNlXv）：不是一根通长光轴，而是左右两块宽黑转轴盖，
        // 各宽约 8.4cm，中心 x=±10.5，把铰链面盖成两段，中间留出散热口
        let hingeCapMat = shellMaterial(0.085, 0.086, 0.092, metal: 0.55, rough: 0.42)
        for hx in [CGFloat(-10.5), CGFloat(10.5)] {
            let cap = SCNBox(width: 8.4, height: 1.02, length: 1.34, chamferRadius: 0.12)
            cap.materials = [hingeCapMat]
            let cn = SCNNode(geometry: cap)
            cn.position = SCNVector3(hx, 2.44, -bodyDepth / 2 + 1.52)
            cn.categoryBitMask = 2
            root.addChildNode(cn)
        }

        // 顶盖
        lidPivot = SCNNode()
        lidPivot.position = SCNVector3(0, 2.50, -bodyDepth / 2 + 1.3)
        root.addChildNode(lidPivot)

        // 官方顶盖是磨砂铝：金属度高但粗糙度也高，主光会摊成整片泛光而不是一块亮斑
        let lidMat = shellMaterial(0.760, 0.760, 0.762, metal: 0.50, rough: 0.56)

        // 官方顶盖：与机身等宽、两边竖直，前缘（屏幕上方）中心略凸成浅 V，合盖能盖住底座
        func lidPolygon(_ inset: CGFloat) -> NSBezierPath {
            // 顶盖前缘改成近乎通宽的浅弧：收肩只留 0.9，合盖时能整片盖住底座的直角前角
            let hw: CGFloat = 21.3 - inset
            let shoulderY: CGFloat = 29.4 - inset
            let shoulderHalf: CGFloat = 20.4 - inset
            let apexY: CGFloat = 30.6 - inset * 1.4
            let path = NSBezierPath()
            path.move(to: NSPoint(x: -hw, y: inset))
            path.line(to: NSPoint(x: hw, y: inset))
            path.line(to: NSPoint(x: hw, y: shoulderY))
            path.line(to: NSPoint(x: shoulderHalf, y: apexY - 0.2))
            path.line(to: NSPoint(x: 0, y: apexY))
            path.line(to: NSPoint(x: -shoulderHalf, y: apexY - 0.2))
            path.line(to: NSPoint(x: -hw, y: shoulderY))
            path.close()
            return path
        }

        // 官方内边框是深灰塑件：在屏幕外圈压一圈哑光深灰窄环，不让亮银壳体直接露在屏幕边上
        func lidOutline(_ inset: CGFloat) -> [NSPoint] {
            let hw: CGFloat = 21.3 - inset
            let shoulderY: CGFloat = 28.4 - inset
            let shoulderHalf: CGFloat = 20.4 - inset
            let apexY: CGFloat = 30.6 - inset * 1.4
            return [NSPoint(x: -hw, y: inset), NSPoint(x: hw, y: inset),
                    NSPoint(x: hw, y: 25.4 - inset * 0.0), NSPoint(x: shoulderHalf, y: shoulderY),
                    NSPoint(x: 0, y: apexY), NSPoint(x: -shoulderHalf, y: shoulderY),
                    NSPoint(x: -hw, y: 25.4 - inset * 0.0)]
        }

        // 只用一块银色壳体（不再在外面留一圈浅灰边框，那圈灰边会挡住侧边灯带）
        let bodyShape = SCNShape(path: lidPolygon(0.0), extrusionDepth: 0.60)
        bodyShape.chamferRadius = 0.08
        bodyShape.materials = [lidMat]
        let bodyBB = bodyShape.boundingBox
        let lidBackZ = bodyBB.min.z - bodyBB.max.z
        let lidBody = SCNNode(geometry: bodyShape)
        lidBody.position = SCNVector3(0, 0, -bodyBB.max.z)
        lidBody.name = "lid"
        lidBody.categoryBitMask = 2
        lidPivot.addChildNode(lidBody)
        lidAFaceZ = lidBackZ - 0.05

        // A 面折面与分割线（官方顶盖的三角切割质感）
        // 官方 A 面是柔和磨砂银：主光在折面上是缓慢过渡的泛光，不是一块死白高光
        let facetSilver = shellMaterial(0.900, 0.902, 0.908, metal: 0.10, rough: 0.44)
        let seamSilver = shellMaterial(0.34, 0.35, 0.37, metal: 0.2, rough: 0.45)

        // 顶边到分叉点的竖脊
        do {
            let bar = SCNBox(width: 0.22, height: 11.8, length: 0.16, chamferRadius: 0.02)
            bar.materials = [seamSilver]
            let node = SCNNode(geometry: bar)
            node.position = SCNVector3(0, 24.7, lidAFaceZ + 0.05)
            node.name = "lid"
            node.categoryBitMask = 2
            lidPivot.addChildNode(node)
        }

        // 分叉点向左右下角的斜缝
        // 官方背面照：缝线交点落在 A 面头标（y≈19）处，两道斜缝从头标分向左右下角
        // 端点要求：上端落在头标上沿 (0, 19.0)，下端必须顶到折肩（±21.0, 0.9）——原来只到 ±19.05 就断了
        let splitY: CGFloat = 18.4
        let seamLen: CGFloat = 27.72
        for (cx, ang) in [(CGFloat(-10.5), CGFloat(0.710)), (CGFloat(10.5), CGFloat(-0.710))] {
            let bar = SCNBox(width: seamLen, height: 0.22, length: 0.16, chamferRadius: 0.02)
            bar.materials = [seamSilver]
            let node = SCNNode(geometry: bar)
            node.position = SCNVector3(cx, 9.95, lidAFaceZ + 0.05)
            node.eulerAngles = SCNVector3(0, 0, ang)
            node.name = "lid"
            node.categoryBitMask = 2
            lidPivot.addChildNode(node)
        }

        // A 面顶边黑色饰条：官方合盖背面照里顶盖最上沿是一条贯穿全宽的黑色亮带宽约 1.5cm
        do {
            let bandMat = shellMaterial(0.045, 0.047, 0.05, metal: 0.18, rough: 0.34)
            let path = NSBezierPath()
            // 按实拍（XhLutzDyyF / rl7wG2TtCQ）量取：黑饰条垂直厚度约 2.1cm，比原先 1.5cm 更厚
            path.move(to: NSPoint(x: -21.3, y: 23.3))
            path.line(to: NSPoint(x: -21.3, y: 29.4))
            path.line(to: NSPoint(x: -20.4, y: 30.4))
            path.line(to: NSPoint(x: 0, y: 30.6))
            path.line(to: NSPoint(x: 20.4, y: 30.4))
            path.line(to: NSPoint(x: 21.3, y: 29.4))
            path.line(to: NSPoint(x: 21.3, y: 23.3))
            path.line(to: NSPoint(x: 20.4, y: 28.4))
            path.line(to: NSPoint(x: 0, y: 28.5))
            path.line(to: NSPoint(x: -20.4, y: 28.4))
            path.close()
            let shape = SCNShape(path: path, extrusionDepth: 0.05)
            shape.chamferRadius = 0.04
            shape.materials = [bandMat]
            let node = SCNNode(geometry: shape)
            node.position = SCNVector3(0, 0, lidAFaceZ + 0.04)
            node.name = "lid"
            node.categoryBitMask = 2
            lidPivot.addChildNode(node)
        }

        // B 面（屏幕这一面）除屏幕外的整圈边框：材质和颜色直接跟 C 面掌托同款
        // 官方顶盖内表面是一整块深灰塑件（顶部银带、左右窄边、下巴都是同一种），只有 A 面外侧才是银铝
        do {
            let bFaceMat = shellMaterial(0.340, 0.342, 0.345, metal: 0.62, rough: 0.38)
            let plate = SCNShape(path: lidPolygon(0.06), extrusionDepth: 0.06)
            plate.chamferRadius = 0.05
            plate.materials = [bFaceMat]
            let node = SCNNode(geometry: plate)
            node.position = SCNVector3(0, 0, 0.02 - plate.boundingBox.max.z)
            node.name = "lid"
            node.categoryBitMask = 2
            lidPivot.addChildNode(node)
        }

        // 下巴黑带：跟 C 面键盘上方那条钢琴黑（外星人头标所在台面）同款材质，ALIENWARE 字标落在这一条上
        do {
            let chinMat = shellMaterial(0.034, 0.036, 0.042, metal: 0.12, rough: 0.12)
            let path = NSBezierPath(roundedRect: NSRect(x: -20.5, y: 0.08, width: 41.0, height: 3.47),
                                    xRadius: 0.45, yRadius: 0.45)
            let shape = SCNShape(path: path, extrusionDepth: 0.04)
            shape.chamferRadius = 0.03
            shape.materials = [chinMat]
            let node = SCNNode(geometry: shape)
            node.position = SCNVector3(0, 0, 0.045 - shape.boundingBox.max.z)
            node.name = "lid"
            node.categoryBitMask = 2
            lidPivot.addChildNode(node)
        }

        // 屏幕：优先用内置的 Alien Logo 动效壁纸循环播放，缺失时退回静态壁纸
        let wall = Self.screenWallpaper()
        let screenMat = SCNMaterial()
        screenMat.lightingModel = .constant

        if Bundle.main.url(forResource: "alien_wallpaper", withExtension: "mp4") != nil {
            screenMat.emission.contents = NSColor.black
            screenMat.emission.intensity = 0
            startWallpaperProvider(mat: screenMat)
        } else {
            screenMat.diffuse.contents = wall
            screenMat.emission.contents = wall
            screenMat.emission.intensity = 0.42
        }
        screenMaterial = screenMat
        let screen = SCNBox(width: 40.9, height: 23.00, length: 0.05, chamferRadius: 0.06)
        // SCNBox 只给一个材质时六个面共用，屏幕背面（顶盖内侧）也会贴上同一张壁纸，
        // 而且是镜像的，看着就是一张上下颠倒的静态图。背面这里改成纯黑：
        // 顺带说明，那张「颠倒壁纸」没有功能作用，纯粹是共用材质的副作用
        let screenBackMat = SCNMaterial()
        screenBackMat.lightingModel = .constant
        screenBackMat.diffuse.contents = NSColor(calibratedWhite: 0.03, alpha: 1)
        // 顺序：前(+z) 右 后(-z) 左 上 下
        screen.materials = [screenMat, screenBackMat, screenBackMat, screenBackMat, screenBackMat, screenBackMat]
        let screenNode = SCNNode(geometry: screen)
        screenNode.position = SCNVector3(0, 15.25, 0.12)
        screenNode.name = "screen-link"
        screenNode.categoryBitMask = 3
        lidPivot.addChildNode(screenNode)

        // 摄像头：嵌在屏幕上方那条银带正中，两侧各一颗拾音孔（照实拍，孔距约 ±3.0）
        let camMat = SCNMaterial()
        camMat.diffuse.contents = NSColor.black
        let camera = SCNCylinder(radius: 0.14, height: 0.05)
        camera.materials = [camMat]
        let cameraNode = SCNNode(geometry: camera)
        cameraNode.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
        cameraNode.position = SCNVector3(0, 29.05, 0.26)
        cameraNode.categoryBitMask = 2
        lidPivot.addChildNode(cameraNode)

        for mx in [CGFloat(-3.0), CGFloat(3.0)] {
            let mic = SCNCylinder(radius: 0.07, height: 0.04)
            mic.materials = [camMat]
            let micNode = SCNNode(geometry: mic)
            micNode.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
            micNode.position = SCNVector3(mx, 29.05, 0.24)
            micNode.categoryBitMask = 2
            lidPivot.addChildNode(micNode)
        }

        // 后部排气格栅
        let ventMat = SCNMaterial()
        ventMat.lightingModel = .physicallyBased
        ventMat.diffuse.contents = NSColor(calibratedWhite: 0.015, alpha: 1)
        ventMat.roughness.contents = 0.9
        // 后部“尾翼”导轨：官方合盖/开盖渲染里，铰链后方有一道高出桌面线的黑色散热翼
        do {
            let rail = SCNBox(width: bodyWidth - 0.6, height: 0.72, length: 1.45, chamferRadius: 0.18)
            rail.materials = [shroudMat]
            let node = SCNNode(geometry: rail)
            node.position = SCNVector3(0, 1.86, -16.02)
            node.categoryBitMask = 2
            root.addChildNode(node)
        }

        // 导轨上的密集散热鳍片：左右两组，中间留出接口面板
        for side in [CGFloat(-1), CGFloat(1)] {
            for i in 0..<18 {
                // 官方后部是一整排密集鳍片（18 道/侧），之前 11 道、间距 0.82 太稀
                let rib = SCNBox(width: 0.29, height: 1.15, length: 0.72, chamferRadius: 0.04)
                rib.materials = [ventMat]
                let node = SCNNode(geometry: rib)
                node.position = SCNVector3(side * (1.25 + CGFloat(i) * 0.56), 2.66, -16.22)
                node.categoryBitMask = 2
                root.addChildNode(node)
            }
        }
        // 后部 I/O 两侧竖向散热鳍片
        for side in [CGFloat(-1), CGFloat(1)] {
            for i in 0..<9 {
                let fin = SCNBox(width: 0.09, height: 1.15, length: 0.62, chamferRadius: 0.02)
                fin.materials = [ventMat]
                let node = SCNNode(geometry: fin)
                node.position = SCNVector3(side * (bodyWidth / 2 - 0.30), 1.56, -16.4 + CGFloat(i) * 0.62)
                node.categoryBitMask = 2
                root.addChildNode(node)
            }
        }

        // 后部接口：官方实拍每个口外面有一圈浅灰金属边框，口内是纯黑凹槽；最后两个音频口是圆形
        let portMat = SCNMaterial()
        portMat.lightingModel = .physicallyBased
        portMat.diffuse.contents = NSColor(calibratedWhite: 0.02, alpha: 1)
        let rimMat = SCNMaterial()
        rimMat.lightingModel = .physicallyBased
        rimMat.diffuse.contents = NSColor(calibratedWhite: 0.30, alpha: 1)
        rimMat.metalness.contents = 0.55
        rimMat.roughness.contents = 0.45
        // 官方后部接口顺序（从左到右）：RJ45 → mini-DP → HDMI → Thunderbolt 3 → 外置显卡扩充口 → 电源
        let portWidths: [CGFloat] = [1.55, 0.95, 1.45, 0.80, 1.35, 1.20]
        let gap: CGFloat = 0.62
        let totalW = portWidths.reduce(0, +) + gap * CGFloat(portWidths.count - 1)
        // 官方后 3/4 渲染里这组口整体落在后缘左半侧，右半侧留给中段散热格栅与铰链
        var portX: CGFloat = -totalW / 2 - 2.0
        for w in portWidths {
            let cx = portX + w / 2
            let rim = SCNBox(width: w + 0.12, height: 0.68, length: 0.08, chamferRadius: 0.05)
            rim.materials = [rimMat]
            let rimNode = SCNNode(geometry: rim)
            rimNode.position = SCNVector3(cx, 1.02, -bodyDepth / 2 - 0.01)
            rimNode.categoryBitMask = 2
            root.addChildNode(rimNode)

            let port = SCNBox(width: w, height: 0.58, length: 0.12, chamferRadius: 0.05)
            port.materials = [portMat]
            let portNode = SCNNode(geometry: port)
            portNode.position = SCNVector3(cx, 1.02, -bodyDepth / 2 - 0.03)
            portNode.categoryBitMask = 2
            root.addChildNode(portNode)
            portX += w + gap
        }

        // 后部圆角尾翼（官方侧视：铰链后方是圆弧收尾，不是直角）
        do {
            let tail = SCNCylinder(radius: 1.10, height: bodyWidth - 1.0)
            tail.materials = [shroudMat]
            let node = SCNNode(geometry: tail)
            node.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2)
            node.position = SCNVector3(0, 1.30, -15.62)
            node.categoryBitMask = 2
            root.addChildNode(node)
        }

        // 左右两侧排气格栅：按 17 R4 后 3/4 官方渲染（1220×440）改成 6 道窄而高的槽
        func sideVents(_ side: CGFloat, centerZ: CGFloat) {
            do {
                let plate = SCNBox(width: 0.06, height: 0.66, length: 4.1, chamferRadius: 0.10)
                plate.materials = [shellMaterial(0.38, 0.382, 0.386, metal: 0.55, rough: 0.34)]
                let node = SCNNode(geometry: plate)
                node.position = SCNVector3(side * (bodyWidth / 2 - 0.02), 1.02, centerZ)
                node.categoryBitMask = 2
                root.addChildNode(node)
            }
            for i in 0..<6 {
                let slot = SCNBox(width: 0.12, height: 0.42, length: 0.40, chamferRadius: 0.03)
                slot.materials = [ventMat]
                let slotNode = SCNNode(geometry: slot)
                slotNode.position = SCNVector3(side * (bodyWidth / 2 - 0.05), 1.02,
                                               centerZ - 1.70 + CGFloat(i) * 0.68)
                slotNode.categoryBitMask = 2
                root.addChildNode(slotNode)
            }
        }
        sideVents(-1, centerZ: -7.9)    // 左侧：锁孔与 USB-C 之间
        sideVents(1, centerZ: -8.6)     // 右侧：USB 3.0 之后

        // 侧面接口：位置按 Dell 官方左右侧视图量出来的 z 坐标（后 → 前）
        let sidePortMat = SCNMaterial()
        sidePortMat.lightingModel = .physicallyBased
        sidePortMat.diffuse.contents = NSColor(calibratedWhite: 0.03, alpha: 1)
        sidePortMat.roughness.contents = 0.75
        func sideHole(_ side: CGFloat, z: CGFloat, len: CGFloat, hgt: CGFloat) {
            let hole = SCNBox(width: 0.16, height: hgt, length: len, chamferRadius: 0.06)
            hole.materials = [sidePortMat]
            let node = SCNNode(geometry: hole)
            node.position = SCNVector3(side * (bodyWidth / 2 - 0.02), 0.70, z)
            node.categoryBitMask = 2
            root.addChildNode(node)
        }
        // 左侧（-x）：Noble 锁 -13.7、USB-C -1.5、USB 3.0 0.6、耳机 2.5、麦克风 4.0
        sideHole(-1, z: -13.7, len: 0.85, hgt: 0.32)      // Noble 锁孔
        sideHole(-1, z: -1.9, len: 0.85, hgt: 0.38)       // USB-C
        sideHole(-1, z: 0.3, len: 0.72, hgt: 0.44)        // USB 3.0 PowerShare
        sideHole(-1, z: 1.75, len: 0.55, hgt: 0.55)       // 耳机
        sideHole(-1, z: 3.15, len: 0.55, hgt: 0.55)       // 麦克风
        // 右侧（+x）：USB 3.0 -3.6，排气格栅在其后
        sideHole(1, z: -3.6, len: 0.85, hgt: 0.44)
        // 后部电源接口（官方后部清单第 6 项）
        do {
            let hole = SCNBox(width: 1.15, height: 0.45, length: 0.1, chamferRadius: 0.05)
            hole.materials = [sidePortMat]
            let node = SCNNode(geometry: hole)
            node.position = SCNVector3(12.2, 1.15, -bodyDepth / 2 - 0.02)
            node.categoryBitMask = 2
            root.addChildNode(node)
        }

    }


    /// 生成宽字距品牌字标贴图（透明底），SCNText 在 SceneKit 里太细不显影，必须走贴图
    private static func wordmarkImage(_ text: String, kern: CGFloat, color: NSColor) -> NSImage? {
        let font = NSFont.systemFont(ofSize: 40, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern]
        let str = text as NSString
        let ts = str.size(withAttributes: attrs)
        let size = NSSize(width: ceil(ts.width) + 8, height: ceil(ts.height) + 8)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: size).fill()
        str.draw(at: NSPoint(x: 4, y: 4), withAttributes: attrs)
        image.unlockFocus()
        return image
    }

    /// 生成键帽丝印贴图（透明底 + 浅灰字），供 SCNPlane 贴面使用
    private static func silkscreenImage(_ text: String) -> NSImage? {
        let size = NSSize(width: 128, height: 128)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: size).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 96, weight: .semibold),
            .foregroundColor: NSColor(calibratedWhite: 0.72, alpha: 1)
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let textSize = str.size()
        str.draw(at: NSPoint(x: (size.width - textSize.width) / 2,
                             y: (size.height - textSize.height) / 2))
        image.unlockFocus()
        return image
    }


    /// 主键区每行 14 列的键帽铭牌（US 布局，空格与空白格用空串）
    private static let keyLegends: [[String]] = [
        ["Esc", "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12", "PrtSc"],
        ["`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-", "=", "⌫"],
        ["Tab", "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P", "[", "]", "\\"],
        ["Caps", "A", "S", "D", "F", "G", "H", "J", "K", "L", ";", "'", "Enter", "Enter"],
        ["Shift", "Z", "X", "C", "Space", "", "", "V", "B", "N", "M", "", "", ""]
    ]

    /// 数字键盘 5 行 4 列铭牌
    private static let numpadLegends: [[String]] = [
        ["NumLk", "/", "*", "-"],
        ["7", "8", "9", "+"],
        ["4", "5", "6", "+"],
        ["1", "2", "3", "⏎"],
        ["0", "0", ".", "⏎"]
    ]

    private static var legendCache: [String: (image: NSImage, aspect: CGFloat)] = [:]

    /// 生成键帽铭牌贴图（透明底白字，颜色由 multiply 乘主题色得到）。
    /// 画布按文字外框紧贴裁切（只留 8pt 余量），这样贴图缩到键面后各键字高一致，
    /// 长标（Shft / NumLk）不会再被固定画布摊薄成一小撮。
    private static func legendEntry(_ text: String) -> (image: NSImage, aspect: CGFloat) {
        if let cached = legendCache[text] { return cached }
        // 字标按长度分三档：短标（字母/数字/箭头）最大，长标自动缩一号
        let fontSize: CGFloat = text.count >= 4 ? 104 : (text.count >= 3 ? 146 : 288)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let textSize = str.size()
        let pad: CGFloat = 8
        let size = NSSize(width: ceil(textSize.width) + pad * 2,
                          height: ceil(textSize.height) + pad * 2)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: size).fill()
        str.draw(at: NSPoint(x: pad, y: pad))
        image.unlockFocus()
        let entry = (image: image, aspect: size.height / size.width)
        legendCache[text] = entry
        return entry
    }

    private func buildKeyboard(_ root: SCNNode) {
        // 按 Dell 官方 17 R4 顶视图重建键位：左侧 6 颗宏键列、数字键盘含顶部 4 颗宏键共 6 行、
        // 方向键为 3×2 半高小键（PgUp ▲ PgDn / ◄ ▼ ►）
        let keyY: CGFloat = 2.05
        let u: CGFloat = 1.80              // 1 键位单位
        // 官方顶视：键盘块更贴铰链，掌托留白更宽 → 整体后移 1.2cm
        let startZ: CGFloat = -7.55
        let rowPitch: CGFloat = 1.80
        let keyGap: CGFloat = 0.14
        let blockGap: CGFloat = 0.3 * 1.80

        let mainLeft: CGFloat = -16.2       // 宏键列之后，主键区 15u
        let numpadLeft: CGFloat = 11.34     // 数字键盘起始
        let macroX: CGFloat = -17.45        // 宏键列中心（比主键窄一圈，且紧贴主键区）

        // 四盏键盘灯按列边界划分（分界线固定在列上），跨界键整体归入中心所在的一侧，
        // 描边再按每行真实键位轮廓绕开，不再出现「一颗键被划到另一边」的死矩形边
        func zoneFor(left: CGFloat, right: CGFloat) -> LightZone {
            switch FXKeyboardZoneRule.segment(left: left, right: right) {
            case .left: return .keyboardLeft
            case .middleLeft: return .keyboardMidLeft
            case .middleRight: return .keyboardMidRight
            }
        }

        func key(_ x: CGFloat, _ z: CGFloat, _ w: CGFloat, _ d: CGFloat, zone: LightZone?, id: String,
                 label: String = "") {
            let cap = SCNMaterial()
            cap.lightingModel = .physicallyBased
            // 官方键帽比掌托浅一档（#888D90 vs #676767）
            cap.diffuse.contents = NSColor(calibratedWhite: 0.395, alpha: 1)
            cap.roughness.contents = 0.68
            cap.metalness.contents = 0.06
            cap.emission.contents = NSColor.black
            cap.emission.intensity = 0

            // 键帽只用一个材质：原先顶面单独一层「浅灰顶」的 6 材质写法会让每颗键
            // 被拆成 6 个绘制单元，上百颗键就是几百 draw call，是弱核显 20fps 的主因。
            // 顶面改成与侧面同色（略提亮到 0.42，保持官方实拍那种浅灰键帽观感）。
            cap.diffuse.contents = NSColor(calibratedWhite: 0.420, alpha: 1)

            let box = SCNBox(width: w, height: 0.24, length: d, chamferRadius: 0.10)
            box.materials = [cap]
            let node = SCNNode(geometry: box)
            node.position = SCNVector3(x, keyY, z)
            if let zone = zone {
                node.categoryBitMask = 1
                node.name = "zone-\(zone.rawValue)#key-\(id)"
                let keyRect = CGRect(x: x - w / 2, y: z - d / 2, width: w, height: d)
                zoneKeyRects[zone, default: []].append(keyRect)

                let glow = SCNMaterial()
                glow.lightingModel = .constant
                glow.diffuse.contents = NSColor.black
                glow.emission.contents = NSColor.black
                glow.emission.intensity = 0
                glow.isDoubleSided = true
                let halo = SCNPlane(width: w + 0.10, height: d + 0.10)
                halo.cornerRadius = 0.05
                halo.materials = [glow]
                let haloNode = SCNNode(geometry: halo)
                haloNode.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
                haloNode.position = SCNVector3(x, keyY + 0.11, z)
                haloNode.categoryBitMask = 2
                haloNode.name = "zone-\(zone.rawValue)#halo-\(id)"
                root.addChildNode(haloNode)

                registerKeyTop(glow, zone: zone, id: id)
            } else {
                node.categoryBitMask = 2
            }
            root.addChildNode(node)

            if !label.isEmpty {
                let legend = Self.legendEntry(label)
                let mat = SCNMaterial()
                mat.lightingModel = .constant
                mat.diffuse.contents = legend.image
                // 官方暗场实拍里键帽字标本身是发光的：字标材质带自发光并跟随所在灯区颜色
                mat.emission.contents = NSColor.black
                mat.emission.intensity = 0
                // 白字贴图 × multiply 混色 = 当前主题色字标（每帧由灯光刷新逻辑写入真实颜色）
                mat.multiply.contents = NSColor(calibratedWhite: 0.93, alpha: 1)
                mat.multiply.intensity = 0.9
                mat.name = "keyLegend"
                if let zone = zone { registerKeyTop(mat, zone: zone, id: id) }
                mat.transparencyMode = .aOne
                mat.isDoubleSided = true
                mat.writesToDepthBuffer = false
                // 字标版面：字高约占键深 78%（宽键按键宽封顶），比早先的 0.58 宽度画法大一圈，
                // 且各键字高一致，不再出现宽键字标特别大、长标特别小
                let maxW = w * 0.80
                let maxH = d * 0.78
                var planeW = min(maxW, maxH / max(legend.aspect, 0.01))
                planeW = max(planeW, 0.05)
                let planeH = planeW * legend.aspect
                let plane = SCNPlane(width: planeW, height: planeH)
                plane.materials = [mat]
                let textNode = SCNNode(geometry: plane)
                textNode.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
                textNode.position = SCNVector3(x, keyY + 0.135, z)
                textNode.categoryBitMask = 2
                if let zone = zone { textNode.name = "zone-\(zone.rawValue)#text-\(id)" }
                root.addChildNode(textNode)
            }
        }

        func layoutRow(_ row: Int, _ items: [(String, CGFloat)]) {
            var cursor = mainLeft
            let z = startZ + CGFloat(row) * rowPitch
            for (label, units) in items {
                let w = units * u - keyGap
                let x = cursor + units * u / 2
                // 归属按这一格的左右沿判：分界在列边界上，跨界键整体落到中心所在的一侧
                let xLeft = cursor + keyGap / 2
                let xRight = cursor + units * u - keyGap / 2
                key(x, z, w, rowPitch - 0.16, zone: zoneFor(left: xLeft, right: xRight),
                    id: "main-r\(row)c\(Int(cursor * 10))", label: label)
                cursor += units * u
            }
        }

        layoutRow(0, [("Esc", 1.0)] + (1...12).map { ("F\($0)", 1.0) }
                  + [("Home", 0.75), ("End", 0.65), ("Del", 0.6)])
        layoutRow(1, [("`", 1.0), ("1", 1.0), ("2", 1.0), ("3", 1.0), ("4", 1.0), ("5", 1.0),
                      ("6", 1.0), ("7", 1.0), ("8", 1.0), ("9", 1.0), ("0", 1.0), ("-", 1.0),
                      ("=", 1.0), ("⌫", 2.0)])
        layoutRow(2, [("Tab", 1.5), ("Q", 1.0), ("W", 1.0), ("E", 1.0), ("R", 1.0), ("T", 1.0),
                      ("Y", 1.0), ("U", 1.0), ("I", 1.0), ("O", 1.0), ("P", 1.0), ("[", 1.0),
                      ("]", 1.0), ("\\", 1.5)])
        layoutRow(3, [("Caps", 1.75), ("A", 1.0), ("S", 1.0), ("D", 1.0), ("F", 1.0), ("G", 1.0),
                      ("H", 1.0), ("J", 1.0), ("K", 1.0), ("L", 1.0), (";", 1.0), ("'", 1.0),
                      ("Enter", 2.25)])
        layoutRow(4, [("Shift", 2.25), ("Z", 1.0), ("X", 1.0), ("C", 1.0), ("V", 1.0), ("B", 1.0),
                      ("N", 1.0), ("M", 1.0), (",", 1.0), (".", 1.0), ("/", 1.0), ("Shift", 2.75)])
        layoutRow(5, [("Ctrl", 1.25), ("Fn", 1.25), ("Win", 1.25), ("Alt", 1.25), ("", 4.5),
                      ("Alt", 1.25), ("Ctrl", 1.25)])

        // 左侧宏键列：6 颗，与六行一一对应
        let macroLabels = ["ΔX", "Δ1", "Δ2", "Δ3", "Δ4", "Δ5"]
        for row in 0..<6 {
            key(macroX, startZ + CGFloat(row) * rowPitch, 1.58, rowPitch - 0.16,
                zone: .macroKeys, id: "macro-\(row)", label: macroLabels[row])
        }

        // 方向键簇：官方 17 R4 顶视实拍里，它是主键区右下角与数字键盘之间的一块 3×2 小键区
        // 上排 PAGE UP / ▲ / PAGE DN 与主键盘底排（Ctrl 行）齐平，下排 ◄ ▼ ► 再往下一行探进槽底
        do {
            let arrowLeft: CGFloat = 5.85       // 主键区底排右缘 5.40 之后留 0.45 的缝
            let pitch: CGFloat = 1.65
            let smallW: CGFloat = 1.50
            let smallD: CGFloat = 1.36
            let topZ = startZ + 5.0 * rowPitch
            let botZ = topZ + 1.45
            let tops = ["PgUp", "▲", "PgDn"]
            let bots = ["◄", "▼", "►"]
            for col in 0..<3 {
                let x = arrowLeft + pitch * CGFloat(col) + smallW / 2
                key(x, topZ, smallW, smallD, zone: .keyboardMidRight, id: "arrow-t\(col)", label: tops[col])
                key(x, botZ, smallW, smallD, zone: .keyboardMidRight, id: "arrow-b\(col)", label: bots[col])
            }
        }

        // 数字键盘：4 列 × 6 行（顶行 4 颗宏键），+ / Enter / 0 跨行跨列
        do {
            let kd = rowPitch - 0.16
            let kw = u - 0.14
            func np(_ col: CGFloat, _ row: CGFloat, _ label: String, w: CGFloat, d: CGFloat) {
                let x = numpadLeft + u * col
                let z = startZ + row * rowPitch
                key(x, z, w, d, zone: .keyboardRight, id: "num-\(Int(col))-\(Int(row))", label: label)
            }
            let npTopLabels = ["Δ6", "Δ7", "Δ8", "Δ9"]
            for col in 0..<4 {
                np(CGFloat(col) + 0.5, 0, npTopLabels[col], w: kw, d: kd)
            }
            np(0.5, 1, "NumLk", w: kw, d: kd)
            np(1.5, 1, "/", w: kw, d: kd)
            np(2.5, 1, "*", w: kw, d: kd)
            np(3.5, 1, "-", w: kw, d: kd)
            np(0.5, 2, "7", w: kw, d: kd)
            np(1.5, 2, "8", w: kw, d: kd)
            np(2.5, 2, "9", w: kw, d: kd)
            np(3.5, 2.5, "+", w: kw, d: 2 * rowPitch - 0.16)
            np(0.5, 3, "4", w: kw, d: kd)
            np(1.5, 3, "5", w: kw, d: kd)
            np(2.5, 3, "6", w: kw, d: kd)
            np(0.5, 4, "1", w: kw, d: kd)
            np(1.5, 4, "2", w: kw, d: kd)
            np(2.5, 4, "3", w: kw, d: kd)
            np(3.5, 4.5, "Enter", w: kw, d: 2 * rowPitch - 0.16)
            np(1.0, 5, "0", w: 2 * u - 0.14, d: kd)
            np(2.5, 5, ".", w: kw, d: kd)
            _ = blockGap
        }
    }

    // MARK: 灯区

    private func buildZones(_ root: SCNNode) {
        addScreenLogo()
        addAlienHead()
        addPowerButton(root)
        addStrips(root)
        addTouchpadFrame(root)
        addKeyboardOutlines(root)
    }

    /// 每个键顶面的材质，用于单键配色
    private var keyMaterials: [(id: String, zone: LightZone, material: SCNMaterial)] = []
    /// 各键盘灯区实际键位的矩形（逐个键帽收集，用来算每一行的真实轮廓）
    private var zoneKeyRects: [LightZone: [CGRect]] = [:]
    /// 触摸板整面背光材质
    private var touchpadPadMaterial: SCNMaterial?
    /// 触摸板四薄条边光材质
    private var touchpadEdgeMaterials: [SCNMaterial] = []
    /// 电源键外圈与外星头图标材质
    private var powerButtonMaterials: [SCNMaterial] = []
    /// 按下电源键的时间，用于长按识别
    private var powerPressStartedAt = Date()

    /// 上一次刷新按键材质的 0.12s 桶
    private var lastKeyBucket = -1
    /// 单键颜色/选中/悬停状态签名，状态一变立刻重刷，不等下一个桶
    private var keyStateSignature = ""

    private func currentKeyStateSignature(_ vm: LightingViewModel) -> String {
        let keys = vm.keyColors.keys.sorted().joined(separator: ",")
        let sel = vm.selectedKeys.sorted().joined(separator: ",")
        return "\(keys)|\(sel)|\(vm.hoveredKey ?? "")|\(vm.isLightsOff)"
    }

    private func registerKeyTop(_ material: SCNMaterial, zone: LightZone, id: String) {
        keyMaterials.append((id: id, zone: zone, material: material))
    }

    private func addKeyboardOutlines(_ root: SCNNode) {
        // 键盘四盏灯按列边界划分：分界线固定在主键区第 5 / 第 10 列上，
        // 不再是「取所有键的并集包围盒」那种边界随各行键位漂移的画法。
        // 跨在分界线上的那一颗键整体归入中心所在的一侧（见 FXKeyboardZoneRule）。
        let lineWidth: CGFloat = 0.05
        let barHalf = lineWidth / 2
        // v2.6.7：上下边只探出 0.10（原来 0.16，正视时会明显探到键帽外）
        let padZ: CGFloat = 0.10
        // 贴住键帽顶面（keyTopY），只抬 0.01 防 Z-fighting；原来抬 0.10，侧视会浮空。
        let outlineY = keyTopY + 0.01

        func unionRect(_ zone: LightZone) -> CGRect? {
            zoneKeyRects[zone]?.reduce(nil, { (acc: CGRect?, r: CGRect) in
                acc.map { $0.union(r) } ?? r
            })
        }
        // 四个键盘区的行边界本来就一致，取中左（没有则以左区）作为共用上下边基准
        guard let ref = unionRect(.keyboardMidLeft) ?? unionRect(.keyboardLeft) else { return }
        let zMin = ref.minY - padZ
        let zMax = ref.maxY + padZ
        let midZ = ref.midY

        seamLines.removeAll()

        for (zone, _) in zoneKeyRects {
            guard let union = unionRect(zone) else { continue }
            var minX = union.minX + barHalf
            var maxX = union.maxX - barHalf
            // 交界边由 seam 节点负责，各区不再重复绘制
            var skipLeft = false
            var skipRight = false
            switch zone {
            case .keyboardLeft:
                maxX = FXKeyboardZoneRule.leftSplit
                skipRight = true
            case .keyboardMidLeft:
                minX = FXKeyboardZoneRule.leftSplit
                maxX = FXKeyboardZoneRule.middleSplit
                skipLeft = true
                skipRight = true
            case .keyboardMidRight:
                minX = FXKeyboardZoneRule.middleSplit
                skipLeft = true
            default:
                break
            }
            addOutline(zone: zone, root: root,
                       center: SCNVector3((minX + maxX) / 2, outlineY, union.midY),
                       size: SCNVector3(maxX - minX, 0.4, union.height + padZ * 2),
                       // 键盘区的键缝只有 0.14 宽，边框必须比半个缝更细，否则线会压到键帽上。
                       barThickness: lineWidth,
                       xEdges: (minX, maxX), skipLeftBar: skipLeft, skipRightBar: skipRight)
        }

        // v2.6.7：交界竖线改成「只画一次」的独立节点，两侧共用，任一侧亮就点亮。
        // 必须挂在键盘描边同一父节点下，否则拆解视图里键盘层浮起它会留在原地。
        let seamParent = zoneEntries[.keyboardLeft]?.outline.parent ?? root
        let seams: [(x: CGFloat, left: LightZone, right: LightZone)] = [
            (FXKeyboardZoneRule.leftSplit, .keyboardLeft, .keyboardMidLeft),
            (FXKeyboardZoneRule.middleSplit, .keyboardMidLeft, .keyboardMidRight)
        ]
        for seam in seams {
            let bar = SCNBox(width: lineWidth, height: 0.03, length: zMax - zMin, chamferRadius: 0.02)
            bar.materials = [outlineMaterial()]
            let node = SCNNode(geometry: bar)
            node.position = SCNVector3(seam.x, outlineY, midZ)
            node.categoryBitMask = 4
            node.renderingOrder = 120
            node.isHidden = true
            seamParent.addChildNode(node)
            seamLines.append((node: node, left: seam.left, right: seam.right))
        }
    }

    private func outlineMaterial(depthTested: Bool = false) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = NSColor(calibratedRed: 0.3, green: 0.95, blue: 1.0, alpha: 0.5)
        mat.emission.contents = NSColor(calibratedRed: 0.3, green: 0.95, blue: 1.0, alpha: 1)
        mat.emission.intensity = 0.7
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false
        // 选择框默认不做深度遮挡：叠在屏幕/壁纸上时也要看得见；
        // 但贴在 A 面的顶盖 logo 描边必须受遮挡，否则开盖正面观看时会隔着屏幕浮出来
        mat.readsFromDepthBuffer = depthTested
        mat.blendMode = .alpha
        return mat
    }

    private func attachOutline(zone: LightZone, node: SCNNode) {
        var visual = zoneEntries[zone] ?? ZoneVisual(node: node, materials: [], outline: node, glowIntensity: 1)
        visual = ZoneVisual(node: visual.node, materials: visual.materials, outline: node,
                            glowIntensity: visual.glowIntensity)
        zoneEntries[zone] = visual
    }

    /// 描边所在平面：horizontal 贴 C 面（XZ），vertical 贴 A/B 面（XY）
    private enum OutlinePlane { case horizontal, vertical }

    private func addOutline(zone: LightZone, root: SCNNode, center: SCNVector3, size: SCNVector3,
                            parent: SCNNode? = nil, plane: OutlinePlane = .horizontal,
                            barThickness: CGFloat = 0.12,
                            xEdges: (left: CGFloat, right: CGFloat)? = nil,
                            skipLeftBar: Bool = false, skipRightBar: Bool = false,
                            cornerOnly: Bool = false, depthTested: Bool = false) {
        let mat = outlineMaterial(depthTested: depthTested)
        // 相邻灯区可在交界处共用同一条竖线：给出绝对 x 坐标后，左右两条竖条直接落在边界上
        let barCenterX = xEdges.map { ($0.left + $0.right) / 2 } ?? center.x
        let barSpanX = xEdges.map { $0.right - $0.left } ?? size.x

        // 贴合表面的细边框：四条薄条，避免出现悬空的线框盒
        let node = SCNNode()
        let barHeight: CGFloat = 0.03
        switch plane {
        case .horizontal:
            let leftX = xEdges.map { $0.left - barCenterX } ?? -size.x / 2
            let rightX = xEdges.map { $0.right - barCenterX } ?? size.x / 2
            var bars: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (0,  size.z / 2, barSpanX, barThickness),
                (0, -size.z / 2, barSpanX, barThickness)
            ]
            if !skipLeftBar { bars.append((leftX, 0, barThickness, size.z)) }
            if !skipRightBar { bars.append((rightX, 0, barThickness, size.z)) }
            for (x, z, w, d) in bars {
                let bar = SCNBox(width: w, height: barHeight, length: d, chamferRadius: 0.02)
                bar.materials = [mat]
                let barNode = SCNNode(geometry: bar)
                barNode.position = SCNVector3(x, 0, z)
                node.addChildNode(barNode)
            }
        case .vertical:
            // A/B 面：size.x 为宽、size.y 为高，薄条平铺在 XY 平面
            if cornerOnly {
                // 只画四角括号（取景框），纯黑背景上不再出现孤立的整方框
                let arm = min(size.x, size.y) * 0.34
                let hx = size.x / 2, hy = size.y / 2
                for sx in [CGFloat(-1), CGFloat(1)] {
                    for sy in [CGFloat(-1), CGFloat(1)] {
                        let hBar = SCNBox(width: arm, height: barThickness, length: barHeight, chamferRadius: 0.02)
                        hBar.materials = [mat]
                        let hn = SCNNode(geometry: hBar)
                        hn.position = SCNVector3(sx * (hx - arm / 2), sy * hy, 0)
                        node.addChildNode(hn)

                        let vBar = SCNBox(width: barThickness, height: arm, length: barHeight, chamferRadius: 0.02)
                        vBar.materials = [mat]
                        let vn = SCNNode(geometry: vBar)
                        vn.position = SCNVector3(sx * hx, sy * (hy - arm / 2), 0)
                        node.addChildNode(vn)
                    }
                }
                break
            }
            let bars: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (0,  size.y / 2, size.x, barThickness),
                (0, -size.y / 2, size.x, barThickness),
                (-size.x / 2, 0, barThickness, size.y),
                ( size.x / 2, 0, barThickness, size.y)
            ]
            for (x, y, w, h) in bars {
                let bar = SCNBox(width: w, height: h, length: barHeight, chamferRadius: 0.02)
                bar.materials = [mat]
                let barNode = SCNNode(geometry: bar)
                barNode.position = SCNVector3(x, y, 0)
                node.addChildNode(barNode)
            }
        }
        node.position = SCNVector3(barCenterX, center.y, center.z)
        node.name = "outline-\(zone.rawValue)"
        node.categoryBitMask = 4
        node.renderingOrder = 120
        node.isHidden = true
        (parent ?? root).addChildNode(node)

        // C 面上的灯区记录成世界坐标矩形，键缝/缝隙处命中不到实体时用它兜底
        if plane == .horizontal, parent == nil {
            deckZoneRects[zone] = DeckZoneRect(
                rect: CGRect(x: barCenterX - barSpanX / 2, y: center.z - size.z / 2,
                             width: barSpanX, height: size.z),
                y: center.y)
        }

        attachOutline(zone: zone, node: node)
    }

    private func ensureEntry(_ zone: LightZone, materials: [SCNMaterial]) {
        if var visual = zoneEntries[zone] {
            visual = ZoneVisual(node: visual.node, materials: visual.materials + materials,
                                outline: visual.outline, glowIntensity: visual.glowIntensity)
            zoneEntries[zone] = visual
        } else {
            // 占位节点，outline 稍后补
            let holder = SCNNode()
            let placeholder = SCNNode()
            zoneEntries[zone] = ZoneVisual(node: holder, materials: materials,
                                           outline: placeholder, glowIntensity: 1)
        }
    }

    private func addScreenLogo() {
        // 官方下巴上的 ALIENWARE 字标：字距很宽、浅灰、贴在黑色下巴上
        let mat = SCNMaterial()
        mat.name = "screenWord"
        mat.lightingModel = .constant
        let img = Self.wordmarkImage("ALIENWARE", kern: 22,
                                     color: NSColor(calibratedWhite: 0.92, alpha: 0.96))
        mat.diffuse.contents = img
        mat.diffuse.mipFilter = .none
        mat.transparent.contents = img
        mat.transparencyMode = .aOne
        mat.emission.contents = NSColor.black
        mat.emission.intensity = 0
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false

        let wordW: CGFloat = 11.6
        let ratio: CGFloat = (img?.size.height ?? 1) / max(img?.size.width ?? 1, 1)
        let plane = SCNPlane(width: wordW, height: wordW * ratio)
        plane.materials = [mat]
        let node = SCNNode(geometry: plane)
        // 官方下巴：字标落在屏幕下方那条银下巴正中，不再贴在黑边上
        node.position = SCNVector3(0, 1.50, 0.17)
        node.categoryBitMask = 1
        node.name = "zone-\(LightZone.screenLogo.rawValue)"
        lidPivot.addChildNode(node)

        ensureEntry(.screenLogo, materials: [mat])
        addOutline(zone: .screenLogo, root: lidPivot,
                   center: SCNVector3(0, 1.50, 0.14),
                   size: SCNVector3(wordW + 0.8, wordW * ratio + 0.5, 0.2),
                   parent: lidPivot, plane: .vertical, cornerOnly: true)
    }

    private func addAlienHead() {
        // 真实 Alienware 头标贴图（用户提供，带透明通道）
        let logoMat = SCNMaterial()
        logoMat.name = "logoTexture"
        logoMat.lightingModel = .constant
        logoMat.diffuse.contents = Self.lidLogo()
        logoMat.diffuse.wrapS = .clamp
        logoMat.diffuse.wrapT = .clamp
        logoMat.diffuse.minificationFilter = .linear
        logoMat.diffuse.magnificationFilter = .linear
        logoMat.diffuse.mipFilter = .none
        logoMat.transparent.contents = Self.lidLogo()
        logoMat.transparencyMode = .aOne
        logoMat.emission.contents = NSColor.black
        logoMat.emission.intensity = 0
        logoMat.isDoubleSided = true
        logoMat.writesToDepthBuffer = false

        let plane = SCNPlane(width: 3.3, height: 4.68)
        plane.materials = [logoMat]
        let logoNode = SCNNode(geometry: plane)
        logoNode.position = SCNVector3(0, 19.0, lidAFaceZ - 0.075)
        logoNode.eulerAngles = SCNVector3(0, CGFloat.pi, 0)
        logoNode.name = "zone-\(LightZone.alienHead.rawValue)"
        logoNode.categoryBitMask = 1
        lidPivot.addChildNode(logoNode)
        lidLogoNode = logoNode

        ensureEntry(.alienHead, materials: [logoMat])
        addOutline(zone: .alienHead, root: lidPivot,
                   center: SCNVector3(0, 19.0, lidAFaceZ - 0.10),
                   size: SCNVector3(3.3 + 0.6, 4.68 + 0.6, 0.2),
                   parent: lidPivot, plane: .vertical, depthTested: true)
    }

    private func addPowerButton(_ root: SCNNode) {
        // 官方口径：键盘正上方黑板条中央、与键盘水平居中的外星人头标；
        // 用与 A 面同一张 lid_logo 贴图（文件级透明通道，比运行时画的贴图可靠）
        let stripTop: CGFloat = deckTop + 0.24
        let buttonZ: CGFloat = -11.75
        let logoW: CGFloat = 1.42                      // 官方电源键直径约 2.1cm，头标约占 1.4cm
        let logoH: CGFloat = logoW * 580 / 408

        let mat = SCNMaterial()
        mat.name = "powerLogo"
        mat.lightingModel = .constant
        mat.diffuse.contents = Self.lidLogo()
        mat.diffuse.wrapS = .clamp
        mat.diffuse.wrapT = .clamp
        mat.diffuse.minificationFilter = .linear
        mat.diffuse.magnificationFilter = .linear
        mat.diffuse.mipFilter = .none
        // 关键：用同一张图当透明度贴图，quads 才有真正的透明通道
        mat.transparent.contents = Self.lidLogo()
        mat.transparencyMode = .aOne
        mat.emission.contents = NSColor.black
        mat.emission.intensity = 0
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false

        // 官方实拍：电源键是嵌在黑板条上的圆形键帽——圆形底座 + 一圈金属环，头标在圆内
        let disc = SCNCylinder(radius: 1.05, height: 0.10)
        let discMat = SCNMaterial()
        discMat.lightingModel = .physicallyBased
        discMat.diffuse.contents = NSColor(calibratedWhite: 0.035, alpha: 1)
        discMat.metalness.contents = 0.25
        discMat.roughness.contents = 0.55
        disc.materials = [discMat]
        let discNode = SCNNode(geometry: disc)
        discNode.position = SCNVector3(0, stripTop + 0.006, buttonZ)
        discNode.categoryBitMask = 2
        root.addChildNode(discNode)

        let ring = SCNTorus(ringRadius: 1.05, pipeRadius: 0.06)
        let ringMat = SCNMaterial()
        ringMat.lightingModel = .physicallyBased
        ringMat.diffuse.contents = NSColor(calibratedWhite: 0.38, alpha: 1)
        ringMat.metalness.contents = 0.65
        ringMat.roughness.contents = 0.38
        ring.materials = [ringMat]
        let ringNode = SCNNode(geometry: ring)
        ringNode.position = SCNVector3(0, stripTop + 0.058, buttonZ)
        ringNode.categoryBitMask = 2
        root.addChildNode(ringNode)

        let plane = SCNPlane(width: logoW, height: logoH)
        plane.materials = [mat]
        let node = SCNNode(geometry: plane)
        node.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        node.position = SCNVector3(0, stripTop + 0.062, buttonZ)
        node.categoryBitMask = 1
        node.name = "zone-\(LightZone.powerButton.rawValue)"
        root.addChildNode(node)

        ensureEntry(.powerButton, materials: [mat])
        powerButtonMaterials = [mat]
        addOutline(zone: .powerButton, root: root,
                   center: SCNVector3(0, stripTop + 0.05, buttonZ),
                   size: SCNVector3(2.26, 0.5, 2.26))
    }

    private func addStrips(_ root: SCNNode) {
        func strip(zone: LightZone, x: CGFloat, z: CGFloat, width: CGFloat, y: CGFloat) {
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = NSColor(calibratedWhite: 0.05, alpha: 1)
            mat.emission.contents = NSColor.black
            mat.emission.intensity = 0

            let bar = SCNBox(width: width, height: 0.14, length: 0.30, chamferRadius: 0.06)
            bar.materials = [mat]
            let node = SCNNode(geometry: bar)
            node.position = SCNVector3(x, y, z)
            if z > 0 { node.eulerAngles = SCNVector3(-0.16, 0, 0) }
            node.categoryBitMask = 1
            node.name = "zone-\(zone.rawValue)"
            root.addChildNode(node)

            ensureEntry(zone, materials: [mat])
            addOutline(zone: zone, root: root,
                       center: SCNVector3(x, y, z), size: SCNVector3(width + 0.4, 0.7, 0.62))
        }

        // 基座左右侧边灯条：靠单条光线贯穿整个侧边（与官方侧视图一致）
        for (side, zone) in [(CGFloat(-1), LightZone.tronLeft), (CGFloat(1), LightZone.tronRight)] {
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = NSColor(calibratedWhite: 0.05, alpha: 1)
            mat.emission.contents = NSColor.black
            mat.emission.intensity = 0

            // 单条侧灯线：贴着 D 面外侧边缘走，贯通整个侧边
            let bar = SCNBox(width: 0.30, height: 0.22, length: 30.2, chamferRadius: 0.05)
            bar.materials = [mat]
            let node = SCNNode(geometry: bar)
            node.position = SCNVector3(side * (bodyWidth / 2 - 0.10), 0.26, 0.6)
            node.categoryBitMask = 1
            node.name = "zone-\(zone.rawValue)"
            root.addChildNode(node)

            ensureEntry(zone, materials: [mat])
            addOutline(zone: zone, root: root,
                       center: SCNVector3(side * (bodyWidth / 2 - 0.10), 0.26, 0.6),
                       size: SCNVector3(0.62, 0.6, 30.6))
        }

        // 顶盖左右侧边竖条（真实机是盖上的侧边灯条，不在后部散热口上）
        for (side, zone) in [(CGFloat(-1), LightZone.lcdPanelLeft), (CGFloat(1), LightZone.lcdPanelRight)] {
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = NSColor(calibratedWhite: 0.05, alpha: 1)
            mat.emission.contents = NSColor.black
            mat.emission.intensity = 0

            // 官方纯侧视实拍（YeU7VUX65v 625×599）：顶盖侧灯条几乎整条顶盖高度都亮，
            // 下到铰链上方约 1.2cm，上到折肩前约 0.2cm，只在最上端的收角处断开
            let bar = SCNBox(width: 0.30, height: 26.8, length: 0.22, chamferRadius: 0.02)
            bar.materials = [mat]
            let node = SCNNode(geometry: bar)
            node.position = SCNVector3(side * (21.30 - 0.15), 14.60, lidAFaceZ - 0.06)
            node.categoryBitMask = 1
            node.name = "zone-\(zone.rawValue)"
            lidPivot.addChildNode(node)

            ensureEntry(zone, materials: [mat])
            addOutline(zone: zone, root: lidPivot,
                       center: SCNVector3(side * (21.30 - 0.15), 14.60, lidAFaceZ - 0.10),
                       size: SCNVector3(0.68, 27.1, 0.2),
                       plane: .vertical)
        }
    }

    private func addTouchpadFrame(_ root: SCNNode) {
        // 官方 17 R4：窄长触控板 + 下方左右两颗独立按键，不是一块大板
        let padMat = SCNMaterial()
        padMat.lightingModel = .constant
        padMat.diffuse.contents = NSColor(calibratedWhite: 0.06, alpha: 1)
        padMat.emission.contents = NSColor.black
        padMat.emission.intensity = 0

        let edgeMat = SCNMaterial()
        edgeMat.lightingModel = .constant
        edgeMat.diffuse.contents = NSColor(calibratedWhite: 0.06, alpha: 1)
        edgeMat.emission.contents = NSColor.black
        edgeMat.emission.intensity = 0

        // 发光面必须与玻璃面板完全重合，否则点亮时红块会偏出触控板本体
        let padW = touchpadWidth
        let padD = touchpadDepth
        let padX = touchpadCenterX
        let padZ = touchpadCenterZ

        let pad = SCNPlane(width: padW, height: padD)
        pad.cornerRadius = 0.35
        pad.materials = [padMat]
        let padNode = SCNNode(geometry: pad)
        padNode.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        padNode.position = SCNVector3(padX, deckTop + 0.045, padZ)
        padNode.categoryBitMask = 1
        padNode.name = "zone-\(LightZone.touchpad.rawValue)"
        root.addChildNode(padNode)

        // 触控板四周一圈亮边
        let thickness: CGFloat = 0.18
        let parts: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (0, padD / 2, padW, thickness),
            (0, -padD / 2, padW, thickness),
            (-padW / 2, 0, thickness, padD),
            (padW / 2, 0, thickness, padD)
        ]
        let group = SCNNode()
        group.name = "zone-\(LightZone.touchpad.rawValue)"
        group.categoryBitMask = 1
        for (x, z, w, d) in parts {
            let box = SCNBox(width: w, height: 0.06, length: d, chamferRadius: 0.03)
            box.materials = [edgeMat]
            let child = SCNNode(geometry: box)
            child.position = SCNVector3(x + padX, deckTop + 0.055, padZ + z)
            child.categoryBitMask = 1
            child.name = "zone-\(LightZone.touchpad.rawValue)"
            group.addChildNode(child)
        }
        root.addChildNode(group)

        // 板沿外侧一圈极细的泄光带（实拍里触控板点亮时边缘有一层很淡的彩光外溢，不是硬边）
        let haloMat = SCNMaterial()
        haloMat.lightingModel = .constant
        haloMat.diffuse.contents = NSColor(calibratedWhite: 0.055, alpha: 1)
        haloMat.emission.contents = NSColor.black
        haloMat.emission.intensity = 0
        let haloW = padW + 0.62, haloD = padD + 0.62
        let haloParts: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (0, haloD / 2, haloW, 0.10),
            (0, -haloD / 2, haloW, 0.10),
            (-haloW / 2, 0, 0.10, haloD),
            (haloW / 2, 0, 0.10, haloD)
        ]
        for (x, z, w, d) in haloParts {
            let box = SCNBox(width: w, height: 0.035, length: d, chamferRadius: 0.02)
            box.materials = [haloMat]
            let hn = SCNNode(geometry: box)
            hn.position = SCNVector3(x + padX, deckTop + 0.018, padZ + z)
            hn.categoryBitMask = 2
            root.addChildNode(hn)
        }

        // 下方左右两颗实体按键
        let btnMat = SCNMaterial()
        btnMat.lightingModel = .constant
        btnMat.diffuse.contents = NSColor(calibratedWhite: 0.07, alpha: 1)
        btnMat.emission.contents = NSColor.black
        btnMat.emission.intensity = 0
        for (idx, dx) in [CGFloat(-2.50), CGFloat(2.50)].enumerated() {
            // 官方近拍（chiphell rLIEQMjlpQ 980×653）：左右键落在触控板下沿，各自占板宽一半，中间只有一条细缝
            let btn = SCNBox(width: 4.90, height: 0.10, length: 0.98, chamferRadius: 0.08)
            btn.materials = [btnMat]
            let node = SCNNode(geometry: btn)
            node.position = SCNVector3(padX + dx, deckTop + 0.03, padZ + padD / 2 + 0.55)
            node.categoryBitMask = 1
            node.name = "zone-\(LightZone.touchpad.rawValue)#btn-\(idx)"
            root.addChildNode(node)
        }

        touchpadPadMaterial = padMat
        touchpadEdgeMaterials = [edgeMat, haloMat]
        // 选中描边要与板体同心：之前 z 上多偏 0.60、深度多 2.4，看起来像"框歪到下沿"
        addOutline(zone: .touchpad, root: root,
                   center: SCNVector3(padX, deckTop + 0.07, padZ),
                   size: SCNVector3(padW + 0.44, 0.4, padD + 0.44))
    }

    // MARK: 灯光

    private func buildLights(_ scene: SCNScene) {
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.color = NSColor(calibratedRed: 0.55, green: 0.62, blue: 0.78, alpha: 1)
        ambient.light?.intensity = 260
        ambient.name = "light.ambient"
        scene.rootNode.addChildNode(ambient)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .omni
        key.light?.color = NSColor(calibratedRed: 0.95, green: 0.97, blue: 1.0, alpha: 1)
        key.light?.intensity = 420
        key.light?.attenuationStartDistance = 10
        key.light?.attenuationEndDistance = 140
        key.position = SCNVector3(-22, 42, 28)
        key.name = "light.key"
        scene.rootNode.addChildNode(key)

        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .omni
        fill.light?.color = NSColor(calibratedRed: 0.90, green: 0.93, blue: 1.0, alpha: 1)
        fill.light?.intensity = 110
        fill.light?.attenuationEndDistance = 120
        fill.position = SCNVector3(30, 16, -26)
        fill.name = "light.fill"
        scene.rootNode.addChildNode(fill)

        let sun = SCNNode()
        sun.light = SCNLight()
        sun.light?.type = .directional
        sun.light?.color = NSColor(calibratedRed: 0.85, green: 0.9, blue: 1.0, alpha: 1)
        sun.light?.intensity = 520
        sun.light?.castsShadow = false
        sun.position = SCNVector3(-26, 46, 34)
        sun.eulerAngles = SCNVector3(-0.62, -0.45, 0)
        sun.name = "light.sun"
        scene.rootNode.addChildNode(sun)

        // 顶盖 A 面补光：合盖/看顶盖时给银色面板拉出明暗渐变
        let lidFill = SCNNode()
        lidFill.light = SCNLight()
        lidFill.light?.type = .omni
        lidFill.light?.color = NSColor(calibratedRed: 0.98, green: 0.98, blue: 0.985, alpha: 1)
        lidFill.light?.intensity = 620
        lidFill.light?.attenuationStartDistance = 8
        lidFill.light?.attenuationEndDistance = 150
        lidFill.position = SCNVector3(-2, 52, -64)
        lidFill.name = "light.lidFill"
        scene.rootNode.addChildNode(lidFill)

        let rim = SCNNode()
        rim.light = SCNLight()
        rim.light?.type = .omni
        rim.light?.color = NSColor(calibratedRed: 0.80, green: 0.84, blue: 1.0, alpha: 1)
        rim.light?.intensity = 110
        rim.light?.attenuationEndDistance = 110
        rim.position = SCNVector3(2, 10, 34)
        rim.name = "light.rim"
        scene.rootNode.addChildNode(rim)
    }

    // MARK: 相机

    private func buildCamera(_ scene: SCNScene) {
        let camera = SCNCamera()
        camera.fieldOfView = 30
        camera.projectionDirection = .vertical
        camera.zNear = 5
        camera.zFar = 600
        camera.wantsHDR = true
        camera.bloomIntensity = 0.3
        camera.bloomThreshold = 0.92
        camera.bloomBlurRadius = 12
        camera.vignettingIntensity = 0.55
        camera.vignettingPower = 2.0
        camera.wantsExposureAdaptation = false
        camera.exposureOffset = 0
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)

        cameraReady = true
        updateCamera()
    }

    /// 视图被 SwiftUI 重建时用于恢复用户拖出来的机位
    struct CameraState {
        let theta: CGFloat
        let phi: CGFloat
        let targetY: CGFloat
        let zoom: CGFloat
        var lookX: CGFloat = 0
        var lookZ: CGFloat = 0
    }
    static var lastCamera: CameraState?

    func restoreCamera(_ state: CameraState) {
        theta = state.theta
        phi = state.phi
        targetY = state.targetY
        zoomScale = state.zoom
        cameraLookX = state.lookX
        cameraLookZ = state.lookZ
        updateCamera()
    }

    private func updateCamera() {
        Self.lastCamera = CameraState(theta: theta, phi: phi, targetY: targetY, zoom: zoomScale,
                                      lookX: cameraLookX, lookZ: cameraLookZ)
        let r = baseRadius * zoomScale
        let cosPhi = cos(phi)
        let position = SCNVector3(
            cameraLookX + r * cosPhi * sin(theta),
            targetY + r * sin(phi),
            cameraLookZ + r * cosPhi * cos(theta)
        )
        cameraNode.position = position
        cameraNode.look(at: SCNVector3(cameraLookX, targetY, cameraLookZ), up: SCNVector3(0, 1, 0),
                        localFront: SCNVector3(0, 0, -1))
        reportModelFrame()
    }

    override func layout() {
        super.layout()
        guard cameraReady, bounds.width > 10, bounds.height > 10 else { return }
        let fov = CGFloat((cameraNode.camera?.fieldOfView ?? 30) * .pi / 180)
        let aspect = bounds.width / bounds.height
        // 鼠标常显（拆解时也保留），取景左右各留出模型与鼠标的位置
        // 局部特写时机位由 focus... 独占，窗口缩放不能把它拽回整机取景
        if !isDetailFocus {
            cameraLookX = isExploded ? 5.6 : 8.2
            cameraLookZ = 0
        }
        let span = framedWorldSpan()
        // 固定经验值兜底；动态联合包围盒跨度超出时自动拉远，保证机身+顶盖+鼠标都在 frustum 内并留少许留白
        let needH = max(isExploded ? 56 : 50, span.height + 6)
        let needW = max(isExploded ? 88 : 86, span.width + 12)
        let tanHalf = tan(fov / 2)
        // 垂直 FOV：垂直可见半高 = r·tanHalf，水平可见半宽 = r·tanHalf·aspect。
        // 按窗口宽高比双向取最近距离：宽屏由垂直项主导，模型保持填满高度、不被拉远变小；
        // 窄屏由水平项兜底，保证机身+鼠标不出画。
        let rV = (needH / 2) / tanHalf
        let rH = (needW / 2) / (tanHalf * aspect)
        baseRadius = max(rV, rH) * 1.15
        updateCamera()
        ensureWithinFrustum()
        reportModelFrame()

    }

    /// 把底座包围盒 8 个角点投影到视图，取屏幕矩形；用于机身下缘中线贴底摆放底栏
    private func reportModelFrame() {
        guard let cb = onModelCenterRatio else { return }
        guard bounds.width > 10, bounds.height > 10,
              let base = scene?.rootNode.childNode(withName: "chassisBase", recursively: true) else {
            cb(0.5); return
        }
        var points: [CGPoint] = []
        let (minB, maxB) = base.boundingBox
        for x in [minB.x, maxB.x] {
            for y in [minB.y, maxB.y] {
                for z in [minB.z, maxB.z] {
                    let world = base.convertPosition(SCNVector3(x, y, z), to: nil)
                    let p = projectPoint(world)
                    points.append(CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)))
                }
            }
        }
        guard !points.isEmpty else { cb(0.5); return }
        // 透视下包围盒左右并不对称，横向用底座几何中心投影，保证落在机身中线上
        let centerWorld = base.convertPosition(SCNVector3((minB.x + maxB.x) / 2,
                                                        (minB.y + maxB.y) / 2,
                                                        (minB.z + maxB.z) / 2), to: nil)
        let cp = projectPoint(centerWorld)
        let ratio = max(0.1, min(0.9, CGFloat(cp.x) / bounds.width))
        let w = bounds.width
        // 动画飞行期间按 60ms 节流回传，避免每帧刷底栏；窗口尺寸变化或落定时立即补发
        let now = CACurrentMediaTime()
        let sizeChanged = abs(w - lastReportedWidth) >= 1
        lastReportedWidth = w
        guard sizeChanged || now - lastReportTime >= 0.06 else { return }
        lastReportTime = now
        DispatchQueue.main.async { [weak self] in
            guard let self, abs(self.bounds.width - w) < 1 else { return }
            cb(ratio)
        }
    }

    /// 摄像头手势：把角度增量并入当前机位（与鼠标拖动共享同一套 theta / phi）
    func applyGestureOrbit(dTheta: CGFloat, dPhi: CGFloat) {
        theta -= dTheta
        phi = min(1.35, max(-0.10, phi + dPhi))
        updateCamera()
    }

    /// ⌘0 视角复位：回到当前视角组（正面/俯视/后视）的标准机位，缩放也拉回默认距离。
    /// 特写里或拆解里转晕了都能一键回来；拆解态留一点余量，免得零件顶到画面边缘。
    func resetView() {
        setPose(currentPose, animated: true)
        zoomScale = isExploded ? 0.92 : 1.0
        updateCamera()
    }

    func setPose(_ pose: ScenePose, animated: Bool) {
        if animated { noteInteraction() }
        // 用户主动选整体视角（正面/俯视/后视）就退出局部特写
        isDetailFocus = false
        detailFocusSaved = nil
        cameraLookZ = 0
        cameraLookX = isExploded ? 5.6 : 8.2
        currentPose = pose
        let target = pose.orbit
        theta = target.theta
        phi = target.phi
        targetY = target.targetY
        // 拆解状态下整摞零件抬高了，取景中心跟着抬高，不然俯视/后视会切到半个机身；
        // 同时把「进入拆解前的相机」也换成这一次选择，退出拆解时停在用户选的视角上。
        if isExploded {
            // 俯视时相机几乎垂直往下看，零件之间的高度差在画面上会被压没，
            // 顶盖就会压住基座、键帽从盖边穿出来。这里把俯视压斜一点，
            // 并把各层的垂直间距拉开，保证一眼能看出是拆开的几层。
            switch pose {
            case .top:
                phi = 0.58
                targetY = 26.0
                // 俯视看的是整摞炸开的零件，横宽比正面大，稍微拉远一点免得两侧灯带/顶盖出画
                zoomScale = min(zoomScale, 0.86)
                explodeLiftBoost = 1.70
            case .rear:
                targetY = 15.0
                zoomScale = min(zoomScale, 1.18)
                explodeLiftBoost = 1.25
            case .hero:
                targetY = 19.0
                explodeLiftBoost = 1.0
            }
            applyExplodeLift(animated: animated)
            thetaBeforeExplode = theta
            phiBeforeExplode = phi
            targetYBeforeExplode = targetY
            zoomBeforeExplode = zoomScale
        } else {
            targetY = target.targetY
        }
        updateCamera()
    }

    // MARK: 局部特写机位（触控板 / 键盘）

    /// 当前机位快照
    private var currentCameraState: CameraState {
        CameraState(theta: theta, phi: phi, targetY: targetY, zoom: zoomScale,
                    lookX: cameraLookX, lookZ: cameraLookZ)
    }

    /// 平滑飞到指定机位（theta/phi/targetY/zoom/注视点一起插值，相机朝向与位移同步过渡）
    private func flyCamera(to target: CameraState, duration: TimeInterval) {
        cameraFlight = (from: currentCameraState, to: target, start: CACurrentMediaTime(), duration: duration)
        noteInteraction()
        advanceCameraFlight()
    }

    private func advanceCameraFlight() {
        guard let flight = cameraFlight else { return }
        let now = CACurrentMediaTime()
        let raw = flight.duration <= 0.001 ? 1.0 : (now - flight.start) / flight.duration
        let p = CGFloat(min(1, max(0, raw)))
        // ease-in-out，起落都不生硬
        let e = p * p * (3 - 2 * p)
        let f = flight.from, t = flight.to
        theta = f.theta + (t.theta - f.theta) * e
        phi = f.phi + (t.phi - f.phi) * e
        targetY = f.targetY + (t.targetY - f.targetY) * e
        zoomScale = f.zoom + (t.zoom - f.zoom) * e
        cameraLookX = f.lookX + (t.lookX - f.lookX) * e
        cameraLookZ = f.lookZ + (t.lookZ - f.lookZ) * e
        updateCamera()
        if p >= 1 { cameraFlight = nil }
    }

    /// 进入局部特写前先记下原机位（只记第一次，特写之间互切不会把「整机机位」覆盖掉）
    private func beginDetailFocus() {
        if !isDetailFocus {
            detailFocusSaved = currentCameraState
        }
        isDetailFocus = true
    }

    /// 按要覆盖的实物尺寸算出机位缩放：让 width × depth 的平面刚好装进当前视口
    private func zoom(fitting width: CGFloat, depth: CGFloat) -> CGFloat {
        guard baseRadius > 1, bounds.width > 10, bounds.height > 10 else { return 0.5 }
        let fov = CGFloat((cameraNode.camera?.fieldOfView ?? 30) * .pi / 180)
        let aspect = bounds.width / bounds.height
        let hTan = tan(fov / 2) * aspect
        let vTan = tan(fov / 2)
        // 俯视时纵深方向被透视压扁，留的余量比宽度更多
        let rH = (width / 2) / max(hTan, 0.01)
        let rV = (depth * 1.30 / 2) / max(vTan, 0.01)
        return max(0.05, min(1.6, max(rH, rV) * 1.04 / baseRadius))
    }

    /// 镜头飞到触控板特写：注视点取触控板玻璃面的世界坐标，拆解抬高时也跟得上
    func focusTouchpad(animated: Bool = true) {
        beginDetailFocus()
        let padWorld = scene?.rootNode
            .childNode(withName: "zone-\(LightZone.touchpad.rawValue)", recursively: true)
            .map { $0.convertPosition(SCNVector3Zero, to: nil) }
            ?? SCNVector3(touchpadCenterX, deckTop, touchpadCenterZ)
        // 触控板 10 × 5.6 cm，取景带上掌托与下排键帽边，构图才看得出是「笔记本 C 面局部」；
        // 机位偏正俯视（phi 接近 90°），透视收敛一点，触控板不会被拉成梯形。
        let target = CameraState(theta: 0.12,
                                 phi: 1.08,
                                 targetY: CGFloat(padWorld.y) + 0.10,
                                 // 拆解状态下触控板整层抬到空中，镜头多退一点才不会被邻层零件顶满
                                 zoom: isExploded ? 0.36 : 0.265,
                                 lookX: CGFloat(padWorld.x) + 0.8,
                                 lookZ: CGFloat(padWorld.z) - 4.2)
        flyCamera(to: target, duration: animated ? 0.65 : 0)
    }

    /// 镜头飞到键盘特写：键区横跨宏键列到小键盘，按实际键帽包围盒算取景
    func focusKeyboard(animated: Bool = true) {
        beginDetailFocus()
        let (center, size) = keyboardWorldBounds()
        // 键盘块约 36 × 11 cm，取景留出掌托前沿与键帽四周，俯视角略斜一点保留纵深；
        // 拆解时四段键区分开浮起、跨度更大，包围盒已经算进抬高偏移，这里再多留些余量
        let marginW: CGFloat = isExploded ? 6.0 : 3.0
        let marginD: CGFloat = isExploded ? 7.0 : 3.6
        let target = CameraState(theta: 0.10,
                                 phi: 0.98,
                                 targetY: CGFloat(center.y) + 0.20,
                                 zoom: zoom(fitting: size.x + marginW, depth: size.z + marginD),
                                 lookX: CGFloat(center.x),
                                 lookZ: CGFloat(center.z))
        flyCamera(to: target, duration: animated ? 0.65 : 0)
    }

    /// 镜头飞到外设特写：外设页看的是那只 AW558，注视点取鼠标模型的当前世界包围盒
    func focusPeripheral(animated: Bool = true) {
        beginDetailFocus()
        let center: SCNVector3
        var width: CGFloat = 13.0
        var depth: CGFloat = 9.0
        if let mouse = mouseNode, !mouse.isHidden {
            let (lo, hi) = Self.worldBounds(of: mouse)
            center = SCNVector3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
            width = max(6.0, CGFloat(hi.x - lo.x))
            depth = max(5.0, CGFloat(hi.z - lo.z))
        } else {
            // 鼠标没建出来时的兜底：按建模基准位
            center = SCNVector3(Float(mouseBaseX), Float(mouseBaseY), 6.2)
        }
        // 俯视偏斜一点（phi 约 66°），鼠标的圆弧背脊和两侧灯线才立得起来，不至于压成一张饼
        // 取景按鼠标自身尺寸再收紧一档：广角下机身边缘会从左沿探进来，收一半才能把整只鼠标框满
        let target = CameraState(theta: 0.18,
                                 phi: 1.40,
                                 targetY: CGFloat(center.y) + 0.6,
                                 zoom: zoom(fitting: width + 2.2, depth: depth + 3.0) * 0.84,
                                 lookX: CGFloat(center.x) + 4.4,
                                 lookZ: CGFloat(center.z) - 0.1)
        flyCamera(to: target, duration: animated ? 0.7 : 0)
    }

    /// 某个节点的世界包围盒（局部 boundingBox 的 8 个角换到根坐标）
    private static func worldBounds(of node: SCNNode) -> (SCNVector3, SCNVector3) {
        let (lo, hi) = node.boundingBox
        var minV = SCNVector3(Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
        var maxV = SCNVector3(-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)
        for xi in [lo.x, hi.x] {
            for yi in [lo.y, hi.y] {
                for zi in [lo.z, hi.z] {
                    let p = node.convertPosition(SCNVector3(xi, yi, zi), to: nil)
                    minV = SCNVector3(min(minV.x, p.x), min(minV.y, p.y), min(minV.z, p.z))
                    maxV = SCNVector3(max(maxV.x, p.x), max(maxV.y, p.y), max(maxV.z, p.z))
                }
            }
        }
        return (minV, maxV)
    }

    /// 机身 + 顶盖 + 鼠标 的联合世界包围盒跨度（垂直高度 / 水平宽度），供整机取景兜底。
    /// 只累加这三个实体节点，不遍历 rootNode 全部子节点，避免环境光/灯效粒子污染包围盒。
    private func framedWorldSpan() -> (height: CGFloat, width: CGFloat) {
        guard let db = scene?.rootNode.childNode(withName: "chassisBase", recursively: true) else { return (42, 76) }
        var lo = SCNVector3(Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
        var hi = SCNVector3(-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)
        let accum = { (node: SCNNode) in
            let (a, b) = Self.worldBounds(of: node)
            lo = SCNVector3(min(lo.x, a.x), min(lo.y, a.y), min(lo.z, a.z))
            hi = SCNVector3(max(hi.x, b.x), max(hi.y, b.y), max(hi.z, b.z))
        }
        accum(db)
        if let lid = lidPivot { accum(lid) }
        if let mouse = mouseNode { accum(mouse) }
        let height = CGFloat(hi.y - lo.y)
        let width = max(CGFloat(hi.x - lo.x), CGFloat(hi.z - lo.z))
        return (height, width)
    }

    /// 投影兜底：把机身/顶盖/鼠标包围盒角点投到视图，任一越出安全边距就把镜头再拉远一档，
    /// 避免窄视口或斜机位下模型右缘（或侧缘）被视口边界切掉。
    private func ensureWithinFrustum() {
        guard bounds.width > 10, bounds.height > 10 else { return }
        var nodes: [SCNNode] = []
        if let db = scene?.rootNode.childNode(withName: "chassisBase", recursively: true) { nodes.append(db) }
        if let lid = lidPivot { nodes.append(lid) }
        if let mouse = mouseNode { nodes.append(mouse) }
        guard !nodes.isEmpty else { return }
        var minX = CGFloat.greatestFiniteMagnitude, maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
        for n in nodes {
            let (lo, hi) = Self.worldBounds(of: n)
            for x in [lo.x, hi.x] {
                for y in [lo.y, hi.y] {
                    for z in [lo.z, hi.z] {
                        let p = projectPoint(SCNVector3(x, y, z))
                        minX = min(minX, CGFloat(p.x)); maxX = max(maxX, CGFloat(p.x))
                        minY = min(minY, CGFloat(p.y)); maxY = max(maxY, CGFloat(p.y))
                    }
                }
            }
        }
        let padX = bounds.width * 0.03
        let padY = bounds.height * 0.05
        var scale: CGFloat = 1
        if minX < padX { scale = max(scale, padX / max(padX, minX)) }
        if maxX > bounds.width - padX { scale = max(scale, (bounds.width - padX) / max(1, maxX)) }
        if minY < padY { scale = max(scale, padY / max(padY, minY)) }
        if maxY > bounds.height - padY { scale = max(scale, (bounds.height - padY) / max(1, maxY)) }
        guard scale > 1.001 else { return }
        baseRadius *= scale
        updateCamera()
    }

    /// 键盘键帽的世界包围盒中心与跨度（未命名的非灯区键不算入，留 margin 补足）
    private func keyboardWorldBounds() -> (center: SCNVector3, size: (x: CGFloat, z: CGFloat)) {
        var minX = CGFloat.greatestFiniteMagnitude, maxX = -CGFloat.greatestFiniteMagnitude
        var minZ = CGFloat.greatestFiniteMagnitude, maxZ = -CGFloat.greatestFiniteMagnitude
        var minY: CGFloat = deckTop, count = 0
        scene?.rootNode.enumerateChildNodes { node, _ in
            guard let name = node.name, name.contains("#key-") else { return }
            let w = node.convertPosition(SCNVector3Zero, to: nil)
            count += 1
            minX = min(minX, CGFloat(w.x)); maxX = max(maxX, CGFloat(w.x))
            minZ = min(minZ, CGFloat(w.z)); maxZ = max(maxZ, CGFloat(w.z))
            minY = max(minY, CGFloat(w.y))
        }
        guard count > 4 else {
            // 兜底：官方 17 R4 键区中心与跨度
            return (SCNVector3(0.6, deckTop, -2.2), (36.0, 11.0))
        }
        let cx = (minX + maxX) / 2, cz = (minZ + maxZ) / 2
        return (SCNVector3(cx, minY, cz), (maxX - minX, maxZ - minZ))
    }

    /// 退出局部特写，飞回进入前的整机机位
    func clearDetailFocus(animated: Bool = true) {
        guard isDetailFocus else { return }
        isDetailFocus = false
        let back = detailFocusSaved
            ?? CameraState(theta: currentPose.orbit.theta, phi: currentPose.orbit.phi,
                           targetY: isExploded ? 19.0 : currentPose.orbit.targetY,
                           zoom: 1.0, lookX: isExploded ? 5.6 : 8.2, lookZ: 0)
        detailFocusSaved = nil
        flyCamera(to: CameraState(theta: back.theta, phi: back.phi, targetY: back.targetY,
                                  zoom: max(0.75, back.zoom), lookX: back.lookX, lookZ: back.lookZ),
                  duration: animated ? 0.55 : 0)
    }

    /// 按当前视角的抬升倍率重排拆解层：顶盖高度 + 各灯区零件的世界偏移
    private func applyExplodeLift(animated: Bool) {
        guard isExploded else { return }
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.5 : 0
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        lidPivot.position = SCNVector3(lidBasePosition.x,
                                       lidBasePosition.y + 20.0 * explodeLiftBoost,
                                       lidBasePosition.z - 2.0)
        syncExplodeOffsets()
        SCNTransaction.commit()
    }

    // MARK: 开合盖

    func setLid(open: Bool, animated: Bool) {
        guard open != lidIsOpen else { return }
        if animated { noteInteraction() }
        lidIsOpen = open
        // 合盖时屏幕看不见，暂停动效壁纸省电；开盖继续
        setWallpaperPlaying(open)
        let angle = open ? CGFloat(-0.08) : CGFloat.pi / 2
        // 合盖要把顶盖落到 C 面上（内表面离键帽约 0.1），不能悬在半空——否则侧面看进去键盘还露着
        let restingY: CGFloat = deckTop + 0.30
        let openY: CGFloat = 2.50
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.7 : 0
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        lidPivot.eulerAngles = SCNVector3(angle, 0, 0)
        // 合盖时顶盖前缘要压到机身最前沿（真机合盖前后缘齐平），所以整体往前推 1.3
        // 拆解状态下顶盖是整层抬起来的，开合盖也要保持这个抬升量，
        // 否则一合/一开就会掉回机身原位，和炸开的键盘层叠在一起。
        let liftY: CGFloat = isExploded ? 20.0 : 0
        let liftZ: CGFloat = isExploded ? -2.0 : 0
        lidPivot.position = SCNVector3(0,
                                       (open ? openY : restingY) + liftY,
                                       (open ? (-bodyDepth / 2 + 1.3) : (-bodyDepth / 2 + 2.6)) + liftZ)
        // 拆解状态下开合盖：顶盖上的屏幕 / 屏下灯条 / 顶盖 logo 要保持在原来的世界方向偏移，
        // 跟着开合动画一起换算局部坐标，避免合盖时整片灯带旋进机身。
        if isExploded { syncExplodeOffsets() }
        SCNTransaction.commit()
    }

    // MARK: - 3D 拆解

    private func prepareExplode() {
        lidBasePosition = lidPivot.position
        scene?.rootNode.enumerateChildNodes { node, _ in
            guard let name = node.name else { return }
            var raw: Int?
            if name.hasPrefix("zone-") {
                raw = Int(name.dropFirst(5).split(separator: "#").first ?? "")
            } else if name.hasPrefix("outline-") {
                raw = Int(name.dropFirst(8))
            }
            guard let zoneRaw = raw else { return }
            explodeParts.append(ExplodePart(node: node, base: node.position, zoneRaw: zoneRaw))
        }
    }

    private func explodeOffset(_ zoneRaw: Int) -> SCNVector3 {
        let zone = LightZone(rawValue: UInt32(zoneRaw))
        if zone == .keyboardRight { return SCNVector3(11.0, 9.2, -3.2) }
        if zone == .keyboardMidRight { return SCNVector3(5.2, 9.2, -2.6) }
        if zone == .keyboardMidLeft { return SCNVector3(0, 9.2, -1.0) }
        if zone == .keyboardLeft { return SCNVector3(-5.6, 9.2, -0.4) }
        if zone == .macroKeys { return SCNVector3(-10.4, 9.2, 1.4) }
        if zone == .touchpad { return SCNVector3(0, 5.2, 6.0) }
        if zone == .powerButton { return SCNVector3(-6.5, 11.0, -4.0) }
        if zone == .alienHead { return SCNVector3(30.0, -13.0, 6.0) }
        // 屏幕字标从屏幕里拆出来：往前上方浮起，和屏幕下缘的凹槽分开
        if zone == .screenLogo { return SCNVector3(0, -2.0, 12.0) }
        if zone == .tronLeft { return SCNVector3(-2.6, 3.2, 8.0) }
        if zone == .tronRight { return SCNVector3(2.6, 3.2, 8.0) }
        if zone == .lcdPanelLeft { return SCNVector3(-2.6, 3.2, -8.0) }
        if zone == .lcdPanelRight { return SCNVector3(2.6, 3.2, -8.0) }
        return SCNVector3Zero
    }

    /// 把每个零件的偏移量按「世界坐标」施加：
    /// 顶盖在拆解里还能开合，子节点会跟着 lidPivot 旋转，如果直接加在局部坐标上，
    /// 合盖时整片灯带会跟着转进机身里。这里先取父节点的世界位置，加世界方向偏移，再换算回局部。
    /// 节点是否挂在顶盖转轴上（屏幕 / 屏下灯条 / 顶盖 logo 都在这个子树里）
    private func isLidMounted(_ node: SCNNode) -> Bool {
        var current: SCNNode? = node
        while let item = current {
            if item === lidPivot { return true }
            current = item.parent
        }
        return false
    }

    private func syncExplodeOffsets() {
        for part in explodeParts {
            let offset = explodeOffset(part.zoneRaw)
            // 顶盖子树（屏幕 / 屏下灯条 / 顶盖 logo）跟着顶盖一起转，偏移用局部坐标：
            // 灯带在拆解里保持贴住顶盖边缘，logo 则沿顶盖法线浮出，合盖时也还在顶盖旁边。
            if isLidMounted(part.node) {
                let zone = LightZone(rawValue: UInt32(part.zoneRaw))
                // 顶盖左右两条灯带单独拆出来：沿顶盖自己的左右方向平移一点，
                // 开/合盖时都平行贴在盖边外侧，不会转进机身也不会飞太远。
                let localOffset: SCNVector3
                switch zone {
                case .alienHead, .screenLogo:
                    localOffset = offset
                case .lcdPanelLeft, .lcdPanelRight:
                    // 顶盖左右两条侧灯带是真的拆出去：按顶盖当前朝向，沿盖面左右推开一大截，
                    // 再沿屏幕正面浮起一点，看起来是独立零件，而不是还黏在盖沿上。
                    let side: CGFloat = (zone == .lcdPanelLeft) ? -1 : 1
                    // 用顶盖的「右方向」在世界里的真实朝向算横向距离，避免父节点带缩放时位移缩水
                    let rightWorld = lidPivot.convertVector(SCNVector3(1, 0, 0), to: nil)
                    let norm = max(0.0001, sqrt(rightWorld.x * rightWorld.x + rightWorld.y * rightWorld.y + rightWorld.z * rightWorld.z))
                    let sideX = rightWorld.x / norm * 4.8 * side
                    let sideY = rightWorld.y / norm * 4.8 * side
                    let sideZ = rightWorld.z / norm * 4.8 * side
                    let dir = SCNVector3(sideX, sideY, sideZ + 2.0)
                    if let parent = part.node.parent {
                        let baseWorld = parent.convertPosition(part.base, to: nil)
                        let target = SCNVector3(baseWorld.x + dir.x, baseWorld.y + dir.y, baseWorld.z + dir.z)
                        part.node.position = parent.convertPosition(target, from: nil)
                    } else {
                        part.node.position = part.base
                    }
                    continue
                default:
                    localOffset = SCNVector3Zero
                }
                part.node.position = SCNVector3(part.base.x + localOffset.x,
                                                part.base.y + localOffset.y,
                                                part.base.z + localOffset.z)
                continue
            }
            guard let parent = part.node.parent else {
                part.node.position = part.base
                continue
            }
            let worldBase = parent.convertPosition(part.base, to: nil)
            let target = SCNVector3(worldBase.x + offset.x,
                                    worldBase.y + offset.y * explodeLiftBoost,
                                    worldBase.z + offset.z)
            part.node.position = parent.convertPosition(target, from: nil)
        }
    }

    /// 进入 / 退出 3D 拆解
    func setExploded(_ value: Bool, animated: Bool = true) {
        guard value != isExploded else { return }
        if animated { noteInteraction() }
        isExploded = value

        if value {
            lidBeforeExplode = lidIsOpen
            // 拆解默认开盖：顶盖立起来才能把屏幕/键盘层分开看
            if !lidIsOpen { setLid(open: true, animated: animated) }
        }

        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.8 : 0
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        // 鼠标与它的 RGB 灯条也一起拆：整体抬升一层，灯条再从壳体上浮出来
        mouseNode?.position = SCNVector3(value ? mouseExplodeX : mouseBaseX,
                                         mouseBaseY + (value ? 3.4 : 0), 6.2)
        for entry in mouseGlowNodes {
            guard let parent = entry.node.parent else { continue }
            // 灯条节点所在的父层可能带米→厘米的缩放，按世界坐标抬 2.6 cm 才不会飞太远
            let world = parent.convertPosition(entry.base, to: nil)
            let target = SCNVector3(world.x, world.y + (value ? 4.6 : 0), world.z)
            entry.node.position = parent.convertPosition(target, from: nil)
        }

        if value {
            lidPivot.position = SCNVector3(lidBasePosition.x, lidBasePosition.y + 20.0, lidBasePosition.z - 2.0)
            syncExplodeOffsets()
            zoomBeforeExplode = zoomScale
            thetaBeforeExplode = theta
            phiBeforeExplode = phi
            targetYBeforeExplode = targetY
            theta = 0.52
            phi = 0.30
            targetY = 19.0
            zoomScale = min(zoomScale, 1.42)
        } else {
            lidPivot.position = lidBasePosition
            for part in explodeParts {
                part.node.position = part.base
            }
            zoomScale = zoomBeforeExplode
            theta = thetaBeforeExplode
            phi = phiBeforeExplode
            targetY = targetYBeforeExplode
        }

        SCNTransaction.commit()
        mouseNode?.isHidden = false
        // 拆解会重排触控板 / 键盘各层位置，特写机位跟着失效，直接退回整机取景
        isDetailFocus = false
        detailFocusSaved = nil
        cameraLookZ = 0
        cameraLookX = value ? 5.6 : 8.2
        updateCamera()

        if !value, lidIsOpen != lidBeforeExplode {
            setLid(open: lidBeforeExplode, animated: animated)
        }
    }

    // MARK: 每帧刷新

    func tick() {
        if isFrozen3D {
            // 定格期间只做唤醒判断，不动相机、不碰材质
            updateIdleRendering()
            return
        }
        if window != nil && focusedRenderSuspended {
            PerfProbe.shared.hit("tickSuspended")
            return
        }
        PerfProbe.shared.hit("tick")
        let t0 = PerfProbe.shared.mark()
        advanceCameraFlight()
        PerfProbe.shared.since(t0, "flight")
        let t1 = PerfProbe.shared.mark()
        refreshLighting()
        PerfProbe.shared.since(t1, "refreshLighting")
        let t2 = PerfProbe.shared.mark()
        updateIdleRendering()
        PerfProbe.shared.since(t2, "idleCheck")
        // 动效停了以后自己把帧率降回来，不必等下一次鼠标事件
        if preferredFramesPerSecond > Self.idleFramesPerSecond,
           CACurrentMediaTime() - lastInteraction > 2.0,
           !needsFastTick {
            updateFrameRate()
        }
    }

    struct ZoneMaterialKey: Equatable {
        var r: Float
        var g: Float
        var b: Float
        var intensity: Float
        var boost: Float
        var brightness: Float
    }

    /// 取 SwiftUI Color 的 sRGB 三分量。只做一次色彩空间归一，避免在材质提交处反复
    /// `usingColorSpace` / `blended(withFraction:)` 往返（采样里这部分占主线程颜色转换的大头）。
    private static func sRGBComponents(_ color: Color) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        return (ns.redComponent, ns.greenComponent, ns.blueComponent)
    }

    /// 深静置低画质：HDR + bloom + 抗锯齿 + 地面反射全关。
    /// 这台机器 Metal 走软件渲染时，单帧成本主要就砸在这几项上，画面本来就静止，
    /// 关掉看不出差别，却能省掉大半 CPU。
    private func setIdleQuality(_ deep: Bool) {
        if let cam = pointOfView?.camera {
            let hdr = !deep
            if cam.wantsHDR != hdr {
                cam.wantsHDR = hdr
                cam.bloomIntensity = deep ? 0 : 0.3
                PerfProbe.shared.hit(deep ? "qualityLow" : "qualityHigh")
            }
        }
        let aa: SCNAntialiasingMode = deep ? .none : .multisampling4X
        if antialiasingMode != aa { antialiasingMode = aa }
        setFloorReflection(!deep)
        setOpaqueForIdle(deep)
    }

    /// 播放画质档：焦点态下屏内视频要一直放，单帧成本必须压到 33 ms 以内才能真的 30fps。
    /// 地面反射是「每帧再渲染一遍整个场景」，最贵；5K 分辨率下 2x 抗锯齿肉眼看不出，
    /// bloom 减到 0.1 仍保留灯条泛光。观感与流畅度在这里做交换。
    /// 实验开关：播放态隐藏字标与光晕，用来量出节点数对单帧成本的影响
    private func applyPlaybackNodeLite(_ on: Bool) {
        guard UserDefaults.standard.bool(forKey: "AlienMAC.liteNodes") else { return }
        scene?.rootNode.enumerateChildNodes { node, _ in
            guard let name = node.name else { return }
            if name.contains("#text-") {
                node.isHidden = on
            }
        }
    }

    private func setPlaybackQuality(_ on: Bool) {
        setFloorReflection(!on)
        // 保留 2x MSAA：独显上多重采样开销很小，关掉会让模型边缘出现阶梯锯齿、显得发糊。
        // 弱核显可在偏好里显式写 AlienMAC.disableAA 关掉兜底。
        let aa: SCNAntialiasingMode = UserDefaults.standard.bool(forKey: "AlienMAC.disableAA") ? .none : .multisampling2X
        antialiasingMode = aa
        applyPlaybackNodeLite(on)
        if let cam = pointOfView?.camera {
            let bloom: CGFloat = on ? 0 : 0.3
            if abs(cam.bloomIntensity - bloom) > 0.001 {
                cam.bloomIntensity = bloom
                PerfProbe.shared.hit(on ? "playbackQuality" : "fullQuality")
            }
            if on {
                // 5K 全屏下 HDR + bloom 的逐像素后处理是单帧最大开销，播放态先关掉
                if cam.wantsHDR { cam.wantsHDR = false }
            } else if !cam.wantsHDR {
                cam.wantsHDR = true
            }
        }
        // 播放态默认按原生像素密度出图：早年给 HD 630 压帧曾降到 0.75x，渲染缓冲
        // 被低分辨率光栅化再放大，模型整体发虚。仅当在偏好里显式写了 playbackScale
        // 才再降分辨率兜底。
        let configured = UserDefaults.standard.object(forKey: "AlienMAC.playbackScale") as? Double
        let native = window?.backingScaleFactor ?? 2.0
        let scale: CGFloat = configured.map { CGFloat(min(2.0, max(0.35, $0))) } ?? native
        if let layer = self.layer, layer.contentsScale != scale {
            layer.contentsScale = scale
            PerfProbe.shared.hit(on ? "scale1x" : "scaleNative")
        }
    }

    /// 静置时把绘图图层改成不透明：透明层每次合成都要做整幅 alpha 混合，
    /// 软件渲染环境下这一项能占到两位数 CPU 百分比。
    /// 默认开启，可用 `defaults write com.alienmac.AlienMAC AlienMAC.opaqueIdle -bool false` 关掉。
    private func setOpaqueForIdle(_ on: Bool) {
        guard UserDefaults.standard.object(forKey: "AlienMAC.opaqueIdle") == nil
            || UserDefaults.standard.bool(forKey: "AlienMAC.opaqueIdle") else { return }
        let target = on
        guard let layer, layer.isOpaque != target else { return }
        layer.isOpaque = target
        PerfProbe.shared.hit(on ? "opaqueIdleOn" : "opaqueIdleOff")
    }

    /// 定格快照降一半像素：Retina 下整窗快照 20–30 MB，减半后肉眼无差、内存省一半
    private static func downsample(_ image: NSImage) -> NSImage {
        guard let src = (image.representations.first as? NSBitmapImageRep)
                ?? image.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) }),
              src.pixelsWide > 1600 else { return image }
        let w = src.pixelsWide / 2, h = src.pixelsHigh / 2
        guard let dst = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: dst) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        src.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: image.size)
        out.addRepresentation(dst)
        return out
    }

    /// 深静置定格：拍一张正常画质的快照盖在视图上，然后把场景整个摘掉。
    /// 这样连那 1 fps 的出帧也省了（这台机器上 1 fps 就要 7% CPU）。
    private func freezeSceneForIdle() {
        guard !isFrozen3D, window != nil, bounds.width > 2, bounds.height > 2 else { return }
        // 定格图按正常画质拍，避免恢复后前后画面观感对不上
        if let cam = pointOfView?.camera {
            cam.wantsHDR = true
            cam.bloomIntensity = 0.3
        }
        antialiasingMode = .multisampling4X
        if let floor = floorNode?.geometry as? SCNFloor {
            floor.reflectivity = Self.floorReflectivity
        }
        isPlaying = true
        rendersContinuously = true
        let image = Self.downsample(self.snapshot())
        let box = NSImageView(frame: bounds)
        box.image = image
        box.imageScaling = .scaleAxesIndependently
        box.autoresizingMask = [.width, .height]
        addSubview(box)
        freezeImageView = box
        self.scene = nil
        self.rendersContinuously = false
        self.isPlaying = false
        isFrozen3D = true
        // 定格期间任何用户输入都要立刻解冻，不能等 tick 轮询：
        // 否则第一次点击会打空（场景不在，点不到灯区）
        freezeEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .flagsChanged, .leftMouseDragged]
        ) { [weak self] event in
            guard let self, self.isFrozen3D else { return event }
            self.thawSceneIfNeeded()
            return event
        }
        PerfProbe.shared.hit("freeze3D")
    }

    /// 有任何操作立刻重建场景：定格期间节点引用都失效，缓存必须一起清掉
    private func thawSceneIfNeeded() {
        guard isFrozen3D else { return }
        isFrozen3D = false
        if let monitor = freezeEventMonitor {
            NSEvent.removeMonitor(monitor)
            freezeEventMonitor = nil
        }
        freezeImageView?.removeFromSuperview()
        freezeImageView = nil
        zoneMaterialKeys.removeAll()
        keyMaterialKeys.removeAll()
        outlineApplied.removeAll()
        outlineAppliedOpacity.removeAll()
        outlineAppliedHidden.removeAll()
        seamAppliedOpacity.removeAll()
        seamAppliedHidden.removeAll()
        seamAppliedColor.removeAll()
        build()
        // 定格期间挂的是省电画质与不透明图层，解冻要整组还原
        setIdleQuality(false)
        setOpaqueForIdle(false)
        setFloorReflection(true)
        if let cam = pointOfView?.camera {
            cam.wantsHDR = true
            cam.bloomIntensity = 0.3
        }
        refreshLighting()
        PerfProbe.shared.hit("thaw3D")
    }

    /// 窗口被拉伸/缩放时定格图会失真，直接解冻重绘
    override func setFrameSize(_ newSize: NSSize) {
        let resized = abs(newSize.width - frame.width) > 1 || abs(newSize.height - frame.height) > 1
        super.setFrameSize(newSize)
        if resized && isFrozen3D { thawSceneIfNeeded() }
    }

    /// 地面反射开关：反射是「每帧再渲染一遍整个场景」，静置时关掉最划算
    private func setFloorReflection(_ on: Bool) {
        guard let floor = floorNode?.geometry as? SCNFloor else { return }
        let target: CGFloat = on ? Self.floorReflectivity : 0
        guard abs(floor.reflectivity - target) > 0.001 else { return }
        floor.reflectivity = target
        PerfProbe.shared.hit(on ? "reflectionOn" : "reflectionOff")
    }

    /// 兜底恢复：通知漏发时也能把渲染重新打开（重复调用无副作用）
    func resumeIfSuspended() {
        guard window != nil else { return }
        // 只有在「有人刚动过 / 有动效要跑」的时候才唤醒；
        // 静置停机不能被这个兜底唤醒，否则会一帧停一帧开地来回抖
        let needsWake = needsFastTick || CACurrentMediaTime() - lastInteraction < 1.5
        guard needsWake else { return }
        guard isSuspendedForHidden || idleRenderingStopped || !isPlaying else { return }
        isSuspendedForHidden = false
        idleRenderingStopped = false
        setIdleQuality(false)
        if !isPlaying { isPlaying = true }
        if !rendersContinuously { rendersContinuously = true }
        if lidIsOpen && wallpaperTimer == nil { setWallpaperPlaying(true) }
        updateFrameRate()
        PerfProbe.shared.hit("resume")
    }

    /// 兜底停机：通知漏发时也能立刻把渲染停住（重复调用无副作用）
    func enforceSuspension() {
        guard window != nil else { return }
        // 失焦时逐帧灯效也一并停掉，否则 HID 仍然每秒下发 60 多帧，CPU 压不下来
        viewModel?.isPlaybackPaused = true
        if isPlaying || rendersContinuously {
            isPlaying = false
            rendersContinuously = false
            preferredFramesPerSecond = 1
            isSuspendedForHidden = true
            setWallpaperPlaying(false)
            PerfProbe.shared.hit("enforceSuspend")
        }
    }

    /// 完全静止时连 SceneKit 的连续出帧一起关掉：
    /// rendersContinuously 会按 display link 一帧一帧重画整个场景，
    /// 哪怕材质一个字节都没变，13 灯区 + 上百结点的场景照样吃掉 20~30% CPU。
    private func updateIdleRendering() {
        guard window != nil, !focusedRenderSuspended else { return }
        let now = CACurrentMediaTime()
        let idleFor = now - lastInteraction
        if isFocused {
            // 焦点态：视频必须持续循环，静置多久都不定格；渲染链路保持开启，
            // 但用「播放画质档」压低单帧成本（关地面反射、关抗锯齿、bloom 减半）
            if isFrozen3D { thawSceneIfNeeded() }
            if lidIsOpen, wallpaperTimer == nil { setWallpaperPlaying(true) }
            setPlaybackQuality(true)
            idleRenderingStopped = false
            if !rendersContinuously || !isPlaying {
                rendersContinuously = true
                isPlaying = true
            }
            // 不再强拉回 30fps，交回 updateFrameRate 按档位（满帧 / 15fps / 静置）决定
            updateFrameRate()
            PerfProbe.shared.hit("focusPlayback")
            return
        }
        if isFrozen3D {
            let keepFrozen = idleFreezeEnabled && !needsFastTick && !outlineFadeMoving
            && cameraFlight == nil && idleFor > Self.deepIdleThreshold
            if !keepFrozen { thawSceneIfNeeded() }
            return
        }
        // 静置 8 秒没人碰：连壁纸视频一起定格，画面完全静止，SceneKit 一帧都不出
        if idleFreezeEnabled && !needsFastTick && !outlineFadeMoving && cameraFlight == nil
            && idleFor > Self.deepIdleThreshold {
            if wallpaperTimer != nil { setWallpaperPlaying(false) }
            if rendersContinuously || isPlaying {
                rendersContinuously = false
                isPlaying = false
                PerfProbe.shared.hit("deepIdleStop")
            }
            if !idleRenderingStopped {
                idleRenderingStopped = true
            }
            setIdleQuality(true)
            preferredFramesPerSecond = 1
            freezeSceneForIdle()
            return
        }
        let still = !needsFastTick
            && !outlineFadeMoving
            && wallpaperTimer == nil
            && cameraFlight == nil
            && idleFor > 2.0
        PerfProbe.shared.hit(still ? "still" : "notStill")
        if isPlaying { PerfProbe.shared.hit("flag.playing") }
        if rendersContinuously { PerfProbe.shared.hit("flag.continuous") }
        if still {
            // 不管之前记没记过，只要还在连续出帧就停掉：
            // 别的地方（视口重建、策略回调）可能又把 rendersContinuously 打开过
            idleRenderingStopped = true
            if rendersContinuously || isPlaying {
                rendersContinuously = false
                isPlaying = false
                PerfProbe.shared.hit("idleStop")
            }
            setFloorReflection(false)
        } else if idleRenderingStopped {
            idleRenderingStopped = false
            setIdleQuality(false)
            rendersContinuously = true
            isPlaying = true
            PerfProbe.shared.hit("idleWake")
        }
    }

    private func refreshLighting() {
        guard !isFrozen3D, let vm = viewModel else { return }
        PerfProbe.shared.hit("refreshLighting")
        let brightness = CGFloat(vm.brightness / 100.0)
        let time = CACurrentMediaTime()
        // 悬停描边的过渡步长：首帧按 1/30 估，之后取真实帧间隔（最长 0.25s，切后台回来不会一次跳完）
        let dt: CGFloat = outlineLastTick > 0
            ? min(0.25, max(1.0 / 60.0, CGFloat(time - outlineLastTick)))
            : 1.0 / 30.0
        outlineLastTick = time
        var fadeMoving = false
        var touchedMaterial = false
        let tZone = PerfProbe.shared.mark()

        for (zone, visual) in zoneEntries {
            let color = vm.zoneColors[zone] ?? Color(red: 0.9, green: 0.2, blue: 0.9)
            var ns = NSColor(color).usingColorSpace(.sRGB) ?? .magenta
            var intensity: CGFloat = vm.isLightsOff ? 0 : 1.0

            if let animated = vm.animatedColor(for: zone, at: time) {
                ns = NSColor(animated).usingColorSpace(.sRGB) ?? ns
            } else {
            switch vm.effect(for: zone) {
            case .color, .spectrum, .wave, .scanner:
                break
            case .pulse:
                let phase = CGFloat(sin(time * 2.4))
                intensity *= 0.55 + 0.45 * abs(phase)
            case .breathing:
                let phase = CGFloat(sin(time * 0.9))
                intensity *= 0.3 + 0.7 * ((phase + 1) / 2)
            case .morph:
                let secondary = NSColor(vm.secondaryColor).usingColorSpace(.sRGB) ?? .black
                let t = CGFloat((sin(time * 0.55) + 1) / 2)
                ns = NSColor(red: ns.redComponent + (secondary.redComponent - ns.redComponent) * t,
                             green: ns.greenComponent + (secondary.greenComponent - ns.greenComponent) * t,
                             blue: ns.blueComponent + (secondary.blueComponent - ns.blueComponent) * t,
                             alpha: 1)
            }
            }

            let selected = vm.selectedZones.contains(zone)
            let hovered = vm.hoveredZone == zone
            var boost: CGFloat = 1
            if selected { boost += 0.25 }
            if hovered { boost += 0.35 }

            let diffuse = ns.blended(withFraction: 0.82, of: .black) ?? ns
            // 颜色没变就别碰材质：每写一次 SceneKit 都会整场景重画一帧，
            // 静态灯效下这正是 20~30% CPU 的来源
            let key = ZoneMaterialKey(r: Float(ns.redComponent), g: Float(ns.greenComponent),
                                      b: Float(ns.blueComponent), intensity: Float(intensity),
                                      boost: Float(boost), brightness: Float(brightness))
            let materialChanged = zoneMaterialKeys[zone] != key
            if materialChanged { zoneMaterialKeys[zone] = key }
            for material in visual.materials where materialChanged {
                if material.name == "powerLogo" {
                    // 与 A 面同一张贴图：保留原本的霓虹质感，只加一层很弱的灯色辉光
                    let k = intensity * boost * brightness
                    material.emission.contents = (ns.usingColorSpace(.deviceRGB) ?? ns)
                    material.emission.intensity = 0.06 * k
                    continue
                }
                if material.name == "logoTexture" {
                    let k = intensity * boost * brightness * 1.35
                    let base = ns.usingColorSpace(.deviceRGB) ?? .magenta
                    // 保留原画质感的轻度染色
                    let tint = NSColor(red: (1 - 0.55 * (1 - base.redComponent)) * k,
                                       green: (1 - 0.55 * (1 - base.greenComponent)) * k,
                                       blue: (1 - 0.55 * (1 - base.blueComponent)) * k,
                                       alpha: 1)
                    material.multiply.contents = tint
                    continue
                }
                material.emission.contents = ns
                material.emission.intensity = intensity * visual.glowIntensity * boost * 0.95 * brightness * (zone == .alienHead ? 0.38 : 1.0)
                material.diffuse.contents = diffuse
                touchedMaterial = true
            }

            // 描边不再瞬间显隐：选中 → 全亮，悬停 → 七成，其余淡出；淡出比淡入慢，快速划过多盏也不闪
            let targetAlpha: CGFloat = !vm.outlinesEnabled ? 0.0 : (selected ? 1.0 : (hovered ? 0.72 : 0.0))
            let currentAlpha = outlineAlphas[zone] ?? 0
            let rate: CGFloat = targetAlpha > currentAlpha ? 14.0 : 7.0
            var alpha = currentAlpha + (targetAlpha - currentAlpha) * min(1.0, rate * dt)
            if abs(alpha - targetAlpha) < 0.02 {
                alpha = targetAlpha
            } else {
                fadeMoving = true
            }
            outlineAlphas[zone] = alpha
            outlineStates[zone] = ZoneOutlineState(alpha: alpha, selected: selected, hovered: hovered)

            // 描边结点可能上百个，只有透明度/选中态真的变了才重新遍历；
            // 否则每帧 enumerateChildNodes 白白吃掉大量 CPU
            let applied = outlineApplied[zone]
            if applied == nil || abs(applied!.alpha - alpha) > 0.01 || applied!.selected != selected {
                visual.outline.enumerateChildNodes { child, _ in
                    child.geometry?.firstMaterial?.emission.contents = selected ? Self.selectedOutlineColor : Self.normalOutlineColor
                    child.geometry?.firstMaterial?.emission.intensity = (selected ? 0.9 : 0.35) * alpha
                    child.geometry?.firstMaterial?.diffuse.contents = selected ? Self.selectedOutlineColor : Self.normalOutlineColor
                }
                outlineApplied[zone] = (alpha, selected)
                touchedMaterial = true
            }
            let hidden = alpha <= 0.01
            if outlineAppliedHidden[zone] != hidden {
                visual.outline.isHidden = hidden
                outlineAppliedHidden[zone] = hidden
                touchedMaterial = true
            }
            if outlineAppliedOpacity[zone].map({ abs($0 - alpha) > 0.005 }) ?? true {
                visual.outline.opacity = alpha
                outlineAppliedOpacity[zone] = alpha
            }
        }

        PerfProbe.shared.since(tZone, "zones")
        outlineFadeMoving = fadeMoving
        // 连续渲染已关掉时，材质改了要主动标脏，否则画面会停在旧颜色上
        if touchedMaterial {
            PerfProbe.shared.hit("touched")
            if !rendersContinuously { needsDisplay = true }
        }

        let tSeam = PerfProbe.shared.mark()
        // 交界共用竖线：取两侧里更亮的一侧样式（选中 > 悬停），任一侧亮点亮整条线
        for (idx, seam) in seamLines.enumerated() {
            let l = outlineStates[seam.left] ?? ZoneOutlineState(alpha: 0, selected: false, hovered: false)
            let r = outlineStates[seam.right] ?? ZoneOutlineState(alpha: 0, selected: false, hovered: false)
            let pick = (l.rank, l.alpha) >= (r.rank, r.alpha) ? l : r
            // 拆解时键盘被拆成几块，分界线留在原地会像「没跟着升起的选择框」，直接收起
            let hidden = isExploded || pick.alpha <= 0.01
            if seamAppliedHidden[idx] != hidden {
                seam.node.isHidden = hidden
                seamAppliedHidden[idx] = hidden
                touchedMaterial = true
            }
            if seamAppliedOpacity[idx].map({ abs($0 - pick.alpha) > 0.005 }) ?? true {
                seam.node.opacity = pick.alpha
                seamAppliedOpacity[idx] = pick.alpha
            }
            // 颜色只在「选中态 / 透明度」变了才重写
            let colorKey = Int((pick.alpha * 500).rounded()) &* 2 &+ (pick.selected ? 1 : 0)
            if seamAppliedColor[idx] != colorKey {
                seamAppliedColor[idx] = colorKey
                let seamColor = pick.selected ? Self.selectedOutlineColor : Self.normalOutlineColor
                if let mat = seam.node.geometry?.firstMaterial {
                    mat.emission.contents = seamColor
                    mat.emission.intensity = (pick.selected ? 0.9 : 0.35) * pick.alpha
                    mat.diffuse.contents = seamColor
                }
                touchedMaterial = true
            }
        }

        PerfProbe.shared.since(tSeam, "seams")
        let tMouse = PerfProbe.shared.mark()
        // 鼠标 AlienFX 灯条：实时跟随「外设」页 AW558 控制台的颜色 / 亮度 / 光效
        if !mouseGlowMaterials.isEmpty {
            if time - lastAW558Poll > 0.1 {
                lastAW558Poll = time
                // 优先用共享状态（面板改动、局域网对端推来的参数都会进这里），
                // 没接过设备时退回默认键位里的存档
                let live = AW558Sync.shared
                let settings: AW558ControlSettings = (live.present || live.revision > 0)
                    ? live.settings
                    : AW558SettingsStore.load(vid: 0x04CA, pid: 0x00A5)
                mouseColorCache = Self.hexNSColor(settings.color1)
                mouseColor2Cache = Self.hexNSColor(settings.color2)
                mouseBrightnessCache = CGFloat(max(0, min(100, settings.brightness))) / 100.0
                mouseEffectCache = settings.effect
                mouseTempoCache = min(max(settings.tempo, 0), 2)
            }
            // 官方 8 特效在 3D 模型上也要能看出来：常亮稳定，呼吸/脉冲按节奏起伏，
            // 渐变在两种颜色之间过渡，光谱走色相，旋转沿灯条相位滚动
            let speed: Double = [2.6, 1.4, 0.85][mouseTempoCache]   // 0 快 / 1 中 / 2 慢
            let t = time * speed
            let count = max(1, mouseGlowMaterials.count)
            let dim: CGFloat = (vm.isLightsOff || mouseBrightnessCache <= 0) ? 0 : mouseBrightnessCache
            for (index, material) in mouseGlowMaterials.enumerated() {
                let phase = Double(index) / Double(count)
                var color = mouseColorCache
                var level: CGFloat = 1
                switch mouseEffectCache {
                case .color:
                    level = 1
                case .defaultBlue:
                    color = NSColor(srgbRed: 0.15, green: 0.90, blue: 1.0, alpha: 1)
                    level = 1
                case .breathing:
                    level = 0.28 + 0.72 * CGFloat((sin(2 * Double.pi * t) + 1) / 2)
                case .pulse:
                    let v = (sin(2 * Double.pi * t) + 1) / 2
                    level = 0.18 + 0.82 * CGFloat(pow(v, 6))
                case .morph:
                    let v = CGFloat((sin(2 * Double.pi * t) + 1) / 2)
                    color = Self.blend(mouseColorCache, mouseColor2Cache, v)
                    level = 1
                case .spectrum:
                    let hue = (t + phase).truncatingRemainder(dividingBy: 1)
                    color = NSColor(hue: CGFloat(hue), saturation: 1, brightness: 1, alpha: 1)
                    level = 1
                case .fireworks:
                    let v = sin(2 * Double.pi * (t + phase * 3))
                    color = NSColor(hue: CGFloat((t + phase).truncatingRemainder(dividingBy: 1)),
                                    saturation: 1, brightness: 1, alpha: 1)
                    level = 0.12 + 0.88 * CGFloat(abs(v) * abs(sin(6 * Double.pi * t + phase * 7)))
                case .rotary:
                    let p = (t + phase).truncatingRemainder(dividingBy: 1)
                    level = 0.10 + 0.90 * CGFloat(pow(sin(p * Double.pi), 2))
                }
                // 灯带材质是 .constant（不看光照），此时只有 diffuse 会被画出来，
                // 光改 emission 灯条根本不变色 —— 这里把两者一起改，
                // 并按亮度系数缩放，呼吸/脉冲/旋转才有真明暗。
                let k = min(1.0, level * dim)
                let shown = Self.scaled(color, k)
                material.diffuse.contents = shown
                material.emission.contents = shown
                material.emission.intensity = k
            }
        }
        PerfProbe.shared.since(tMouse, "mouse")

        outlineFadeActive = fadeMoving

        // 键盘每个键的顶面：单键有自定义颜色时优先用它。
        // 两百多个按键材质逐个写一遍要花掉单帧近一半时间，而真实灯效的硬件下发
        // 本来就是 0.12s 一帧，这里同样按 0.12s 的节拍刷新，中间帧不动材质。
        let keyBucket = Int(time / 0.12)
        let keyStateChanged = keyStateSignature != currentKeyStateSignature(vm)
        if keyBucket != lastKeyBucket || keyStateChanged {
            lastKeyBucket = keyBucket
            keyStateSignature = currentKeyStateSignature(vm)
            let tKeys = PerfProbe.shared.mark()
            for entry in keyMaterials {
            let zone = entry.zone
            let color = vm.keyColors[entry.id]
                ?? vm.animatedColor(for: zone, at: time)
                ?? vm.zoneColors[zone]
                ?? Color(red: 0.9, green: 0.2, blue: 0.9)
            var comp = Self.sRGBComponents(color)
            var intensity: CGFloat = vm.isLightsOff ? 0 : 1.0
            switch vm.effect(for: zone) {
            case .spectrum, .wave, .scanner:
                break
            case .color:
                break
            case .pulse:
                intensity *= 0.6 + 0.4 * abs(CGFloat(sin(time * 2.4)))
            case .breathing:
                intensity *= 0.35 + 0.65 * ((CGFloat(sin(time * 0.9)) + 1) / 2)
            case .morph:
                let sec = Self.sRGBComponents(vm.secondaryColor)
                let t = CGFloat((sin(time * 0.55) + 1) / 2)
                comp.r += (sec.r - comp.r) * t
                comp.g += (sec.g - comp.g) * t
                comp.b += (sec.b - comp.b) * t
            }
            var boost: CGFloat = vm.selectedZones.contains(zone) ? 1.15 : 1
            if vm.selectedKeys.contains(entry.id) { boost *= 1.5 }
            if vm.hoveredKey == entry.id { boost *= 1.3 }
            // 颜色 / 强度 / 选中态 / 亮度都没变就跳过该键：避免 200+ 键每帧重复标脏材质
            let matKey = ZoneMaterialKey(
                r: Float(comp.r), g: Float(comp.g), b: Float(comp.b),
                intensity: Float(intensity), boost: Float(boost), brightness: Float(brightness))
            if keyMaterialKeys[entry.id] == matKey { continue }
            keyMaterialKeys[entry.id] = matKey
            let ns = NSColor(calibratedRed: comp.r, green: comp.g, blue: comp.b, alpha: 1)
            // 字标：贴图是透明底白字，用 multiply 把白字直接乘成当前主题色；
            // 自发光只留不到一半强度做余辉，否则白光会盖过主题色、字永远看着发灰白。
            if entry.material.name == "keyLegend" {
                entry.material.multiply.contents = ns
                entry.material.multiply.intensity = 0.9 * brightness
                entry.material.emission.contents = ns
                entry.material.emission.intensity = intensity * 0.42 * brightness * boost
            } else {
                entry.material.emission.contents = ns
                entry.material.emission.intensity = intensity * 1.15 * brightness * boost
                entry.material.diffuse.contents = NSColor(calibratedRed: comp.r * 0.72, green: comp.g * 0.72, blue: comp.b * 0.72, alpha: 1)
            }
            }
            PerfProbe.shared.since(tKeys, "keys")
            touchedMaterial = true
        }

        let tPad = PerfProbe.shared.mark()
        // 触摸板：整面背光与边光各自跟随「触摸板细调」
        let touchpadEffect = vm.effect(for: .touchpad)
        var touchpadEnvelope: CGFloat = 1
        switch touchpadEffect {
        case .color, .morph, .spectrum, .wave, .scanner:
            touchpadEnvelope = 1
        case .pulse:
            touchpadEnvelope = 0.55 + 0.45 * abs(CGFloat(sin(time * 2.4)))
        case .breathing:
            touchpadEnvelope = 0.3 + 0.7 * ((CGFloat(sin(time * 0.9)) + 1) / 2)
        }
        let touchpadBoost: CGFloat = vm.selectedZones.contains(.touchpad)
            ? 1.15
            : (vm.hoveredZone == .touchpad ? 1.25 : 1)
        let touchpadOn = !vm.isLightsOff

        func morphIfNeeded(_ base: NSColor) -> NSColor {
            guard case .morph = touchpadEffect else { return base }
            let secondary = NSColor(vm.secondaryColor).usingColorSpace(.sRGB) ?? .black
            let t = CGFloat((sin(time * 0.55) + 1) / 2)
            return NSColor(red: base.redComponent + (secondary.redComponent - base.redComponent) * t,
                           green: base.greenComponent + (secondary.greenComponent - base.greenComponent) * t,
                           blue: base.blueComponent + (secondary.blueComponent - base.blueComponent) * t,
                           alpha: 1)
        }

        if let padMaterial = touchpadPadMaterial {
            let base = NSColor(vm.animatedColor(for: .touchpad, at: time) ?? vm.touchpadPadDisplayColor())
                .usingColorSpace(.sRGB) ?? .cyan
            let color = morphIfNeeded(base)
            padMaterial.emission.contents = color
            let padIntensity: CGFloat = touchpadOn
                ? touchpadEnvelope * brightness * CGFloat(vm.touchpad.padBrightness / 100) * touchpadBoost
                : 0
            padMaterial.emission.intensity = padIntensity * 0.22
            padMaterial.diffuse.contents = padIntensity < 0.05
                ? NSColor(calibratedWhite: 0.05, alpha: 1)
                : (color.blended(withFraction: 0.82, of: .black) ?? color)
        }

        if !touchpadEdgeMaterials.isEmpty {
            let base = NSColor(vm.animatedColor(for: .touchpad, at: time) ?? vm.touchpadEdgeDisplayColor())
                .usingColorSpace(.sRGB) ?? .cyan
            let color = morphIfNeeded(base)
            let intensity: CGFloat = (touchpadOn && vm.touchpad.edgeEnabled)
                ? touchpadEnvelope * brightness * CGFloat(vm.touchpad.edgeBrightness / 100) * touchpadBoost * 1.25
                : 0
            for material in touchpadEdgeMaterials {
                material.emission.contents = color
                material.emission.intensity = intensity
                material.diffuse.contents = intensity < 0.05
                    ? NSColor(calibratedWhite: 0.05, alpha: 1)
                    : (color.blended(withFraction: 0.6, of: .black) ?? color)
            }
        }
        PerfProbe.shared.since(tPad, "touchpad")
        let tPower = PerfProbe.shared.mark()

        // 电源键：跟随灯区色或使用独立颜色 / 亮度
        if !powerButtonMaterials.isEmpty {
            let powerEffect = vm.effect(for: .powerButton)
            var powerEnvelope: CGFloat = 1
            switch powerEffect {
            case .color, .morph, .spectrum, .wave, .scanner:
                powerEnvelope = 1
            case .pulse:
                powerEnvelope = 0.55 + 0.45 * abs(CGFloat(sin(time * 2.4)))
            case .breathing:
                powerEnvelope = 0.3 + 0.7 * ((CGFloat(sin(time * 0.9)) + 1) / 2)
            }
            let boost: CGFloat = vm.selectedZones.contains(.powerButton)
                ? 1.15
                : (vm.hoveredZone == .powerButton ? 1.25 : 1)
            var base = NSColor(vm.animatedColor(for: .powerButton, at: time) ?? vm.powerButtonDisplayColor())
                .usingColorSpace(.sRGB) ?? .cyan
            if case .morph = powerEffect {
                let secondary = NSColor(vm.secondaryColor).usingColorSpace(.sRGB) ?? .black
                let t = CGFloat((sin(time * 0.55) + 1) / 2)
                base = NSColor(red: base.redComponent + (secondary.redComponent - base.redComponent) * t,
                               green: base.greenComponent + (secondary.greenComponent - base.greenComponent) * t,
                               blue: base.blueComponent + (secondary.blueComponent - base.blueComponent) * t,
                               alpha: 1)
            }
            let intensity: CGFloat = vm.isLightsOff
                ? 0
                : powerEnvelope * brightness * CGFloat(vm.powerButton.lightBrightness / 100) * boost
            for material in powerButtonMaterials {
                if material.name == "powerLogo" {
                    // 贴图版头标：和 A 面同一张图自发光，看上去就是同一块霓虹头标
                    material.multiply.contents = NSColor(calibratedWhite: 1, alpha: 1)
                    material.emission.contents = material.diffuse.contents
                    material.emission.intensity = 0.85 * intensity
                    continue
                }
                material.emission.contents = base
                material.emission.intensity = intensity
                material.diffuse.contents = intensity < 0.05
                    ? NSColor(calibratedWhite: 0.05, alpha: 1)
                    : (base.blended(withFraction: 0.78, of: .black) ?? base)
            }
        }
        PerfProbe.shared.since(tPower, "power")
    }

    // MARK: 交互

    /// 从节点名解析灯区：形如 zone-<raw>#key-<id>
    private func zone(fromName name: String) -> LightZone? {
        guard name.hasPrefix("zone-") else { return nil }
        let body = name.dropFirst("zone-".count)
        let digits = body.split(separator: "#", maxSplits: 1).first.map(String.init) ?? ""
        guard let raw = UInt32(digits), raw != 0 else { return nil }
        return LightZone(rawValue: raw)
    }

    /// 从节点名解析按键 id：形如 zone-<raw>#key-<id>
    private func keyID(fromName name: String) -> String? {
        guard let range = name.range(of: "#key-") else { return nil }
        return String(name[range.upperBound...])
    }

    /// C 面上灯区占位矩形（world XZ 平面 + 高度）
    private struct DeckZoneRect { var rect: CGRect; var y: CGFloat }
    private var deckZoneRects: [LightZone: DeckZoneRect] = [:]

    /// 射线落空时的兜底：把灯区矩形四个角投影到视口，做四边形点包含判定。
    /// 这样指在键缝、描边缝里也能落到该灯区，而不是判成空白。
    private func zoneByDeckRects(_ point: NSPoint) -> LightZone? {
        // 用各灯区「选择框」当前的世界位置做兜底命中，而不是建场景时固定在 C 面的旧矩形：
        // 拆解视图里键盘整层上浮，旧矩形留在原地，浮动键块就点不中了。
        guard let root = scene?.rootNode else { return nil }
        var best: (zone: LightZone, distance: CGFloat)?
        for (zone, _) in zoneEntries {
            guard let outline = root.childNode(withName: "outline-\(zone.rawValue)", recursively: true) else { continue }
            // SCNNode.boundingBox 只看自身几何，分组节点恒为零，这里逐个描边条取包围盒
            guard !outline.childNodes.isEmpty else { continue }
            var xs: [CGFloat] = []
            var ys: [CGFloat] = []
            for bar in outline.childNodes {
                let (minB, maxB) = bar.boundingBox
                guard maxB.x > minB.x || maxB.y > minB.y else { continue }
                for x in [minB.x, maxB.x] {
                    for y in [minB.y, maxB.y] {
                        for z in [minB.z, maxB.z] {
                            let world = bar.convertPosition(SCNVector3(x, y, z), to: nil)
                            let projected = projectPoint(world)
                            guard projected.x.isFinite, projected.y.isFinite else { continue }
                            xs.append(CGFloat(projected.x)); ys.append(CGFloat(projected.y))
                        }
                    }
                }
            }
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max(),
                  x1 - x0 > 3, y1 - y0 > 3 else { continue }
            let rect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).insetBy(dx: -4, dy: -4)
            guard rect.contains(CGPoint(x: point.x, y: point.y)) else { continue }
            let d = hypot(rect.midX - point.x, rect.midY - point.y)
            if best == nil || d < best!.distance { best = (zone, d) }
        }
        return best?.zone
    }

    private static func pointInQuad(_ p: NSPoint, _ quad: [CGPoint]) -> Bool {
        guard quad.count == 4 else { return false }
        var inside = false
        var j = 3
        for i in 0..<4 {
            let a = quad[i], b = quad[j]
            if (a.y > p.y) != (b.y > p.y) {
                let x = a.x + (p.y - a.y) / (b.y - a.y) * (b.x - a.x)
                if p.x < x { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    private func zone(at point: NSPoint) -> LightZone? {
        let hits = hitTest(point, options: [
            .searchMode: SCNHitTestSearchMode.all.rawValue,
            .categoryBitMask: 1,
            .ignoreHiddenNodes: true
        ])
        for hit in hits {
            var node: SCNNode? = hit.node
            while let current = node {
                if let name = current.name, let zone = zone(fromName: name) { return zone }
                node = current.parent
            }
        }
        // 从后视/合盖看过去时，灯区矩形会投影到顶盖上，不能穿透选灯
        let nearest = hitTest(point, options: [.ignoreHiddenNodes: true]).first?.node
        if isLidNode(nearest) || isScreenHit(nearest) { return nil }
        return zoneByDeckRects(point)
    }

    private func isLidNode(_ node: SCNNode?) -> Bool {
        var current: SCNNode? = node
        while let n = current {
            if n.name == "lid" { return true }
            current = n.parent
        }
        return false
    }

    /// 是否命中「屏幕 Logo」灯区：屏幕平面会挡住它，必须把所有命中都翻一遍
    private func isScreenLogoPick(at point: NSPoint) -> Bool {
        let hits = hitTest(point, options: [
            .searchMode: SCNHitTestSearchMode.all.rawValue,
            .ignoreHiddenNodes: true
        ])
        let target = "zone-\(LightZone.screenLogo.rawValue)"
        for h in hits {
            var node: SCNNode? = h.node
            while let n = node {
                if let name = n.name, name == target { return true }
                node = n.parent
            }
        }
        // 兜底：屏幕玻璃平面常把字标挡住，按字标自身的投影矩形判一次（放宽 8pt）
        if let logo = scene?.rootNode.childNode(withName: target, recursively: true) {
            let (minB, maxB) = logo.boundingBox
            var xs: [CGFloat] = []
            var ys: [CGFloat] = []
            for x in [minB.x, maxB.x] {
                for y in [minB.y, maxB.y] {
                    let world = logo.convertPosition(SCNVector3(x, y, 0), to: nil)
                    let p = projectPoint(world)
                    xs.append(CGFloat(p.x)); ys.append(CGFloat(p.y))
                }
            }
            if let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() {
                // 屏幕上那张壁纸本身也印着大号 ALIENWARE，用户点的往往是它；
                // 命中框往上放宽到下沿字标一带，保证「点屏幕上的 Logo」能落到这个灯区
                let rect = CGRect(x: x0 - 8, y: y0 - 8, width: (x1 - x0) + 16, height: (y1 - y0) + 36)
                if rect.contains(CGPoint(x: point.x, y: point.y)) { return true }
            }
        }
        return false
    }

    /// 命中节点是否属于鼠标模型（含灯条 / 按键等子树）
    private func isMouseHit(_ node: SCNNode?) -> Bool {
        guard let mouse = mouseNode, let node = node else { return false }
        var current: SCNNode? = node
        while let n = current {
            if n === mouse { return true }
            current = n.parent
        }
        return false
    }

    private func keyID(at point: NSPoint) -> String? {
        let hits = hitTest(point, options: [
            .searchMode: SCNHitTestSearchMode.all.rawValue,
            .categoryBitMask: 1,
            .ignoreHiddenNodes: true
        ])
        for hit in hits {
            var node: SCNNode? = hit.node
            while let current = node {
                if let name = current.name, let id = keyID(fromName: name) { return id }
                node = current.parent
            }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        powerPressStartedAt = Date()
        dragOrigin = convert(event.locationInWindow, from: nil)
        lastDrag = dragOrigin
        didDrag = false
        noteInteraction()
        NSCursor.closedHand.set()
        window?.makeFirstResponder(self)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 旋转过程中收起屏幕悬停提示
        if hoveringScreen {
            hoveringScreen = false
            onScreenHover?(nil)
        }
        let dx = point.x - lastDrag.x
        let dy = point.y - lastDrag.y
        if abs(point.x - dragOrigin.x) > 2 || abs(point.y - dragOrigin.y) > 2 { didDrag = true }
        theta -= dx * 0.0075 * orbitInvertSign
        phi = min(1.35, max(-0.10, phi - dy * 0.0055 * orbitInvertSign))
        lastDrag = point
        noteInteraction()
        updateCamera()
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.arrow.set()
        let point = convert(event.locationInWindow, from: nil)
        let hit = hitTest(point, options: [.ignoreHiddenNodes: true]).first
        // 松开鼠标后立刻重算屏幕悬停，避免停在屏幕上却不弹提示
        let overScreen = isScreenHit(hit?.node)
        hoveringScreen = overScreen
        onScreenHover?(overScreen ? point : nil)
        guard !didDrag else { return }

        // 点到 AW558 鼠标模型：直接跳「外设」一级页面
        if isMouseHit(hit?.node) {
            onMouseTap?()
            return
        }

        // 盖合状态下点顶盖 logo：选中「顶盖头像」灯区，绝不能触发开合盖
        if !lidIsOpen, isLogoPick(point) {
            onZoneTap?(.alienHead)
            return
        }

        // 屏幕 Logo（ALIENWARE 字标）在屏幕下缘，命中的常常是屏幕平面，先把它挑出来
        if isScreenLogoPick(at: point) {
            onZoneTap?(.screenLogo)
            return
        }

        // 屏幕壁纸区域：交给系统默认浏览器打开官网
        if isScreenHit(hit?.node) {
            NSWorkspace.shared.open(Self.screenLink)
            return
        }

        // 键盘上的单个按键：仅「按键」面板打开时走单键映射，否则交给下面的灯区选择
        if keyPickEnabled, let key = keyID(at: point) {
            onKeyTap?(key)
            return
        }
        if hit == nil || zone(at: point) == nil {
            if hit?.node.name == "lid" || hit?.node.parent?.name == "lid" {
                setLid(open: !lidIsOpen, animated: true)
                return
            }
        }
        let tapped = zone(at: point)
        // 电源键功能：双击 / 长按优先，其次单击动作；都未配置时保持原来的「选灯区上色」
        if tapped == .powerButton, let vm = viewModel {
            let config = vm.powerButton
            let held = Date().timeIntervalSince(powerPressStartedAt)
            if event.clickCount >= 2, config.doubleClickAction != .none {
                vm.runPowerAction(config.doubleClickAction)
                return
            }
            if held >= 1.2, config.holdAction != .none {
                vm.runPowerAction(config.holdAction)
                return
            }
            if config.clickAction != .none {
                vm.runPowerAction(config.clickAction)
                return
            }
        }
        onZoneTap?(tapped)
    }

    /// logo 是否被点到：投影顶盖头标包围盒到视口坐标判断，避免被盖板遮挡时误判成开合盖
    private func isLogoPick(_ point: NSPoint) -> Bool {
        guard let logo = lidLogoNode else { return false }
        let (minB, maxB) = logo.boundingBox
        var xs: [CGFloat] = []
        var ys: [CGFloat] = []
        for x in [minB.x, maxB.x] {
            for y in [minB.y, maxB.y] {
                for z in [minB.z, maxB.z] {
                    let p = logo.convertPosition(SCNVector3(x, y, z), to: nil)
                    let projected = projectPoint(p)
                    guard projected.x.isFinite, projected.y.isFinite else { return false }
                    xs.append(CGFloat(projected.x))
                    ys.append(CGFloat(projected.y))
                }
            }
        }
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max(),
              maxX - minX > 4, maxY - minY > 4 else { return false }
        let rect = NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).insetBy(dx: -4, dy: -4)
        return rect.contains(point)
    }

    /// 判断命中的节点是否属于屏幕面
    private func isScreenHit(_ node: SCNNode?) -> Bool {
        var current: SCNNode? = node
        while let n = current {
            if n.name == "screen-link" { return true }
            current = n.parent
        }
        return false
    }

    override func scrollWheel(with event: NSEvent) {
        noteInteraction()
        // 触控板双指滑动 = 转视角（横向绕 Y 轴、纵向俯仰），和鼠标拖动共用同一套 theta/phi；
        // 方向跟着手指走：向右扫机身跟着向右转，向上扫视角抬起来。
        // 缩放留给捏合（magnify）和鼠标滚轮，按住 ⌥ 时双指滑动仍旧缩放，给习惯老操作的留个口子。
        let precise = event.hasPreciseScrollingDeltas
        let wantsZoom = !precise || event.modifierFlags.contains(.option)
        // 惯性阶段：手指已经离开触控板，系统还在续发一串越来越小的滚动量。
        // 不折算的话一甩就直接转到头，得再手动往回拖，所以惯性只留一半。
        let isMomentum = !event.momentumPhase.isEmpty
        if wantsZoom {
            zoomScale = min(2.5, max(0.55, zoomScale + event.scrollingDeltaY * 0.012 * (isMomentum ? 0.5 : 1)))
        } else {
            // 把滚动的像素增量还原成「手指位移」：自然滚动时 scrollingDelta 与手指方向相反，
            // 按系统设置取反后，手感和鼠标拖动完全一致（向右扫=机身向右转，向上扫=视角抬高）。
            // 设置页开了「反向旋转」就再翻一次号。
            let dir: CGFloat = (event.isDirectionInvertedFromDevice ? -1 : 1) * orbitInvertSign
            var fdx = event.scrollingDeltaX * dir
            var fdy = event.scrollingDeltaY * dir
            if isMomentum {
                fdx *= 0.5
                fdy *= 0.5
                // 尾巴已经小到肉眼看不出位移，直接丢掉，视角停在用户想停的地方
                if abs(fdx) < 0.35 && abs(fdy) < 0.35 { return }
            }
            applyGestureOrbit(dTheta: fdx * 0.0075, dPhi: -fdy * 0.0055)
        }
        updateCamera()
    }

    override func magnify(with event: NSEvent) {
        noteInteraction()
        zoomScale = min(2.5, max(0.55, zoomScale - event.magnification * 0.8))
        updateCamera()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        resumeVideoIfFrozen()
        scheduleVideoIdleFreeze()
        if !needsFastTick { tick() }
        let point = convert(event.locationInWindow, from: nil)
        let zone = zone(at: point)
        if zone != hovered {
            hovered = zone
            onZoneHover?(zone)
        }
        // 单键悬停高亮（同样只在按键模式下生效）
        let key = keyPickEnabled ? keyID(at: point) : nil
        if key != hoveredKey {
            hoveredKey = key
            onKeyHover?(key)
        }
        // 屏幕（壁纸）区域悬停：弹出跳转博客的胶囊提示
        let overScreen = isScreenHit(hitTest(point, options: [.ignoreHiddenNodes: true]).first?.node)
        if overScreen {
            onScreenHover?(point)
        } else if hoveringScreen {
            onScreenHover?(nil)
        }
        hoveringScreen = overScreen

        if overScreen || zone != nil || key != nil { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
    }

    override func mouseExited(with event: NSEvent) {
        if hovered != nil {
            hovered = nil
            onZoneHover?(nil)
        }
        if hoveringScreen {
            hoveringScreen = false
            onScreenHover?(nil)
        }
        if hoveredKey != nil {
            hoveredKey = nil
            onKeyHover?(nil)
        }
        NSCursor.arrow.set()
    }

    // MARK: 贴图

    private static func backgroundImage(size: NSSize) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()

        NSColor(calibratedRed: 0.012, green: 0.014, blue: 0.022, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()

        let center = NSPoint(x: size.width * 0.5, y: size.height * 0.5)
        let glow = NSGradient(colorsAndLocations:
            (NSColor(calibratedRed: 0.05, green: 0.11, blue: 0.19, alpha: 1), 0.0),
            (NSColor(calibratedRed: 0.025, green: 0.04, blue: 0.075, alpha: 1), 0.45),
            (NSColor(calibratedRed: 0.008, green: 0.011, blue: 0.018, alpha: 1), 1.0)
        )
        glow?.draw(fromCenter: center, radius: 0,
                   toCenter: center, radius: size.width * 0.66, options: [])

        // 顶部与底部渐隐，避免出现硬边
        let vignette = NSGradient(colorsAndLocations:
            (NSColor.black.withAlphaComponent(0.85), 0.0),
            (NSColor.black.withAlphaComponent(0.0), 0.22),
            (NSColor.black.withAlphaComponent(0.0), 0.78),
            (NSColor.black.withAlphaComponent(0.9), 1.0)
        )
        vignette?.draw(in: NSRect(origin: .zero, size: size), angle: -90)

        image.unlockFocus()
        return image
    }

    private static func environmentImage() -> NSImage {
        let size = NSSize(width: 800, height: 400)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(calibratedWhite: 0.02, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()

        let top = NSGradient(colorsAndLocations:
            (NSColor(calibratedWhite: 0.55, alpha: 0.9), 0.0),
            (NSColor(calibratedWhite: 0.1, alpha: 0.0), 1.0)
        )
        top?.draw(in: NSRect(x: 40, y: 210, width: 720, height: 130), angle: -90)

        NSColor(calibratedRed: 0.1, green: 0.4, blue: 0.6, alpha: 0.4).setFill()
        NSRect(x: 0, y: 0, width: 220, height: 400).fill()
        NSColor(calibratedRed: 0.3, green: 0.1, blue: 0.5, alpha: 0.35).setFill()
        NSRect(x: 560, y: 0, width: 240, height: 400).fill()

        image.unlockFocus()
        return image
    }

    /// 屏幕壁纸（随包资源），缺失时回退到内置生成的渐变图
    static func screenWallpaper() -> NSImage {
        if let url = Bundle.main.url(forResource: "screen_wallpaper", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return screenImage()
    }

    /// 点击屏幕打开的项目主页
    static let screenLink = URL(string: "https://rockjesus.cn")!

    /// 官方 Alienware 头标（白线 + 两道斜眼缝，透明底），用于电源键贴图
    static func powerHeadLogoImage(fill: NSColor = NSColor(calibratedWhite: 1, alpha: 1)) -> NSImage? {
        let canvas = NSSize(width: 300, height: 420)
        let image = NSImage(size: canvas)
        image.lockFocus()
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: canvas).fill()

        let cx: CGFloat = 150
        let cy: CGFloat = 210
        let scale: CGFloat = 36.0

        // 官方 Alienware 外星人头：实心剪影 + 镂空两道斜眼
        func hp(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: cx + x * scale, y: cy + y * scale) }
        let head = NSBezierPath()
        head.move(to: hp(0, 5.30))
        head.curve(to: hp(2.15, 4.55), controlPoint1: hp(1.00, 5.35), controlPoint2: hp(1.75, 5.05))
        head.curve(to: hp(3.55, 1.55), controlPoint1: hp(2.90, 3.70), controlPoint2: hp(3.55, 2.70))
        head.curve(to: hp(3.72, -0.90), controlPoint1: hp(3.90, 0.60), controlPoint2: hp(3.92, -0.20))
        head.curve(to: hp(2.20, -3.60), controlPoint1: hp(3.50, -1.80), controlPoint2: hp(3.00, -2.90))
        head.curve(to: hp(0, -5.30), controlPoint1: hp(1.30, -4.35), controlPoint2: hp(0.50, -5.00))
        head.curve(to: hp(-2.20, -3.60), controlPoint1: hp(-1.30, -4.35), controlPoint2: hp(-0.50, -5.00))
        head.curve(to: hp(-3.72, -0.90), controlPoint1: hp(-3.00, -2.90), controlPoint2: hp(-3.50, -1.80))
        head.curve(to: hp(-3.55, 1.55), controlPoint1: hp(-3.92, -0.20), controlPoint2: hp(-3.90, 0.60))
        head.curve(to: hp(-2.15, 4.55), controlPoint1: hp(-3.55, 2.70), controlPoint2: hp(-2.90, 3.70))
        head.curve(to: hp(0, 5.30), controlPoint1: hp(-1.75, 5.05), controlPoint2: hp(-1.00, 5.35))
        fill.setFill()
        head.fill()

        NSGraphicsContext.current?.compositingOperation = .clear
        for side in [CGFloat(-1), 1] {
            let eye = NSBezierPath()
            eye.lineWidth = 34
            eye.lineCapStyle = .round
            eye.move(to: NSPoint(x: cx + side * 92, y: cy + 34))
            eye.line(to: NSPoint(x: cx + side * 30, y: cy - 6))
            NSColor(calibratedWhite: 1, alpha: 1).setStroke()
            eye.stroke()
        }
        NSGraphicsContext.current?.compositingOperation = .sourceOver

        image.unlockFocus()
        return image
    }

    /// 外星人头轮廓（用于电源键等小标志），scale = 1 时半宽 3.85
    static func alienHeadPath(scale: CGFloat) -> NSBezierPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * scale, y: y * scale) }
        let path = NSBezierPath()
        path.move(to: p(0, 5.30))
        path.curve(to: p(2.15, 4.55), controlPoint1: p(1.00, 5.35), controlPoint2: p(1.75, 5.05))
        path.curve(to: p(3.55, 1.55), controlPoint1: p(2.90, 3.70), controlPoint2: p(3.55, 2.70))
        path.curve(to: p(3.72, -0.90), controlPoint1: p(3.90, 0.60), controlPoint2: p(3.92, -0.20))
        path.curve(to: p(2.20, -3.60), controlPoint1: p(3.50, -1.80), controlPoint2: p(3.00, -2.90))
        path.curve(to: p(0, -5.30), controlPoint1: p(1.30, -4.35), controlPoint2: p(0.50, -5.00))
        path.curve(to: p(-2.20, -3.60), controlPoint1: p(-1.30, -4.35), controlPoint2: p(-0.50, -5.00))
        path.curve(to: p(-3.72, -0.90), controlPoint1: p(-3.00, -2.90), controlPoint2: p(-3.50, -1.80))
        path.curve(to: p(-3.55, 1.55), controlPoint1: p(-3.92, -0.20), controlPoint2: p(-3.90, 0.60))
        path.curve(to: p(-2.15, 4.55), controlPoint1: p(-3.55, 2.70), controlPoint2: p(-2.90, 3.70))
        path.curve(to: p(0, 5.30), controlPoint1: p(-1.75, 5.05), controlPoint2: p(-1.00, 5.35))
        return path
    }

    /// A 面 Alienware 头标贴图
    static func lidLogo() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "lid_logo", withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        return image
    }

    private static func screenImage() -> NSImage {
        let size = NSSize(width: 1200, height: 675)
        let image = NSImage(size: size)
        image.lockFocus()

        let gradient = NSGradient(colorsAndLocations:
            (NSColor(calibratedRed: 0.02, green: 0.05, blue: 0.12, alpha: 1), 0.0),
            (NSColor(calibratedRed: 0.04, green: 0.18, blue: 0.32, alpha: 1), 0.45),
            (NSColor(calibratedRed: 0.16, green: 0.05, blue: 0.3, alpha: 1), 1.0)
        )
        gradient?.draw(in: NSRect(origin: .zero, size: size), angle: -40)

        // 高光斜带
        NSColor.white.withAlphaComponent(0.05).setFill()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 0, y: 0))
        path.line(to: NSPoint(x: size.width * 0.55, y: 0))
        path.line(to: NSPoint(x: 0, y: size.height * 0.75))
        path.close()
        path.fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 34, weight: .regular),
            .foregroundColor: NSColor(calibratedWhite: 0.78, alpha: 0.55),
            .kern: 8
        ]
        let text = "ALIENWARE" as NSString
        let textSize = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: (size.width - textSize.width) / 2, y: size.height / 2 - 22),
                  withAttributes: attrs)

        image.unlockFocus()
        return image
    }
}


// MARK: - 出帧计数（诊断用）

extension LaptopSceneNSView: SCNSceneRendererDelegate {
    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        PerfProbe.shared.hit("render")
        frameMark = PerfProbe.shared.mark()
    }

    func renderer(_ renderer: SCNSceneRenderer, didRenderScene scene: SCNScene, atTime time: TimeInterval) {
        guard frameMark != 0 else { return }
        PerfProbe.shared.since(frameMark, "frameTotal")
        frameMark = 0
    }
}
