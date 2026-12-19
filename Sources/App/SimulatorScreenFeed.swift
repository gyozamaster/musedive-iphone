#if targetEnvironment(simulator) && !LAB_PAD
import SwiftUI

// ScreenCaptureKit is absent from the iOS simulator SDK. Never report a usable frame or permit input.
@MainActor
final class ScreenFeed: ObservableObject, PilotEyes {
    @Published private(set) var isSharing = false
    let choosing = false, mayAsk = false, selectionPending = false, awaitingSelection = false
    let message = String(localized: "Screen sharing is off")
    let store = ScreenStore()
    var onUnsettled: ((String) -> Void)?
    var alive: Bool { false }
    var colour: ScreenStore.Colour? { nil }

    func start() {}
    func stop() async {}
    func want(_ labels: Set<String>) {}
    func latest() -> ScreenReading? { nil }
    func reading(newerThan stamp: Double, timeout: Double) async -> ScreenReading? { nil }
    func settled(quiet: Double, timeout: Double) async -> ScreenReading? { nil }
    func colour(in rect: CGRect, newerThan stamp: Double, timeout: Double) async -> ScreenColour? { nil }
    func measureColour(in region: CGRect?) {}
    func waitForQuiet(after start: Double, verified: Bool = false, probe: Bool = false, anyFrame: Bool = false) async {}
    func watchMotion(_ on: Bool) {}
    var newestMotion: Double { 0 }
    var caretBlinks: Bool { false }
    func heldGrid() async -> ProbeLogic.Grid? { nil }
    func captureGrid(afterMove moved: Double, timeout: Double = 0.7) async -> (grid: ProbeLogic.Grid, frameAt: Double)? { nil }
    func captureSnapshot(maxDimension: CGFloat = 768, quality: CGFloat = 0.65,
                         includeImage: Bool = true, recognize: Bool = true,
                         onJPEG: (@Sendable (Data) -> Void)? = nil, timeout: Double = 3) async -> Snapshot? { nil }
    struct TextItem: Sendable {
        let text: String
        /// Normalized top-left coordinates (0...1).
        let rect: CGRect
    }

    struct Snapshot: Sendable {
        let jpeg: Data
        let pixelSize: CGSize
        let texts: [TextItem]
        let grid: ProbeLogic.Grid?
        let frameAt: Double
        let jpegSeconds, ocrSeconds: Double?
        let ocrCached: Bool
    }
}

struct ScreenStore {
    let newestFrame = 0.0
    struct Colour { let at, red, green: Double }
    func nearMisses(_ labels: Set<String>) -> [String] { [] }
}
#endif
