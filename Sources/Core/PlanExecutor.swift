import Foundation
import CoreGraphics

/// What a run answers. Carries step numbers and reason codes only, never anything read from the screen.
struct RunReport: Sendable, Equatable {
    enum Outcome: String, Sendable { case verified, notVerified = "not_verified", blocked }
    enum Reason: String, Sendable {
        case ok, policy, cancelled, deadline, captureLost, inputFailed
        case homeNotReached, searchNotOpened, appNotFound, appNotOpened
        case labelNotFound, labelAmbiguous, pointerNotConfirmed, targetMoved, notSeen
        case noEffect, nothingChecked
    }
    struct StepResult: Sendable, Equatable { let index: Int; let reason: Reason; let seconds: Double }
    let outcome: Outcome
    let reason: Reason
    let failedStep: Int?
    let steps: [StepResult]

}

/// Runs a plan through the board's mouse and keyboard, checking every step on the screen before and after.
/// Anything it cannot confirm stops the run; nothing is clicked or typed on a guess, and "verified" is said only
/// when the last thing the plan did was seen to have had an effect.
@MainActor
final class PlanExecutor {
    struct Tuning: Sendable {
        /// Mouse units of the measured last move onto a target (about 35 pt). It must exceed the pointer's size on screen
        /// so that its old and new picture do not overlap; 27...63 works.
        var probeUnits = 45
        /// Half size (screen fractions) of the window in which the pointer is looked for around where it is expected.
        var pointerWindow = CGSize(width: 0.14, height: 0.08)
        var maxCorrections = 4
        /// Seconds the pointer stays put after a click (0.15 is the least that reliably registered as a tap).
        var tapGap = 0.2
        /// Share of the screen height the Home stroke covers. Shorter strokes open the App Switcher instead.
        var homeStroke = 0.86
        /// Try the short, fast Home stroke first. Keep the slower stroke for devices with different acceleration.
        var homeSpeeds: [(speed: Int, gain: Double)] = [(40, 2.2), (20, 1.25)]
        /// Units pushed down at the bottom edge before the Home stroke, so that it starts on the home bar.
        var edgePush = 90
        /// The back swipe: units to the right from the left edge, and its speed. A 40-speed stroke was too abrupt to register.
        var backStroke = (units: 300, speed: 20)
        /// Height (fraction) the back swipe starts at: in the navigation bar, where no list row can take it for a
        /// swipe on that row (mark as read, pin, delete).
        var backStrokeY = 0.105
        /// A list drag in units at speed 9 (about 140 pt of finger travel; momentum carries the list about half a screen).
        var scrollUnits = 180
        var maxBacks = 3
        var maxScrollsUp = 4
        var maxScrollsDown = 4
        /// Pages looked at below the first one before going back a screen: most labels a plan names are near the top.
        var scrollsBelowFold = 1
        /// Apps (folded names) in which a missing label is looked for on the screens behind the current one. Elsewhere a
        /// swipe from the left edge may act on whatever is under it, so there only the plan itself can ask for BACK.
        var backSafeApps: Set<String> = ["settings", "設定"]
        /// Looks at Spotlight (0.5 s apart) while the results have not replaced the suggestions yet.
        var resultLooks = 5
        /// Seconds an app may take to start appearing after Return or a click on it.
        var launchLead = 1.2
        /// Seconds a page may take to show a label before a gesture is spent on looking for it elsewhere.
        var loadTime = 2.5
        /// Seconds a result may take to appear (a page that loads its content after opening).
        var seeTimeout = 6.0
        /// Share of grid cells that may differ between the frame a label was found on and the frame it is clicked on.
        var screenChanged = 0.03
        /// Changed cells allowed in the rows around a label before it is clicked, away from the pointer.
        var strayCells = 2
        /// Share of cells that reader noise accounts for (0.001 measured); at or below it nothing happened.
        var nothingHappened = 0.004
        /// Share of cells that changes when a stroke moved the page. A drag against the end of a list leaves up to
        /// 0.007 behind (its scroll bar, the last of the bounce); a list that moved changes 0.37 and more.
        var strokeMoved = 0.03
        /// Share of cells that changes when a whole page is replaced rather than one row of it.
        var pageTurned = 0.10
        /// Share of cells that changes when the search covers the Home Screen (it blurs all of it and brings the keyboard).
        var searchCovers = 0.2
        /// How far down a notification banner reaches. Text above this line counts as part of the page only with the page under it.
        var bannerBand = PhoneCommand.bannerBand
        /// Where the search field and the keyboard's candidate bar are while the search is up.
        var candidateBand = 0.5...0.7
        /// Where a label may be clicked: clear of the status bar (recording indicator, Notification Centre) and the home bar.
        var tapRegion = CGRect(x: 0.02, y: 0.06, width: 0.96, height: 0.895)
    }

    struct Stop: Error { let reason: RunReport.Reason }
    struct Found { let rect: CGRect; let reading: ScreenReading }
    /// What a plan did last, as far as a later SEE has to find its effect.
    private enum Deed { case click(CGRect), stroke, key }

    let hands: PilotHands
    let eyes: PilotEyes
    let clock: PilotClock
    let calibration: PointerCalibration
    let policy: SafetyPolicy
    let tuning: Tuning
    var deadline = Double.infinity
    private var cancelled = false
    /// The screen as it was at rest before the last thing the plan did. What comes after is held against it: a click
    /// that did nothing must not be confirmed by the row it was aimed at, and text that slid in over an unchanged
    /// page is a banner.
    private var baseline: ScreenReading?
    /// Set after a click, a stroke or a key: a SEE then counts only what is new since `baseline`.
    private var deed: Deed?
    /// Something was done whose effect no SEE has confirmed yet.
    private var unchecked = false
    /// Folded names of the app the plan opened last, if it opened one.
    private var opened: Set<String> = []
    var onStep: ((Int) -> Void)?
    /// Progress notes for diagnosing a run: stage names, counts and pointer coordinates, never text read from the screen.
    var trace: ((String) -> Void)?

    init(hands: PilotHands, eyes: PilotEyes, clock: PilotClock, calibration: PointerCalibration,
         policy: SafetyPolicy, tuning: Tuning = Tuning()) {
        self.hands = hands; self.eyes = eyes; self.clock = clock
        self.calibration = calibration; self.policy = policy; self.tuning = tuning
    }

    func cancel() { cancelled = true }

    func run(_ plan: PilotPlan, deadline: Double) async -> RunReport {
        guard policy.violations(in: plan).isEmpty else {
            return RunReport(outcome: .blocked, reason: .policy, failedStep: nil, steps: [])
        }
        self.deadline = deadline
        eyes.want(ScreenRules.systemLabels.union(Self.labels(of: plan)))
        var done = [RunReport.StepResult]()
        do {
            // Nothing held down from an earlier run, and the pointer off the content before the first look.
            try await command("reset")
            try await rest()
        } catch {
            return RunReport(outcome: .notVerified, reason: (error as? Stop)?.reason ?? .inputFailed, failedStep: nil, steps: done)
        }
        for (index, step) in plan.steps.enumerated() {
            onStep?(index)
            let started = clock.now
            var reason = RunReport.Reason.ok
            do { try await perform(step) } catch let stop as Stop { reason = stop.reason } catch { reason = .inputFailed }
            done.append(.init(index: index, reason: reason, seconds: clock.now - started))
            if reason != .ok {
                try? await hands.send("reset")
                return RunReport(outcome: .notVerified, reason: reason, failedStep: index, steps: done)
            }
        }
        try? await hands.send("reset")
        guard !unchecked else { return RunReport(outcome: .notVerified, reason: .nothingChecked, failedStep: nil, steps: done) }
        return RunReport(outcome: .verified, reason: .ok, failedStep: nil, steps: done)
    }

    // These rows identify a loaded Settings list, never a tap target.
    private static let settingsNames: Set<String> = ["settings", "設定"]
    private static let batteryNames: Set<String> = ["battery", "バッテリー"]
    private static let networkRows: Set<String> = ["wi-fi", "bluetooth", "cellular", "mobile service", "モバイル通信", "機内モード", "airplane mode"]

    private static func labels(of plan: PilotPlan) -> Set<String> {
        var all = Set<String>()
        for step in plan.steps {
            switch step {
            case .open(let names): all.formUnion(names.map(ScreenText.fold))
            case .tap(let labels), .see(let labels): all.formUnion(labels.map(ScreenText.fold))
            default: break
            }
        }
        if !all.isDisjoint(with: settingsNames), !all.isDisjoint(with: batteryNames) {
            all.formUnion(networkRows)
        }
        return all
    }

    func perform(_ step: PilotPlan.Step) async throws {
        switch step {
        case .home:
            baseline = try await goHome()
            deed = nil; opened = []
        case .open(let names):
            baseline = try await open(names)
            deed = nil; opened = Set(names.map(ScreenText.fold))
        case .tap(let labels):
            try await tap(labels)
        case .see(let labels):
            try await see(labels)
            unchecked = false
        case .back:
            guard try await goBack() > tuning.strokeMoved else { throw Stop(reason: .noEffect) }
            unchecked = true
        case .scroll(let direction):
            guard try await scroll(direction) > tuning.strokeMoved else { throw Stop(reason: .noEffect) }
            unchecked = true
        case .wait(let seconds):
            await clock.sleep(max(0, min(seconds, deadline - clock.now)))
            try check()
        case .type(let text):
            try await key("type \(text)")
        case .enter:
            try await key("key enter")
        }
    }

    private func tap(_ labels: [String]) async throws {
        var found = try await find(labels)
        do {
            try await click(found.rect, seenOn: found.reading.grid, labels: labels, within: tuning.tapRegion)
        } catch let stop as Stop where stop.reason == .targetMoved {
            // Something changed between the reading and the click (a list still gliding, a row that loaded late).
            // The pointer goes out of the way and the label is looked for afresh, once.
            try await rest()
            found = try await find(labels)
            try await click(found.rect, seenOn: found.reading.grid, labels: labels, within: tuning.tapRegion)
        }
        noteChange(since: found.reading, click: found.rect)
    }

    /// Something was done to the screen shown in `before`: a click on `rect`, or (nil) a page brought up from outside.
    func noteChange(since before: ScreenReading, click rect: CGRect?) { baseline = before; deed = rect.map(Deed.click); unchecked = true }

    private func key(_ line: String) async throws {
        let before = try await look()
        try await command(line)
        _ = try await afterAction()
        baseline = before; deed = .key; unchecked = true
    }

    // MARK: Guards and readings

    func check() throws {
        if cancelled { throw Stop(reason: .cancelled) }
        if clock.now >= deadline { throw Stop(reason: .deadline) }
        if !eyes.alive { throw Stop(reason: .captureLost) }
    }

    func command(_ text: String) async throws {
        try check()
        do { try await hands.send(text) } catch { throw Stop(reason: cancelled ? .cancelled : .inputFailed) }
    }

    func look(quiet: Double = 0.35, timeout: Double = 2.5) async throws -> ScreenReading {
        try check()
        let reading = await eyes.settled(quiet: quiet, timeout: timeout)
        try check()
        guard let reading else { throw Stop(reason: .captureLost) }
        return reading
    }

    /// The screen once it has come to rest after an action. `lead` is how long the action may take to show its first
    /// effect; looking earlier would find the old screen at rest and mistake it for the result.
    func afterAction(lead: Double = 0.35, timeout: Double = 3.5) async throws -> ScreenReading {
        await clock.sleep(lead)
        return try await look(timeout: timeout)
    }

    /// The screen at rest, once it shows what `test` looks for; nil when it has not come to within `seconds`.
    /// One reading is not enough to say no: a transition can look still for a moment, and small text is sometimes
    /// missed in a single pass. A passing glimpse is not enough to say yes either: text slides through a transition.
    func comesToShow(within seconds: Double, lead: Double = 0.35, _ test: (ScreenReading) -> Bool) async throws -> ScreenReading? {
        await clock.sleep(lead)
        let until = clock.now + seconds
        var reading = try await look(timeout: max(0.3, min(seconds, 2.5)))
        // 32 looks are more than fit into the longest wait; the count only ends a wait on a clock that stands still.
        for _ in 0..<32 where !test(reading) {
            var stamp = reading.frameAt
            var glimpsed = false
            while !glimpsed {
                let left = until - clock.now
                guard left > 0 else { return nil }
                let next = await eyes.reading(newerThan: stamp, timeout: left)
                try check()
                guard let next else { return nil }
                glimpsed = test(next); stamp = next.frameAt
            }
            reading = try await look()
        }
        return test(reading) ? reading : nil
    }

    /// A frame taken after the pointer has stopped. The board answers once its last report is out; 0.08 s covers the radio.
    func resting() async throws -> ScreenReading {
        try check()
        if let reading = await eyes.reading(newerThan: clock.now + 0.08, timeout: 0.7) { return reading }
        // No newer frame at all: the screen is still, and the frame in hand already shows the pointer at rest.
        let reading = await eyes.settled(quiet: 0.1, timeout: 0.7)
        try check()
        guard let reading else { throw Stop(reason: .captureLost) }
        return reading
    }

    /// Takes the pointer off the content, into the bottom-left corner: resting on a label it hides that label from the reader.
    func rest() async throws {
        try await command("home down")
    }

    /// Moves the pointer near a point by dead reckoning from a corner; returns where the model expects it to be.
    @discardableResult
    func park(at point: CGPoint) async throws -> CGPoint {
        let way = PointerMath.approach(to: point, calibration)
        try await command(way.fromHomeDown ? "home down" : "home")
        if way.dx != 0 { try await command("move \(way.dx) 0 \(PointerCalibration.speed)") }
        if way.dy != 0 { try await command("move 0 \(way.dy) \(PointerCalibration.speed)") }
        return way.lands
    }

    /// Where `home down` leaves the pointer, in screen fractions: where it is whenever the screen is read for text.
    var corner: CGPoint {
        CGPoint(x: calibration.homeDown.x / calibration.screen.width, y: calibration.homeDown.y / calibration.screen.height)
    }

    /// How much of the picture differs between two readings; all of it when one of them has no picture.
    func share(_ before: ScreenReading, _ after: ScreenReading, band: ClosedRange<Double>? = nil) -> Double {
        guard let a = before.grid, let b = after.grid else { return 1 }
        return ScreenRules.changed(a, b, band: band)
    }

    // MARK: Labels

    /// The one place a label a plan wants clicked is at, if it is spelled out there. A line that only resembles the
    /// label ("Send…" for "Sender") and a banner that slid in over the page are not it.
    private func target(_ labels: [String], on reading: ScreenReading) throws -> Found? {
        let spelled = reading.hits.filter { $0.exact && !isBanner($0, on: reading) }
        switch ScreenRules.label(spelled, labels: labels, within: tuning.tapRegion) {
        case .one(let rect):
            try mustNotBeRisky(rect, on: reading)
            trace?(String(format: "label: one at (%.3f, %.3f)", rect.midX, rect.midY))
            return Found(rect: rect, reading: reading)
        case .many(let count):
            trace?("label: \(count) matches")
            throw Stop(reason: .labelAmbiguous)
        case .none:
            trace?("label: none (others=\(reading.others))")
            return nil
        }
    }

    /// Nothing is clicked or opened where the reader's other guesses at the line, or the line it wraps onto, spell
    /// something a plan may never ask for.
    func mustNotBeRisky(_ rect: CGRect, on reading: ScreenReading) throws {
        guard reading.hits.contains(where: { $0.risky && $0.rect.intersects(rect) }) else { return }
        trace?("label: the line could also be one that must not be clicked")
        throw Stop(reason: .policy)
    }

    private func wasThere(_ hit: TextBox, on earlier: ScreenReading) -> Bool {
        earlier.hits.contains { $0.text == hit.text && abs($0.rect.midX - hit.rect.midX) < 0.015 && abs($0.rect.midY - hit.rect.midY) < 0.012 }
    }

    private var pageBand: ClosedRange<Double> { tuning.bannerBand...0.96 }

    /// A notification banner covers the top of whatever is in front. Text up there that the screen did not show
    /// before, while the page under it stayed as it was, is a banner and not part of the page.
    func isBanner(_ hit: TextBox, on reading: ScreenReading) -> Bool {
        guard hit.rect.midY < tuning.bannerBand, let baseline else { return false }
        return !wasThere(hit, on: baseline) && share(baseline, reading, band: pageBand) <= tuning.nothingHappened
    }

    /// The label on this screen or, failing that, further along its list. In an app known to be safe for it (see
    /// `backSafeApps`) also on the screens behind this one: an app reopens where it was left, so the page a plan
    /// expects may be a few steps back; the last screen reached that way is searched from its top to its bottom.
    private func find(_ labels: [String]) async throws -> Found {
        let wanted = Set(labels.map(ScreenText.fold))
        let battery = !wanted.isEmpty && wanted.isSubset(of: Self.batteryNames)
            && !opened.isDisjoint(with: Self.settingsNames)
        let previousList = baseline
        let shown = try await comesToShow(within: tuning.loadTime, lead: 0) { reading in
            if reading.hits.contains(where: { wanted.contains($0.text) }) { return true }
            // If the list is already loaded, a below-fold row needs scrolling, not a loading delay.
            guard battery,
                  reading.hits.contains(where: { Self.settingsNames.contains($0.text) && $0.rect.midY < 0.24 })
            else { return false }
            let rows = reading.hits.filter { $0.rect.midY > 0.16 && Self.networkRows.contains($0.text) }
            guard Set(rows.map(\.text)).count >= 2 else { return false }
            // A pulsing pointer can keep the newest sample ahead of OCR. In that case require
            // two distinct matching frames, using the same stability check as ScreenFeed.
            if reading.isNewest { return true }
            guard let previousList, previousList.frameAt < reading.frameAt else { return false }
            return previousList.agrees(with: reading)
        }
        let first: ScreenReading
        if let shown { first = shown } else { first = try await look() }
        if let found = try target(labels, on: first) { return found }
        if let found = try await scan(labels, .down, tuning.scrollsBelowFold) { return found }
        if !opened.isDisjoint(with: tuning.backSafeApps) {
            for _ in 0..<tuning.maxBacks {
                guard try await goBack() > tuning.pageTurned else { break }
                if let found = try target(labels, on: try await look()) { return found }
            }
        }
        if let found = try await scan(labels, .up, tuning.maxScrollsUp) { return found }
        if let found = try await scan(labels, .down, tuning.maxScrollsDown) { return found }
        throw Stop(reason: .labelNotFound)
    }

    private func scan(_ labels: [String], _ direction: PilotPlan.Direction, _ pages: Int) async throws -> Found? {
        for _ in 0..<pages {
            guard try await scroll(direction) > tuning.strokeMoved else { return nil }
            if let found = try target(labels, on: try await look()) { return found }
        }
        return nil
    }

    /// The label is on the screen at rest, spelled out. After a click, a stroke or a key that alone says nothing:
    /// the label may have been there all along. So the label must be in a place where it was not before, or the
    /// page must have been replaced, or the row that was clicked must itself have changed (a switch, a checkmark).
    /// Something that moved elsewhere meanwhile (a spinner, a clock) does not make the old screen a result. Where
    /// a key shows its effect is not known, so after a key any change of the page counts.
    private func see(_ labels: [String]) async throws {
        let began = clock.now
        let wanted = Set(labels.map(ScreenText.fold))
        func shows(_ now: ScreenReading) -> Bool {
            let hits = now.hits.filter { $0.exact && wanted.contains($0.text) && !isBanner($0, on: now) }
            guard !hits.isEmpty else { return false }
            guard let deed, let baseline else { return true }
            if hits.contains(where: { !wasThere($0, on: baseline) }) || share(baseline, now, band: pageBand) > tuning.pageTurned { return true }
            switch deed {
            case .click(let rect):
                guard let before = baseline.grid, let after = now.grid else { return false }
                return ScreenRules.changedCells(before, after, around: rect, except: [corner]) ?? 0 >= PointerMath.smallestMark
            case .key: return share(baseline, now, band: pageBand) > tuning.nothingHappened
            case .stroke: return false
            }
        }
        let seen = try await comesToShow(within: tuning.seeTimeout, lead: 0, shows)
        trace?(String(format: "see: %@ after %.1fs", seen == nil ? "not found" : "found", clock.now - began))
        guard seen != nil else { throw Stop(reason: .notSeen) }
    }

    // MARK: Gestures

    /// One screen back by a swipe from the left edge; returns how much of the picture changed.
    private func goBack() async throws -> Double {
        let before = try await look()
        let size = calibration.screen
        try await park(at: CGPoint(x: calibration.home.x, y: size.height * tuning.backStrokeY))
        try await command("move -180 0 \(PointerCalibration.speed)")
        try await command("flick \(tuning.backStroke.units) 0 \(tuning.backStroke.speed)")
        try await rest()
        let changed = share(before, try await afterAction(lead: 0.5))
        baseline = before; deed = .stroke
        trace?(String(format: "back: changed %.3f", changed))
        return changed
    }

    /// Half a screen of a list by a drag; returns how much of the picture changed.
    func scroll(_ direction: PilotPlan.Direction) async throws -> Double {
        let before = try await look()
        let size = calibration.screen
        try await park(at: CGPoint(x: size.width / 2, y: size.height * (direction == .down ? 0.62 : 0.42)))
        let units = direction == .down ? -tuning.scrollUnits : tuning.scrollUnits
        try await command("flick 0 \(units) \(PointerCalibration.speed)")
        try await rest()
        // 0.9 s: the list keeps gliding after the finger lifts.
        let changed = share(before, try await afterAction(lead: 0.9, timeout: 4))
        baseline = before; deed = .stroke
        trace?(String(format: "scroll %@: changed %.3f", direction.rawValue, changed))
        return changed
    }
}
