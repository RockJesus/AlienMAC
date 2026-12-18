//
//  DeviceReportPanel.swift
//  AlienMAC
//
//  右下角「提交设备」浮层。用户点一下 → 一次采集本机全部可接入设备（机身 + 外设 + 显示器 + USB/蓝牙设备树）
//  → 分类清单预览 → 三种出口：复制 / 存桌面 / 直接打开预填好的 GitHub issue。
//  不弹独立窗口，全部内嵌在当前界面右下角。
//

import SwiftUI
import AppKit

struct DeviceReportPanel: View {
    @Binding var isOpen: Bool

    @State private var payload: DeviceReportPayload?
    @State private var preview = ""
    @State private var flash = ""
    @State private var submissions = 0
    /// false = 看分类清单（人读）；true = 看完整 JSON（复制/核对用）
    @State private var showJSON = false
    /// 系统内部件默认收起，点标题才展开明细
    @State private var internalExpanded = false
    /// 蓝牙授权还是「未决定」时，2.5 秒后自动重采一次（用户点了允许就能读到已配对）
    @State private var bluetoothRescanScheduled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("提交本机设备")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Button {
                    isOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .padding(5)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }

            Text("点一次就采全：机身与所有可接入的 Alienware 设备（键盘、鼠标、耳机、显示器等）。发给我就能把它们并进 App。只含设备识别字段，不含序列号、UUID、用户名与按键内容。")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            identity

            if let payload {
                Text(DeviceReportService.categoryLine(payload))
                    .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                    .foregroundStyle(Color(red: 0.36, green: 0.95, blue: 0.58).opacity(0.95))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                modePill("设备清单", active: !showJSON) { showJSON = false }
                modePill("完整 JSON", active: showJSON) { showJSON = true }
                Spacer()
                if let ms = payload?.captureMS {
                    Text("采集 \(ms) ms")
                        .font(.system(size: 9 * AppTheme.fontScale))
                        .foregroundStyle(.tertiary)
                }
            }

            ScrollView {
                if showJSON {
                    Text(preview)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(deviceRows, id: \.self) { row in
                            rowView(row)
                        }
                        if !internalRows.isEmpty {
                            Button {
                                internalExpanded.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Text("系统内部件 · \(internalRows.count) 台")
                                        .font(.system(size: 10 * AppTheme.fontScale, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Image(systemName: internalExpanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.tertiary)
                                    Spacer(minLength: 0)
                                }
                            }
                            .buttonStyle(.plain)
                            if internalExpanded {
                                ForEach(internalRows, id: \.self) { row in
                                    rowView(row, indented: true)
                                }
                            }
                        }
                        if deviceRows.isEmpty && internalRows.isEmpty {
                            Text("没扫到任何 HID 设备：多半是没给这个 App「输入监控」权限")
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .foregroundStyle(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(height: 158)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.35)))

            HStack(spacing: 8) {
                PanelPillButton(title: "发到 GitHub", icon: "paperplane.fill", kind: .primary) { submit() }
                PanelPillButton(title: "复制 JSON", icon: "doc.on.doc") { copy() }
                PanelPillButton(title: "存到桌面", icon: "arrow.down.circle") { save() }
                Spacer()
            }

            HStack(spacing: 6) {
                if !flash.isEmpty {
                    Text(flash)
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundStyle(.green)
                        .lineLimit(2)
                }
                Spacer()
                if submissions > 0 {
                    Text("已收录 \(submissions) 份他人提交")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 400)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.1)))
        )
        .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        .onAppear {
            collect()
            submissions = DeviceReportService.loadSubmissions().count
        }
    }

    // MARK: - 子视图

    /// 机型没对上时给一句人话，而不是「未识别 / ---- / —」
    private var hostLine: String {
        var extras: [String] = []
        if let model = payload?.system["hostModel"], !model.isEmpty { extras.append(model) }
        if let box = payload?.system["chassisType"], !box.isEmpty { extras.append(box) }
        let head = "未识别 Alienware 机身"
        return extras.isEmpty ? head : "\(head)（\(extras.joined(separator: " · "))）"
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let name = payload?.modelMatch["name"], !name.isEmpty {
                row("机型", name)
                row("VID:PID", "\(payload?.chassis["vid"] ?? "----"):\(payload?.chassis["pid"] ?? "----")")
                row("协议族", payload?.chassis["proto"] ?? "—")
                row("灯区", payload?.modelMatch["zones"] ?? "—")
                if let confidence = payload?.modelMatch["confidence"], !confidence.isEmpty {
                    // 判定有多硬直接写出来：产品名对上、还是只有 PID 拓扑推断
                    row("判定", confidence)
                }
                if let board = payload?.chassis["boardModel"], !board.isEmpty {
                    row("板载型号", board)
                }
                if let machine = payload?.system["chassisType"], !machine.isEmpty {
                    row("机箱", machine)
                }
            } else {
                // 非 Alienware 机身：不再堆四行“未识别 / ---- / —”，换成一句说清本机是什么
                row("机身", hostLine)
                row("提交内容", "仅外设清单，机身灯控不适用")
            }
            if let auth = payload?.system["bluetoothAuth"], auth != "已授权" {
                HStack(spacing: 6) {
                    Text(auth == "未决定" ? "蓝牙授权：\(auth)（已弹窗，允许后自动重采）" : "蓝牙授权：\(auth)")
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundStyle(.orange)
                    Button {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text("去打开")
                            .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
            }
            if let candidates = payload?.modelMatch["candidates"], !candidates.isEmpty {
                // 同一个 PID 对上多款机器时把候选亮出来，别让人以为已经认准了
                row("候选机型", candidates)
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(spacing: 8) {
            Text(k)
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            Text(v)
                .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func modePill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                .padding(.horizontal, 7)
                .frame(height: 19)
                .background(Capsule().fill(Color.white.opacity(active ? 0.18 : 0.06)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(active ? 0.35 : 0.08)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 分类清单

    /// 清单一行：标题 + 次要说明，长文本从中间截断
    private func rowView(_ row: DeviceRow, indented: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(row.title)
                .font(.system(size: 10 * AppTheme.fontScale, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if let detail = row.detail {
                Text(detail)
                    .font(.system(size: 9 * AppTheme.fontScale))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.leading, indented ? 10 : 0)
    }

    private struct DeviceRow: Hashable {
        var title: String
        var detail: String?
    }

    /// 清单顺序：机身 → 键盘 → 鼠标 → 耳机 → 显示器 → 其它，和分类顺序一致
    /// 存储 / 网络 / 蓝牙适配器这类系统内部件不算“可接入设备”，收成一行，别把清单刷满
    private static let internalKinds: Set<String> = ["存储", "网络", "蓝牙适配器", "集线器", "其它 USB", "其它 HID"]

    private var deviceRows: [DeviceRow] {
        guard let payload else { return [] }
        var rows: [DeviceRow] = []
        let devices = payload.devices ?? []
        for kind in DeviceInventory.kindOrder where !Self.internalKinds.contains(kind) {
            for device in devices where device.kind == kind {
                var detail = "\(device.vid):\(device.pid) · \(device.interfaces.count) 接口 · \(device.transport)"
                if let lamp = device.lampArray { detail += " · \(lamp)" }
                if device.catalog != "未收录" { detail += " · 库命中" }
                rows.append(DeviceRow(title: "\(kind) · \(device.product)", detail: detail))
            }
            for display in (payload.displays ?? []) where display.kind == kind {
                let size = "\(display.widthPixels)×\(display.heightPixels)"
                let where_ = display.isBuiltIn ? "内建" : (display.isMain ? "主屏" : "外接")
                let model = display.model == "0xFFFF"
                    ? (display.modelFallback.map { "0xFFFF（按名称 \($0) 识别）" } ?? "EDID 未写型号")
                    : display.model
                rows.append(DeviceRow(title: "\(kind) · \(display.name)",
                                      detail: "\(display.vendor):\(model) · \(size) · \(where_)"))
            }
            for usb in (payload.usb ?? []) where usb.kind == kind && !usb.inHID {
                rows.append(DeviceRow(title: "\(kind) · \(usb.product)",
                                      detail: "\(usb.vid):\(usb.pid) · USB \(usb.speed) · 第 \(usb.depth) 级"))
            }
            for bt in (payload.bluetooth ?? []) where bt.kind == kind {
                var detail = "蓝牙 · \(bt.classOfDevice)"
                if bt.connected { detail += " · 已连接" }
                rows.append(DeviceRow(title: "\(kind) · \(bt.name)", detail: detail))
            }
        }

        return rows
    }

    /// 系统内部件明细（默认收起，点标题展开）：存储 / 网络 / 蓝牙适配器 / 集线器
    private var internalRows: [DeviceRow] {
        guard let payload else { return [] }
        var rows: [DeviceRow] = []
        for usb in payload.usb ?? [] where Self.internalKinds.contains(usb.kind) {
            rows.append(DeviceRow(title: "\(usb.kind) · \(usb.product)",
                                  detail: "\(usb.vid):\(usb.pid) · USB \(usb.speed) · 第 \(usb.depth) 级"))
        }
        for bt in payload.bluetooth ?? [] where bt.kind == "蓝牙设备" {
            var detail = "蓝牙 · \(bt.classOfDevice)"
            if bt.connected { detail += " · 已连接" }
            rows.append(DeviceRow(title: "蓝牙 · \(bt.name)", detail: detail))
        }
        return rows
    }

    // MARK: - 动作

    private func collect() {
        let p = DeviceReportService.collect()
        payload = p
        preview = DeviceReportService.json(p)
        scheduleBluetoothRescan(p)
    }

    /// 采集时已经弹了系统蓝牙授权框；用户点「允许」需要点时间，
    /// 所以 2.5 秒后自动重采一次，别让人手动再点一次才看到已配对设备
    private func scheduleBluetoothRescan(_ p: DeviceReportPayload) {
        guard !bluetoothRescanScheduled, p.system["bluetoothAuth"] == "未决定" else { return }
        bluetoothRescanScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            bluetoothRescanScheduled = false
            collect()
        }
    }

    private func submit() {
        guard let payload else { return }
        // 先落两份：App 支持目录（作者批量导入）与桌面（用户拖进 issue 当附件）
        _ = DeviceReportService.storeSubmission(payload)
        submissions = DeviceReportService.loadSubmissions().count
        _ = DeviceReportService.writeToDesktop(payload)
        if let url = DeviceReportService.issueURL(payload) {
            NSWorkspace.shared.open(url)
            flash = "已打开提交页；桌面那份 JSON 拖进输入框即可（内容太长时 GitHub 需要附件）"
        } else {
            flash = "生成提交链接失败，用「复制 JSON」发给我也行"
        }
    }

    private func copy() {
        guard let payload else { return }
        DeviceReportService.copyToPasteboard(payload)
        flash = "JSON 已复制到剪贴板"
    }

    private func save() {
        guard let payload else { return }
        if let url = DeviceReportService.writeToDesktop(payload) {
            flash = "已存到 \(url.lastPathComponent)"
        } else {
            flash = "保存失败"
        }
    }
}

/// 底栏胶囊按钮：GitHub 之后、版本号之前，点开「提交本机设备信息」浮层
struct DeviceReportBadge: View {
    var action: () -> Void
    @State private var hover = false

    private let tint = Color(red: 0.36, green: 0.95, blue: 0.58)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "paperplane")
                    .font(.system(size: 11, weight: .semibold))
                Text("提交设备")
                    .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
            }
            .foregroundColor(tint.opacity(hover ? 1 : 0.95))
            .padding(.horizontal, 6)
            .frame(height: 24)
            .background(Capsule().fill(tint.opacity(hover ? 0.34 : 0.20)))
            .overlay(Capsule().strokeBorder(tint.opacity(hover ? 0.85 : 0.55), lineWidth: 1))
            .shadow(color: tint.opacity(hover ? 0.45 : 0.28), radius: hover ? 8 : 5)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("一次采集机身与全部可接入外设，打包提交给作者")
    }
}
