import AppKit
import Foundation
import OSLog

enum DisplayRecallError: LocalizedError {
    case accessibilityPermissionRequired
    case externalDisplayRequired
    case noWindows
    case noSnapshot
    case incompatibleSnapshot
    case displayConfigurationChanged

    var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired:
            return "请先授予辅助功能权限"
        case .externalDisplayRequired:
            return "请先连接一台外接显示器"
        case .noWindows:
            return "没有找到可保存的普通窗口"
        case .noSnapshot:
            return "还没有保存过布局"
        case .incompatibleSnapshot:
            return "保存的布局版本不受支持"
        case .displayConfigurationChanged:
            return "显示器配置已变化"
        }
    }
}

struct RestoreReport: Equatable {
    var savedWindowCount: Int
    var matchedWindowCount: Int
    var restoredWindowCount: Int
    var failedWindowCount: Int
    var restoredWindowIDs: Set<UUID> = []

    var needsAutomaticRetry: Bool {
        restoredWindowCount < savedWindowCount || failedWindowCount > 0
    }
}

enum SizeConstraintRefreshPolicy {
    static func shouldRefresh(
        actual: CGRect,
        target: CGRect,
        displayFrame: CGRect,
        orientationChanged: Bool = false
    ) -> Bool {
        let targetIsFullHeight = target.height >= displayFrame.height - 32
        let targetRemainsTooShort = actual.height < target.height - 32
        return targetRemainsTooShort && (targetIsFullHeight || orientationChanged)
    }
}

enum PostZoomFrameRecoveryPolicy {
    static let initialSettleNanoseconds: UInt64 = 900_000_000
    static let deferredReapplyNanoseconds: UInt64 = 2_000_000_000
    static let verificationNanoseconds: UInt64 = 250_000_000

    static func needsDeferredReapply(actual: CGRect, target: CGRect) -> Bool {
        abs(actual.minX - target.minX) > 32 ||
            abs(actual.minY - target.minY) > 32 ||
            abs(actual.width - target.width) > 32 ||
            abs(actual.height - target.height) > 32
    }
}

enum AppConstrainedFramePolicy {
    private static let sizeTolerance: CGFloat = 5
    private static let edgeTolerance: CGFloat = 32

    static func accommodatedFrame(
        actual: CGRect,
        requested: CGRect,
        displayFrame: CGRect
    ) -> CGRect? {
        let appExpandedWidth = actual.width > requested.width + sizeTolerance
        let appExpandedHeight = actual.height > requested.height + sizeTolerance
        guard appExpandedWidth || appExpandedHeight,
              actual.width <= displayFrame.width + sizeTolerance,
              actual.height <= displayFrame.height + sizeTolerance else {
            return nil
        }

        let origin = CGPoint(
            x: accommodatedOrigin(
                requestedMin: requested.minX,
                requestedMax: requested.maxX,
                requestedMid: requested.midX,
                actualLength: actual.width,
                displayMin: displayFrame.minX,
                displayMax: displayFrame.maxX
            ),
            y: accommodatedOrigin(
                requestedMin: requested.minY,
                requestedMax: requested.maxY,
                requestedMid: requested.midY,
                actualLength: actual.height,
                displayMin: displayFrame.minY,
                displayMax: displayFrame.maxY
            )
        )
        let accommodated = CGRect(origin: origin, size: actual.size)
        return isContained(accommodated, in: displayFrame) ? accommodated : nil
    }

    static func isContained(
        _ frame: CGRect,
        in displayFrame: CGRect,
        tolerance: CGFloat = 5
    ) -> Bool {
        frame.minX >= displayFrame.minX - tolerance &&
            frame.minY >= displayFrame.minY - tolerance &&
            frame.maxX <= displayFrame.maxX + tolerance &&
            frame.maxY <= displayFrame.maxY + tolerance
    }

    private static func accommodatedOrigin(
        requestedMin: CGFloat,
        requestedMax: CGFloat,
        requestedMid: CGFloat,
        actualLength: CGFloat,
        displayMin: CGFloat,
        displayMax: CGFloat
    ) -> CGFloat {
        if abs(requestedMax - displayMax) <= edgeTolerance {
            return displayMax - actualLength
        }
        if abs(requestedMin - displayMin) <= edgeTolerance {
            return displayMin
        }

        let centered = requestedMid - actualLength / 2
        return min(max(centered, displayMin), displayMax - actualLength)
    }
}

@MainActor
final class RestoreEngine {
    private struct PendingVerification {
        var savedID: UUID
        var element: AXUIElement
        var target: CGRect
        var targetDisplayFrame: CGRect
        var bundleIdentifier: String
        var ordinal: Int
        var orientationChanged: Bool
    }

    private let accessibility: AccessibilityClient
    private let displays: DisplayInventory
    private let bundleIdentifier: String
    private let logger = Logger(subsystem: "com.zomeelee.DisplayRecall", category: "Restore")

    init(
        accessibility: AccessibilityClient,
        displays: DisplayInventory,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.zomeelee.DisplayRecall"
    ) {
        self.accessibility = accessibility
        self.displays = displays
        self.bundleIdentifier = bundleIdentifier
    }

    func captureSnapshot(
        in expectedTopology: DisplayTopology? = nil,
        windowIDs: Set<UInt32>? = nil
    ) throws -> LayoutSnapshot {
        guard accessibility.isTrusted else {
            throw DisplayRecallError.accessibilityPermissionRequired
        }

        let topology = displays.capture()
        if let expectedTopology, topology.signature != expectedTopology.signature {
            throw DisplayRecallError.displayConfigurationChanged
        }
        guard topology.hasExternalDisplay else {
            throw DisplayRecallError.externalDisplayRequired
        }

        let liveWindows = accessibility.enumerateWindows(
            excludingBundleIdentifier: bundleIdentifier,
            includingWindowIDs: windowIDs
        )
        var savedWindows: [SavedWindow] = []

        for window in liveWindows {
            if let windowIDs {
                guard let id = window.matchKey.runtimeWindowID, windowIDs.contains(id) else { continue }
            }
            guard let display = topology.display(containing: window.frame) else {
                continue
            }
            savedWindows.append(
                SavedWindow(
                    id: UUID(),
                    appName: window.appName,
                    matchKey: window.matchKey,
                    displaySlot: display.slot,
                    normalizedFrame: LayoutMapper.normalize(window.frame, in: display.axVisibleFrame),
                    sourceFrame: RectRecord(window.frame)
                )
            )
        }

        guard !savedWindows.isEmpty else {
            throw DisplayRecallError.noWindows
        }
        try checkTopology(topology)

        let savedDisplays = topology.displays.map {
            SavedDisplay(
                slot: $0.slot,
                name: $0.name,
                visibleFrame: RectRecord($0.axVisibleFrame),
                rotation: $0.rotation
            )
        }

        return LayoutSnapshot(
            schemaVersion: LayoutSnapshot.currentSchemaVersion,
            savedAt: Date(),
            topologySignature: topology.signature,
            displays: savedDisplays,
            windows: savedWindows
        )
    }

    func restore(
        _ snapshot: LayoutSnapshot,
        in topology: DisplayTopology,
        alreadyRestored: Set<UUID>
    ) async throws -> RestoreReport {
        guard accessibility.isTrusted else {
            throw DisplayRecallError.accessibilityPermissionRequired
        }
        guard snapshot.schemaVersion == LayoutSnapshot.currentSchemaVersion else {
            throw DisplayRecallError.incompatibleSnapshot
        }

        try checkTopology(topology)
        guard topology.hasExternalDisplay else {
            throw DisplayRecallError.externalDisplayRequired
        }

        let savedBundleIdentifiers = Set(
            snapshot.windows.map { $0.matchKey.bundleIdentifier }
        )
        let liveWindows = accessibility.enumerateWindows(
            excludingBundleIdentifier: bundleIdentifier,
            includingBundleIdentifiers: savedBundleIdentifiers
        )
        let pairs = WindowMatcher.match(
            saved: snapshot.windows,
            liveKeys: liveWindows.map(\.matchKey)
        )
        try checkTopology(topology)
        let matchedSavedIndices = Set(pairs.map(\.savedIndex))
        if matchedSavedIndices.count < snapshot.windows.count {
            let unmatched = snapshot.windows.indices
                .filter { !matchedSavedIndices.contains($0) }
                .prefix(12)
                .map {
                    let key = snapshot.windows[$0].matchKey
                    return "\(key.bundleIdentifier)#\(key.ordinal)"
                }
                .joined(separator: ", ")
            logger.notice(
                "Unmatched saved windows (\(snapshot.windows.count - matchedSavedIndices.count)): \(unmatched, privacy: .public)"
            )
        }

        var pending: [PendingVerification] = []
        var failed = 0

        for pair in pairs {
            let savedWindow = snapshot.windows[pair.savedIndex]
            guard !alreadyRestored.contains(savedWindow.id) else { continue }
            let liveWindow = liveWindows[pair.liveIndex]
            guard let targetDisplay = topology.targetDisplay(for: savedWindow.displaySlot) else {
                failed += 1
                continue
            }
            let sourceDisplay = snapshot.displays.first {
                $0.slot == savedWindow.displaySlot
            }
            let sourceVisibleFrame = sourceDisplay?.visibleFrame.cgRect
            let orientationChanged = LayoutMapper.requiresAxisSwap(
                from: sourceVisibleFrame,
                to: targetDisplay.axVisibleFrame
            )

            let targetFrame = LayoutMapper.map(
                savedWindow.normalizedFrame,
                from: sourceVisibleFrame,
                to: targetDisplay.axVisibleFrame
            )
            if !accessibility.unzoomIfNeeded(liveWindow.element) {
                logger.notice(
                    "Unable to clear zoom state for \(savedWindow.matchKey.bundleIdentifier, privacy: .public) ordinal=\(savedWindow.matchKey.ordinal); continuing with direct frame restore"
                )
            }
            if accessibility.setFrame(targetFrame, for: liveWindow.element) {
                pending.append(
                    PendingVerification(
                        savedID: savedWindow.id,
                        element: liveWindow.element,
                        target: targetFrame,
                        targetDisplayFrame: targetDisplay.axVisibleFrame,
                        bundleIdentifier: savedWindow.matchKey.bundleIdentifier,
                        ordinal: savedWindow.matchKey.ordinal,
                        orientationChanged: orientationChanged
                    )
                )
            } else {
                logger.error(
                    "Initial frame write rejected by \(savedWindow.matchKey.bundleIdentifier, privacy: .public) ordinal=\(savedWindow.matchKey.ordinal)"
                )
                failed += 1
            }
        }

        try await waitForFrameUpdate(250_000_000, in: topology)

        var restored = alreadyRestored
        for item in pending {
            if let actual = accessibility.frame(of: item.element),
               isAcceptableRestoredFrame(actual, item: item) {
                restored.insert(item.savedID)
                continue
            }

            // A size write made while WindowServer still associates the window with the
            // previous display is capped to that display's visible height. Move first,
            // wait for screen reassociation, then resize and pin the origin again.
            let movedToTargetDisplay = accessibility.setPosition(item.target.origin, for: item.element)
            if movedToTargetDisplay {
                try await waitForFrameUpdate(350_000_000, in: topology)
            }
            let resizedOnTargetDisplay = accessibility.setSize(item.target.size, for: item.element)
            let finalPositionSucceeded = accessibility.setPosition(item.target.origin, for: item.element)
            let retrySucceeded = movedToTargetDisplay && resizedOnTargetDisplay && finalPositionSucceeded
            if retrySucceeded {
                try await waitForFrameUpdate(180_000_000, in: topology)
            }

            if retrySucceeded,
               let actual = accessibility.frame(of: item.element),
               isAcceptableRestoredFrame(actual, item: item, tolerance: 32) {
                restored.insert(item.savedID)
                continue
            }

            if let actual = accessibility.frame(of: item.element),
               SizeConstraintRefreshPolicy.shouldRefresh(
                   actual: actual,
                   target: item.target,
                   displayFrame: item.targetDisplayFrame,
                   orientationChanged: item.orientationChanged
               ),
               accessibility.refreshSizeConstraintByZooming(item.element) {
                logger.notice(
                    "Refreshing target-display size constraint for \(item.bundleIdentifier, privacy: .public) ordinal=\(item.ordinal)"
                )
                try await waitForFrameUpdate(
                    PostZoomFrameRecoveryPolicy.initialSettleNanoseconds, in: topology
                )
                let resizedAfterZoom = accessibility.setSize(item.target.size, for: item.element)
                let positionedAfterZoom = accessibility.setPosition(item.target.origin, for: item.element)
                if resizedAfterZoom, positionedAfterZoom {
                    try await waitForFrameUpdate(180_000_000, in: topology)
                }

                if resizedAfterZoom,
                   positionedAfterZoom,
                   let refreshedFrame = accessibility.frame(of: item.element),
                   isAcceptableRestoredFrame(refreshedFrame, item: item, tolerance: 32) {
                    restored.insert(item.savedID)
                    continue
                }

                // Chromium can finish the native Zoom animation after accepting the
                // first AXSize write, leaving a half-screen target at full display width.
                // Once the animation is fully settled, a normal size/position write
                // releases that state and also forces the renderer to reflow its content.
                if let actualAfterZoom = accessibility.frame(of: item.element),
                   PostZoomFrameRecoveryPolicy.needsDeferredReapply(
                       actual: actualAfterZoom,
                       target: item.target
                   ) {
                    logger.notice(
                        "Zoom left a stale frame for \(item.bundleIdentifier, privacy: .public) ordinal=\(item.ordinal); scheduling deferred frame reapply"
                    )
                    try await waitForFrameUpdate(
                        PostZoomFrameRecoveryPolicy.deferredReapplyNanoseconds, in: topology
                    )
                    let resizedAfterSettle = accessibility.setSize(
                        item.target.size,
                        for: item.element
                    )
                    let positionedAfterSettle = accessibility.setPosition(
                        item.target.origin,
                        for: item.element
                    )
                    if resizedAfterSettle, positionedAfterSettle {
                        try await waitForFrameUpdate(
                            PostZoomFrameRecoveryPolicy.verificationNanoseconds, in: topology
                        )
                    }

                    if resizedAfterSettle,
                       positionedAfterSettle,
                       let settledFrame = accessibility.frame(of: item.element),
                       isAcceptableRestoredFrame(settledFrame, item: item, tolerance: 32) {
                        restored.insert(item.savedID)
                        continue
                    }
                }
            }

            if let actual = accessibility.frame(of: item.element),
               let accommodated = AppConstrainedFramePolicy.accommodatedFrame(
                   actual: actual,
                   requested: item.target,
                   displayFrame: item.targetDisplayFrame
               ),
               accessibility.setPosition(accommodated.origin, for: item.element) {
                try await waitForFrameUpdate(180_000_000, in: topology)
                if let finalFrame = accessibility.frame(of: item.element),
                   approximatelyEqual(finalFrame, accommodated, tolerance: 8),
                   AppConstrainedFramePolicy.isContained(
                       finalFrame,
                       in: item.targetDisplayFrame
                   ) {
                    logger.notice(
                        "Accommodated app-constrained frame for \(item.bundleIdentifier, privacy: .public) ordinal=\(item.ordinal); requested=\(String(describing: item.target), privacy: .public); final=\(String(describing: finalFrame), privacy: .public)"
                    )
                    restored.insert(item.savedID)
                    continue
                }
            }

            let actualDescription = accessibility.frame(of: item.element)
                .map { String(describing: $0) } ?? "unavailable"
            logger.error(
                "Frame verification failed for \(item.bundleIdentifier, privacy: .public) ordinal=\(item.ordinal); target=\(String(describing: item.target), privacy: .public); actual=\(actualDescription, privacy: .public)"
            )
            failed += 1
        }

        return RestoreReport(
            savedWindowCount: snapshot.windows.count,
            matchedWindowCount: alreadyRestored.union(pairs.map { snapshot.windows[$0.savedIndex].id }).count,
            restoredWindowCount: restored.count,
            failedWindowCount: failed,
            restoredWindowIDs: restored
        )
    }

    private func checkTopology(_ topology: DisplayTopology) throws {
        guard displays.capture().signature == topology.signature else {
            throw DisplayRecallError.displayConfigurationChanged
        }
    }

    private func waitForFrameUpdate(_ nanoseconds: UInt64, in topology: DisplayTopology) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
        try checkTopology(topology)
    }

    private func isAcceptableRestoredFrame(
        _ actual: CGRect,
        item: PendingVerification,
        tolerance: CGFloat = 5
    ) -> Bool {
        approximatelyEqual(actual, item.target, tolerance: tolerance) &&
            AppConstrainedFramePolicy.isContained(
                actual,
                in: item.targetDisplayFrame
            )
    }

    private func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 5) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance &&
            abs(lhs.minY - rhs.minY) <= tolerance &&
            abs(lhs.width - rhs.width) <= tolerance &&
            abs(lhs.height - rhs.height) <= tolerance
    }

}
