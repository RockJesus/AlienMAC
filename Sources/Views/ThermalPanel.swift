import SwiftUI
import AppKit

struct ThermalPanel: View {
    /// true = 内嵌到灯效页二级 tab（外层已有滚动区，自己不再套 ScrollView）
    var inline: Bool = false

    static let tempRange: ClosedRange<Double> = 30...100
    @State private var snap = SMCReader.Snapshot()
    @State private var lastUpdated = Date()
    @State private var timer: Timer?
    @State private var cpuSeries: [Double] = []
    @State private var gpuSeries: [Double] = []
    @State private var fanSeries: [Double] = []
    /// 每路风扇各自观测到的峰值：部分机型 SMC 不给 FxMx，用实测峰值当 100% 分母
    @State private var fanPeaks: [Int: Int] = [:]
    /// 113 路温度一次铺满会把整页拉长到要滚很久，默认只给最热的 12 路
    @State private var showAllTemps = false
    /// 「其它传感器」每类默认只铺前 6 项，这个开关决定是否把每一类摊全
    @State private var showAllOthers = false
    private let historyLimit = 60
    /// 前台 2 秒、后台 5 秒：面板看不见的时候没人看那点抖动，
    /// 但也不能彻底停 —— 回来时要能立刻看到趋势，不是重新攒一条空曲线。
    private let activeInterval: TimeInterval = 2.0
    private let idleInterval: TimeInterval = 5.0
    /// 当前实际采样间隔，页头按它写文案，免得界面写 2 秒、实际跑 5 秒
    @State private var sampleSeconds: Double = 2.0
    @State private var activityObservers: [NSObjectProtocol] = []
    /// CPU 占用 / 网速 / 进程 Top / 系统信息（SystemStatReader 两次采样差分）
    @State private var sys = SystemStat()
    /// 进程列表排序口径：CPU 占用 或 常驻内存
    @State private var procSort: ProcSort = .cpu

    // 17R4 功能：风扇受控 / GPU 模式标记 / Fn 键旁听（共享单例）
    @ObservedObject private var fan = FanController.shared
    @ObservedObject private var gpu = GpuModeController.shared
    @ObservedObject private var fnKeys = FnKeyMonitor.shared
    // 系统音量 / 内屏亮度（跟随系统当前默认输出，不锁定设备）
    @ObservedObject private var sysCtl = SystemControlController.shared

    private enum ProcSort { case cpu, memory }

    /// 按当前口径排序后取前 8；读取器已保留前 16 供内存口径挑选
    private var sortedProcesses: [ProcStat] {
        let rows = sys.topProcesses
        switch procSort {
        case .cpu:
            return Array(rows.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(8))
        case .memory:
            return Array(rows.sorted { $0.memoryMB > $1.memoryMB }.prefix(8))
        }
    }

    private var hasAnyReading: Bool {
        !snap.allTemps.isEmpty || !snap.powerRails.isEmpty || !snap.fans.isEmpty
    }

    private var runningFanRPM: Int {
        snap.fans.compactMap(\.rpm).reduce(0, +)
    }

    private func peak(for index: Int) -> Int? {
        let observed = fanPeaks[index] ?? 0
        return observed > 0 ? observed : nil
    }

    private var fanPercent: Double {
        guard let fan = snap.fans.first, let pct = fan.percent(peak: peak(for: fan.index)) else { return 0 }
        return pct
    }

    private var powerPeak: Double {
        max(snap.powerRails.map(\.value).max() ?? 1, 1)
    }

    var body: some View {
        Group {
            if inline {
                contentBody
                    .padding(.top, 4)
                    .padding(.bottom, PanelMetrics.bottomInset)
            } else {
                ScrollView(.vertical) {
                    contentBody
                        .padding(PanelMetrics.pagePadding)
                        .panelScrollGutter()
                }
            }
        }
        .onAppear {
            // 截图 / 自检用的直达开关：两个折叠区一次性展开，省得手点
            if ProcessInfo.processInfo.environment["ALIENMAC_THERMAL_EXPAND"] == "1" {
                showAllTemps = true
                showAllOthers = true
            }
            refresh()
            // 只为把 SMART 读进 DiskTempReader 的缓存，「其它传感器 · 存储」类从缓存取值
            DiskTempReader.shared.current { _ in }
            startTimer()
            // 切到别的 App 就把采样降频，切回来立刻恢复 2 秒
            let center = NotificationCenter.default
            activityObservers = [
                center.addObserver(forName: NSApplication.didResignActiveNotification,
                                   object: nil, queue: .main) { _ in restartTimer() },
                center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                   object: nil, queue: .main) { _ in restartTimer() }
            ]
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
            activityObservers.forEach { NotificationCenter.default.removeObserver($0) }
            activityObservers.removeAll()
        }
    }

    /// 面板正文：独立页时自己套 ScrollView，内嵌到灯效页时由外层滚动区承载
    private var contentBody: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
            PanelPageHeader(title: "散热与传感器",
                            subtitle: "\(snap.machineClass) · SMC 全键扫描 \(snap.scannedKeys) 键 · \(Int(sampleSeconds)) 秒采样") {
                Text(lastUpdated.formatted(date: .omitted, time: .standard))
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            if !hasAnyReading {
                VStack(alignment: .leading, spacing: 5) {
                    Text("这台机器没读到 SMC 温度/风扇键")
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                        .foregroundColor(.orange)
                    Text("已按 #KEY 逐索引枚举全表，对温度、转速、功耗、电压逐键解码，电池与适配器另走 IOKit 的电池节点；全部读空说明这台机器确实没有对外暴露这些传感器，面板不会编造数值。")
                        .font(.system(size: 11 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.10)))
            }

            temperatureOverview

            cpuUsageSection

            networkSection

            processSection

            systemInfoSection

            if !snap.allTemps.isEmpty {
                allTempsSection
            }

            if !snap.cpuCores.isEmpty {
                section(title: "CPU 核心", trailing: "\(snap.cpuCores.count) 路") {
                    HStack(spacing: 8) {
                        ForEach(snap.cpuCores) { core in
                            coreCell(core)
                        }
                    }
                }
            }

            // 有风扇时它已经在「其它传感器 · 风扇」类里；没风扇的机型才单独给说明卡
            if snap.fans.isEmpty, snap.fanKeysPresent == false, snap.scannedKeys > 30 {
                // 键表里连 F0Ac 都没有：这是无风扇机型（MacBook Air 全系、部分 M 系无风扇
                // 设计），不是读取失败。照实说明，别让用户以为传感器坏了。
                fanlessCard
            }

            if !otherGroups.isEmpty {
                otherSensorsSection
            }

            chartSection

            systemControlSection

            fanControlSection

            gpuModeSection

            fnKeySection

            VStack(alignment: .leading, spacing: 6) {
                Text("AWCC 三段曲线口径")
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                Text("初始温度→初始转速、中段温度→中段转速、终止温度→终止转速，另可固定 RPM。默认情况下 AlienMAC 只读取并展示；主动接管风扇需在上方「风扇受控」区块手动选档，受 20 秒间隔与回读校验门控，异常即停写。")
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelCard()

            readReport
        }
    }

    // MARK: - 温度总览

    private var temperatureOverview: some View {
        HStack(spacing: 10) {
            // 每格都带上「读的是哪个键 / 为什么没有」：以前四格缺失时一律写
            // 「本机未暴露该键」，看不出是机型就没这键，还是这一路读失败了。
            gauge(title: "CPU", value: snap.cpuTemp, tint: .cyan,
                  source: snap.cpuTempKey,
                  missing: "SMC 无 CPU 温度键")
            gauge(title: "GPU", value: snap.gpuTemp, tint: .purple,
                  source: snap.gpuTempKey,
                  missing: "SMC 无 TG* 键，IOAccelerator 也没暴露")
            gauge(title: "内存邻近", value: snap.memoryTemp, tint: .orange,
                  source: nil,
                  missing: "SMC 未暴露内存温度键")
            gauge(title: "最高温", value: snap.hotTemp, tint: hotTint,
                  source: nil,
                  missing: "未读到任何温度键")
        }
    }

    private var hotTint: Color {
        guard let v = snap.hotTemp else { return .gray }
        return tint(for: v)
    }

    private func gauge(title: String, value: Double?, tint: Color,
                       source: String?, missing: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Text(value.map { String(format: "%.1f°C", $0) } ?? "--")
                .font(.system(size: 19 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                .foregroundColor(tint)
            if let value {
                ProgressView(value: min(1, max(0, value / 100))).tint(tint)
            } else {
                Text(missing)
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
        .help(value == nil ? missing : (source.map { "来源：\($0)" } ?? ""))
    }

    // MARK: - CPU / 网络 / 进程 / 系统信息

    private var cpuUsageSection: some View {
        section(title: "CPU 占用", trailing: "\(sys.perCore.count) 核") {
            HStack(spacing: 10) {
                miniGauge(title: "用户态", value: sys.cpuUser, tint: .cyan)
                miniGauge(title: "内核态", value: sys.cpuSys, tint: .orange)
                miniGauge(title: "空闲", value: sys.cpuIdle, tint: .green)
            }
            if !sys.perCore.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 6)],
                          alignment: .leading, spacing: 7) {
                    ForEach(Array(sys.perCore.enumerated()), id: \.offset) { index, load in
                        perCoreCell(index: index, load: load)
                    }
                }
            }
        }
    }

    private var networkSection: some View {
        section(title: "网络", trailing: "实时速率") {
            VStack(spacing: 8) {
                netRow(direction: "下载", symbol: "arrow.down.circle", bytes: sys.netDown, tint: .cyan)
                netRow(direction: "上传", symbol: "arrow.up.circle", bytes: sys.netUp, tint: .purple)
            }
        }
    }

    private var processSection: some View {
        section(title: "进程占用", trailing: "Top \(sortedProcesses.count)") {
            VStack(spacing: 7) {
                HStack(spacing: 6) {
                    Spacer()
                    sortToggle("CPU", .cpu)
                    sortToggle("内存", .memory)
                }
                HStack(spacing: 8) {
                    Text("进程").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                    Spacer()
                    Text("CPU").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                        .frame(width: 52, alignment: .trailing)
                    Text("内存").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                        .frame(width: 64, alignment: .trailing)
                }
                ForEach(sortedProcesses) { proc in
                    procRow(proc)
                }
            }
        }
    }

    private func sortToggle(_ label: String, _ mode: ProcSort) -> some View {
        Button { procSort = mode } label: {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(procSort == mode ? Color.cyan : .secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule(style: .continuous)
                    .fill(procSort == mode ? Color.cyan.opacity(0.14) : Color.secondary.opacity(0.08)))
                .overlay(Capsule(style: .continuous)
                    .stroke(procSort == mode ? Color.cyan.opacity(0.3) : Color.clear, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var systemInfoSection: some View {
        section(title: "本机信息") {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                      alignment: .leading, spacing: 6) {
                infoRow(label: "运行时间", value: sys.uptimeText)
                infoRow(label: "机型", value: sys.model)
                infoRow(label: "系统", value: sys.macosVersion)
            }
        }
    }

    private func miniGauge(title: String, value: Double?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Text(value.map { String(format: "%.0f%%", $0) } ?? "--")
                .font(.system(size: 17 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                .foregroundColor(tint)
            if let value {
                ProgressView(value: min(1, max(0, value / 100))).tint(tint)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func perCoreCell(index: Int, load: Double) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text("核 \(index + 1)")
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                Spacer()
                Text(String(format: "%.0f%%", load))
                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(tint(for: load))
            }
            ProgressView(value: min(1, max(0, load / 100))).tint(tint(for: load))
        }
    }

    private func netRow(direction: String, symbol: String, bytes: Double, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundColor(tint)
            Text(direction)
                .font(.system(size: 11.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Spacer()
            Text(SystemStatReader.formatRate(bytes))
                .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }

    private func procRow(_ proc: ProcStat) -> some View {
        HStack(spacing: 8) {
            Text(proc.name)
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(.secondary.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Text(String(format: "%.1f%%", proc.cpuPercent))
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.cyan)
                .frame(width: 52, alignment: .trailing)
            Text(String(format: "%.0f MB", proc.memoryMB))
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 64, alignment: .trailing)
        }
    }

    private func infoRow(label: String, value: String?) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(.secondary.opacity(0.85))
            Spacer(minLength: 0)
            Text(value ?? "--")
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }

    // MARK: - 全部温度

    /// 温度按子系统分簇：中文名第一个词就是家族（CPU / 供电 / 硬盘 / 外壳…），
    /// 113 路平铺成一片时没法扫，分簇之后「供电整体 50℃、CPU 单核 71℃」一眼能分开看。
    /// 簇内仍按温度降序，簇间按各自最高温降序。
    private var tempFamilies: [(name: String, sensors: [SMCReader.Sensor])] {
        var buckets: [String: [SMCReader.Sensor]] = [:]
        for sensor in snap.allTemps {
            let family = sensor.label.split(separator: " ").first.map(String.init) ?? "温度"
            buckets[family, default: []].append(sensor)
        }
        return buckets
            .map { (name: $0.key, sensors: $0.value.sorted { $0.value > $1.value }) }
            .sorted { ($0.sensors.first?.value ?? 0) > ($1.sensors.first?.value ?? 0) }
    }

    private var allTempsSection: some View {
        let families = tempFamilies
        // 默认只铺最热的 4 类、每类最热 6 路：Air 上 113 路能拆出 13 类，
        // 供电一族自己就 35 路，全摊开一页要滚好几屏，先给「哪类最烫 + 各类头名」就够判断了
        let shown = showAllTemps ? families : Array(families.prefix(4))
        let hiddenFamilies = max(0, families.count - 4)
        let hiddenRoutes = families.dropFirst(4).map(\.sensors.count).reduce(0, +)
        return section(title: "全部温度传感器",
                       trailing: "\(snap.allTemps.count) 路 · \(families.count) 类 · 按温度排序") {
            VStack(alignment: .leading, spacing: 11) {
                ForEach(shown, id: \.name) { family in
                    let chips = showAllTemps ? family.sensors : Array(family.sensors.prefix(6))
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(family.name)
                                .font(.system(size: 10.5 * AppTheme.fontScale, weight: .semibold))
                                .foregroundColor(.cyan.opacity(0.9))
                            Text("\(family.sensors.count) 路")
                                .font(.system(size: 9 * AppTheme.fontScale))
                                .foregroundColor(.secondary.opacity(0.7))
                            Spacer(minLength: 0)
                            if let top = family.sensors.first {
                                Text(String(format: "最高 %.1f", top.value))
                                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                                    .foregroundColor(.secondary.opacity(0.75))
                            }
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 8)],
                                  alignment: .leading, spacing: 8) {
                            ForEach(chips) { sensor in
                                tempChip(sensor)
                            }
                        }
                        if chips.count < family.sensors.count {
                            Text("另有 \(family.sensors.count - chips.count) 路较凉，展开后可见")
                                .font(.system(size: 9 * AppTheme.fontScale))
                                .foregroundColor(.secondary.opacity(0.55))
                        }
                    }
                }

                if families.count > 4 || !showAllTemps {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { showAllTemps.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(showAllTemps
                                 ? "收起，只看最热 4 类各 6 路"
                                 : (hiddenFamilies > 0
                                    ? "展开全部 \(snap.allTemps.count) 路（另 \(hiddenFamilies) 类 \(hiddenRoutes) 路）"
                                    : "展开全部 \(snap.allTemps.count) 路"))
                            Image(systemName: showAllTemps ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(Color(red: 0.35, green: 0.9, blue: 1.0))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4.5)
                        .background(Capsule(style: .continuous).fill(Color.cyan.opacity(0.12)))
                        .overlay(Capsule(style: .continuous).stroke(Color.cyan.opacity(0.28), lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// 温度小卡：中文名独占一行、数值落在右下。原始 SMC 键只留在悬停提示里，
    /// 界面上一串 mono 大写字母对普通用户没有信息量，还会把中文名挤成「CPU…」。
    private func tempChip(_ sensor: SMCReader.Sensor) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(sensor.label)
                .font(.system(size: 9.5 * AppTheme.fontScale, weight: .medium))
                .foregroundColor(.secondary.opacity(0.9))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Text(String(format: "%.1f", sensor.value))
                    .font(.system(size: 15 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                    .foregroundColor(tint(for: sensor.value))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.04)))
        .help("SMC 键 \(sensor.key)")
    }

    // MARK: - 分组卡片

    private func section<Content: View>(title: String, trailing: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(title)
                    .font(.system(size: 13.5 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelCard()
    }

    private func coreCell(_ core: SMCReader.Sensor) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(core.label)
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            Text(String(format: "%.0f", core.value))
                .font(.system(size: 17 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                .foregroundColor(tint(for: core.value))
            Text("°C")
                .font(.system(size: 9 * AppTheme.fontScale))
                .foregroundColor(.secondary)
            ProgressView(value: min(1, max(0, (core.value - 30) / 70)))
                .tint(tint(for: core.value))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    // MARK: - 风扇

    /// 无风扇机型专用说明卡：M 系 MacBook Air 这类被动散热机器整机没有风扇实体，
    /// SMC 键表里也不会出现 F0Ac，所以这里写「无风扇」而不是显示空的转速列表。
    private var fanlessCard: some View {
        section(title: "风扇", trailing: "无风扇机型") {
            VStack(alignment: .leading, spacing: 5) {
                Text("整机无风扇，靠机身被动散热")
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                Text("SMC 键表里没有 F0Ac/FNum 一类的转速键，说明这台机器本身不带风扇，散热表现由温度曲线体现即可。")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 系统音量 / 亮度（跟随系统默认输出）

    private var systemControlSection: some View {
        section(title: "系统音量 / 亮度",
                trailing: sysCtl.volumeDeviceName ?? (sysCtl.volumeSupported ? "当前输出" : "不支持软件音量")) {
            VStack(alignment: .leading, spacing: 10) {
                // 音量行：只读写系统当前默认输出的主音量，不切换、不锁定输出设备
                if sysCtl.volumeSupported {
                    HStack(spacing: 10) {
                        Button {
                            sysCtl.toggleMute()
                        } label: {
                            Image(systemName: sysCtl.muted ? "speaker.slash" : "speaker.wave.2")
                                .foregroundColor(sysCtl.muted ? .orange : .cyan)
                        }
                        .buttonStyle(.plain)
                        .help(sysCtl.muted ? "取消静音" : "静音")

                        Button { sysCtl.decreaseVolume() } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .disabled(sysCtl.muted)

                        Slider(value: Binding(get: { sysCtl.volume },
                                              set: { sysCtl.setVolume($0) }),
                               in: 0...1)
                        .tint(.cyan)

                        Text(String(format: "%.0f%%", sysCtl.volume * 100))
                            .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(width: 44, alignment: .trailing)

                        Button { sysCtl.increaseVolume() } label: {
                            Image(systemName: "plus.circle")
                        }
                        .buttonStyle(.plain)
                        .disabled(sysCtl.muted)
                    }
                } else {
                    Text("当前输出设备不暴露软件音量标量（数字光纤 / 纯数字输出常见），本机音量请在系统音量条或物理音量键调节。")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // 亮度行：内屏背光只读；用户态写通路在黑苹果上被拒，需提权后开放
                HStack(spacing: 10) {
                    Image(systemName: "sun.max")
                        .foregroundColor(.orange)
                    Text("内屏亮度")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    Spacer()
                    if sysCtl.brightnessSupported {
                        Text(String(format: "%.0f%%", sysCtl.brightness * 100))
                            .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                    } else {
                        Text("--")
                            .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
                Text("亮度写通路在普通用户态被系统拒绝，当前仅回读背光；受控调亮 / 调暗随提权通道一并开放。")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 风扇受控（17R4）

    private var fanCapabilityTitle: String {
        switch fan.capability {
        case .unknown:          return "探测中"
        case .unsupported:      return "只读"
        case .unverified:      return "待校验"
        case .available:        return "可写"
        }
    }

    private var fanStatusLine: String {
        switch fan.state {
        case .idle:     return "未接管，风扇由固件自动控制"
        case .cooling:  return "已下发，正在回读校验…"
        case .active:   return "已接管 · \(fan.tier?.title ?? "—")"
        case .degraded: return "通道异常，需人工复位"
        }
    }

    private var fanControlSection: some View {
        section(title: "风扇受控", trailing: fanCapabilityTitle) {
            VStack(alignment: .leading, spacing: 8) {
                if case .unsupported = fan.capability {
                    Text("本机未暴露可写风扇键，仅支持只读转速。")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(spacing: 8) {
                        ForEach(FanController.Tier.allCases.filter(\.writable)) { tier in
                            Button {
                                _ = fan.request(tier, currentTemp: snap.cpuTemp)
                            } label: {
                                Text(tier.title)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(Capsule()
                                        .fill(fan.tier == tier ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12)))
                                    .foregroundColor(fan.tier == tier ? .accentColor : .primary)
                            }
                            .buttonStyle(.plain)
                            .disabled(fan.state == .degraded || fan.state == .cooling)
                        }
                    }

                    if case .unverified = fan.capability {
                        Text("首次切档会申请管理员权限；写档后回读转速落档校验通过，才标记为可写。")
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text("本机风扇受 EC 最低转速保护，不提供停转档；GPU 风扇由 EC 自管，软件仅接管 CPU 风扇。")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(fanStatusLine)
                        .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(fan.state == .degraded ? .red : .primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let msg = fan.lastMessage {
                        Text(msg)
                            .font(.system(size: 10.5 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if fan.state == .degraded {
                        Button { fan.reset() } label: {
                            Label("复位软件侧状态", systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(AlienPillButtonStyle())
                    }

                    Text("三档离散：停 / 低 ~1700 / 高 ~4300 RPM；两次写档间隔 ≥20 秒，写后回读校验，异常不重试。交回 BIOS 自动在本机实测无效，唯一真正恢复自动是重启。")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 显卡模式（17R4 OC 配置切换）

    private func gpuModeShort(_ mode: GpuMode) -> String {
        switch mode {
        case .integrated: return "省电 · 核显"
        case .discrete:   return "性能 · 独显"
        }
    }

    /// OC 实测态：优先用配置文件回读，其次 NVRAM 标记。
    private var ocStateDescription: String {
        guard gpu.ocDetected else { return "未检测到 OpenCore（选档时申请权限挂载）" }
        if let shielded = gpu.ocShielded {
            return shielded ? "核显态（屏蔽独显）" : "独显未屏蔽"
        }
        return gpu.marked.map { gpuModeShort($0) } ?? "未设置"
    }

    private var gpuModeSection: some View {
        section(title: "显卡模式", trailing: ocStateDescription) {
            VStack(alignment: .leading, spacing: 8) {
                if let pending = gpu.pendingTarget {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("F7 已捕获：下次启动切换到 \(gpuModeShort(pending))")
                            .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                        HStack(spacing: 8) {
                            Button {
                                _ = gpu.confirmPendingToggle()
                            } label: {
                                Text("确认标记")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.25)))
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)
                            .disabled(gpu.applying)

                            Button {
                                gpu.dismissPendingToggle()
                            } label: {
                                Text("取消")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                    .foregroundColor(.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08)))
                }

                if let reboot = gpu.pendingReboot {
                    Text("配置已写入：\(gpuModeShort(reboot))，重启后由 OpenCore 加载")
                        .font(.system(size: 11 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(.accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    ForEach(GpuMode.allCases) { mode in
                        let active = gpu.ocShielded.map { (mode == .integrated) == $0 } ?? (gpu.marked == mode)
                        Button {
                            _ = gpu.persist(mode)
                        } label: {
                            Text(gpuModeShort(mode))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(Capsule()
                                    .fill(active ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12)))
                                .foregroundColor(active ? .accentColor : .primary)
                                .opacity(gpu.applying ? 0.5 : 1)
                        }
                        .buttonStyle(.plain)
                        .disabled(gpu.applying)
                    }
                }

                if let backup = gpu.ocHasBackup {
                    Text(backup ? "已留存基线备份，可一键恢复到改动前配置" : "尚无基线备份")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let msg = gpu.lastMessage {
                    Text(msg)
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(gpu.needsPrivilege ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // helper 自检：只读，不提权。写档 / 切换失败时先看这里，能分出是签名、权限还是设备通路。
                HStack(spacing: 8) {
                    PanelPillButton(title: gpu.helperChecking ? "自检中…" : "helper 自检",
                                    icon: "stethoscope") {
                        gpu.runHelperSelfCheck()
                    }
                    .disabled(gpu.helperChecking)
                    Spacer(minLength: 0)
                }
                if let lines = gpu.helperCheckLines {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10 * AppTheme.fontScale))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.05)))
                }

                Button { gpu.clear() } label: {
                    Label("恢复基线（回到改动前配置）", systemImage: "arrow.uturn.backward")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AlienPillButtonStyle())
                .disabled(gpu.applying)

                Text("运行中不能热切换内屏显卡：macOS 没有 mux 控制 API，本面板只改下次启动加载的 OpenCore 配置，重启后生效。本机 GTX1060 在 macOS 26 无可用驱动，独显直连在当前系统上点不亮；「性能 · 独显」方向仅为占位，不代表独显会被驱动。切到「省电 · 核显」会在 boot-args 追加 -wegnoegpu 屏蔽独显以省电降温。")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Fn 功能键监听（17R4）

    private var fnKeySection: some View {
        section(title: "功能键监听", trailing: fnKeys.isRunning ? "运行中" : "已停") {
            VStack(alignment: .leading, spacing: 8) {
                if let event = fnKeys.lastEvent {
                    HStack(spacing: 8) {
                        Text(event.action?.title ?? "未识别标识")
                            .font(.system(size: 12 * AppTheme.fontScale, weight: .medium))
                        Spacer()
                        Text(event.code)
                            .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text("依次按一下 Fn+F6、Fn+F7；未识别项会同时留下 HID 元素码或 raw 报文码，便于回填映射表。")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !fnKeys.recentUnknown.isEmpty {
                    Text("待登记标识（真机采集后回填映射）：")
                        .font(.system(size: 10.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(fnKeys.recentUnknown, id: \.self) { code in
                                Text(code)
                                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.orange.opacity(0.15)))
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                }

                Text("只监听、不吞键，不改动系统音量 / 亮度。")
                    .font(.system(size: 10.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - 其它传感器（按类别）

    /// 温度以外的读数按类别分开列：功耗 / 电压 / 电流 / 风扇 / 电池 / 电源适配器 / 内存 / 存储。
    /// 风扇以前单开一张卡，但它本质也是「一类非温度读数」，现在并进来统一列，
    /// 免得同一批数据分散在两个位置、类目条数也对不上。
    private var otherGroups: [(group: SMCReader.KeyHit.Group, rows: [SMCReader.KeyHit])] {
        SMCReader.KeyHit.Group.allCases.compactMap { group in
            if group == .fan {
                // 风扇直接取 FanState，行里要带转速条；没有风扇的机型（Air）整类不出现
                let rows = snap.fans.map { fan in
                    SMCReader.KeyHit(key: "F\(fan.index)Ac", label: fan.label,
                                     value: fan.rpm.map { "\($0) RPM" } ?? "--", group: .fan)
                }
                return rows.isEmpty ? nil : (group, rows)
            }
            let rows = snap.extraHits.filter { $0.group == group }
            return rows.isEmpty ? nil : (group, rows)
        }
    }

    /// 每类默认只铺 6 项：Air 上电池 8 项、存储一长串，全摊开会把这张卡拉成两屏
    private let categoryRowLimit = 6

    private var otherTotal: Int { otherGroups.map(\.rows.count).reduce(0, +) }

    private var otherHiddenCount: Int {
        otherGroups.map { max(0, $0.rows.count - categoryRowLimit) }.reduce(0, +)
    }

    private var otherSensorsSection: some View {
        section(title: "其它传感器", trailing: "\(otherTotal) 项 · \(otherGroups.count) 类") {
            VStack(alignment: .leading, spacing: 13) {
                ForEach(otherGroups, id: \.group) { entry in
                    categoryBlock(entry.group, rows: entry.rows)
                }
                if otherHiddenCount > 0 || showAllOthers {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { showAllOthers.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(showAllOthers
                                 ? "收起，每类只看前 \(categoryRowLimit) 项"
                                 : "展开全部 \(otherTotal) 项（另有 \(otherHiddenCount) 项折叠）")
                            Image(systemName: showAllOthers ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .font(.system(size: 10.5 * AppTheme.fontScale, weight: .medium))
                        .foregroundColor(Color(red: 0.35, green: 0.9, blue: 1.0))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.cyan.opacity(0.12)))
                        .overlay(Capsule().stroke(Color.cyan.opacity(0.28), lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("每类超过 \(categoryRowLimit) 项时折叠，点开看全部")
                }
            }
        }
    }

    /// 一类传感器：小标题（类别名 + 来源 + 条数）再加下面的行。
    /// 功耗与风扇沿用带比例条的行，其余用紧凑的两列键值行 —— 画法一多反而更难扫。
    private func categoryBlock(_ group: SMCReader.KeyHit.Group, rows: [SMCReader.KeyHit]) -> some View {
        let shown = showAllOthers ? rows : Array(rows.prefix(categoryRowLimit))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(group.rawValue)
                    .font(.system(size: 11 * AppTheme.fontScale, weight: .semibold))
                    .foregroundColor(.cyan.opacity(0.9))
                Text(group.source)
                    .font(.system(size: 9 * AppTheme.fontScale))
                    .foregroundColor(.secondary.opacity(0.7))
                Spacer(minLength: 0)
                Text("\(rows.count)")
                    .font(.system(size: 9.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
            }
            if group == .power {
                VStack(spacing: 7) {
                    ForEach(shown) { hit in
                        if let rail = snap.powerRails.first(where: { $0.key == hit.key }) {
                            railRow(rail)
                        } else {
                            hitRow(hit)
                        }
                    }
                }
            } else if group == .fan {
                VStack(spacing: 8) {
                    ForEach(shown) { hit in
                        fanCategoryRow(hit)
                    }
                    HStack {
                        Text("合计")
                            .font(.system(size: 11 * AppTheme.fontScale))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(runningFanRPM) RPM")
                            .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                            .foregroundColor(.cyan)
                    }
                }
            } else {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                          alignment: .leading, spacing: 5) {
                    ForEach(shown) { hit in
                        if hit.label == "内存压力" {
                            memoryPressureRow(hit)
                        } else {
                            hitRow(hit)
                        }
                    }
                }
            }
            if shown.count < rows.count {
                Text("另有 \(rows.count - shown.count) 项折叠，展开后可见")
                    .font(.system(size: 9 * AppTheme.fontScale))
                    .foregroundColor(.secondary.opacity(0.55))
            }
        }
    }

    /// 风扇行：转速 + 上限/峰值 + 百分比条，和原来独立卡片里的画法一致，只是挪进了分类
    private func fanCategoryRow(_ hit: SMCReader.KeyHit) -> some View {
        let index = Int(hit.label.split(separator: " ").last.map(String.init) ?? "") ?? 0
        let fan = snap.fans.first { $0.index == index }
        let pct = fan?.percent(peak: peak(for: index))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(hit.label)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .frame(width: 52, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(hit.value)
                        .font(.system(size: 16 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                    Text(fan?.maxRPM.map { "/ \($0) RPM" } ?? (peak(for: index).map { "/ 峰值 \($0) RPM" } ?? "RPM"))
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let pct {
                    Text("\(Int(pct * 100))%")
                        .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.cyan)
                }
            }
            if let pct {
                ProgressView(value: pct).tint(.cyan)
            }
        }
    }

    private func railRow(_ rail: SMCReader.Sensor) -> some View {
        HStack(spacing: 10) {
            Text(rail.label)
                .font(.system(size: 11.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .frame(width: 104, alignment: .leading)
                .lineLimit(1)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.06))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(LinearGradient(colors: [.green.opacity(0.8), .orange.opacity(0.9)],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * CGFloat(min(1, rail.value / max(powerPeak * 1.15, 1))))
                }
            }
            .frame(height: 6)
            Text(String(format: "%.1f W", rail.value))
                .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 58, alignment: .trailing)
        }
    }

    // MARK: - 曲线

    private var chartSection: some View {
        section(title: "最近 2 分钟", trailing: "CPU 青 · GPU 紫 · 风扇 绿") {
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
    }

    private func tint(for celsius: Double) -> Color {
        switch celsius {
        case ..<55: return .cyan
        case ..<70: return .green
        case ..<85: return .orange
        default: return .red
        }
    }

    /// 键诊断：只回答一个问题 —— 这台机器的 SMC 到底读得出多少键。
    /// 具体数值不再在这里列第二遍：温度在网格里、其余各类在「其它传感器」卡里，
    /// 这里只留「扫了多少、命中多少、每类各几条」，作为排查口径而不是又一份读数。
    private var readReport: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("SMC 键诊断")
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Text(snap.hitCount == 0
                     ? "0 键命中"
                     : "\(snap.hitCount) / \(snap.scannedKeys) 键命中")
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(snap.hitCount == 0 ? .orange : .secondary)
            }

            Text(snap.hitCount == 0
                 ? "按 #KEY 全表枚举后全部读空：这台机器的 SMC 不向用户态暴露这些传感器，面板不会补 0。"
                 : "把本机 SMC 全表扫一遍，只有真能读出值的键才算命中。温度 \(snap.allTemps.count) 路已在上面的网格里，其余按类别列在「其它传感器」卡，这里只报分类条数。")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !snap.extraHits.isEmpty {
                let counts = SMCReader.KeyHit.Group.allCases.compactMap { group -> String? in
                    if group == .fan {
                        return snap.fans.isEmpty ? nil : "\(group.rawValue) \(snap.fans.count)"
                    }
                    let n = snap.extraHits.filter { $0.group == group }.count
                    return n == 0 ? nil : "\(group.rawValue) \(n)"
                }
                Text(counts.joined(separator: " · "))
                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                // 命中数只数 SMC 键：电池/适配器走 IOKit、内存走内核统计、存储走文件系统与 SMART
                Text("命中数只算 SMC 键；电池与适配器走 IOKit、内存走内核统计、存储走文件系统与 SMART，都不计入这个分母。")
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelCard()
    }

    /// 一行键命中：中文名 + 格式化值，键名只进悬停提示，和温度网格保持同一套读法
    private func hitRow(_ hit: SMCReader.KeyHit) -> some View {
        HStack(spacing: 5) {
            Text(hit.label)
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundColor(.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            Text(hit.value)
                .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                .foregroundColor(.secondary)
        }
        .help("SMC 键 \(hit.key)")
    }

    /// 内存压力行：三档配色条，当前所在档整段点亮、其余压暗。
    /// 只写「正常 / 偏高 / 紧张」两个汉字，扫一眼分辨不出来，条子能。
    private func memoryPressureRow(_ hit: SMCReader.KeyHit) -> some View {
        let level: Int
        switch hit.value {
        case "偏高": level = 1
        case "紧张": level = 2
        default: level = 0
        }
        let tones: [Color] = [.green, .orange, .red]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(hit.label)
                    .font(.system(size: 10 * AppTheme.fontScale))
                    .foregroundColor(.secondary.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(hit.value)
                    .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(tones[level].opacity(0.95))
            }
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule(style: .continuous)
                        // 未点亮的档用中性灰，别用低透明度的同色 —— 那样三段会连成一条
                        .fill(index == level ? tones[level].opacity(0.92) : Color.white.opacity(0.12))
                        .frame(height: 3.5)
                }
            }
        }
        .help("内核 vm_pressure_level：绿 正常 / 橙 偏高 / 红 紧张")
    }

    /// 按 App 是否在前台决定采样节奏；换节奏要重建 timer，Timer 的间隔改不了
    private func startTimer() {
        let interval = NSApp.isActive ? activeInterval : idleInterval
        sampleSeconds = interval
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in refresh() }
    }

    private func restartTimer() {
        startTimer()
        // 从后台回来先补一次，别让用户盯着 5 秒前的旧数
        if NSApp.isActive { refresh() }
    }

    private func refresh() {
        snap = SMCReader.shared.snapshot()
        sys = SystemStatReader.shared.snapshot()
        sysCtl.refresh()
        lastUpdated = Date()
        for fan in snap.fans {
            guard let rpm = fan.rpm else { continue }
            if rpm > (fanPeaks[fan.index] ?? 0) { fanPeaks[fan.index] = rpm }
        }
        if let v = snap.cpuTemp { cpuSeries.append(v); if cpuSeries.count > historyLimit { cpuSeries.removeFirst() } }
        if let v = snap.gpuTemp { gpuSeries.append(v); if gpuSeries.count > historyLimit { gpuSeries.removeFirst() } }
        let pct = fanPercent * 100
        if !snap.fans.isEmpty { fanSeries.append(pct); if fanSeries.count > historyLimit { fanSeries.removeFirst() } }
        DiskTempReader.shared.current { _ in }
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
