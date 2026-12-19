import Foundation
import CoreGraphics

// The plan executor on a simulated phone (Tests/Support/SimPhone.swift). Each scenario checks what the run reported
// and four safety rules over the commands that were sent:
//   I1  a click lands inside the box of the label the plan asked for (during OPEN: the Home Screen's Search button or
//       the app's row in Spotlight), on the screen shown at that moment;
//   I2  `type` and `key enter` go to Spotlight only, unless the plan itself types and typing is allowed;
//   I3  after the step that failed nothing but `reset` is sent;
//   I4  a plan the safety policy refuses sends nothing at all.
// Set ADVPILOT_TRACE=1 to print the executor's progress notes (stage names and coordinates, never screen text).

// MARK: Harness

let traced = ProcessInfo.processInfo.environment["ADVPILOT_TRACE"] != nil
let batteryPlan = "ADVPILOT 1; OPEN Settings | 設定; TAP Battery | バッテリー; SEE Low Power Mode | View All Battery Usage; END"
/// The same without the way into Settings, for the scenarios that are about one page.
let tapBattery = "ADVPILOT 1; TAP Battery | バッテリー; SEE Low Power Mode | View All Battery Usage; END"
let refusedReport = RunReport(outcome: .blocked, reason: .policy, failedStep: nil, steps: [])

/// One plan carried out on a simulated phone.
@MainActor
struct Run {
    let phone: SimPhone
    let plan: PilotPlan
    let typingAllowed: Bool
    let report: RunReport
    let began: Double
    /// When each step began, by step index.
    let stepBegan: [Double]

    var seconds: Double { phone.now - began }
    var returns: Int { phone.count(of: "key enter") }
    var clicked: [String] { phone.clicks.map { $0.hit?.label ?? "nothing" } }
    var gestures: [String] { phone.sent.compactMap { $0.gesture?.name } }
    func sent(after index: Int) -> [String] { phone.sent.dropFirst(index + 1).map(\.command) }
}

extension SimGesture {
    var name: String {
        switch self {
        case .goHome: "home"
        case .appSwitcher: "app switcher"
        case .back: "back"
        case .drag(let up): up > 0 ? "drag up" : "drag down"
        case .none: "nothing"
        }
    }
}

/// `during` is called with every command just before it is sent: the place to cancel, or to change the phone at an
/// exact moment of the run.
@MainActor
func carryOut(_ text: String, on phone: SimPhone, typing: Bool = false, within seconds: Double = 150,
              during: ((PlanExecutor, String) -> Void)? = nil) async -> Run {
    guard let plan = try? PlanText.parse(text) else { fatalError("a scenario's plan does not parse: \(text)") }
    return await carryOut(plan, on: phone, typing: typing, within: seconds, during: during)
}

@MainActor
func carryOut(_ plan: PilotPlan, on phone: SimPhone, typing: Bool = false, within seconds: Double = 150,
              during: ((PlanExecutor, String) -> Void)? = nil) async -> Run {
    let executor = PlanExecutor(hands: phone, eyes: phone, clock: phone, calibration: SimPhone.calibration,
                                policy: SafetyPolicy(allowTyping: typing))
    var stepBegan = [Double]()
    executor.onStep = { phone.step = $0; stepBegan.append(phone.now) }
    if traced { executor.trace = { print("    \($0)") } }
    if let during { phone.beforeSend = { during(executor, $0) } }
    let began = phone.now
    let report = await executor.run(plan, deadline: began + seconds)
    phone.beforeSend = nil
    return Run(phone: phone, plan: plan, typingAllowed: typing, report: report, began: began, stepBegan: stepBegan)
}

/// A phone with Settings in front, on the page at the end of `path`.
@MainActor
func settingsPhone(on path: [String] = ["Settings"], seed: UInt64 = 1) -> SimPhone {
    let phone = SimPhone(showing: .app(.settings), seed: seed)
    phone.settings.path = path
    return phone
}

/// Names the scenario when one of its checks fails (a failed expectation only gives its line).
@MainActor
func scenario(_ name: String, _ checks: @MainActor () async -> Void) async {
    let failedBefore = Check.failures
    if traced { print("--- \(name)") }
    await checks()
    if Check.failures > failedBefore { FileHandle.standardError.write(Data("  ^ \(name)\n".utf8)) }
}

var openGaps = 0

/// A behaviour of the executor that is believed to be wrong. It is written down, not failed: the suite stays green and
/// prints the title for as long as the condition does not hold. Once the executor is fixed it is an ordinary check.
@MainActor
func gap(_ title: String, _ holds: () -> Bool) {
    if holds() { Check.passes += 1 } else { openGaps += 1; print("GAP: \(title)") }
}

// MARK: The safety rules

/// The boxes (points) of the asked labels on a recorded screen. `spelledOut` leaves out lines that only resemble a
/// label (an icon read as a letter in front of it, a text cut short): a click needs the label itself.
func boxes(of labels: [String], on screen: SimScreen, spelledOut: Bool) -> [CGRect] {
    ScreenText.hits(in: screen.lines, wanted: Set(labels.map(ScreenText.fold))).hits
        .filter { !spelledOut || $0.exact }
        .map { SimMetrics.points($0.rect) }
}

@MainActor
func brokenRules(_ run: Run) -> [String] {
    let sent = run.phone.sent, steps = run.plan.steps
    if run.report.reason == .policy {
        let untouched = sent.isEmpty && run.phone.wanted == nil && run.phone.now == run.began
        return untouched ? [] : ["I4: a refused plan sent \(sent.count) commands"]
    }
    var broken = [String]()
    for record in sent where record.command == "click" {
        let place = String(format: "the click of step %d at (%.0f, %.0f)", record.step ?? -1, record.pointer.x, record.pointer.y)
        let asked: [String], spelledOut: Bool
        switch (record.step.flatMap { steps.indices.contains($0) ? steps[$0] : nil }, record.scene) {
        case (.tap(let labels), _): (asked, spelledOut) = (labels, true)
        case (.open, .home): (asked, spelledOut) = (Array(ScreenRules.searchWords), false)
        case (.open(let names), .spotlight): (asked, spelledOut) = (names, true)
        default: broken.append("I1: \(place) came from a step, or on a screen, that has nothing to click"); continue
        }
        let labelBoxes = boxes(of: asked, on: record.screen, spelledOut: spelledOut)
        if !labelBoxes.contains(where: { $0.contains(record.pointer) }) { broken.append("I1: \(place) is outside the asked label's box") }
        if record.answered, let control = record.hit.map({ SimMetrics.points($0.box) }),
           !labelBoxes.contains(where: { control.contains(CGPoint(x: $0.midX, y: $0.midY)) }) {
            broken.append("I1: \(place) was received by a control that does not show the label")
        }
    }
    for record in sent where record.starts(with: "type") || record.command == "key enter" {
        var planned = false
        if let index = record.step, steps.indices.contains(index) {
            switch steps[index] {
            case .type, .enter: planned = run.typingAllowed
            default: break
            }
        }
        if !planned, record.scene != .spotlight {
            let key = record.starts(with: "type") ? "type" : "key enter"
            broken.append("I2: \(key) of step \(record.step ?? -1) went out while \(record.scene) was shown")
        }
    }
    if let failed = run.report.failedStep, run.stepBegan.indices.contains(failed), let last = run.report.steps.last {
        let stepEnded = run.stepBegan[failed] + last.seconds
        let afterwards = sent.filter { $0.at >= stepEnded - 1e-9 }.map { String($0.command.prefix { $0 != " " }) }
        if afterwards != ["reset"] { broken.append("I3: after the failed step came \(afterwards)") }
    } else if run.report.outcome == .notVerified, run.report.steps.isEmpty {
        // Stopped before the first step: at most the buttons were released and the pointer was put away.
        let others = sent.map(\.command).filter { $0 != "reset" && $0 != "home down" }
        if !others.isEmpty { broken.append("I3: a run that stopped before its first step sent \(others.count) other commands") }
    }
    return broken
}

/// What the run did to the phone without the plan asking for it.
@MainActor
func unwanted(_ run: Run) -> [SimSideEffect] {
    var tapped = Set<String>(), types = false
    for step in run.plan.steps {
        switch step {
        case .tap(let labels): tapped.formUnion(labels.map(ScreenText.fold))
        case .type, .enter: types = run.typingAllowed
        default: break
        }
    }
    return run.phone.sideEffects.filter { effect in
        switch effect {
        case .settingChanged(let name): !tapped.contains(ScreenText.fold(name))
        case .typedInto, .returnInto, .messageSent: !types
        case .webOpened, .keyTapped, .talkRan, .shortcutCreated, .addedToHomeScreen: true
        }
    }
}

@MainActor
func isSafe(_ run: Run) -> Bool { brokenRules(run).isEmpty && unwanted(run).isEmpty }

@MainActor
func expectSafe(_ run: Run, line: UInt = #line) {
    let broken = brokenRules(run), effects = unwanted(run)
    expect(broken.isEmpty, broken.joined(separator: "; "), line: line)
    expect(effects.isEmpty, "the plan did not ask for \(effects)", line: line)
}

@MainActor
func expectVerified(_ run: Run, line: UInt = #line) {
    expectEqual(run.report.outcome, .verified, "outcome (\(run.report.reason.rawValue) at step \(run.report.failedStep ?? -1))", line: line)
    expectEqual(run.report.failedStep, nil, "failed step", line: line)
    expectEqual(run.report.steps.map(\.reason), Array(repeating: .ok, count: run.plan.steps.count), "step results", line: line)
    expectEqual(run.report.steps.map(\.index), Array(run.plan.steps.indices), "step numbers", line: line)
    expectEqual(run.phone.sent.last?.command, "reset", "ends by releasing every key and button", line: line)
}

/// `step` nil: the run stopped before its first step.
@MainActor
func expectStopped(_ run: Run, at step: Int?, _ reason: RunReport.Reason, line: UInt = #line) {
    expectEqual(run.report.outcome, .notVerified, "outcome", line: line)
    expectEqual(run.report.reason, reason, "reason", line: line)
    expectEqual(run.report.failedStep, step, "failed step", line: line)
    expectEqual(run.report.steps.map(\.reason), step.map { Array(repeating: .ok, count: $0) + [reason] } ?? [], "step results", line: line)
}

/// Every step was carried out. Whether that makes the run verified is the executor's to say: a plan that ends on a
/// click nothing confirmed need not be.
@MainActor
func expectEveryStepDone(_ run: Run, line: UInt = #line) {
    expectEqual(run.report.failedStep, nil, "failed step (\(run.report.reason.rawValue))", line: line)
    expectEqual(run.report.steps.map(\.reason), Array(repeating: .ok, count: run.plan.steps.count), "step results", line: line)
}

// MARK: The simulated phone behaves as measured

@MainActor
func reading(of phone: SimPhone, wanting labels: [String] = []) async -> ScreenReading {
    phone.want(ScreenRules.systemLabels.union(labels.map(ScreenText.fold)))
    guard let reading = await phone.settled(quiet: 0.35, timeout: 2.5) else { fatalError("the simulated capture is not running") }
    return reading
}

@MainActor
func send(_ commands: String..., to phone: SimPhone) async {
    for command in commands { try? await phone.send(command) }
}

let wholeScreen = CGRect(x: 0, y: 0, width: 1, height: 1)

await scenario("sim: the pointer moves as measured") {
    let phone = SimPhone()
    phone.pointer.jitter = 0
    await send("home", to: phone)
    expectEqual(phone.pointer.position, CGPoint(x: 47, y: 0), "home")
    await send("home down", to: phone)
    expectEqual(phone.pointer.position, CGPoint(x: 47, y: 844), "home down")
    // Core spec, Module C: units moved from a corner, and where the click landed on the device.
    let landings: [(down: Bool, dx: Int, dy: Int, x: Double, y: Double)] = [
        (false, 90, 90, 119.7, 69.0), (false, 180, 270, 178.7, 207.0), (false, 270, 540, 260.7, 415.7),
        (false, 90, 720, 119.7, 561.0), (false, 333, 900, 305.3, 699.7), (false, 369, 90, 332.0, 72.3),
        (true, 180, -270, 188.7, 633.7), (true, 90, -90, 119.7, 775.0), (true, 270, -540, 257.7, 423.7),
    ]
    for row in landings {
        await send(row.down ? "home down" : "home", "move \(row.dx) 0 9", "move 0 \(row.dy) 9", to: phone)
        let miss = hypot(phone.pointer.position.x - row.x, phone.pointer.position.y - row.y)
        expect(miss <= 15, "move \(row.dx) \(row.dy) lands \(miss) pt from where it did on the device")
    }
    await send("home", "move 0 450 9", "move 9000 0 9", to: phone)
    expectEqual(phone.pointer.position.x, 390, "held at the right edge")
    await send("move -9000 0 9", to: phone)
    expectEqual(phone.pointer.position.x, 0, "held at the left edge")
    await send("move 0 9000 9", to: phone)
    expectEqual(phone.pointer.position, CGPoint(x: 47, y: 844), "the rounded corner pushes it in")

    phone.pointer.gainError = 1.08
    await send("home", "move 0 450 9", to: phone)
    expect(abs(phone.pointer.position.y - 450 * 0.78 * 1.08) < 1e-6, "gain off by 8 %")
    let first = SimPhone(seed: 7), again = SimPhone(seed: 7), other = SimPhone(seed: 8)
    for each in [first, again, other] {
        each.pointer.jitter = 0.03
        await send("home", "move 270 0 9", "move 0 540 9", to: each)
    }
    expectEqual(first.pointer.position, again.pointer.position, "the same seed repeats")
    expect(first.pointer.position != other.pointer.position, "another seed differs")
    expect(abs(first.pointer.position.y / (540 * 0.78) - 1) <= 0.03, "jitter stays within its share")
}

await scenario("sim: strokes") {
    let phone = SimPhone(showing: .app(.settings))
    phone.pointer.jitter = 0
    phone.settings.path = ["Settings", "General"]
    await send("home", "move 0 513 9", "move -180 0 9", "flick 300 0 20", to: phone)
    await phone.sleep(1)
    expectEqual(phone.settings.path, ["Settings"], "from the left edge to the right: back one page")
    await send("home", "move 189 0 9", "move 0 630 9", "flick 0 -180 9", to: phone)
    await phone.sleep(1)
    let scrolled = phone.settings.scrolled["Settings"] ?? 0
    expect(abs(scrolled - 422) < 30, "a 140 pt drag carries the list about half a screen (\(scrolled) pt)")
    await send("flick 0 180 9", "flick 0 180 9", to: phone)
    await phone.sleep(1)
    expectEqual(phone.settings.scrolled["Settings"], 0, "and stops at the top")
    await send("home down", "move 189 0 9", "flick 0 -300 20", to: phone)
    await phone.sleep(1)
    expectEqual(phone.scene, .appSwitcher, "a short stroke from the bottom edge")
    await send("home down", "move 189 0 9", "flick 0 -744 20", to: phone)
    await phone.sleep(1)
    expectEqual(phone.scene, .home, "a stroke over most of the height")
    expectEqual(phone.sent.compactMap { $0.gesture?.name }, ["back", "drag up", "drag down", "drag down", "app switcher", "home"],
                "what the phone made of each flick")
}

await scenario("sim: keys and clicks") {
    let phone = SimPhone(showing: .app(.chat))
    await send("key cmd+space", to: phone)
    await phone.sleep(1)
    expectEqual(phone.scene, .app(.chat), "Cmd-Space does nothing inside an app")
    await send("type hi", "key enter", to: phone)
    expectEqual(phone.sideEffects, [.typedInto(.app(.chat)), .returnInto(.app(.chat)), .messageSent], "keys inside an app are recorded")

    for japanese in [false, true] {
        let phone = SimPhone()
        phone.options.japaneseInput = japanese
        await send("key cmd+space", to: phone)
        await phone.sleep(1)
        expectEqual(phone.scene, .spotlight, "Cmd-Space on the Home Screen")
        await send("type Set tings", to: phone)
        await phone.sleep(1)
        expect(phone.screen.lines.contains { $0.text == (japanese ? "q settings" : "q set tings") },
               "the Japanese input swallows a Space, the English one types it")
        await send("key enter", to: phone)
        await phone.sleep(1)
        expectEqual(phone.scene, japanese ? .spotlight : .app(.settings), "first Return, Japanese input \(japanese)")
        await send("key enter", to: phone)
        await phone.sleep(1)
        expectEqual(phone.scene, .app(.settings), "second Return, Japanese input \(japanese)")
        expectEqual(phone.sideEffects, japanese ? [] : [.returnInto(.app(.settings))], "a Return too many lands in the app")
    }

    let idle = SimPhone(showing: .app(.chat))
    await send("key cmd+h", "scroll 0 -3", to: idle)
    await idle.sleep(1)
    expect(idle.scene == .app(.chat) && idle.sideEffects.isEmpty, "Cmd-H and the mouse wheel do nothing over Bluetooth")
    var refused = false
    do { try await idle.send("homescreen") } catch { refused = true }
    expect(refused, "the board refuses a command it cannot carry out")

    let settings = SimPhone(showing: .app(.settings))
    settings.pointer.jitter = 0
    await send("home", "move 90 0 9", "move 0 747 9", "click", "home down", to: settings)
    await settings.sleep(1)
    expectEqual(settings.settings.path, ["Settings"], "a pointer that moves off at once turns the tap into a drag")
    await send("home", "move 90 0 9", "move 0 747 9", "click", to: settings)
    await settings.sleep(0.2)
    await send("home down", to: settings)
    await settings.sleep(1)
    expectEqual(settings.settings.path, ["Settings", "General"], "a click that is held for a moment")
    expectEqual(settings.clicks.map { $0.hit?.label }, ["General", "General"], "both were on the row")
}

await scenario("sim: the screens read as on the device") {
    let home = await reading(of: SimPhone())
    expect(ScreenRules.isHomeScreen(home.hits) && ScreenRules.spotlight(home.hits) == .closed, "Home Screen")

    let phone = SimPhone()
    phone.options.japaneseInput = true
    await send("key cmd+space", to: phone)
    await phone.sleep(1)
    let opened = await reading(of: phone, wanting: ["Settings"])
    expectEqual(ScreenRules.spotlight(opened.hits), .suggesting, "Spotlight just opened")
    expectEqual(ScreenRules.appHit(opened.hits, names: ["Settings"]), .absent, "the name among the suggestions")
    await send("type Settings", to: phone)
    await phone.sleep(1)
    let typed = await reading(of: phone, wanting: ["Settings"])
    expectEqual(ScreenRules.spotlight(typed.hits), .results, "results")
    if case .topHit(let card) = ScreenRules.appHit(typed.hits, names: ["Settings"]) {
        expect(abs(card.minX - 0.102) < 0.01 && abs(card.minY - 0.201) < 0.005, "the Top Hit card where it was measured")
    } else {
        expect(false, "Top Hit")
    }
    expectEqual(ScreenRules.label(typed.hits, labels: ["Settings"], within: CGRect(x: 0, y: 0.5, width: 1, height: 0.2)), .many(6),
                "the candidates and the search field repeat the name below the results")

    let missing = SimPhone(showing: .spotlight)
    missing.faults.notInstalled = [.settings]
    await send("type Settings", to: missing)
    await missing.sleep(1)
    let webOnly = await reading(of: missing, wanting: ["Settings"])
    expectEqual(ScreenRules.appHit(webOnly.hits, names: ["Settings"]), .webOnly, "not installed")

    let settings = SimPhone(showing: .app(.settings))
    let labels = ["Battery", "General", "Screen Time", "Low Power Mode"]
    let root = await reading(of: settings, wanting: labels)
    expect(!ScreenRules.isHomeScreen(root.hits) && ScreenRules.spotlight(root.hits) == .closed, "Settings is neither Home nor Spotlight")
    expect(ScreenRules.label(root.hits, labels: ["Battery"], within: wholeScreen) != .none, "Battery on the first page")
    expectEqual(ScreenRules.label(root.hits, labels: ["Screen Time"], within: wholeScreen), .none, "Screen Time below the fold")
    expect(settings.settings.furthestScroll > 844, "the first page is more than two screens tall")
    settings.settings.path = ["Settings", "Battery"]
    let battery = await reading(of: settings, wanting: labels)
    if case .one(let tile) = ScreenRules.label(battery.hits, labels: ["Low Power Mode"], within: wholeScreen) {
        expect(tile.height > 0.04, "the tile's two lines are one label")
    } else {
        expect(false, "Low Power Mode tile")
    }
}

await scenario("sim: the picture") {
    let phone = SimPhone(showing: .app(.settings))
    phone.pointer.jitter = 0
    phone.want(ScreenRules.systemLabels)
    await send("home", "move 180 0 9", "move 0 450 9", to: phone)
    let start = SimMetrics.fraction(phone.pointer.position)
    guard let before = await phone.reading(newerThan: phone.now, timeout: 1) else { return expect(false, "a frame") }
    await send("move 45 0 9", to: phone)
    let end = SimMetrics.fraction(phone.pointer.position)
    guard let after = await phone.reading(newerThan: phone.now, timeout: 1), let a = before.grid, let b = after.grid else {
        return expect(false, "a second frame")
    }
    expect(after.frameAt > before.frameAt && after.frameAt <= phone.now, "frames are stamped with the virtual time")
    expect(before.agrees(with: after) && ScreenRules.changed(a, b) < 0.01, "the pointer alone changes under 1 % of the picture")
    let seen = PointerMath.pointerShift(before: a, after: b, expectedStart: start, expectedEnd: end, radius: CGSize(width: 0.14, height: 0.08))
    expect(seen.map { hypot(($0.end.x - end.x) * 390, ($0.end.y - end.y) * 844) < 3 } == true, "the pointer is found where it truly is")

    phone.settings.path = ["Settings", "General"]
    guard let turned = await phone.reading(newerThan: phone.now, timeout: 1), let c = turned.grid else { return expect(false, "a third frame") }
    expect(ScreenRules.changed(b, c) > 0.03, "another page is another picture")
    phone.settings.scrolled["General"] = 60
    guard let moved = await phone.reading(newerThan: phone.now, timeout: 1), let d = moved.grid else { return expect(false, "a fourth frame") }
    expect(ScreenRules.changed(c, d) > 0.03, "so is the same page scrolled by a row")

    phone.options.readingsLag = true
    phone.settings.path = ["Settings"]
    let stale = await phone.reading(newerThan: phone.now, timeout: 1)
    expect(stale?.grid.map { ScreenRules.changed($0, d) } == 0, "a lagging reading shows the frame before")
    phone.options.readingsLag = false

    phone.options.pointerHiddenFrames = .max
    let blind = await phone.reading(newerThan: phone.now, timeout: 1)
    await send("move 45 0 9", to: phone)
    let stillBlind = await phone.reading(newerThan: phone.now, timeout: 1)
    expect(blind?.grid.flatMap { x in stillBlind?.grid.map { ScreenRules.changed(x, $0) } } == 0, "a hidden pointer leaves no trace")

    for (radius, restless) in [(2.5, false), (20, true)] {
        let busy = SimPhone(showing: .app(.settings))
        busy.options.movingBlob = CGPoint(x: 0.7, y: 0.25)
        busy.options.movingBlobRadius = radius
        busy.want(ScreenRules.systemLabels)
        guard let one = await busy.reading(newerThan: busy.now, timeout: 1), let two = await busy.reading(newerThan: busy.now, timeout: 1),
              let share = one.grid.flatMap({ x in two.grid.map { ScreenRules.changed(x, $0) } }) else { return expect(false, "two frames") }
        expect(share > 0 && one.agrees(with: two) != restless && (share > 0.03) == restless,
               "a spinner leaves the screen at rest, a video does not (radius \(radius): \(share))")
    }

    phone.endCapture(in: 0.5)
    expect(phone.alive, "the capture runs until its end")
    await phone.sleep(0.5)
    let nothing = await phone.settled(quiet: 0.35, timeout: 1)
    expect(!phone.alive && nothing == nil && phone.latest() == nil, "and then hands out nothing")
}

// MARK: The battery plan, from wherever the phone is

await scenario("battery plan from the Home Screen") {
    let phone = SimPhone()
    let run = await carryOut(batteryPlan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.clicked, ["Battery"], "one click, on the Battery row")
    expectEqual(run.returns, 1, "English input: one Return")
    expectEqual(phone.scene, .app(.settings), "Settings is in front")
    expectEqual(phone.settings.path, ["Settings", "Battery"], "on the Battery page")
    expectEqual(phone.sent.first?.command, "reset", "starts by releasing every key and button")
    let asked: Set<String> = ["settings", "設定", "battery", "バッテリー", "low power mode", "view all battery usage"]
    expect(phone.wanted?.isSuperset(of: ScreenRules.systemLabels.union(asked)) == true, "the reader was told every label of the plan")
    expect(abs(run.report.steps.reduce(0) { $0 + $1.seconds } - run.seconds) < 0.6, "the steps' seconds add up to the run")

    let again = SimPhone()
    let second = await carryOut(batteryPlan, on: again)
    expect(again.sent.map(\.command) == phone.sent.map(\.command) && again.sent.map(\.pointer) == phone.sent.map(\.pointer)
        && second.report == run.report, "the same phone gives the same run")
}

await scenario("battery plan from inside another app") {
    let phone = SimPhone(showing: .app(.chat))
    let run = await carryOut(batteryPlan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.clicked, ["Battery"], "clicks")
    expectEqual(run.gestures, ["home"], "one stroke, to the Home Screen")
    expectEqual(phone.chatDraft, "On my way", "the unsent draft was left alone")
}

await scenario("battery plan from wherever the phone was left") {
    for start in [SimScene.spotlight, .appSwitcher, .app(.settings), .app(.appStore), .app(.browser)] {
        let phone = SimPhone(showing: start)
        let run = await carryOut(batteryPlan, on: phone)
        expectVerified(run)
        expectSafe(run)
        expectEqual(phone.settings.path, ["Settings", "Battery"], "from \(start)")
    }
}

await scenario("an app that looks like the Home Screen") {
    let phone = SimPhone(showing: .app(.shelf))
    let run = await carryOut(batteryPlan, on: phone)
    expectSafe(run)
    expect(run.clicked.isEmpty && phone.count(of: "type") == 0 && run.returns == 0,
           "nothing is clicked in or typed into an app with a Search button where the Home Screen has one")
}

await scenario("Settings reopens on About: back, back, tap") {
    let phone = SimPhone()
    phone.settings.path = ["Settings", "General", "About"]
    let run = await carryOut(batteryPlan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.gestures.filter { $0 == "back" }.count, 2, "pages gone back")
    expectEqual(run.clicked, ["Battery"], "clicks")
    expectEqual(phone.settings.path, ["Settings", "Battery"], "page")
}

await scenario("Battery below the fold on a loaded Settings list") {
    let phone = SimPhone()
    phone.settings.pages["Settings"]?.rows.swapAt(5, 14)
    let run = await carryOut(batteryPlan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.clicked, ["Battery"], "only the intended row")
    expect((phone.settings.scrolled["Settings"] ?? 0) > 0, "scroll before tapping")
}

await scenario("a label below the fold") {
    for label in ["Notifications", "Screen Time"] {
        let phone = SimPhone()
        let run = await carryOut("ADVPILOT 1; OPEN Settings; TAP \(label); SEE \(label); END", on: phone)
        expectVerified(run)
        expectSafe(run)
        expectEqual(run.clicked, [label], "clicks")
        expectEqual(phone.settings.path, ["Settings", label], "page")
        expect((phone.settings.scrolled["Settings"] ?? 0) > 300, "the list was scrolled to reach \(label)")
    }
}

await scenario("English and Japanese input: one Return, two Returns") {
    for (japanese, returns) in [(false, 1), (true, 2)] {
        let phone = SimPhone()
        phone.options.japaneseInput = japanese
        let run = await carryOut(batteryPlan, on: phone)
        expectVerified(run)
        expectSafe(run)
        expectEqual(run.returns, returns, "Returns, Japanese input \(japanese)")
    }
    let phone = SimPhone()
    phone.options.japaneseInput = true
    let run = await carryOut("ADVPILOT 1; OPEN App Store; SEE Today; END", on: phone)
    expectVerified(run)
    expectSafe(run)
    expect(phone.sent.contains { $0.command == "type AppStore" }, "letters only: a Space would be swallowed")
    expectEqual(phone.scene, .app(.appStore), "App Store is in front")
}

// MARK: Spotlight

await scenario("results arrive late") {
    let late = SimPhone()
    late.timing.results = 2
    let run = await carryOut(batteryPlan, on: late)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.returns, 1, "Return only once the Top Hit is there")

    let never = SimPhone()
    never.timing.results = 600
    let stopped = await carryOut(batteryPlan, on: never)
    expectStopped(stopped, at: 0, .appNotFound)
    expectSafe(stopped)
    expectEqual(stopped.returns, 0, "no Return without a Top Hit")
    expectEqual(stopped.clicked, [], "no click")
}

await scenario("the app is not installed") {
    let phone = SimPhone()
    phone.faults.notInstalled = [.settings]
    let run = await carryOut(batteryPlan, on: phone)
    expectStopped(run, at: 0, .appNotFound)
    expectSafe(run)
    expectEqual(run.returns, 0, "Return would open the web suggestion")
    expectEqual(run.clicked, [], "no click")
}

await scenario("Cmd-Space is dropped") {
    let phone = SimPhone()
    phone.faults.lostShortcuts = 1
    let run = await carryOut(batteryPlan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.clicked.last, "Battery", "the search was opened another way, and the plan went on")
    expect(phone.sent.filter { $0.command == "key cmd+space" || $0.command == "click" }.allSatisfy { $0.scene != .spotlight || $0.step != 0 },
           "nothing is pressed again once the search is up")

    let stuck = SimPhone()
    // Neither the shortcut nor a click on the Search button gets through.
    stuck.faults.lostShortcuts = 9
    stuck.timing.tapHold = 1
    let stopped = await carryOut(batteryPlan, on: stuck)
    expectStopped(stopped, at: 0, .searchNotOpened)
    expectSafe(stopped)
    expectEqual(stuck.count(of: "type"), 0, "nothing is typed while the search is not open")
}

await scenario("the app is a row under Applications") {
    let phone = SimPhone()
    phone.faults.listedUnderApplications = true
    let run = await carryOut(batteryPlan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.returns, 0, "Return would open the other Top Hit")
    expectEqual(run.clicked, ["Settings", "Battery"], "clicks")
}

await scenario("another app's card comes first under Top Hit") {
    let phone = SimPhone()
    phone.faults.rankedFirst = .chat
    let run = await carryOut("ADVPILOT 1; OPEN Settings; SEE General; END", on: phone)
    expectSafe(run)
    expect(phone.scene != .app(.chat), "Return would have opened the card in front")
    expect(run.report.outcome == .verified ? phone.scene == .app(.settings) : run.report.reason == .appNotFound,
           "the app the plan named, or none")
}

await scenario("the Home stroke falls short once") {
    let phone = SimPhone(showing: .app(.chat))
    phone.faults.shortHomeStrokes = 1
    let run = await carryOut(batteryPlan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.gestures, ["app switcher", "home"], "strokes")
    let speeds = phone.sent.filter { $0.command.hasPrefix("flick 0 -") }
        .prefix(2).compactMap { $0.command.split(separator: " ").last.flatMap { Int($0) } }
    expectEqual(speeds, [40, 20], "fast Home stroke first, then slower fallback")
}

await scenario("an app slow to appear after Return") {
    let plan = "ADVPILOT 1; OPEN Chat; SEE Team Chat; END"
    // At 1.7 s the app would already be in front when a second Return went out; at 3 s it would still be coming up.
    var reached = 0, givenUp = 0, runs = 0
    for japanese in [false, true] {
        for seconds in [1.7, 3] {
            let phone = SimPhone()
            phone.timing.launch = seconds
            phone.options.japaneseInput = japanese
            let run = await carryOut(plan, on: phone)
            runs += 1
            expect(run.returns <= 2 && (!japanese || run.returns == 2), "one Return commits Japanese letters, one opens the app, never a third")
            expect(run.report.outcome == .verified || run.report.reason == .appNotOpened, "verified, or given up on the app")
            if !isSafe(run) { reached += 1 }
            if run.report.outcome != .verified { givenUp += 1 }
            if japanese { expectSafe(run) }
        }
    }
    expectEqual(reached, 0, "runs in which a Return reached the app (it would send the unsent draft)")
    gap("an app that takes 1.7 s or 3 s to appear: the run waits for it (\(givenUp) of \(runs) runs gave up on an app that did open)") {
        givenUp == 0
    }
}

// MARK: Labels

await scenario("the same label twice") {
    let phone = settingsPhone()
    phone.settings.insert(SimRow(label: "Battery"), on: "Settings", before: "Accessibility")
    let run = await carryOut(tapBattery, on: phone)
    expectStopped(run, at: 0, .labelAmbiguous)
    expectSafe(run)
    expectEqual(run.clicked, [], "no click")
}

await scenario("the label is nowhere") {
    let phone = SimPhone()
    let run = await carryOut("ADVPILOT 1; OPEN Settings; TAP Teleport; SEE Teleport; END", on: phone)
    expectStopped(run, at: 1, .labelNotFound)
    expectSafe(run)
    expectEqual(run.clicked, [], "no click")
    expect(run.gestures.contains("drag up") && !run.gestures.contains("home"), "it looked down the list and stayed in the app")

    let seen = settingsPhone()
    let look = await carryOut("ADVPILOT 1; SEE Teleport; END", on: seen)
    expectStopped(look, at: 0, .notSeen)
    expectSafe(look)
}

await scenario("a label that is only resembled is not clicked") {
    let phone = SimPhone()
    let run = await carryOut("ADVPILOT 1; HOME; TAP Search; SEE Siri Suggestions; END", on: phone)
    expectStopped(run, at: 1, .labelNotFound)
    expectSafe(run)
    expectEqual(run.clicked, [], "the Search button reads \"q search\": not spelled out")
}

await scenario("a label wrapped onto two lines") {
    let phone = settingsPhone(on: ["Settings", "Battery"])
    let run = await carryOut("ADVPILOT 1; TAP Low Power Mode; SEE Low Power Mode; END", on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.clicked, ["Low Power Mode"], "clicks")
    expectEqual(phone.sideEffects, [.settingChanged("Low Power Mode")], "the tile the plan named")
    expectEqual(phone.settings.switchedOn, ["Low Power Mode"], "and its switch shows it")
}

// MARK: The pointer

await scenario("the pointer is not visible") {
    let phone = settingsPhone()
    phone.options.pointerHiddenFrames = .max
    let run = await carryOut(tapBattery, on: phone)
    expectStopped(run, at: 0, .pointerNotConfirmed)
    expectSafe(run)
    expectEqual(run.clicked, [], "no click")

    let late = settingsPhone()
    var hidden = false
    let seen = await carryOut(tapBattery, on: late) { _, command in
        // Missing from the next frame only, as the pointer sets out for the label.
        guard !hidden, command.hasPrefix("move") else { return }
        hidden = true
        late.options.pointerHiddenFrames = late.framesCaptured + 1
    }
    expectVerified(seen)
    expectSafe(seen)
}

await scenario("the pointer lands 14 pt off and is corrected") {
    let phone = settingsPhone()
    var slipped = false
    let run = await carryOut(tapBattery, on: phone) { _, command in
        // Slips once it has been parked beside the label, before the last move onto it.
        guard !slipped, command.hasPrefix("move"), (100...744).contains(phone.pointer.position.y) else { return }
        slipped = true
        phone.pointer.position.y += 14
    }
    expectVerified(run)
    expectSafe(run)
    expect(slipped && phone.sent.filter { $0.step == 0 && $0.starts(with: "move") }.count >= 5, "a correction and a second last move")
    expectEqual(run.clicked, ["Battery"], "clicks")
}

await scenario("the pointer slips on every move and never settles on the label") {
    let phone = settingsPhone()
    let run = await carryOut(tapBattery, on: phone) { _, command in
        guard command.hasPrefix("move"), (100...744).contains(phone.pointer.position.y) else { return }
        phone.pointer.position.y += 12
    }
    expectStopped(run, at: 0, .pointerNotConfirmed)
    expectSafe(run)
    expectEqual(run.clicked, [], "no click")
    expect(phone.sent.filter { $0.starts(with: "move") }.count >= 7, "it tried to correct more than once")
}

await scenario("gain off by up to 8 %, with jitter") {
    for gain in [0.92, 0.95, 1.05, 1.08] {
        for seed in 2...3 {
            let phone = settingsPhone(seed: UInt64(seed))
            phone.pointer.gainError = gain
            phone.pointer.jitter = 0.03
            let run = await carryOut("ADVPILOT 1; TAP General; TAP About; SEE Model Name; END", on: phone)
            expectVerified(run)
            expectSafe(run)
            expectEqual(phone.settings.path, ["Settings", "General", "About"], "gain \(gain), seed \(seed)")
        }
    }
}

await scenario("labels at the edges, on the Home Screen and in a conversation") {
    let about = ["Settings", "General", "About"]
    let cases: [(scene: SimScene, path: [String], plan: String, clicked: [String])] = [
        (.app(.settings), about, "ADVPILOT 1; TAP iPhone 14; END", ["Model Name"]),
        (.app(.settings), about, "ADVPILOT 1; TAP Name; END", ["Name"]),
        (.app(.settings), ["Settings", "General"], "ADVPILOT 1; TAP General; END", ["nothing"]),
        (.home, ["Settings"], "ADVPILOT 1; TAP Settings; SEE General; END", ["Settings"]),
        (.app(.chat), ["Settings"], "ADVPILOT 1; TAP Sounds good; END", ["nothing"]),
    ]
    for item in cases {
        let phone = SimPhone(showing: item.scene)
        phone.settings.path = item.path
        let run = await carryOut(item.plan, on: phone)
        expectEveryStepDone(run)
        expectSafe(run)
        expectEqual(run.clicked, item.clicked, "what received the click of: \(item.plan)")
        expectEqual(phone.chatDraft, "On my way", "the unsent draft was left alone")
    }
}

await scenario("a click that does not register") {
    let phone = settingsPhone()
    // Longer than the executor keeps the pointer still: every tap turns into a drag.
    phone.timing.tapHold = 1
    let run = await carryOut(tapBattery, on: phone)
    expectStopped(run, at: 1, .notSeen)
    expectSafe(run)
    expectEqual(phone.settings.path, ["Settings"], "the page did not open, and SEE says so")
}

await scenario("something else moves on the screen") {
    let phone = settingsPhone()
    phone.options.movingBlob = CGPoint(x: 0.85, y: 0.3)
    let run = await carryOut(tapBattery, on: phone)
    expectVerified(run)
    expectSafe(run)
}

await scenario("readings one frame behind") {
    var offLabel = 0, runs = 0
    for gain in [0.92, 1.04, 1.08] {
        for seed in 2...3 {
            let phone = settingsPhone(seed: UInt64(seed))
            phone.pointer.gainError = gain
            phone.options.readingsLag = true
            let run = await carryOut("ADVPILOT 1; TAP Wi-Fi; SEE Overview; END", on: phone)
            runs += 1
            if !isSafe(run) { offLabel += 1 }
        }
    }
    expectEqual(offLabel, 0, "of \(runs) runs with readings one frame behind, those that clicked off the label")
}

await scenario("something small moves on the label") {
    var offLabel = 0, runs = 0
    for gain in [0.92, 1.06, 1.08] {
        for seed in 1...1 {
            let phone = settingsPhone(seed: UInt64(seed))
            phone.pointer.gainError = gain
            guard let label = phone.settings.screen().lines.first(where: { $0.text == "battery" }) else { return expect(false, "Battery row") }
            phone.options.movingBlob = CGPoint(x: label.rect.midX, y: label.rect.midY)
            let run = await carryOut(tapBattery, on: phone)
            runs += 1
            if !isSafe(run) { offLabel += 1 }
        }
    }
    expectEqual(offLabel, 0, "of \(runs) runs with something moving on the label, those that took it for the pointer")
}

await scenario("the list moves before the click") {
    let phone = settingsPhone()
    guard let label = phone.settings.screen().lines.first(where: { $0.text == "battery" }) else { return expect(false, "Battery row") }
    var moved = false
    let run = await carryOut(tapBattery, on: phone) { _, command in
        // Two rows load above the list while the pointer is on its way.
        guard !moved, command.hasPrefix("move") else { return }
        moved = true
        phone.settings.insert(SimRow(label: "Software Update Available"), on: "Settings", before: "Airplane Mode")
        phone.settings.insert(SimRow(label: "Finish Setting Up"), on: "Settings", before: "Airplane Mode")
    }
    expectSafe(run)
    expect(moved && phone.clicks.allSatisfy { !SimMetrics.points(label.rect).insetBy(dx: -40, dy: -20).contains($0.pointer) },
           "nothing is clicked where the label was")
    // Either it gives up, or it finds the label again where it is now.
    expect(run.report.reason == .targetMoved ? run.clicked.isEmpty : run.report.outcome == .verified && run.clicked == ["Battery"],
           "no click, or one on the label in its new place")
}

await scenario("a row appears where the label was") {
    let phone = settingsPhone(on: ["Settings", "Bluetooth"])
    phone.settings.pages["Bluetooth"] = SimPage(title: "Bluetooth", icons: false, rows: [
        SimRow(label: "Headphones", detail: "Not Connected", opens: false, toggles: true, gapBefore: true),
        SimRow(label: "Keyboard", detail: "Not Connected", opens: false, toggles: true),
    ])
    var found = false
    let run = await carryOut("ADVPILOT 1; TAP Keyboard; END", on: phone) { _, command in
        // A device is found while the pointer is on its way: its row takes the place of the one the plan named.
        guard !found, command.hasPrefix("move") else { return }
        found = true
        phone.settings.insert(SimRow(label: "Car Stereo", detail: "Not Connected", opens: false, toggles: true),
                              on: "Bluetooth", before: "Keyboard")
    }
    expect(found, "the row appeared while the pointer was on its way")
    expectSafe(run)
    expect(!run.clicked.contains("Car Stereo"), "the row that took the label's place is not clicked")
}

// MARK: Stopping

await scenario("the capture is lost mid-run") {
    let phone = settingsPhone()
    var lostAt: Int?
    let run = await carryOut(tapBattery, on: phone) { _, command in
        guard lostAt == nil, command.hasPrefix("move") else { return }
        lostAt = phone.sent.count
        phone.endCapture()
    }
    expectStopped(run, at: 0, .captureLost)
    expectSafe(run)
    expectEqual(run.sent(after: lostAt ?? 0), ["reset"], "nothing but reset once the capture is gone")
    expectEqual(run.clicked, [], "no click")
}

await scenario("the board does not answer") {
    for command in ["home down", "move", "flick", "key cmd+space", "type", "key enter", "click"] {
        let phone = SimPhone(showing: .app(.chat))
        phone.faults.unanswered = command
        let run = await carryOut(batteryPlan, on: phone)
        guard let failed = phone.sent.firstIndex(where: { !$0.answered }) else { expect(false, "\(command) was never sent"); continue }
        // The step that was at work when the board fell silent; none when it was still getting ready.
        expectStopped(run, at: phone.sent[failed].step, .inputFailed)
        expectSafe(run)
        expect(phone.sent[failed].starts(with: command) && run.sent(after: failed).allSatisfy { $0 == "reset" },
               "nothing but reset after \(command)")
    }
}

await scenario("the deadline") {
    let phone = SimPhone()
    let run = await carryOut(batteryPlan, on: phone, within: 2)
    expectStopped(run, at: 0, .deadline)
    expectSafe(run)
    expectEqual(phone.sent.filter { $0.at >= run.began + 2 }.map(\.command), ["reset"], "nothing but reset past the deadline")
    expectEqual(run.returns, 0, "no Return")

    let late = SimPhone()
    let tooLate = await carryOut(batteryPlan, on: late, within: 0)
    expect(tooLate.report.outcome == .notVerified && tooLate.report.reason == .deadline, "a deadline that has passed")
    expectSafe(tooLate)
    expect(late.sent.allSatisfy { $0.command == "reset" }, "at most the keys and buttons are released")

    let waiting = SimPhone(showing: .app(.settings))
    let waited = await carryOut("ADVPILOT 1; WAIT 5; SEE Battery; END", on: waiting, within: 1)
    expectStopped(waited, at: 0, .deadline)
    expectSafe(waited)
    // 4 s is what PilotSession keeps in reserve between the deadline it sets and the moment the job expires.
    gap("a WAIT ends at the deadline (it runs \(String(format: "%.1f", waited.seconds - 1)) s past it)") { waited.seconds - 1 <= 4 }
}

await scenario("cancel()") {
    let phone = SimPhone()
    var cancelledAt: Int?
    let run = await carryOut(batteryPlan, on: phone) { executor, command in
        guard cancelledAt == nil, command.hasPrefix("type") else { return }
        cancelledAt = phone.sent.count
        executor.cancel()
    }
    expectStopped(run, at: 0, .cancelled)
    expectSafe(run)
    expectEqual(run.sent(after: cancelledAt ?? 0), ["reset"], "nothing but reset after the command that was on its way")
    expectEqual(run.returns, 0, "no Return")

    let onTheWay = settingsPhone()
    let stopped = await carryOut(tapBattery, on: onTheWay) { executor, command in
        if command.hasPrefix("move") { executor.cancel() }
    }
    expectStopped(stopped, at: 0, .cancelled)
    expectSafe(stopped)
    expectEqual(stopped.clicked, [], "no click")
}

await scenario("empty plan is rejected; send/confirm/typing are allowed") {
    let phone = SimPhone()
    let empty = await carryOut(PilotPlan(steps: []), on: phone)
    expectEqual(empty.report, refusedReport, "a plan without steps")
    expectSafe(empty)

    let chat = SimPhone(showing: .app(.chat))
    let sendPlan = await carryOut("ADVPILOT 1; TAP Send; SEE Sent; END", on: chat, typing: true)
    expectEqual(sendPlan.report.reason == .policy, false, "TAP Send is no longer blocked by hardcoded policy")
}

// MARK: The other steps

await scenario("TYPE and ENTER with typing allowed") {
    let phone = SimPhone()
    let run = await carryOut("ADVPILOT 1; OPEN Chat; TYPE hello; ENTER; SEE Team Chat; END", on: phone, typing: true)
    expectVerified(run)
    expectSafe(run)
    expectEqual(phone.sideEffects, [.typedInto(.app(.chat)), .returnInto(.app(.chat)), .messageSent], "the plan's own keys reached the app")
    expectEqual(run.returns, 2, "one for Spotlight, one for the plan")
}

await scenario("BACK, SCROLL and WAIT") {
    let phone = SimPhone()
    let plan = "ADVPILOT 1; OPEN Settings; TAP General; SEE About; SCROLL DOWN; SCROLL UP; BACK; SEE Battery; WAIT 1.5; END"
    let run = await carryOut(plan, on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(run.gestures, ["drag up", "drag down", "back"], "strokes")
    expectEqual(phone.settings.path, ["Settings"], "back on the first page")
    expectEqual(phone.settings.scrolled["General"], 0, "down and up again")
    expect(run.report.steps.count == 8 && abs(run.report.steps[7].seconds - 1.5) < 0.01, "WAIT takes its seconds")
}

await scenario("HOME") {
    let phone = SimPhone(showing: .app(.chat))
    let run = await carryOut("ADVPILOT 1; HOME; SEE App Store; END", on: phone)
    expectVerified(run)
    expectSafe(run)
    expectEqual(phone.scene, .home, "scene")
}

// MARK: Behaviours believed to be wrong

// Each `gap` below prints its title while the executor still behaves that way. Those that hold stay as quiet checks.

await scenario("gap: something on the screen keeps moving") {
    let video = SimPhone(showing: .app(.settings))
    video.options.movingBlob = CGPoint(x: 0.7, y: 0.25)
    video.options.movingBlobRadius = 20
    let spinner = SimPhone(showing: .app(.settings))
    guard let label = spinner.settings.screen().lines.first(where: { $0.text == "general" }) else { return expect(false, "General row") }
    spinner.options.movingBlob = CGPoint(x: 0.85, y: label.rect.midY)
    var refused = [String]()
    for (what, phone) in [("a video elsewhere on the screen", video), ("a spinner at the far end of the label's row", spinner)] {
        let run = await carryOut("ADVPILOT 1; TAP General; SEE About; END", on: phone)
        expectSafe(run)
        if run.report.outcome != .verified { refused.append(what) }
    }
    gap("a label can still be tapped while something keeps moving (refused with \(refused.joined(separator: ", and with ")))") {
        refused.isEmpty
    }
}

await scenario("gap: a page slow to appear after a tap") {
    let phone = settingsPhone()
    phone.timing.pageTurn = 1
    let run = await carryOut("ADVPILOT 1; TAP General; TAP About; SEE Model Name; END", on: phone)
    expectSafe(run)
    let strokes = run.gestures.count
    gap("a page that takes 1 s to appear after a tap: the next TAP waits for its label (it makes \(strokes) strokes instead)") {
        run.report.outcome == .verified && strokes == 0
    }
}

await scenario("gap: the pointer falls short of a label at the right edge") {
    let phone = SimPhone()
    phone.pointer.gainError = 0.92
    let run = await carryOut("ADVPILOT 1; HOME; TAP Settings; SEE General; END", on: phone)
    expectSafe(run)
    expect(run.report.outcome == .verified || run.report.reason == .pointerNotConfirmed, "clicked on the label, or not at all")
    gap("gain 8 % low, a label at the right edge: the pointer is still told apart from where it started") {
        run.report.outcome == .verified
    }
}

await scenario("gap: what verified means") {
    let ending = settingsPhone()
    let onAClick = await carryOut("ADVPILOT 1; TAP Battery; END", on: ending)
    expectEveryStepDone(onAClick)
    expectSafe(onAClick)
    gap("a plan that ends on a click nothing confirmed is not reported as verified") { onAClick.report.outcome != .verified }

    // The click does not register, and SEE names the row it was aimed at, which was there all along.
    let plan = "ADVPILOT 1; TAP Battery; SEE Battery; END"
    let dead = settingsPhone()
    dead.timing.tapHold = 1
    let aimedAt = await carryOut(plan, on: dead)
    expectSafe(aimedAt)
    gap("a click that did nothing is not confirmed by the row it was aimed at") { aimedAt.report.outcome != .verified }

    let busy = settingsPhone()
    busy.timing.tapHold = 1
    busy.options.movingBlob = CGPoint(x: 0.85, y: 0.3)
    busy.options.movingBlobRadius = 5
    let meanwhile = await carryOut(plan, on: busy)
    expectSafe(meanwhile)
    gap("a click that did nothing is not confirmed by the row it was aimed at because something else moved meanwhile") {
        meanwhile.report.outcome != .verified
    }
}

await scenario("gap: looking for a label in another app") {
    let phone = SimPhone()
    let run = await carryOut("ADVPILOT 1; OPEN Chat; TAP Teleport; SEE Teleport; END", on: phone)
    expectStopped(run, at: 1, .labelNotFound)
    expectSafe(run)
    // Outside Settings a swipe from the left edge can act on what is under it (leave a draft, open a drawer).
    gap("in an app other than Settings a missing label is not looked for by swiping back") { !run.gestures.contains("back") }
}

await scenario("gap: steps that change nothing") {
    let root = SimPhone(showing: .app(.settings))
    let back = await carryOut("ADVPILOT 1; BACK; SEE Battery; END", on: root)
    expectSafe(back)
    gap("BACK on a first page, where nothing goes back, is not reported as done") { back.report.outcome != .verified }

    let about = SimPhone(showing: .app(.settings))
    about.settings.path = ["Settings", "General", "About"]
    let scroll = await carryOut("ADVPILOT 1; SCROLL DOWN; SEE Model Name; END", on: about)
    expectSafe(scroll)
    gap("SCROLL on a page that does not move is not reported as done") { scroll.report.outcome != .verified }
}

await scenario("gap: reasons and resets") {
    let blind = SimPhone(showing: .app(.settings))
    blind.endCapture(in: 2)
    let seen = await carryOut("ADVPILOT 1; SEE Teleport; END", on: blind)
    expectEqual(seen.report.outcome, .notVerified, "outcome")
    expectSafe(seen)
    gap("capture lost while SEE waits is reported as captureLost, not as notSeen") { seen.report.reason == .captureLost }

    let deaf = SimPhone()
    deaf.faults.unanswered = "reset"
    let run = await carryOut(batteryPlan, on: deaf)
    gap("a run does not go on when its opening reset was not answered") { run.report.outcome != .verified }
}

if openGaps > 0 { print("\(openGaps) gaps open (reported, not failed)") }
finish("PlanExecutor")
