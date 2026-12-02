import Foundation
import AVFoundation
import Vision

struct CameraDescriptor: Identifiable, Equatable {
    let id: String
    let name: String
    let modelID: String
    let isIR: Bool
    let formats: [String]
    static func == (lhs: CameraDescriptor, rhs: CameraDescriptor) -> Bool { lhs.id == rhs.id }
}

final class CameraService: NSObject, ObservableObject {
    static let shared = CameraService()

    @Published private(set) var devices: [CameraDescriptor] = []
    @Published private(set) var isRunning = false
    @Published private(set) var facePresent = false
    @Published private(set) var lastFaceAt: Date?
    @Published private(set) var framesPerSecond: Double = 0
    @Published var autoSleepOnAway = false

    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var currentDeviceID: String?
    private let queue = DispatchQueue(label: "alienmac.camera.frames")
    private var lastDetectAt = Date.distantPast
    private var lastFrameAt = Date.distantPast
    private var frameCount = 0
    private var awayTimer: Timer?

    var previewSession: AVCaptureSession? { session }

    func refreshDevices() {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .externalUnknown]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        devices = discovery.devices.map { device in
            let formats = device.formats.map { format -> String in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let sub = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                let fourCC = String(format: "%c%c%c%c",
                                    (sub >> 24) & 0xFF, (sub >> 16) & 0xFF, (sub >> 8) & 0xFF, sub & 0xFF)
                return "\(dims.width)×\(dims.height) \(fourCC)"
            }
            // IR 流几乎都是单通道灰度格式（L008/Y800）；RGB 摄像头即使用 420v 也是彩色，
            // 不能只按分辨率判，否则 FaceTime 摄像头会被误标成红外。
            let irKeywords = ["IR", "Infrared", "红外"]
            let named = irKeywords.contains { device.localizedName.localizedCaseInsensitiveContains($0) }
            let mono = device.formats.contains { format in
                let sub = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                return sub == kCVPixelFormatType_OneComponent8 || sub == 0x4C303038
            }
            let ir = named || mono
            return CameraDescriptor(id: device.uniqueID, name: device.localizedName,
                                    modelID: device.modelID, isIR: ir, formats: formats)
        }
    }

    func start(deviceID: String) {
        stop()
        guard let device = AVCaptureDevice.devices().first(where: { $0.uniqueID == deviceID }) else { return }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let session = AVCaptureSession()
            session.sessionPreset = .vga640x480
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            output.setSampleBufferDelegate(self, queue: queue)
            session.addOutput(output)
            session.startRunning()
            self.session = session
            self.output = output
            self.currentDeviceID = deviceID
            DispatchQueue.main.async {
                self.isRunning = true
                self.facePresent = false
            }
            startAwayTimer()
        } catch {
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    /// 供面板一键复制的诊断文本：只列设备与格式，不含用户名、序列号等隐私
    func diagnosticText() -> String {
        var lines = ["AlienMAC 摄像头诊断", "生成时间：\(ISO8601DateFormatter().string(from: Date()))"]
        if devices.isEmpty { lines.append("视频设备：0 个（未授权或被占用）") }
        for (i, d) in devices.enumerated() {
            lines.append("[\(i + 1)] \(d.name)  模型 \(d.modelID)  \(d.isIR ? "判定为红外(IR)" : "判定为彩色(RGB)")")
            for f in d.formats.prefix(6) { lines.append("    · \(f)") }
        }
        lines.append("当前预览：\(isRunning ? "运行中" : "未开启")  \(framesPerSecond > 0 ? String(format: "%.1f fps", framesPerSecond) : "")")
        lines.append("在场判定：\(facePresent ? "有人" : "无人")")
        return lines.joined(separator: "\n")
    }

    func stop() {
        awayTimer?.invalidate()
        awayTimer = nil
        session?.stopRunning()
        session = nil
        output = nil
        currentDeviceID = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.facePresent = false
        }
    }

    private func startAwayTimer() {
        awayTimer?.invalidate()
        awayTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            PerfProbe.shared.hit("camera.1s")
            guard let self else { return }
            if self.facePresent, let last = self.lastFaceAt, Date().timeIntervalSince(last) > 8 {
                DispatchQueue.main.async { self.facePresent = false }
                if self.autoSleepOnAway { self.sleepDisplay() }
            }
        }
    }

    private func sleepDisplay() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        try? process.run()
    }
}

extension CameraService: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = Date()
        if lastFrameAt != .distantPast {
            frameCount += 1
            if frameCount % 10 == 0 {
                let fps = 1.0 / now.timeIntervalSince(lastFrameAt)
                DispatchQueue.main.async { self.framesPerSecond = fps }
            }
        }
        lastFrameAt = now
        guard now.timeIntervalSince(lastDetectAt) > 0.33 else { return }
        lastDetectAt = now
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:]).perform([request])
        let hasFace = !(request.results ?? []).isEmpty
        DispatchQueue.main.async {
            if hasFace {
                self.lastFaceAt = now
                if !self.facePresent { self.facePresent = true }
            }
        }
    }
}
