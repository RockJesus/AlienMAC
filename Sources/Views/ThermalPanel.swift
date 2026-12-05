import SwiftUI

struct ThermalPanel: View {
    static let tempRange: ClosedRange<Double> = 30...100
    @State private var snap = SMCReader.Snapshot()
    @State private var disks: [DiskTemp] = []
    @State private var lastUpdated = Date()
    @State private var timer: Timer?
    @State private var cpuSeries: [Double] = []
    @State private var gpuSeries: [Double] = []
    @State private var fanSeries: [Double] = []
    /// 每路风扇各自观测到的峰值：部分机型 SMC 不给 FxMx，用实测峰值当 100% 分母
    @State private var fanPeaks: [Int: Int] = [:]
    /// 113 路温度一次铺满会把整页拉长到要滚很久，默认只给最热的 12 路
    @State private var showAllTemps = false
    private let historyLimit = 60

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
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
                PanelPageHeader(title: "散热与传感器",
                                subtitle: "\(snap.machineClass) · SMC 全键扫描 \(snap.scannedKeys) 键 · 2 秒采样") {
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

                storageSection

                if !snap.fans.isEmpty {
                    fanSection
                } else if snap.fanKeysPresent == false && snap.scannedKeys > 30 {
                    // 键表里连 F0Ac 都没有：这是无风扇机型（MacBook Air 全系、部分 M 系无风扇
                    // 设计），不是读取失败。照实说明，别让用户以为传感器坏了。
                    fanlessCard
                }

                if !otherGroups.isEmpty {
                    otherSensorsSection
                }

                chartSection

                VStack(alignment: .leading, spacing: 6) {
                    Text("AWCC 三段曲线口径")
                        .font(.system(size: 12.5 * AppTheme.fontScale, weight: .semibold))
                    Text("初始温度→初始转速、中段温度→中段转速、终止温度→终止转速，另可固定 RPM。AlienMAC 只读取并展示，不写 EC——写风扇会与 SMC/固件抢同一路通道。")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .panelCard()

                readReport
            }
            .padding(PanelMetrics.pagePadding)
            .panelScrollGutter()
        }
        .onAppear {
            // 截图 / 自检用的直达开关：两个折叠区一次性展开，省得手点
            if ProcessInfo.processInfo.environment["ALIENMAC_THERMAL_EXPAND"] == "1" {
                showAllTemps = true
            }
            refresh()
            DiskTempReader.shared.current { self.disks = $0 }
            timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in refresh() }
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
    }

    // MARK: - 温度总览

    private var temperatureOverview: some View {
        HStack(spacing: 10) {
            gauge(title: "CPU", value: snap.cpuTemp, tint: .cyan)
            gauge(title: "GPU", value: snap.gpuTemp, tint: .purple)
            gauge(title: "内存邻近", value: snap.memoryTemp, tint: .orange)
            gauge(title: "最高温", value: snap.hotTemp, tint: hotTint)
        }
    }

    private var hotTint: Color {
        guard let v = snap.hotTemp else { return .gray }
        return tint(for: v)
    }

    private func gauge(title: String, value: Double?, tint: Color) -> some View {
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
                Text("本机未暴露该键")
                    .font(.system(size: 9.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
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
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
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

    private var fanSection: some View {
        section(title: "风扇",
                trailing: snap.declaredFanCount.map { "FNum \($0) · 实转 \(snap.fans.count) 路" } ?? "\(snap.fans.count) 路") {
            VStack(spacing: 9) {
                ForEach(snap.fans) { fan in
                    fanRow(fan)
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
        }
    }

    private func fanRow(_ fan: SMCReader.FanState) -> some View {
        let peak = peak(for: fan.index)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(fan.label)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .frame(width: 52, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(fan.rpm.map(String.init) ?? "--")
                        .font(.system(size: 16 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                    Text(fan.maxRPM.map { "/ \($0) RPM" } ?? (peak.map { "/ 峰值 \($0) RPM" } ?? "RPM"))
                        .font(.system(size: 10 * AppTheme.fontScale))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let pct = fan.percent(peak: peak) {
                    Text("\(Int(pct * 100))%")
                        .font(.system(size: 11.5 * AppTheme.fontScale, design: .monospaced))
                        .foregroundColor(.cyan)
                }
            }
            if let pct = fan.percent(peak: peak) {
                ProgressView(value: pct).tint(.cyan)
            }
        }
    }

    // MARK: - 其它传感器（按类别）

    /// 温度以外的读数按类别分开列：功耗 / 电压 / 电流 / 电池 / 电源适配器。
    /// 风扇有自己那张卡（带百分比条和合计），这里不重复列，避免和上一轮的重复问题撞车。
    private var otherGroups: [(group: SMCReader.KeyHit.Group, rows: [SMCReader.KeyHit])] {
        SMCReader.KeyHit.Group.allCases.compactMap { group in
            guard group != .fan else { return nil }
            let rows = snap.extraHits.filter { $0.group == group }
            return rows.isEmpty ? nil : (group, rows)
        }
    }

    private var otherSensorsSection: some View {
        let total = otherGroups.map(\.rows.count).reduce(0, +)
        return section(title: "其它传感器", trailing: "\(total) 项 · \(otherGroups.count) 类") {
            VStack(alignment: .leading, spacing: 13) {
                ForEach(otherGroups, id: \.group) { entry in
                    categoryBlock(entry.group, rows: entry.rows)
                }
            }
        }
    }

    /// 一类传感器：小标题（类别名 + 来源 + 条数）再加下面的行。
    /// 功耗沿用带比例条的行，其余用紧凑的两列键值行 —— 阈值都满了再加三种画法只会更难扫。
    private func categoryBlock(_ group: SMCReader.KeyHit.Group, rows: [SMCReader.KeyHit]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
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
                    ForEach(rows) { hit in
                        if let rail = snap.powerRails.first(where: { $0.key == hit.key }) {
                            railRow(rail)
                        } else {
                            hitRow(hit)
                        }
                    }
                }
            } else {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                          alignment: .leading, spacing: 5) {
                    ForEach(rows) { hit in
                        hitRow(hit)
                    }
                }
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

    // MARK: - 存储

    private var storageSection: some View {
        section(title: "存储", trailing: DiskTempReader.isAvailable ? "SMART" : "缺 smartctl") {
            if disks.isEmpty {
                Text(DiskTempReader.isAvailable
                     ? "正在读 SMART（30 秒一次）…"
                     : "未检测到 smartmontools。SMC 不向用户态暴露硬盘温度，装一个即可读到：brew install smartmontools。")
                    .font(.system(size: 11 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 8) {
                    ForEach(disks) { disk in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(disk.model)
                                    .font(.system(size: 11.5 * AppTheme.fontScale))
                                    .lineLimit(1)
                                Text(disk.device)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(String(format: "%.0f°C", disk.celsius))
                                .font(.system(size: 15 * AppTheme.fontScale, weight: .semibold, design: .rounded))
                                .foregroundColor(tint(for: disk.celsius))
                        }
                    }
                }
            }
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
                    let n = snap.extraHits.filter { $0.group == group }.count
                    return n == 0 ? nil : "\(group.rawValue) \(n)"
                }
                Text(counts.joined(separator: " · "))
                    .font(.system(size: 10 * AppTheme.fontScale, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.85))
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

    private func refresh() {
        snap = SMCReader.shared.snapshot()
        lastUpdated = Date()
        for fan in snap.fans {
            guard let rpm = fan.rpm else { continue }
            if rpm > (fanPeaks[fan.index] ?? 0) { fanPeaks[fan.index] = rpm }
        }
        if let v = snap.cpuTemp { cpuSeries.append(v); if cpuSeries.count > historyLimit { cpuSeries.removeFirst() } }
        if let v = snap.gpuTemp { gpuSeries.append(v); if gpuSeries.count > historyLimit { gpuSeries.removeFirst() } }
        let pct = fanPercent * 100
        if !snap.fans.isEmpty { fanSeries.append(pct); if fanSeries.count > historyLimit { fanSeries.removeFirst() } }
        DiskTempReader.shared.current { disks = $0 }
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
