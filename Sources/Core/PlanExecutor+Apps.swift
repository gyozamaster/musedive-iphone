import Foundation
import CoreGraphics

/// How a plan gets to an app: the Home Screen, then its search.
extension PlanExecutor {
    /// To the Home Screen, by the swipe up from the bottom edge unless it already shows; returns it as read at rest.
    func goHome() async throws -> ScreenReading {
        let first = try await look()
        if ScreenRules.isHomeScreen(first.hits) { trace?("home: already there"); return first }
        let size = calibration.screen
        for (index, stroke) in tuning.homeSpeeds.enumerated() {
            try await park(at: CGPoint(x: size.width / 2, y: size.height))
            try await command("move 0 \(tuning.edgePush) \(PointerCalibration.speed)")
            // Allow AssistiveTouch to reach the bottom edge before pressing the button.
            await clock.sleep(0.12)
            let units = Int(tuning.homeStroke * size.height / (calibration.gainY * stroke.gain))
            try await command("flick 0 \(-units) \(stroke.speed)")
            try await rest()
            // Retry a missed stroke promptly. Keep the full transition budget on the last attempt.
            let budget = index + 1 < tuning.homeSpeeds.count ? 1.0 : 3.5
            let home = try await comesToShow(within: budget, lead: 0.5) { ScreenRules.isHomeScreen($0.hits) }
            trace?("home: stroke \(units)@\(stroke.speed) reached=\(home != nil)")
            if let home { return home }
        }
        throw Stop(reason: .homeNotReached)
    }

    /// Opens an app through the Home Screen's search; returns the app's first screen at rest.
    func open(_ names: [String]) async throws -> ScreenReading {
        guard let query = PlanText.searchQuery(for: names) else { throw Stop(reason: .appNotFound) }
        let home = try await goHome()
        var screen = try await search(over: home)
        try await command("type \(query)")
        var hit = ScreenRules.AppHit.absent
        for attempt in 0..<tuning.resultLooks {
            if attempt > 0 { await clock.sleep(0.5) }
            screen = try await look()
            guard ScreenRules.spotlight(screen.hits) != .closed else {
                trace?("open: look \(attempt) search closed, rows " + ScreenRules.resultsSummary(screen.hits, names: names))
                _ = try? await goHome()
                throw Stop(reason: .searchNotOpened)
            }
            hit = appHit(screen, names)
            trace?("open: look \(attempt) search=\(ScreenRules.spotlight(screen.hits)) hit=\(Self.kind(hit)) others=\(screen.others)")
            if hit != .absent { break }
            if attempt == tuning.resultLooks - 1 { trace?("open: rows " + ScreenRules.resultsSummary(screen.hits, names: names)) }
        }
        switch hit {
        case .absent, .webOnly:
            if hit == .webOnly { trace?("open: rows " + ScreenRules.resultsSummary(screen.hits, names: names)) }
            // Leave the search and what was typed into it behind rather than on the screen.
            _ = try? await goHome()
            throw Stop(reason: .appNotFound)
        case .listed(let row):
            try mustNotBeRisky(row, on: screen)
            try await click(row, seenOn: screen.grid, labels: names, within: tuning.tapRegion)
            let arrival = try await afterAction(lead: tuning.launchLead, timeout: 4)
            guard appCameUp(arrival, from: home) else { throw Stop(reason: .appNotOpened) }
            return arrival
        case .topHit(let card):
            try mustNotBeRisky(card, on: screen)
            try await command("key enter")
            switch try await afterReturn(names, from: home, typed: screen) {
            case .appUp(let arrival): return arrival
            case .unclear: throw Stop(reason: .appNotOpened)
            case .committed(let search):
                // With a Japanese or Chinese input source the first Return only commits the letters and the second
                // opens the Top Hit.
                if case .topHit(let card) = appHit(search, names) { try mustNotBeRisky(card, on: search) }
                try await command("key enter")
                guard case .appUp(let arrival) = try await afterReturn(names, from: home, typed: search) else {
                    throw Stop(reason: .appNotOpened)
                }
                return arrival
            }
        }
    }

    /// Brings the search up with its shortcut and returns it only when it surely is up: the letters typed next go
    /// to whatever has the keyboard.
    private func search(over home: ScreenReading) async throws -> ScreenReading {
        for attempt in 0..<2 {
            try await command("key cmd+space")
            let shown = try await comesToShow(within: 2.5) { self.isSearch($0, over: home) }
            trace?("open: search after shortcut \(attempt): \(shown != nil)")
            if let shown { return shown }
            // The shortcut is sometimes dropped. It goes once more only from the Home Screen: anywhere else it
            // could close a search that did open.
            guard attempt == 0, ScreenRules.isHomeScreen(try await look().hits) else { break }
        }
        throw Stop(reason: .searchNotOpened)
    }

    /// A header of the search alone could be any app's text; the search also replaces the whole picture of the Home Screen.
    private func isSearch(_ reading: ScreenReading, over home: ScreenReading) -> Bool {
        ScreenRules.spotlight(reading.hits) != .closed && share(home, reading) > tuning.searchCovers
    }

    private enum AfterReturn { case appUp(ScreenReading), committed(ScreenReading), unclear }

    /// What Return did, judged on screens at rest only: a single odd reading while the results redraw must neither
    /// pass for the app nor end the run. `typed` is the search as it was before the key.
    ///
    /// The same Top Hit with the letters committed (the field and the keyboard's candidates changed) means the key
    /// went to the input source, and Return may go again. The same Top Hit with nothing changed means the app is
    /// only slow to appear: it is waited for, because a second Return would act inside it.
    private func afterReturn(_ names: [String], from home: ScreenReading, typed: ScreenReading) async throws -> AfterReturn {
        await clock.sleep(tuning.launchLead)
        let until = clock.now + 4
        repeat {
            let screen = try await look()
            let hit = appHit(screen, names), keys = share(typed, screen, band: tuning.candidateBand)
            trace?("open: return -> search=\(ScreenRules.spotlight(screen.hits)) home=\(ScreenRules.isHomeScreen(screen.hits)) "
                   + "hit=\(Self.kind(hit)) keys=\(String(format: "%.3f", keys))")
            if appCameUp(screen, from: home) { return .appUp(screen) }
            if case .topHit = hit, keys > tuning.nothingHappened { return .committed(screen) }
        } while clock.now < until
        return .unclear
    }

    /// Where the app is in the search results. Return opens the first card of the Top Hit row, whatever it is, so the
    /// name only counts as the Top Hit when no other text precedes it on its row.
    private func appHit(_ screen: ScreenReading, _ names: [String]) -> ScreenRules.AppHit {
        let hit = ScreenRules.appHit(screen.hits, names: names)
        guard case .topHit(let rect) = hit else { return hit }
        return screen.hits.contains { $0.rect == rect && $0.rowLead == 0 } ? hit : .absent
    }

    private static func kind(_ hit: ScreenRules.AppHit) -> String {
        switch hit {
        case .topHit: "topHit"
        case .listed: "listed"
        case .webOnly: "webOnly"
        case .absent: "absent"
        }
    }

    /// Something other than the search and the Home Screen is up. The Home Screen is told by one small word, which
    /// a reading can miss, so the picture has to differ from it as well.
    private func appCameUp(_ reading: ScreenReading, from home: ScreenReading) -> Bool {
        ScreenRules.spotlight(reading.hits) == .closed && !ScreenRules.isHomeScreen(reading.hits)
            && share(home, reading) > tuning.pageTurned
    }
}
