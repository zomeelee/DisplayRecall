import CoreGraphics
import XCTest
@testable import DisplayRecall

final class DisplayTopologyTests: XCTestCase {
    func testMapsSavedExternalSlotToReplacementExternalDisplay() {
        let builtIn = makeDisplay(
            id: 1,
            uuid: "built-in-current",
            role: .builtIn,
            slotIndex: 0,
            isMain: true
        )
        let replacement = makeDisplay(
            id: 2,
            uuid: "external-new",
            role: .external,
            slotIndex: 0,
            isMain: false
        )
        let topology = DisplayTopology(displays: [builtIn, replacement], signature: "test")

        let target = topology.targetDisplay(
            for: DisplaySlot(role: .external, index: 0, exactUUID: "external-old")
        )

        XCTAssertEqual(target?.uuid, "external-new")
        XCTAssertEqual(target?.role, .external)
    }

    func testPrefersExactDisplayWhenItIsStillConnected() {
        let firstExternal = makeDisplay(
            id: 2,
            uuid: "external-first",
            role: .external,
            slotIndex: 0,
            isMain: false
        )
        let exactExternal = makeDisplay(
            id: 3,
            uuid: "external-exact",
            role: .external,
            slotIndex: 1,
            isMain: false
        )
        let topology = DisplayTopology(
            displays: [firstExternal, exactExternal],
            signature: "test"
        )

        let target = topology.targetDisplay(
            for: DisplaySlot(role: .external, index: 0, exactUUID: "external-exact")
        )

        XCTAssertEqual(target?.runtimeID, 3)
    }

    func testDetectsReplacementExternalDisplay() {
        let replacement = makeDisplay(
            id: 2,
            uuid: "external-new",
            role: .external,
            slotIndex: 0,
            isMain: false
        )
        let topology = DisplayTopology(displays: [replacement], signature: "test")
        let savedDisplays = [
            SavedDisplay(
                slot: DisplaySlot(role: .external, index: 0, exactUUID: "external-old"),
                name: "Old display",
                visibleFrame: RectRecord(CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                rotation: 0
            )
        ]

        XCTAssertTrue(topology.usesReplacementExternalDisplay(comparedTo: savedDisplays))
    }

    func testDoesNotTreatSameExternalDisplayAsReplacement() {
        let external = makeDisplay(
            id: 2,
            uuid: "external-same",
            role: .external,
            slotIndex: 0,
            isMain: false
        )
        let topology = DisplayTopology(displays: [external], signature: "test")
        let savedDisplays = [
            SavedDisplay(
                slot: DisplaySlot(role: .external, index: 0, exactUUID: "external-same"),
                name: "Same display",
                visibleFrame: RectRecord(CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                rotation: 0
            )
        ]

        XCTAssertFalse(topology.usesReplacementExternalDisplay(comparedTo: savedDisplays))
    }

    func testAddsMenuBarSafeInsetWhenExternalVisibleFrameReportsFullFrame() {
        let result = DisplayFramePolicy.safeVisibleFrame(
            role: .external,
            frame: CGRect(x: 1200, y: -60, width: 2000, height: 1100),
            visibleFrame: CGRect(x: 1200, y: -60, width: 1960, height: 1100),
            minimumTopInset: 20
        )

        XCTAssertEqual(result.minY, -40, accuracy: 0.001)
        XCTAssertEqual(result.height, 1080, accuracy: 0.001)
    }

    func testKeepsExistingExternalTopInset() {
        let visibleFrame = CGRect(x: 1200, y: -40, width: 1960, height: 1080)
        let result = DisplayFramePolicy.safeVisibleFrame(
            role: .external,
            frame: CGRect(x: 1200, y: -60, width: 2000, height: 1100),
            visibleFrame: visibleFrame,
            minimumTopInset: 20
        )

        XCTAssertEqual(result, visibleFrame)
    }

    func testWindowAdjustmentIsSavedAfterMouseReleaseAndStableSamples() {
        var tracker = WindowLayoutChanges()
        let original = CGRect(x: 0, y: 0, width: 600, height: 450)
        let moved = original.offsetBy(dx: 70, dy: 20)
        tracker.reset(to: [1: original, 2: original])

        XCTAssertTrue(tracker.sample([1: moved, 2: original], isDragging: true).isEmpty)
        XCTAssertTrue(tracker.sample([1: moved, 2: original], isDragging: true).isEmpty)
        XCTAssertTrue(tracker.sample([1: moved, 2: original], isDragging: false).isEmpty)
        XCTAssertEqual(tracker.sample([1: moved, 2: original], isDragging: false), [1])
        XCTAssertTrue(tracker.sample([1: moved, 2: original], isDragging: false).isEmpty)
    }

    func testDisplayChangeClearsPendingWindowAdjustments() {
        var tracker = WindowLayoutChanges()
        let frame = CGRect(x: 0, y: 0, width: 600, height: 450)
        tracker.reset(to: [1: frame])
        XCTAssertTrue(tracker.sample([1: frame.offsetBy(dx: 70, dy: 20)], isDragging: false).isEmpty)

        tracker.reset(to: [1: frame])
        XCTAssertTrue(tracker.sample([1: frame], isDragging: false).isEmpty)
        XCTAssertTrue(tracker.sample([1: frame], isDragging: false).isEmpty)
    }

    func testReplacementDisplayImmediatePassContinuesForPartialResult() {
        let report = RestoreReport(
            savedWindowCount: 5,
            matchedWindowCount: 2,
            restoredWindowCount: 2,
            failedWindowCount: 0
        )

        XCTAssertFalse(
            ImmediateRestorePassPolicy.shouldStop(
                usesReplacementDisplay: true,
                report: report
            )
        )
    }

    func testReplacementDisplayImmediatePassStopsForCompleteResult() {
        let report = RestoreReport(
            savedWindowCount: 5,
            matchedWindowCount: 5,
            restoredWindowCount: 5,
            failedWindowCount: 0
        )

        XCTAssertTrue(
            ImmediateRestorePassPolicy.shouldStop(
                usesReplacementDisplay: true,
                report: report
            )
        )
    }

    func testSameDisplayManualRestoreKeepsSinglePassBehavior() {
        let report = RestoreReport(
            savedWindowCount: 5,
            matchedWindowCount: 2,
            restoredWindowCount: 2,
            failedWindowCount: 0
        )

        XCTAssertTrue(
            ImmediateRestorePassPolicy.shouldStop(
                usesReplacementDisplay: false,
                report: report
            )
        )
    }

    func testManualRestoreStartsOnlyWhenRestoreEngineIsAvailable() {
        XCTAssertTrue(AppModel.Phase.idle.allowsManualRestore)
        XCTAssertFalse(AppModel.Phase.settling.allowsManualRestore)
        XCTAssertFalse(AppModel.Phase.saving.allowsManualRestore)
        XCTAssertFalse(AppModel.Phase.restoring.allowsManualRestore)
    }

    func testRefreshesConstraintWhenFullHeightTargetRemainsTooShort() {
        XCTAssertTrue(
            SizeConstraintRefreshPolicy.shouldRefresh(
                actual: CGRect(x: 1200, y: -40, width: 979, height: 850),
                target: CGRect(x: 1200, y: -80, width: 979.5, height: 1000),
                displayFrame: CGRect(x: 1200, y: -80, width: 1959, height: 1000)
            )
        )
    }

    func testDoesNotZoomRefreshOrdinaryWindowHeight() {
        XCTAssertFalse(
            SizeConstraintRefreshPolicy.shouldRefresh(
                actual: CGRect(x: 1200, y: -20, width: 900, height: 650),
                target: CGRect(x: 1200, y: -50, width: 900, height: 700),
                displayFrame: CGRect(x: 1200, y: -80, width: 1960, height: 1000)
            )
        )
    }

    func testRefreshesConstraintForOrientationAdaptedHalfHeightWindow() {
        XCTAssertTrue(
            SizeConstraintRefreshPolicy.shouldRefresh(
                actual: CGRect(x: 1200, y: 1300, width: 1100, height: 800),
                target: CGRect(x: 1200, y: 1100, width: 1060, height: 1200),
                displayFrame: CGRect(x: 1200, y: -100, width: 1060, height: 2400),
                orientationChanged: true
            )
        )
    }

    func testDefersFrameReapplyWhenZoomLeavesHalfScreenWindowFullWidth() {
        XCTAssertTrue(
            PostZoomFrameRecoveryPolicy.needsDeferredReapply(
                actual: CGRect(x: 2180, y: -40, width: 1960, height: 1000),
                target: CGRect(x: 2180, y: -40, width: 980, height: 1000)
            )
        )
    }

    func testSkipsDeferredFrameReapplyWhenOnlyRoundingDiffers() {
        XCTAssertFalse(
            PostZoomFrameRecoveryPolicy.needsDeferredReapply(
                actual: CGRect(x: 2179, y: -40, width: 981, height: 1000),
                target: CGRect(x: 2180, y: -40, width: 980, height: 1000)
            )
        )
    }

    func testMovesExpandedRightAnchoredWindowAwayFromRightDock() {
        let displayFrame = CGRect(x: 1200, y: -40, width: 1960, height: 1000)
        let target = CGRect(x: 2180, y: -40, width: 980, height: 1000)
        let actual = CGRect(x: 2180, y: -40, width: 1040, height: 1000)

        let result = AppConstrainedFramePolicy.accommodatedFrame(
            actual: actual,
            requested: target,
            displayFrame: displayFrame
        )

        XCTAssertEqual(result, CGRect(x: 2120, y: -40, width: 1040, height: 1000))
        XCTAssertEqual(result?.maxX, displayFrame.maxX)
    }

    func testKeepsExpandedLeftAnchoredWindowAwayFromLeftDock() {
        let displayFrame = CGRect(x: 1240, y: -40, width: 1960, height: 1000)
        let target = CGRect(x: 1240, y: -40, width: 980, height: 1000)
        let actual = CGRect(x: 1240, y: -40, width: 1040, height: 1000)

        let result = AppConstrainedFramePolicy.accommodatedFrame(
            actual: actual,
            requested: target,
            displayFrame: displayFrame
        )

        XCTAssertEqual(result?.minX, displayFrame.minX)
        XCTAssertTrue(
            result.map { AppConstrainedFramePolicy.isContained($0, in: displayFrame) } ?? false
        )
    }

    func testMovesExpandedBottomAnchoredWindowAboveBottomDock() {
        let displayFrame = CGRect(x: 1200, y: -40, width: 2000, height: 960)
        let target = CGRect(x: 2200, y: 440, width: 1000, height: 480)
        let actual = CGRect(x: 2200, y: 440, width: 1000, height: 510)

        let result = AppConstrainedFramePolicy.accommodatedFrame(
            actual: actual,
            requested: target,
            displayFrame: displayFrame
        )

        XCTAssertEqual(result, CGRect(x: 2200, y: 410, width: 1000, height: 510))
        XCTAssertEqual(result?.maxY, displayFrame.maxY)
    }

    func testRejectsFrameThatStillExtendsBehindDock() {
        let displayFrame = CGRect(x: 1200, y: -40, width: 1960, height: 1000)
        let obscured = CGRect(x: 2180, y: -40, width: 1040, height: 1000)

        XCTAssertFalse(AppConstrainedFramePolicy.isContained(obscured, in: displayFrame))
    }

    private func makeDisplay(
        id: CGDirectDisplayID,
        uuid: String,
        role: DisplayRole,
        slotIndex: Int,
        isMain: Bool
    ) -> DisplayDescriptor {
        let frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        return DisplayDescriptor(
            runtimeID: id,
            uuid: uuid,
            name: uuid,
            role: role,
            slotIndex: slotIndex,
            isMain: isMain,
            vendorID: 0,
            modelID: 0,
            serialNumber: 0,
            rotation: 0,
            frame: frame,
            visibleFrame: frame,
            axFrame: frame,
            axVisibleFrame: frame
        )
    }
}
