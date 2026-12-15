import XCTest
@testable import DisplayRecall

final class LayoutMapperTests: XCTestCase {
    func testAutomaticSavePreservesUnavailableWindowWhenDisplayRotates() {
        let oldSlot = DisplaySlot(role: .external, index: 0, exactUUID: "old")
        let newSlot = DisplaySlot(role: .external, index: 0, exactUUID: "new")
        let landscape = CGRect(x: 0, y: 0, width: 2000, height: 1000)
        let portrait = CGRect(x: 0, y: 0, width: 1000, height: 2000)
        let window = SavedWindow(
            id: UUID(),
            appName: "Example",
            matchKey: WindowMatchKey(
                bundleIdentifier: "example.test",
                identifier: nil,
                titleHash: nil,
                documentHash: nil,
                role: "AXWindow",
                subrole: nil,
                ordinal: 0
            ),
            displaySlot: oldSlot,
            normalizedFrame: NormalizedFrame(x: 0.5, y: 0, width: 0.5, height: 1),
            sourceFrame: RectRecord(CGRect(x: 1000, y: 0, width: 1000, height: 1000))
        )
        var moved = window
        moved.id = UUID()
        moved.displaySlot = newSlot
        moved.matchKey.bundleIdentifier = "example.moved"
        let old = LayoutSnapshot(
            schemaVersion: 1, savedAt: .distantPast, topologySignature: "old",
            displays: [SavedDisplay(slot: oldSlot, name: "Landscape", visibleFrame: RectRecord(landscape), rotation: 0)],
            windows: [window]
        )
        let changes = LayoutSnapshot(
            schemaVersion: 1, savedAt: Date(), topologySignature: "new",
            displays: [SavedDisplay(slot: newSlot, name: "Portrait", visibleFrame: RectRecord(portrait), rotation: 90)],
            windows: [moved]
        )

        let merged = old.updatingWindows(from: changes)

        XCTAssertEqual(merged.windows.map(\.id), [window.id, moved.id])
        XCTAssertEqual(merged.windows.first?.displaySlot, newSlot)
        XCTAssertEqual(merged.windows.first?.normalizedFrame, NormalizedFrame(x: 0, y: 0.5, width: 1, height: 0.5))
        XCTAssertEqual(merged.windows.last, moved)
    }

    func testMapsLayoutProportionallyToDifferentDisplaySize() {
        let sourceDisplay = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let sourceWindow = CGRect(x: 500, y: 0, width: 500, height: 800)
        let normalized = LayoutMapper.normalize(sourceWindow, in: sourceDisplay)

        let target = LayoutMapper.map(
            normalized,
            to: CGRect(x: 1500, y: 120, width: 2000, height: 1000)
        )

        XCTAssertEqual(target.origin.x, 2500, accuracy: 0.001)
        XCTAssertEqual(target.origin.y, 120, accuracy: 0.001)
        XCTAssertEqual(target.size.width, 1000, accuracy: 0.001)
        XCTAssertEqual(target.size.height, 1000, accuracy: 0.001)
    }

    func testClampsWindowToVisibleFrame() {
        let result = LayoutMapper.map(
            NormalizedFrame(x: -0.4, y: 0.9, width: 2.0, height: 0.5),
            to: CGRect(x: 100, y: 200, width: 800, height: 600)
        )

        XCTAssertEqual(result.minX, 100, accuracy: 0.001)
        XCTAssertEqual(result.width, 800, accuracy: 0.001)
        XCTAssertLessThanOrEqual(result.maxY, 800.001)
    }

    func testMapsLandscapeLeftHalfToPortraitTopHalf() {
        let result = LayoutMapper.map(
            NormalizedFrame(x: 0, y: 0, width: 0.5, height: 1),
            from: CGRect(x: 1440, y: -97, width: 1876, height: 1050),
            to: CGRect(x: 1440, y: -419, width: 1358, height: 2560)
        )

        XCTAssertEqual(result.minX, 1440, accuracy: 0.001)
        XCTAssertEqual(result.minY, -419, accuracy: 0.001)
        XCTAssertEqual(result.width, 1358, accuracy: 0.001)
        XCTAssertEqual(result.height, 1280, accuracy: 0.001)
    }

    func testMapsLandscapeRightHalfToPortraitBottomHalf() {
        let result = LayoutMapper.map(
            NormalizedFrame(x: 0.5, y: 0, width: 0.5, height: 1),
            from: CGRect(x: 1440, y: -97, width: 1876, height: 1050),
            to: CGRect(x: 1440, y: -419, width: 1358, height: 2560)
        )

        XCTAssertEqual(result.minX, 1440, accuracy: 0.001)
        XCTAssertEqual(result.minY, 861, accuracy: 0.001)
        XCTAssertEqual(result.width, 1358, accuracy: 0.001)
        XCTAssertEqual(result.height, 1280, accuracy: 0.001)
    }

    func testMapsPortraitTopHalfBackToLandscapeLeftHalf() {
        let result = LayoutMapper.map(
            NormalizedFrame(x: 0, y: 0, width: 1, height: 0.5),
            from: CGRect(x: 1440, y: -419, width: 1358, height: 2560),
            to: CGRect(x: 1440, y: -97, width: 1876, height: 1050)
        )

        XCTAssertEqual(result.minX, 1440, accuracy: 0.001)
        XCTAssertEqual(result.minY, -97, accuracy: 0.001)
        XCTAssertEqual(result.width, 938, accuracy: 0.001)
        XCTAssertEqual(result.height, 1050, accuracy: 0.001)
    }

    func testKeepsNormalizedAxesWhenOrientationDoesNotChange() {
        let result = LayoutMapper.map(
            NormalizedFrame(x: 0.5, y: 0, width: 0.5, height: 1),
            from: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            to: CGRect(x: 100, y: 200, width: 2560, height: 1440)
        )

        XCTAssertEqual(result.minX, 1380, accuracy: 0.001)
        XCTAssertEqual(result.minY, 200, accuracy: 0.001)
        XCTAssertEqual(result.width, 1280, accuracy: 0.001)
        XCTAssertEqual(result.height, 1440, accuracy: 0.001)
    }
}
