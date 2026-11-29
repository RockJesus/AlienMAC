import SwiftUI
import AVFoundation
import AppKit

struct VisionPanel: View {
    @ObservedObject private var camera = CameraService.shared
    @State private var selectedID: String?

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("视觉与在场")
                        .font(.system(size: 15.5 * AppTheme.fontScale, weight: .semibold))
                    Spacer()
                    HStack(spacing: 12) {
                        Button {
                            camera.refreshDevices()
                        } label: {
                            Label("刷新设备", systemImage: "arrow.clockwise")
                                .font(.system(size: 11.5 * AppTheme.fontScale))
                        }
                        .buttonStyle(.plain)
                        Button {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(camera.diagnosticText(), forType: .string)
                        } label: {
                            Label("复制诊断", systemImage: "doc.on.doc")
                                .font(.system(size: 11.5 * AppTheme.fontScale))
                        }
                        .buttonStyle(.plain)
                    }
                }

                deviceList

                if camera.isRunning { previewCard }

                presenceCard

                Text("说明：AW17R4 的摄像头是 Realtek 0BDA:58C2 单接口 UVC，IR 是否作为独立视频流暴露由模组固件决定；若这里只列出 1 路彩色设备，IR 帧在 macOS 上拿不到，本页就只做 RGB 在场检测。")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
        }
        .onAppear {
            camera.refreshDevices()
            if selectedID == nil { selectedID = camera.devices.first?.id }
        }
    }

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("摄像头").font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
            if camera.devices.isEmpty {
                Text("未发现摄像头（首次使用需要在系统里允许 AlienMAC 访问相机）")
                    .font(.system(size: 12 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }
            ForEach(camera.devices) { device in
                Button {
                    selectedID = device.id
                    camera.start(deviceID: device.id)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: device.isIR ? "viewfinder.circle.fill" : "camera.fill")
                            .foregroundColor(device.isIR ? .green : .cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                                .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                            Text(device.formats.prefix(3).joined(separator: " · "))
                                .font(.system(size: 10.5 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if device.isIR {
                            Text("IR")
                                .font(.system(size: 10 * AppTheme.fontScale, weight: .bold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.18)))
                                .foregroundColor(.green)
                        }
                        if selectedID == device.id && camera.isRunning {
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundColor(.cyan)
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(selectedID == device.id ? Color.white.opacity(0.10) : Color.white.opacity(0.045)))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            CameraPreview(session: camera.previewSession)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 1))
            HStack {
                Text(camera.facePresent ? "有人在场" : "当前无人")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(camera.facePresent ? .green : .secondary)
                Spacer()
                Button("停止预览") { camera.stop() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
            }
        }
    }

    private var presenceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { camera.autoSleepOnAway }, set: { camera.autoSleepOnAway = $0 })) {
                Text("离开 8 秒后熄屏")
                    .font(.system(size: 12.5 * AppTheme.fontScale))
            }
            .toggleStyle(.switch)
            Text(camera.lastFaceAt.map { "最近一次检测到人脸：\($0.formatted(date: .omitted, time: .standard))" } ?? "还没有检测到人脸")
                .font(.system(size: 11 * AppTheme.fontScale))
                .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.045)))
    }
}

private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = CALayer()
        guard let session else { return view }
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(layer)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let preview = nsView.layer?.sublayers?.first(where: { $0 is AVCaptureVideoPreviewLayer }) as? AVCaptureVideoPreviewLayer,
           preview.session !== session {
            preview.session = session
        }
    }
}
