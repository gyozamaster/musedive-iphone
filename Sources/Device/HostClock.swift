import CoreMedia
import Foundation
import os

/// Fixed event names only. Never log speech, commands, parameters, images or identifiers.
enum PilotPerformance {
    static let timeline = OSSignposter(subsystem: "com.neighbor.musedive", category: .pointsOfInterest)
}

/// The clock screen frames are stamped with.
@MainActor
final class HostClock: PilotClock {
    nonisolated static var seconds: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    var now: Double { Self.seconds }
    func sleep(_ seconds: Double) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
}
