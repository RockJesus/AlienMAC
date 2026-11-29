import SwiftUI

struct ThermalPanel: View {
    static let tempRange: ClosedRange<Double> = 30...100
    @State private var snap = SMCReader.Snapshot()
    @State private var lastUpdated = Date()
    @State private var timer: Timer?
    @State private var cpuSeries: [Double] = []
    @State private var gpuSeries: [Double] = []
    @State private var fanSeries: [Double] = []
    private let historyLimit = 60

    private var hasAnyReading: Bool {
        snap.cpuTemp != nil || snap.gpuTemp != nil || snap.enclosureTemp != nil
            || snap.fanLeftRPM != nil || snap.fanRightRPM != nil
    }

    private var fanPercent: Double {
        guard let rpm = snap.fanLeftRPM, let maxRPM = snap.fanLeftMax, maxRPM > 0 else { return 0 }
        return min(1, Double(rpm) / Double(maxRPM))
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("散热与传感器")
                        .font(.system(size: 15.5 * AppTheme.fontScale, weight: .semibold))
                    Spacer()
                    Text(lastUpdated.formatted(date: .omitted, time: .standard))
                        .font(.system(size: 11 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                if !hasAnyReading {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("这台机器没读到 SMC 温度/风扇键")
                            .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                            .foregroundColor(.orange)
                        Text("已尝试 TC0P/TC0D/TC0C/TC1P、TG0P/TG0D/TG1P、TB0T/Ts0P/TA0P 与 F0Ac/F1Ac/F0Mx/F1Mx。非 Apple 硬件或键名不同的机型会全部读空，面板不会编造数值。")
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.10)))
                }

                HStack(spacing: 10) {
                    gauge(title: "CPU", value: snap.cpuTemp, tint: .cyan)
                    gauge(title: "GPU", value: snap.gpuTemp, tint: .purple)
                    gauge(title: "机身", value: snap.enclosureTemp, tint: .orange)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("风扇")
                            .font(.system(size: 13.5 * AppTheme.fontScale, weight: .semibold))
                        Spacer()
                        Text("\(Int(fanPercent * 100))%")
                            .font(.system(size: 13 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.cyan)
                    }
                    HStack(spacing: 18) {
                        fanRow("左风扇", rpm: snap.fanLeftRPM, maxRPM: snap.fanLeftMax)
                        fanRow("右风扇", rpm: snap.fanRightRPM, maxRPM: snap.fanRightMax)
                    }
                    ProgressView(value: fanPercent).tint(.cyan)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("最近 2 分钟")
                            .font(.system(size: 13.5 * AppTheme.fontScale, weight: .semibold))
                        Spacer()
                        Text("CPU 青 · GPU 紫 · 风扇 绿")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                    }
                    if cpuSeries.count < 2 {
                        Text("采样中，2 秒一个点…")
                            .font(.system(size: 11.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: 90)
                    } else {
                        SparkChart(cpu: cpuSeries, gpu: gpuSeries, fan: fanSeries)
                            .frame(height: 96)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))

                VStack(alignment: .leading, spacing: 6) {
                    Text("AWCC 三段曲线口径")
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                    Text("初始温度→初始转速、中段温度→中段转速、终止温度→终止转速，另可固定 RPM。AlienMAC 只读取并展示，不写 EC——写风扇会与 SMC/固件抢同一路通道。")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.045)))

                readReport
            }
            .padding(18)
        }
        .onAppear {
            refresh()
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in refresh() }
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
    }

    private func gauge(title: String, value: Double?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Text(value.map { String(format: "%.1f°C", $0) } ?? "--")
                .font(.system(size: 20 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                .foregroundColor(tint)
            if let value {
                ProgressView(value: min(1, max(0, value / 100))).tint(tint)
            } else {
                Text("本机未暴露该键")
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func fanRow(_ title: String, rpm: Int?, maxRPM: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11.5 * AppTheme.fontScale)).foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(rpm.map(String.init) ?? "--")
                    .font(.system(size: 18 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                Text(maxRPM.map { "/ \($0) RPM" } ?? "RPM")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }
        }
    }

    /// 读取明细：这台机器上哪些 SMC 键真的存在，避免「空读」被误当成 0
    private var readReport: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("SMC 读取明细")
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Text(snap.hits.isEmpty ? "0 个键命中" : "\(snap.hits.count) 个键命中")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(snap.hits.isEmpty ? .orange : .secondary)
            }
            if snap.hits.isEmpty {
                Text("尝试过 TC0P / TC0D / TC0C / TG0P / TB0T / F0Ac / F1Ac 等键，全部无返回：这台机器的 SMC 不向用户态暴露这些传感器，面板不会补 0。")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 4) {
                    ForEach(snap.hits, id: \.key) { hit in
                        HStack(spacing: 5) {
                            Text(hit.key)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundColor(.cyan.opacity(0.85))
                            Text(hit.value)
                                .font(.system(size: 10.5 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.045)))
    }

    private func refresh() {
        snap = SMCReader.shared.snapshot()
        lastUpdated = Date()
        if let v = snap.cpuTemp { cpuSeries.append(v); if cpuSeries.count > historyLimit { cpuSeries.removeFirst() } }
        if let v = snap.gpuTemp { gpuSeries.append(v); if gpuSeries.count > historyLimit { gpuSeries.removeFirst() } }
        let pct = fanPercent * 100
        if snap.fanLeftRPM != nil { fanSeries.append(pct); if fanSeries.count > historyLimit { fanSeries.removeFirst() } }
    }
}

/// 三路折线：温度用左轴（30–100℃），风扇百分比按 0–100% 直接映射到同一高度
private struct SparkChart: View {
    let cpu: [Double]
    let gpu: [Double]
    let fan: [Double]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack(alignment: .leading) {
                ForEach(0..<4) { i in
                    Path { p in
                        let y = h * CGFloat(i) / 3
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: w, y: y))
                    }
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
                }
                line(cpu, max: 100, in: geo.size).stroke(Color.cyan.opacity(0.9), lineWidth: 1.6)
                line(gpu, max: 100, in: geo.size).stroke(Color.purple.opacity(0.9), lineWidth: 1.6)
                line(fan, max: 100, in: geo.size).stroke(Color.green.opacity(0.75), lineWidth: 1.1)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.black.opacity(0.25))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.white.opacity(0.06), lineWidth: 1)))
    }

    private func line(_ values: [Double], max maxValue: Double, in size: CGSize) -> Path {
        var path = Path()
        guard values.count > 1 else { return path }
        let stepX = size.width / CGFloat(values.count - 1)
        for (i, v) in values.enumerated() {
            let x = CGFloat(i) * stepX
            let y = size.height * (1 - CGFloat(min(max(v, 0), maxValue) / maxValue))
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        return path
    }
}
