import Foundation
import AppKit
import UserNotifications

enum PopoverTab: String, CaseIterable {
    case overview = "监控"
    case processes = "进程"
    case sensors = "传感器"
    case logs = "日志"
}

enum ProtectionMode: String, CaseIterable, Identifiable {
    case smartThrottle = "smart"
    case strictPause = "strict"
    case alertOnly = "alert"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smartThrottle: return "智能限流 (推荐)"
        case .strictPause: return "超温暂停"
        case .alertOnly: return "仅提醒告警"
        }
    }

    var shortDescription: String {
        switch self {
        case .smartThrottle:
            return "接近上限时自动对高耗能用户进程脉冲限流，降温后自动恢复，不丢失数据"
        case .strictPause:
            return "达到温度上限时立即暂停最高负载用户进程，降至安全温度后自动恢复"
        case .alertOnly:
            return "仅通过菜单栏变红、提示音与系统通知告警，不干预任何进程"
        }
    }
}

enum MetricMode: String, CaseIterable, Identifiable {
    case maxCPU = "max"
    case avgCPU = "avg"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .maxCPU: return "CPU 最高核温"
        case .avgCPU: return "CPU 平均温度"
        }
    }
}

enum GuardThermalStatus: Equatable {
    case normal
    case warning
    case throttling(dutyPercent: Int)
    case emergencyCooling

    var label: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏高预警"
        case .throttling(let pct): return "智能限流 \(pct)%"
        case .emergencyCooling: return "超温紧急降温"
        }
    }

    var isActiveProtection: Bool {
        switch self {
        case .throttling, .emergencyCooling: return true
        default: return false
        }
    }
}

struct TempDataPoint: Identifiable {
    let id = UUID()
    let timestamp: Date
    let temperature: Double
}

struct SensorItem: Identifiable {
    let id: String
    let name: String
    let temperature: Double
    let category: TGSensorCategory
}

struct ProcessItem: Identifiable {
    let id: pid_t
    let pid: pid_t
    let uid: uid_t
    let name: String
    let executablePath: String
    let cpuPercent: Double
    let isStopped: Bool
    let startTimeSec: UInt64
    let isOwnedByUser: Bool
    let isProtectedSystem: Bool
    let isWhitelisted: Bool
    let isActivelyThrottled: Bool
}

struct ThermalLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let message: String
    let isAlert: Bool
}

private struct PersistedPausedPID: Codable {
    let pid: Int32
    let startTimeSec: UInt64
    let name: String
}

private struct ThrottledTarget {
    let pid: pid_t
    let name: String
    let startTimeSec: UInt64
    var peakCPU: Double
    var currentlyPaused: Bool
}

@MainActor
final class ThermalController: ObservableObject {
    static let shared = ThermalController()

    // MARK: - Published State
    @Published var monitoredTemp: Double = 0.0
    @Published var cpuMaxTemp: Double = 0.0
    @Published var cpuAvgTemp: Double = 0.0
    @Published var gpuMaxTemp: Double? = nil
    @Published var batteryTemp: Double? = nil
    @Published var ssdTemp: Double? = nil
    @Published var macThermalStateText: String = "正常"

    @Published var status: GuardThermalStatus = .normal
    @Published var history: [TempDataPoint] = []
    @Published var sensors: [SensorItem] = []
    @Published var topProcesses: [ProcessItem] = []
    @Published var eventLogs: [ThermalLogEntry] = []
    @Published var selectedTab: PopoverTab = .overview

    // Settings
    @Published var tempLimit: Double {
        didSet { UserDefaults.standard.set(tempLimit, forKey: Keys.tempLimit) }
    }
    @Published var protectionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(protectionEnabled, forKey: Keys.protectionEnabled)
            if !protectionEnabled {
                releaseAllManagedProcesses(reason: "用户关闭了温控保护")
            }
        }
    }
    @Published var protectionMode: ProtectionMode {
        didSet {
            UserDefaults.standard.set(protectionMode.rawValue, forKey: Keys.protectionMode)
            if protectionMode == .alertOnly {
                releaseAllManagedProcesses(reason: "已切换至仅提醒模式")
            }
        }
    }
    @Published var metricMode: MetricMode {
        didSet { UserDefaults.standard.set(metricMode.rawValue, forKey: Keys.metricMode) }
    }
    @Published var soundAlertEnabled: Bool {
        didSet { UserDefaults.standard.set(soundAlertEnabled, forKey: Keys.soundAlert) }
    }
    @Published var notificationEnabled: Bool {
        didSet { UserDefaults.standard.set(notificationEnabled, forKey: Keys.notificationAlert) }
    }
    @Published var whitelistedNames: Set<String> {
        didSet { UserDefaults.standard.set(Array(whitelistedNames).sorted(), forKey: Keys.whitelist) }
    }
    @Published var launchAtLogin: Bool {
        didSet { LaunchAgentManager.shared.setEnabled(launchAtLogin) }
    }

    let hardwareModel: String
    let cpuBrand: String
    var onStatusBarUpdate: ((Double, GuardThermalStatus, Double) -> Void)?

    // MARK: - Private Internals
    private enum Keys {
        static let tempLimit = "tg_temp_limit"
        static let protectionEnabled = "tg_protection_enabled"
        static let protectionMode = "tg_protection_mode"
        static let metricMode = "tg_metric_mode"
        static let soundAlert = "tg_sound_alert"
        static let notificationAlert = "tg_notification_alert"
        static let whitelist = "tg_whitelist"
    }

    private let bridge = TGSystemMonitorBridge.shared()
    private let currentUID: uid_t
    private let selfPID: pid_t = getpid()

    private var sampleTimer: Timer?
    private var dutyTimer: Timer?
    private var dutyTickIndex: Int = 0
    private var currentPauseTicksPerTen: Int = 0
    private var isCoolingCycleActive: Bool = false

    private var managedTargets: [pid_t: ThrottledTarget] = [:]
    private var manuallyPausedPIDs: [pid_t: (name: String, startTimeSec: UInt64)] = [:]
    private var lastAlertTime: Date = .distantPast
    private var notificationAuthorized: Bool = false

    // Critical macOS & interactive shell/IDE processes never auto-throttled
    private let protectedSystemNames: Set<String> = [
        "TempGuard", "kernel_task", "launchd", "WindowServer", "Finder", "Dock",
        "SystemUIServer", "ControlCenter", "NotificationCenter", "loginwindow",
        "coreaudiod", "bluetoothd", "UserEventAgent", "cfprefsd", "distnoted",
        "pboard", "universalaccessd", "VoiceOver", "CoreServicesUIAgent",
        "Spotlight", "mds", "mds_stores", "Terminal", "iTerm2", "zsh", "bash",
        "sh", "fish", "sshd", "Activity Monitor", "System Settings", "AudioComponentRegistrar",
        "Antigravity", "Antigravity Helper", "Antigravity Helper (Renderer)",
        "Antigravity Helper (GPU)", "Antigravity Helper (Plugin)", "language_server"
    ]

    var resumeThreshold: Double {
        max(45.0, tempLimit - 5.0)
    }

    var preThrottleThreshold: Double {
        max(50.0, tempLimit - 2.0)
    }

    var activeThrottledCount: Int {
        managedTargets.count + manuallyPausedPIDs.count
    }

    private var stateFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        let dir = appSupport.appendingPathComponent("TempGuard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("paused_state.json")
    }

    private init() {
        let defaults = UserDefaults.standard
        let savedLimit = defaults.double(forKey: Keys.tempLimit)
        self.tempLimit = savedLimit >= 50.0 && savedLimit <= 100.0 ? savedLimit : 80.0
        self.protectionEnabled = defaults.object(forKey: Keys.protectionEnabled) as? Bool ?? true
        self.protectionMode = ProtectionMode(rawValue: defaults.string(forKey: Keys.protectionMode) ?? "") ?? .smartThrottle
        self.metricMode = MetricMode(rawValue: defaults.string(forKey: Keys.metricMode) ?? "") ?? .maxCPU
        self.soundAlertEnabled = defaults.object(forKey: Keys.soundAlert) as? Bool ?? true
        self.notificationEnabled = defaults.object(forKey: Keys.notificationAlert) as? Bool ?? true
        self.whitelistedNames = Set(defaults.stringArray(forKey: Keys.whitelist) ?? [])
        self.launchAtLogin = LaunchAgentManager.shared.isEnabled

        self.currentUID = bridge.currentUserID()
        self.hardwareModel = bridge.hardwareModel()
        self.cpuBrand = bridge.cpuBrandString()

        bridge.installSafetySignalHandlers()
        recoverOrphanedPausedProcesses()
        requestNotificationPermissionIfBundled()
        appendLog("TempGuard 已启动（\(cpuBrand) / \(hardwareModel)，上限 \(Int(tempLimit))°C）", isAlert: false)
    }

    // MARK: - Lifecycle
    func start() {
        guard sampleTimer == nil else { return }

        // Initial prime poll for process CPU deltas
        _ = bridge.sampleTopProcesses(withLimit: 20)
        pollOnce()

        sampleTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollOnce()
            }
        }
        if let sampleTimer {
            RunLoop.main.add(sampleTimer, forMode: .common)
        }

        dutyTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.dutyCycleTick()
            }
        }
        if let dutyTimer {
            RunLoop.main.add(dutyTimer, forMode: .common)
        }
    }

    func shutdown() {
        sampleTimer?.invalidate()
        sampleTimer = nil
        dutyTimer?.invalidate()
        dutyTimer = nil
        resumeAllProcesses(reason: "应用退出，自动恢复所有受控进程")
        bridge.resumeAllTrackedProcesses()
    }

    // MARK: - Polling & Thermal Control
    private func pollOnce() {
        let rawSensors = bridge.readAllTemperatureSensors()
        let mappedSensors = rawSensors.map {
            SensorItem(id: $0.name, name: $0.name, temperature: $0.temperature, category: $0.category)
        }
        sensors = mappedSensors

        let cpuReadings = mappedSensors.filter { $0.category == .CPU }
        let fallbackReadings = cpuReadings.isEmpty ? mappedSensors : cpuReadings

        if !fallbackReadings.isEmpty {
            let maxT = fallbackReadings.map(\.temperature).max() ?? 0.0
            let avgT = fallbackReadings.map(\.temperature).reduce(0.0, +) / Double(fallbackReadings.count)
            cpuMaxTemp = maxT
            cpuAvgTemp = avgT
            monitoredTemp = (metricMode == .maxCPU) ? maxT : avgT
        }

        gpuMaxTemp = mappedSensors.filter { $0.category == .GPU }.map(\.temperature).max()
        batteryTemp = mappedSensors.filter { $0.category == .battery }.map(\.temperature).max()
        ssdTemp = mappedSensors.filter { $0.category == .storage }.map(\.temperature).max()
        macThermalStateText = formatMacThermalState(ProcessInfo.processInfo.thermalState)

        let now = Date()
        history.append(TempDataPoint(timestamp: now, temperature: monitoredTemp))
        if history.count > 120 {
            history.removeFirst(history.count - 120)
        }

        let rawProcs = bridge.sampleTopProcesses(withLimit: 48)
        evaluateThermalPolicy(currentTemp: monitoredTemp, rawProcs: rawProcs)
        rebuildProcessList(rawProcs: rawProcs)

        onStatusBarUpdate?(monitoredTemp, status, tempLimit)
    }

    private func evaluateThermalPolicy(currentTemp: Double, rawProcs: [TGProcessSnapshot]) {
        // Prune targets that exited or became whitelisted
        let aliveMap: [pid_t: TGProcessSnapshot] = Dictionary(uniqueKeysWithValues: rawProcs.map { ($0.pid, $0) })
        for (pid, target) in Array(managedTargets) {
            if whitelistedNames.contains(target.name) || isSystemProtected(name: target.name, path: aliveMap[pid]?.executablePath ?? "") {
                _ = bridge.resumeProcess(pid, expectedStartTime: target.startTimeSec)
                managedTargets.removeValue(forKey: pid)
            } else if kill(pid, 0) != 0 {
                managedTargets.removeValue(forKey: pid)
            }
        }
        for (pid, _) in Array(manuallyPausedPIDs) {
            if kill(pid, 0) != 0 {
                manuallyPausedPIDs.removeValue(forKey: pid)
            }
        }

        guard protectionEnabled else {
            isCoolingCycleActive = false
            currentPauseTicksPerTen = 0
            status = currentTemp >= tempLimit ? .warning : .normal
            return
        }

        if protectionMode == .alertOnly {
            isCoolingCycleActive = false
            currentPauseTicksPerTen = 0
            if currentTemp >= tempLimit {
                status = .emergencyCooling
                fireAlertIfNeeded(temp: currentTemp, actionDetail: "仅提醒模式：请手动关闭高负载应用")
            } else if currentTemp >= resumeThreshold {
                status = .warning
            } else {
                status = .normal
            }
            return
        }

        // Active throttling / strict pause logic with hysteresis
        let triggerTemp = (protectionMode == .smartThrottle) ? preThrottleThreshold : tempLimit

        if currentTemp >= triggerTemp {
            isCoolingCycleActive = true
        } else if isCoolingCycleActive && currentTemp <= resumeThreshold {
            isCoolingCycleActive = false
            currentPauseTicksPerTen = 0
            releaseAllManagedProcesses(reason: String(format: "温度已降至 %.1f°C（≤ %.0f°C），自动恢复所有受限进程", currentTemp, resumeThreshold))
            status = .normal
            return
        }

        if !isCoolingCycleActive {
            currentPauseTicksPerTen = 0
            status = (currentTemp >= tempLimit - 6.0) ? .warning : .normal
            return
        }

        // Cooling cycle is active: select eligible user CPU-hogging targets
        selectThrottleTargets(from: rawProcs)

        if protectionMode == .strictPause {
            currentPauseTicksPerTen = 10
            status = .emergencyCooling
            if currentTemp >= tempLimit {
                fireAlertIfNeeded(temp: currentTemp, actionDetail: targetSummaryText("已暂停"))
            }
        } else {
            // Smart duty-cycle mode: proportional pause ratio
            if currentTemp >= tempLimit {
                currentPauseTicksPerTen = 10 // Full pause until it drops below limit
                status = .emergencyCooling
                fireAlertIfNeeded(temp: currentTemp, actionDetail: targetSummaryText("已紧急限流"))
            } else if currentTemp >= preThrottleThreshold {
                let ratio = (currentTemp - preThrottleThreshold) / max(0.5, (tempLimit - preThrottleThreshold))
                let pauseTicks = min(9, max(5, Int(round(5.0 + ratio * 4.0))))
                currentPauseTicksPerTen = pauseTicks
                status = .throttling(dutyPercent: pauseTicks * 10)
            } else {
                // Between resumeThreshold and preThrottleThreshold during cooldown
                currentPauseTicksPerTen = 4
                status = .throttling(dutyPercent: 40)
            }
        }
    }

    private func selectThrottleTargets(from rawProcs: [TGProcessSnapshot]) {
        let maxManaged = 32
        let eligible = rawProcs.filter { proc in
            proc.pid != selfPID &&
            proc.uid == currentUID &&
            proc.cpuPercent >= 10.0 &&
            !whitelistedNames.contains(proc.name) &&
            !isSystemProtected(name: proc.name, path: proc.executablePath) &&
            manuallyPausedPIDs[proc.pid] == nil
        }

        for proc in eligible {
            if var existing = managedTargets[proc.pid] {
                existing.peakCPU = max(existing.peakCPU, proc.cpuPercent)
                managedTargets[proc.pid] = existing
            } else if managedTargets.count < maxManaged {
                managedTargets[proc.pid] = ThrottledTarget(
                    pid: proc.pid,
                    name: proc.name,
                    startTimeSec: proc.startTimeSec,
                    peakCPU: proc.cpuPercent,
                    currentlyPaused: false
                )
                appendLog(
                    String(format: "温度 %.1f°C，纳入限流保护：%@ (PID %d, CPU %.0f%%)", monitoredTemp, proc.name, proc.pid, proc.cpuPercent),
                    isAlert: true
                )
            }
        }
    }

    private func dutyCycleTick() {
        dutyTickIndex = (dutyTickIndex + 1) % 10
        guard !managedTargets.isEmpty else { return }

        let shouldPauseNow = isCoolingCycleActive && (dutyTickIndex < currentPauseTicksPerTen)
        var stateChanged = false

        for pid in Array(managedTargets.keys) {
            guard var target = managedTargets[pid] else { continue }
            if shouldPauseNow && !target.currentlyPaused {
                if bridge.pauseProcess(pid, expectedStartTime: target.startTimeSec) {
                    target.currentlyPaused = true
                    managedTargets[pid] = target
                    stateChanged = true
                }
            } else if !shouldPauseNow && target.currentlyPaused {
                _ = bridge.resumeProcess(pid, expectedStartTime: target.startTimeSec)
                target.currentlyPaused = false
                managedTargets[pid] = target
                stateChanged = true
            }
        }

        if stateChanged {
            persistPausedState()
        }
    }

    // MARK: - Manual Controls & Recovery
    func toggleWhitelist(processName: String) {
        if whitelistedNames.contains(processName) {
            whitelistedNames.remove(processName)
            appendLog("已将 \(processName) 移出白名单", isAlert: false)
        } else {
            whitelistedNames.insert(processName)
            // Resume any managed instance immediately
            for (pid, target) in Array(managedTargets) where target.name == processName {
                _ = bridge.resumeProcess(pid, expectedStartTime: target.startTimeSec)
                managedTargets.removeValue(forKey: pid)
            }
            persistPausedState()
            appendLog("已将 \(processName) 加入白名单（永不自动限流）", isAlert: false)
        }
    }

    func toggleManualPause(process: ProcessItem) {
        guard process.isOwnedByUser, !process.isProtectedSystem else { return }
        if process.isStopped || manuallyPausedPIDs[process.pid] != nil {
            _ = bridge.resumeProcess(process.pid, expectedStartTime: process.startTimeSec)
            manuallyPausedPIDs.removeValue(forKey: process.pid)
            managedTargets.removeValue(forKey: process.pid)
            appendLog("手动恢复进程：\(process.name) (PID \(process.pid))", isAlert: false)
        } else {
            managedTargets.removeValue(forKey: process.pid)
            if bridge.pauseProcess(process.pid, expectedStartTime: process.startTimeSec) {
                manuallyPausedPIDs[process.pid] = (process.name, process.startTimeSec)
                appendLog("手动暂停进程：\(process.name) (PID \(process.pid))", isAlert: false)
            }
        }
        persistPausedState()
        pollOnce()
    }

    func resumeAllProcesses(reason: String = "用户点击一键恢复所有进程") {
        let hadAny = !managedTargets.isEmpty || !manuallyPausedPIDs.isEmpty
        for (pid, target) in managedTargets {
            _ = bridge.resumeProcess(pid, expectedStartTime: target.startTimeSec)
        }
        managedTargets.removeAll()

        for (pid, info) in manuallyPausedPIDs {
            _ = bridge.resumeProcess(pid, expectedStartTime: info.startTimeSec)
        }
        manuallyPausedPIDs.removeAll()

        isCoolingCycleActive = false
        currentPauseTicksPerTen = 0
        bridge.resumeAllTrackedProcesses()
        persistPausedState()

        if hadAny {
            appendLog(reason, isAlert: false)
        }
    }

    private func releaseAllManagedProcesses(reason: String) {
        guard !managedTargets.isEmpty else { return }
        for (pid, target) in managedTargets {
            _ = bridge.resumeProcess(pid, expectedStartTime: target.startTimeSec)
        }
        managedTargets.removeAll()
        persistPausedState()
        appendLog(reason, isAlert: false)
    }

    // MARK: - Helpers
    private func rebuildProcessList(rawProcs: [TGProcessSnapshot]) {
        var items: [ProcessItem] = []
        var seenPids: Set<pid_t> = []

        // First include actively managed or manually paused processes so they stay visible
        for proc in rawProcs {
            seenPids.insert(proc.pid)
            let isOwned = (proc.uid == currentUID)
            let isSys = isSystemProtected(name: proc.name, path: proc.executablePath)
            let isManaged = (managedTargets[proc.pid] != nil)
            items.append(ProcessItem(
                id: proc.pid,
                pid: proc.pid,
                uid: proc.uid,
                name: proc.name,
                executablePath: proc.executablePath,
                cpuPercent: proc.cpuPercent,
                isStopped: proc.isStopped || (managedTargets[proc.pid]?.currentlyPaused == true) || (manuallyPausedPIDs[proc.pid] != nil),
                startTimeSec: proc.startTimeSec,
                isOwnedByUser: isOwned,
                isProtectedSystem: isSys,
                isWhitelisted: whitelistedNames.contains(proc.name),
                isActivelyThrottled: isManaged
            ))
        }

        // Ensure managed/paused PIDs with 0% CPU during pause remain visible at top
        for (pid, target) in managedTargets where !seenPids.contains(pid) {
            items.insert(ProcessItem(
                id: pid,
                pid: pid,
                uid: currentUID,
                name: target.name,
                executablePath: "",
                cpuPercent: 0.0,
                isStopped: target.currentlyPaused,
                startTimeSec: target.startTimeSec,
                isOwnedByUser: true,
                isProtectedSystem: false,
                isWhitelisted: false,
                isActivelyThrottled: true
            ), at: 0)
        }

        // Sort: actively throttled/paused first, then by CPU%
        items.sort { lhs, rhs in
            if lhs.isActivelyThrottled != rhs.isActivelyThrottled {
                return lhs.isActivelyThrottled
            }
            if lhs.isStopped != rhs.isStopped {
                return lhs.isStopped
            }
            return lhs.cpuPercent > rhs.cpuPercent
        }

        topProcesses = Array(items.prefix(10))
    }

    private func isSystemProtected(name: String, path: String) -> Bool {
        if protectedSystemNames.contains(name) { return true }
        if path.hasPrefix("/System/Library/CoreServices/") ||
           path.hasPrefix("/System/Library/Frameworks/") ||
           path.hasPrefix("/usr/libexec/") ||
           path.hasPrefix("/sbin/") {
            return true
        }
        return false
    }

    private func targetSummaryText(_ verb: String) -> String {
        if managedTargets.isEmpty {
            return "未检测到可限流的高负载用户进程（可能是系统进程负载）"
        }
        let names = managedTargets.values.map(\.name).sorted().joined(separator: ", ")
        return "\(verb)：\(names)"
    }

    private func fireAlertIfNeeded(temp: Double, actionDetail: String) {
        let now = Date()
        guard now.timeIntervalSince(lastAlertTime) >= 15.0 else { return }
        lastAlertTime = now

        appendLog(String(format: "超温告警 %.1f°C ≥ %.0f°C — %@", temp, tempLimit, actionDetail), isAlert: true)

        if soundAlertEnabled {
            if NSSound(named: NSSound.Name("Funk"))?.play() != true {
                NSSound.beep()
            }
        }

        if notificationEnabled && notificationAuthorized {
            let content = UNMutableNotificationContent()
            content.title = String(format: "CPU 温度过高：%.1f°C", temp)
            content.body = actionDetail
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
    }

    private func requestNotificationPermissionIfBundled() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            Task { @MainActor in
                self?.notificationAuthorized = granted
            }
        }
    }

    private func persistPausedState() {
        var list: [PersistedPausedPID] = []
        for (pid, target) in managedTargets where target.currentlyPaused {
            list.append(PersistedPausedPID(pid: pid, startTimeSec: target.startTimeSec, name: target.name))
        }
        for (pid, info) in manuallyPausedPIDs {
            list.append(PersistedPausedPID(pid: pid, startTimeSec: info.startTimeSec, name: info.name))
        }
        if list.isEmpty {
            try? FileManager.default.removeItem(at: stateFileURL)
        } else if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: stateFileURL, options: .atomic)
        }
    }

    private func recoverOrphanedPausedProcesses() {
        guard let data = try? Data(contentsOf: stateFileURL),
              let list = try? JSONDecoder().decode([PersistedPausedPID].self, from: data) else {
            return
        }
        for item in list {
            if bridge.resumeProcess(item.pid, expectedStartTime: item.startTimeSec) {
                appendLog("启动自检：已恢复上次残留暂停进程 \(item.name) (PID \(item.pid))", isAlert: false)
            }
        }
        try? FileManager.default.removeItem(at: stateFileURL)
    }

    private func appendLog(_ message: String, isAlert: Bool) {
        eventLogs.insert(ThermalLogEntry(timestamp: Date(), message: message, isAlert: isAlert), at: 0)
        if eventLogs.count > 60 {
            eventLogs.removeLast(eventLogs.count - 60)
        }
    }

    private func formatMacThermalState(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "正常 (Nominal)"
        case .fair: return "微热 (Fair)"
        case .serious: return "较热 (Serious)"
        case .critical: return "严重过热 (Critical)"
        @unknown default: return "未知"
        }
    }
}
