import AppKit
import Foundation
import OSLog
import ServiceManagement

struct WindowLayoutChanges {
    private var previousFrames: [UInt32: CGRect] = [:]
    private var pendingWindowIDs: Set<UInt32> = []
    private var stableSamples = 0

    mutating func reset(to frames: [UInt32: CGRect] = [:]) {
        previousFrames = frames
        pendingWindowIDs.removeAll()
        stableSamples = 0
    }

    mutating func sample(_ frames: [UInt32: CGRect], isDragging: Bool) -> Set<UInt32> {
        let changed = frames.keys.filter { id in
            guard let previous = previousFrames[id] else { return false }
            return frames[id] != previous
        }
        previousFrames = frames
        pendingWindowIDs.formIntersection(frames.keys)
        pendingWindowIDs.formUnion(changed)
        if isDragging || !changed.isEmpty {
            stableSamples = 0
            return []
        }
        stableSamples = min(stableSamples + 1, 2)
        guard stableSamples == 2 else { return [] }
        defer { pendingWindowIDs.removeAll() }
        return pendingWindowIDs
    }
}

enum ImmediateRestorePassPolicy {
    static func shouldStop(
        usesReplacementDisplay: Bool,
        report: RestoreReport
    ) -> Bool {
        guard usesReplacementDisplay else {
            return true
        }
        return !report.needsAutomaticRetry
    }
}

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case settling
        case saving
        case restoring

        var label: String {
            switch self {
            case .idle: return "就绪"
            case .settling: return "等待显示器稳定"
            case .saving: return "正在保存"
            case .restoring: return "正在恢复"
            }
        }

        var allowsManualRestore: Bool {
            self == .idle
        }
    }

    @Published private(set) var permissionGranted = false
    @Published private(set) var topologySummary = "正在检测显示器"
    @Published private(set) var hasExternalDisplay = false
    @Published private(set) var snapshotSummary: SnapshotSummary?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var statusMessage = "等待首次保存布局"
    @Published var autoRestore: Bool {
        didSet { defaults.set(autoRestore, forKey: Keys.autoRestore) }
    }
    @Published var restoreOnLaunch: Bool {
        didSet { defaults.set(restoreOnLaunch, forKey: Keys.restoreOnLaunch) }
    }
    @Published private(set) var launchAtLogin = false

    let store: LayoutStore

    private let defaults: UserDefaults
    private let commandStatusStore: CommandStatusStore
    private let accessibility: AccessibilityClient
    private let displayInventory: DisplayInventory
    private let displayMonitor: DisplayMonitor
    private let engine: RestoreEngine
    private let logger = Logger(subsystem: "com.zomeelee.DisplayRecall", category: "Restore")
    private var settleTask: Task<Void, Never>?
    private var permissionPollingTask: Task<Void, Never>?
    private var topologyWatchTask: Task<Void, Never>?
    private var activationObserver: NSObjectProtocol?
    private var commandURLObserver: NSObjectProtocol?
    private var started = false
    private var layoutChanges = WindowLayoutChanges()
    private var observedTopologySignature = ""

    private enum Keys {
        static let autoRestore = "autoRestore"
        // The previous key defaulted to true, including for users who never enabled it.
        static let restoreOnLaunch = "restoreOnAppLaunch"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        accessibility = AccessibilityClient()
        displayInventory = DisplayInventory()
        displayMonitor = DisplayMonitor()
        let layoutStore = LayoutStore()
        store = layoutStore
        commandStatusStore = CommandStatusStore(directoryURL: layoutStore.directoryURL)
        engine = RestoreEngine(accessibility: accessibility, displays: displayInventory)

        if defaults.object(forKey: Keys.autoRestore) == nil {
            defaults.set(true, forKey: Keys.autoRestore)
        }
        autoRestore = defaults.bool(forKey: Keys.autoRestore)
        restoreOnLaunch = defaults.bool(forKey: Keys.restoreOnLaunch)

        start()
    }

    deinit {
        settleTask?.cancel()
        permissionPollingTask?.cancel()
        topologyWatchTask?.cancel()
        displayMonitor.stop()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        if let commandURLObserver {
            NotificationCenter.default.removeObserver(commandURLObserver)
        }
    }

    func start() {
        guard !started else {
            return
        }
        started = true

        displayMonitor.onConfigurationChanged = { [weak self] in
            self?.displayConfigurationChanged(reason: "显示器配置变化")
        }
        displayMonitor.start()

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissionState()
            }
        }

        commandURLObserver = NotificationCenter.default.addObserver(
            forName: .displayRecallCommandURLReceived,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let url = notification.object as? URL else {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleCommandURL(url)
            }
        }

        let initialTopology = refresh()
        observedTopologySignature = initialTopology.signature
        startTopologyWatch()
        if !permissionGranted {
            requestAccessibilityPermission()
        }
        if restoreOnLaunch, autoRestore, initialTopology.hasExternalDisplay {
            displayConfigurationChanged(reason: "启动时自动恢复", force: true)
        } else {
            resetWindowTracking(in: initialTopology)
        }
    }

    @discardableResult
    func refresh() -> DisplayTopology {
        permissionGranted = accessibility.isTrusted
        let topology = displayInventory.capture()
        topologySummary = topology.summary
        hasExternalDisplay = topology.hasExternalDisplay
        snapshotSummary = store.summary()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        return topology
    }

    func requestAccessibilityPermission() {
        accessibility.requestTrustPrompt()
        statusMessage = "请在系统设置中开启 DisplayRecall 的辅助功能权限，App 会自动检测授权结果"
        refreshPermissionState()
        pollForAccessibilityPermission()
    }

    func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
        pollForAccessibilityPermission()
    }

    @discardableResult
    func saveCurrentLayout() -> Bool {
        guard phase == .idle else {
            statusMessage = "显示器或窗口仍在变化，请稍后再保存"
            return false
        }

        phase = .saving
        var succeeded = false
        do {
            let snapshot = try engine.captureSnapshot()
            try store.save(snapshot)
            snapshotSummary = store.summary()
            statusMessage = "已保存 \(snapshot.windows.count) 个窗口，后续调整会自动保存"
            succeeded = true
        } catch {
            statusMessage = error.localizedDescription
        }
        resetWindowTracking(in: refresh())
        phase = .idle
        return succeeded
    }

    func restoreManually(
        completion: (@MainActor (RestoreReport?) -> Void)? = nil
    ) {
        Task { [weak self] in
            guard let self else {
                completion?(nil)
                return
            }
            guard await self.waitUntilManualRestoreCanStart() else {
                completion?(nil)
                return
            }
            let report = await self.restoreNow(trigger: "手动恢复")
            completion?(report)
        }
    }

    func handleCommandURL(_ url: URL) {
        guard let request = DisplayRecallCommandRequest(url: url) else {
            logger.error("Rejected unsupported command URL")
            return
        }

        switch request.action {
        case .status:
            refresh()
            writeCommandStatus(
                request: request,
                state: .completed,
                message: statusMessage
            )
        case .save:
            let succeeded = saveCurrentLayout()
            writeCommandStatus(
                request: request,
                state: succeeded ? .completed : .failed,
                message: statusMessage
            )
        case .restore:
            writeCommandStatus(
                request: request,
                state: .pending,
                message: "已收到恢复命令，正在匹配窗口"
            )
            restoreManually { [weak self] report in
                guard let self else { return }
                self.writeCommandStatus(
                    request: request,
                    state: report == nil ? .failed : .completed,
                    message: self.statusMessage,
                    report: report
                )
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            statusMessage = "开机启动设置失败：\(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func revealDataFolder() {
        do {
            try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([store.fileURL])
        } catch {
            statusMessage = "无法打开数据目录：\(error.localizedDescription)"
        }
    }

    private func refreshPermissionState() {
        let wasGranted = permissionGranted
        permissionGranted = accessibility.isTrusted
        if permissionGranted, !wasGranted {
            statusMessage = "辅助功能权限已启用，可以保存或恢复布局"
        }
    }

    private func waitUntilManualRestoreCanStart() async -> Bool {
        for _ in 0..<240 {
            if phase.allowsManualRestore {
                return true
            }
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                statusMessage = "手动恢复已取消"
                return false
            }
        }
        statusMessage = "等待当前显示器恢复结束超时，请稍后再试"
        return false
    }

    private func writeCommandStatus(
        request: DisplayRecallCommandRequest,
        state: DisplayRecallCommandStatus.State,
        message: String,
        report: RestoreReport? = nil
    ) {
        let summary = store.summary()
        let status = DisplayRecallCommandStatus(
            requestID: request.requestID,
            command: request.action,
            state: state,
            message: message,
            updatedAt: Date(),
            permissionGranted: permissionGranted,
            hasExternalDisplay: hasExternalDisplay,
            savedWindowCount: summary?.windowCount,
            savedAt: summary?.savedAt,
            externalDisplayName: summary?.externalDisplayName,
            matchedWindowCount: report?.matchedWindowCount,
            restoredWindowCount: report?.restoredWindowCount,
            failedWindowCount: report?.failedWindowCount
        )
        do {
            try commandStatusStore.save(status)
        } catch {
            logger.error("Unable to save command status: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func pollForAccessibilityPermission() {
        permissionPollingTask?.cancel()
        permissionPollingTask = Task { [weak self] in
            for _ in 0..<120 {
                if Task.isCancelled { return }
                guard let self else { return }
                self.refreshPermissionState()
                if self.permissionGranted { return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func startTopologyWatch() {
        topologyWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.phase == .idle else { continue }

                let topology = self.displayInventory.capture()
                if topology.signature != self.observedTopologySignature {
                    self.displayConfigurationChanged(reason: "显示器配置变化")
                } else {
                    self.saveWindowChanges(in: topology)
                }
            }
        }
    }

    private func resetWindowTracking(in topology: DisplayTopology) {
        layoutChanges.reset(
            to: topology.hasExternalDisplay && accessibility.isTrusted
                ? accessibility.onScreenWindowFrames() : [:]
        )
    }

    private func saveWindowChanges(in topology: DisplayTopology) {
        guard topology.hasExternalDisplay, accessibility.isTrusted else {
            layoutChanges.reset()
            return
        }

        let changedIDs = layoutChanges.sample(
            accessibility.onScreenWindowFrames(),
            isDragging: NSEvent.pressedMouseButtons != 0
        )
        guard !changedIDs.isEmpty else { return }

        do {
            let previous = try store.load()
            let snapshot: LayoutSnapshot
            if let previous {
                guard previous.schemaVersion == LayoutSnapshot.currentSchemaVersion else {
                    throw DisplayRecallError.incompatibleSnapshot
                }
                let changes = try engine.captureSnapshot(in: topology, windowIDs: changedIDs)
                snapshot = previous.updatingWindows(from: changes)
            } else {
                snapshot = try engine.captureSnapshot(in: topology)
            }
            try store.save(snapshot)
            snapshotSummary = store.summary()
            statusMessage = "已自动保存窗口调整"
        } catch DisplayRecallError.noWindows {
            // WindowServer also reports panels and other unsupported windows.
        } catch DisplayRecallError.displayConfigurationChanged {
            displayConfigurationChanged(reason: "显示器配置变化")
        } catch {
            statusMessage = "自动保存失败：\(error.localizedDescription)"
        }
    }

    private func displayConfigurationChanged(reason: String, force: Bool = false) {
        guard phase == .idle,
              force || displayInventory.capture().signature != observedTopologySignature else { return }

        phase = .settling
        layoutChanges.reset()
        statusMessage = "\(reason)，正在等待系统窗口坐标稳定"
        settleTask = Task { [weak self] in
            guard let self else { return }
            var previousSignature: String?
            var stableSamples = 0

            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }

                let topology = self.displayInventory.capture()
                stableSamples = topology.signature == previousSignature ? stableSamples + 1 : 0
                previousSignature = topology.signature
                guard stableSamples >= 3 else { continue }

                let changed = topology.signature != self.observedTopologySignature
                self.observedTopologySignature = topology.signature
                self.topologySummary = topology.summary
                self.hasExternalDisplay = topology.hasExternalDisplay
                if topology.hasExternalDisplay, self.autoRestore, changed || force {
                    await self.restoreNow(trigger: reason)
                } else {
                    self.resetWindowTracking(in: topology)
                    self.phase = .idle
                    self.statusMessage = topology.hasExternalDisplay
                        ? "等待窗口调整"
                        : "外接显示器已断开，已保留双屏布局"
                }
                return
            }

            self.refresh()
            self.phase = .idle
            self.statusMessage = "显示器配置仍在变化，等待下次检测"
        }
    }

    @discardableResult
    private func restoreNow(trigger: String) async -> RestoreReport? {
        guard phase != .restoring else {
            return nil
        }

        let topology = refresh()
        guard permissionGranted else {
            statusMessage = DisplayRecallError.accessibilityPermissionRequired.localizedDescription
            phase = .idle
            return nil
        }
        guard hasExternalDisplay else {
            statusMessage = DisplayRecallError.externalDisplayRequired.localizedDescription
            phase = .idle
            return nil
        }

        defer {
            let current = refresh()
            if current.signature == topology.signature {
                resetWindowTracking(in: current)
            }
            phase = .idle
        }

        do {
            guard let snapshot = try store.load() else {
                throw DisplayRecallError.noSnapshot
            }
            phase = .restoring
            let usesReplacement = topology.usesReplacementExternalDisplay(
                comparedTo: snapshot.displays
            )
            if usesReplacement {
                statusMessage = "\(trigger)：检测到另一台外接显示器，正在等待窗口稳定"
                logger.notice("Replacement external display detected; using delayed multi-pass restore")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            } else {
                statusMessage = "\(trigger)：正在匹配窗口"
            }

            let maximumPasses = usesReplacement ? 3 : 1
            var latestReport: RestoreReport?
            var restoredWindowIDs: Set<UUID> = []
            for pass in 0..<maximumPasses {
                if pass > 0 {
                    statusMessage = "\(trigger)：正在执行第 \(pass + 1) 次恢复校正"
                    let delay: UInt64 = pass == 1 ? 900_000_000 : 1_800_000_000
                    try? await Task.sleep(nanoseconds: delay)
                }

                let report = try await engine.restore(snapshot, in: topology, alreadyRestored: restoredWindowIDs)
                latestReport = report
                restoredWindowIDs = report.restoredWindowIDs
                logger.notice(
                    "Restore pass \(pass + 1): matched=\(report.matchedWindowCount), restored=\(report.restoredWindowCount), failed=\(report.failedWindowCount)"
                )
                // During a display replacement, applications can republish their AX
                // windows at different times. A partial match with no write failures is
                // still partial and must not end the immediate correction passes.
                if ImmediateRestorePassPolicy.shouldStop(
                    usesReplacementDisplay: usesReplacement,
                    report: report
                ) {
                    break
                }
            }

            guard let report = latestReport else {
                throw DisplayRecallError.noWindows
            }
            let prefix = usesReplacement ? "已跨显示器恢复" : "已恢复"
            statusMessage = "\(prefix) \(report.restoredWindowCount)/\(report.savedWindowCount) 个窗口，匹配到 \(report.matchedWindowCount) 个"
            if report.failedWindowCount > 0 {
                statusMessage += "，\(report.failedWindowCount) 个窗口被应用拒绝或位置受限"
            }
            return report
        } catch {
            statusMessage = error.localizedDescription
            return nil
        }
    }
}
