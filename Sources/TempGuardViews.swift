import SwiftUI
import AppKit

struct TempGuardPopoverView: View {
    @ObservedObject var controller: ThermalController

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()

            Picker("", selection: $controller.selectedTab) {
                ForEach(PopoverTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Group {
                switch controller.selectedTab {
                case .overview:
                    overviewTab
                case .processes:
                    processesTab
                case .sensors:
                    sensorsTab
                case .logs:
                    logsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footerSection
        }
        .frame(width: 390, height: 550)
        .background(Color(NSColor.windowBackgroundColor))
    }

    // MARK: - Header
    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(String(format: "%.1f°C", controller.monitoredTemp))
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(temperatureColor)

                    statusBadge
                }

                HStack(spacing: 8) {
                    Text("\(controller.cpuBrand)")
                    Text("·")
                    Text(String(format: "峰值 %.1f°C / 均值 %.1f°C", controller.cpuMaxTemp, controller.cpuAvgTemp))
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                Toggle("", isOn: $controller.protectionEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                Text(controller.protectionEnabled ? "温控已开启" : "温控已关闭")
                    .font(.caption2)
                    .foregroundColor(controller.protectionEnabled ? .green : .secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var statusBadge: some View {
        Text(controller.status.label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(statusBadgeColor.opacity(0.16))
            .foregroundColor(statusBadgeColor)
            .clipShape(Capsule())
    }

    private var temperatureColor: Color {
        if controller.monitoredTemp >= controller.tempLimit {
            return .red
        } else if controller.monitoredTemp >= controller.tempLimit - 5.0 {
            return .orange
        } else {
            return .primary
        }
    }

    private var statusBadgeColor: Color {
        switch controller.status {
        case .normal: return .green
        case .warning: return .orange
        case .throttling: return .orange
        case .emergencyCooling: return .red
        }
    }

    // MARK: - Overview Tab
    private var overviewTab: some View {
        ScrollView {
            VStack(spacing: 12) {
                // Live Chart
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("实时温度趋势 (最近 2 分钟)")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("红线 = \(Int(controller.tempLimit))°C 上限")
                            .font(.caption2)
                            .foregroundColor(.red.opacity(0.85))
                    }

                    TemperatureChartView(
                        points: controller.history,
                        limitTemp: controller.tempLimit,
                        resumeTemp: controller.resumeThreshold
                    )
                    .frame(height: 115)
                }
                .padding(12)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)

                // Quick Metrics Row
                HStack(spacing: 8) {
                    miniMetricCard(title: "GPU / SoC", value: controller.gpuMaxTemp.map { String(format: "%.1f°C", $0) } ?? "--")
                    miniMetricCard(title: "固态硬盘", value: controller.ssdTemp.map { String(format: "%.1f°C", $0) } ?? "--")
                    miniMetricCard(title: "电池温度", value: controller.batteryTemp.map { String(format: "%.1f°C", $0) } ?? "--")
                }

                // Limit & Strategy Controls
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("温度上限")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(Int(controller.tempLimit))°C")
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                            .foregroundColor(.red)
                    }

                    Slider(value: $controller.tempLimit, in: 55...95, step: 1)

                    HStack {
                        Text("预限流：\(Int(controller.preThrottleThreshold))°C")
                        Spacer()
                        Text("自动恢复：≤ \(Int(controller.resumeThreshold))°C")
                    }
                    .font(.caption2)
                    .foregroundColor(.secondary)

                    Divider()

                    HStack {
                        Text("保护策略")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Picker("", selection: $controller.protectionMode) {
                            ForEach(ProtectionMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }

                    Text(controller.protectionMode.shortDescription)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack {
                        Text("监测口径")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Picker("", selection: $controller.metricMode) {
                            ForEach(MetricMode.allCases) { m in
                                Text(m.title).tag(m)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }

                    Divider()

                    HStack(spacing: 14) {
                        Toggle("提示音", isOn: $controller.soundAlertEnabled)
                        Toggle("系统通知", isOn: $controller.notificationEnabled)
                        Toggle("开机自启", isOn: $controller.launchAtLogin)
                    }
                    .font(.caption)
                    .toggleStyle(.checkbox)
                }
                .padding(12)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    private func miniMetricCard(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    // MARK: - Processes Tab
    private var processesTab: some View {
        VStack(spacing: 6) {
            HStack {
                Text("高 CPU 进程实时控制")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
                Spacer()
                if controller.activeThrottledCount > 0 {
                    Text("受控中：\(controller.activeThrottledCount)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.orange)
                }
            }
            .padding(.horizontal, 14)

            ScrollView {
                LazyVStack(spacing: 6) {
                    if controller.topProcesses.isEmpty {
                        Text("当前无显著高负载进程")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.top, 40)
                    } else {
                        ForEach(controller.topProcesses) { proc in
                            processRow(proc)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            if !controller.whitelistedNames.isEmpty {
                HStack {
                    Text("白名单：\(controller.whitelistedNames.sorted().joined(separator: "、"))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }
        }
    }

    private func processRow(_ proc: ProcessItem) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(proc.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)

                    if proc.isActivelyThrottled {
                        tagLabel("限流中", color: .orange)
                    } else if proc.isStopped {
                        tagLabel("已暂停", color: .red)
                    } else if proc.isProtectedSystem {
                        tagLabel("系统", color: .gray)
                    } else if proc.isWhitelisted {
                        tagLabel("白名单", color: .blue)
                    }
                }

                Text("PID \(proc.pid)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }

            Spacer()

            Text(String(format: "%.1f%%", proc.cpuPercent))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(proc.cpuPercent >= 60 ? .red : (proc.cpuPercent >= 25 ? .orange : .primary))
                .frame(width: 56, alignment: .trailing)

            if proc.isOwnedByUser && !proc.isProtectedSystem {
                Button(proc.isWhitelisted ? "移出" : "白名单") {
                    controller.toggleWhitelist(processName: proc.name)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button(proc.isStopped ? "恢复" : "暂停") {
                    controller.toggleManualPause(process: proc)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(proc.isStopped ? .green : .orange)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    private func tagLabel(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.16))
            .foregroundColor(color)
            .cornerRadius(4)
    }

    // MARK: - Sensors Tab
    private var sensorsTab: some View {
        VStack(spacing: 6) {
            HStack {
                Text("系统热状态：\(controller.macThermalStateText)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Text("共 \(controller.sensors.count) 个传感器")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)

            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(controller.sensors) { sensor in
                        HStack {
                            Text(categoryName(sensor.category))
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 40)
                                .padding(.vertical, 2)
                                .background(categoryColor(sensor.category).opacity(0.14))
                                .foregroundColor(categoryColor(sensor.category))
                                .cornerRadius(4)

                            Text(sensor.name)
                                .font(.caption)
                                .lineLimit(1)

                            Spacer()

                            Text(String(format: "%.1f°C", sensor.temperature))
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundColor(sensor.temperature >= controller.tempLimit ? .red : .primary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(6)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private func categoryName(_ c: TGSensorCategory) -> String {
        switch c {
        case .CPU: return "CPU"
        case .GPU: return "GPU"
        case .battery: return "电池"
        case .storage: return "SSD"
        default: return "主板"
        }
    }

    private func categoryColor(_ c: TGSensorCategory) -> Color {
        switch c {
        case .CPU: return .red
        case .GPU: return .purple
        case .battery: return .green
        case .storage: return .blue
        default: return .gray
        }
    }

    // MARK: - Logs Tab
    private var logsTab: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if controller.eventLogs.isEmpty {
                    Text("暂无事件日志")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.top, 40)
                } else {
                    ForEach(controller.eventLogs) { log in
                        HStack(alignment: .top, spacing: 8) {
                            Text(Self.timeFormatter.string(from: log.timestamp))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                            Text(log.message)
                                .font(.caption)
                                .foregroundColor(log.isAlert ? .red : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(6)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }

    // MARK: - Footer
    private var footerSection: some View {
        HStack {
            Button("一键恢复全部进程") {
                controller.resumeAllProcesses()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(controller.activeThrottledCount == 0)

            Spacer()

            Button("退出 TempGuard") {
                controller.shutdown()
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()
}

// MARK: - Native Lightweight Temperature Chart
struct TemperatureChartView: View {
    let points: [TempDataPoint]
    let limitTemp: Double
    let resumeTemp: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let minY: Double = 30.0
            let maxY: Double = max(100.0, limitTemp + 12.0)

            ZStack {
                // Background grid & danger zone above limit
                let limitY = yPos(limitTemp, height: h, minY: minY, maxY: maxY)
                Rectangle()
                    .fill(Color.red.opacity(0.08))
                    .frame(height: max(0, limitY))
                    .frame(maxHeight: .infinity, alignment: .top)

                // Horizontal reference lines
                ForEach([40.0, 60.0, 80.0, 100.0], id: \.self) { tick in
                    if tick >= minY && tick <= maxY {
                        let y = yPos(tick, height: h, minY: minY, maxY: maxY)
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: y))
                            p.addLine(to: CGPoint(x: w, y: y))
                        }
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 0.7)

                        Text("\(Int(tick))°")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary.opacity(0.7))
                            .position(x: 14, y: max(8, y - 6))
                    }
                }

                // Limit dashed line
                Path { p in
                    p.move(to: CGPoint(x: 0, y: limitY))
                    p.addLine(to: CGPoint(x: w, y: limitY))
                }
                .stroke(Color.red.opacity(0.85), style: StrokeStyle(lineWidth: 1.2, dash: [5, 3]))

                // Resume threshold subtle line
                let resumeY = yPos(resumeTemp, height: h, minY: minY, maxY: maxY)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: resumeY))
                    p.addLine(to: CGPoint(x: w, y: resumeY))
                }
                .stroke(Color.green.opacity(0.45), style: StrokeStyle(lineWidth: 0.9, dash: [3, 3]))

                // Temperature curve
                if points.count >= 2 {
                    let maxPoints = 120
                    let startOffset = maxPoints - points.count
                    let stepX = w / CGFloat(maxPoints - 1)

                    Path { p in
                        for (idx, pt) in points.enumerated() {
                            let x = CGFloat(startOffset + idx) * stepX
                            let y = yPos(pt.temperature, height: h, minY: minY, maxY: maxY)
                            if idx == 0 {
                                p.move(to: CGPoint(x: x, y: y))
                            } else {
                                p.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                    }
                    .stroke(
                        LinearGradient(
                            colors: [.blue, .orange, .red],
                            startPoint: .bottom,
                            endPoint: .top
                        ),
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
        .clipped()
    }

    private func yPos(_ temp: Double, height: CGFloat, minY: Double, maxY: Double) -> CGFloat {
        let clamped = min(max(temp, minY), maxY)
        let norm = (clamped - minY) / (maxY - minY)
        return height * (1.0 - CGFloat(norm))
    }
}
