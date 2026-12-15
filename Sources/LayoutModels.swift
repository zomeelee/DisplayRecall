import Foundation

struct RectRecord: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.size.width
        height = rect.size.height
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

struct NormalizedFrame: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

enum DisplayRole: String, Codable, Sendable {
    case builtIn
    case external
}

struct DisplaySlot: Codable, Equatable, Hashable, Sendable {
    var role: DisplayRole
    var index: Int
    var exactUUID: String?
}

struct SavedDisplay: Codable, Equatable, Sendable {
    var slot: DisplaySlot
    var name: String
    var visibleFrame: RectRecord
    var rotation: Double
}

struct WindowMatchKey: Codable, Equatable, Sendable {
    var bundleIdentifier: String
    var identifier: String?
    var titleHash: String?
    var documentHash: String?
    var role: String
    var subrole: String?
    var ordinal: Int
    var runtimeOwnerPID: Int32? = nil
    var runtimeWindowID: UInt32? = nil
}

struct SavedWindow: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var appName: String
    var matchKey: WindowMatchKey
    var displaySlot: DisplaySlot
    var normalizedFrame: NormalizedFrame
    var sourceFrame: RectRecord
}

struct LayoutSnapshot: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var savedAt: Date
    var topologySignature: String
    var displays: [SavedDisplay]
    var windows: [SavedWindow]

    static let currentSchemaVersion = 1

    func updatingWindows(from changes: LayoutSnapshot) -> LayoutSnapshot {
        var result = changes
        let matches = WindowMatcher.match(saved: windows, liveKeys: changes.windows.map(\.matchKey))
        let replacements = Dictionary(uniqueKeysWithValues: matches.map { ($0.savedIndex, $0.liveIndex) })
        let matchedLiveIndices = Set(matches.map(\.liveIndex))
        result.windows = []

        for (index, original) in windows.enumerated() {
            var window = original
            if let liveIndex = replacements[index] {
                window = changes.windows[liveIndex]
                window.id = original.id
                result.windows.append(window)
                continue
            }
            let source = displays.first { $0.slot == window.displaySlot }
            let target = changes.displays.first { $0.slot == window.displaySlot }
                ?? changes.displays.first { $0.slot.role == window.displaySlot.role && $0.slot.index == window.displaySlot.index }
            if let target {
                window.normalizedFrame = LayoutMapper.orientationAdjusted(
                    window.normalizedFrame,
                    from: source?.visibleFrame.cgRect,
                    to: target.visibleFrame.cgRect
                )
                window.displaySlot = target.slot
            } else if let source, !result.displays.contains(where: { $0.slot == source.slot }) {
                result.displays.append(source)
            }
            result.windows.append(window)
        }
        result.windows.append(contentsOf: changes.windows.enumerated().compactMap { index, window in
            matchedLiveIndices.contains(index) ? nil : window
        })
        return result
    }
}

struct SnapshotSummary: Equatable, Sendable {
    var savedAt: Date
    var windowCount: Int
    var externalDisplayName: String?
}
