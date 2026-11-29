import SwiftUI

struct ThermalPanel: View {
    @State private var snap = SMCReader.Snapshot()
    @State private var lastUpdated = Date()
    @State private var timer: Timer?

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
            ProgressView(value: min(1, max(0, (value ?? 0) / 100))).tint(tint)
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

    private func refresh() {
        snap = SMCReader.shared.snapshot()
        lastUpdated = Date()
    }
}
