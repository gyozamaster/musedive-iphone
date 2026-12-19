#if !LAB_PAD
import CoreGraphics
import Foundation
import UIKit

/// Executes universal, app-agnostic iPhone commands (screen capture + OCR, coordinate/label tap,
/// Unicode/Japanese typing via paste or HID, keys, swipes, app opening) for Muse or any AI agent.
@MainActor
final class PhoneController {
    private weak var session: PilotSession?
    let gate = CommandGate()
    private var previousResult: Double?
    private var arrival = 0.0
    var timing = CommandTiming()
    var topHidden = false
    // Replaying a gesture can move the caret or discard a selection, so only clear may reuse a single tap.
    var lastTapPoint: CGPoint?

    init(session: PilotSession) {
        self.session = session
    }

    /// `arrived`: when Muse's call came in, before the app's own wait for the result notice.
    func handle(command: String, params: [String: Any], reservation: CommandGate.Ticket? = nil,
                arrived: Double? = nil) async -> [String: Any] {
        if command == "device.health" {
            guard let session else { return fail("session unavailable") }
            return healthPayload(session)
        }
        let timeline = PilotPerformance.timeline
        let interval = timeline.beginInterval("Phone command", id: timeline.makeSignpostID())
        defer { timeline.endInterval("Phone command", interval) }
        let entered = HostClock.seconds
        let start = arrived ?? entered
        let acquired = await gate.enter(reservation ?? gate.reserve())
        let wait = HostClock.seconds - entered
        let cue = arrived.map { entered - $0 }
        defer {
            let end = HostClock.seconds
            let trace = acquired ? timing : CommandTiming(queue: wait, cue: cue)
            IntentTrace.note(trace.line(command: command, start: start, end: end, previous: previousResult))
            previousResult = HostClock.seconds
            if acquired { gate.leave() }
        }
        guard acquired else { return fail("another phone action is still running (queue timeout)") }
        timing = CommandTiming(queue: wait, cue: cue)
        arrival = start
        guard let session else { return fail("session unavailable") }
        session.screen.watchMotion(true)
        defer { session.screen.watchMotion(false) }
        // Fork customization: action commands show the sagyou icon while they run and a
        // kanryou flash after; pure observation (screen/capture/health) leaves the icon alone.
        let isAction = ["phone.tap", "phone.type", "phone.key", "phone.swipe",
                        "phone.home", "phone.back", "phone.open", "phone.run"].contains(command)
        if isAction { HiyoIconSwitcher.commandBegan() }
        defer { if isAction { HiyoIconSwitcher.commandEnded() } }

        topHidden = command.hasPrefix("phone.") && FinishNotifier.shared.bannerWait > 0
        var result = await SnapshotTrace.$record.withValue({ [weak self] snap in
            guard let self else { return }
            if let seconds = snap.ocrSeconds { timing.ocr = (timing.ocr ?? 0) + seconds }
            if snap.ocrCached { timing.ocrCached = true }
            if let seconds = snap.jpegSeconds { timing.jpeg = seconds }
        }) {
            await perform(session, command: command, params: params)
        }
        if topHidden {
            var payload = result["payload"] as? [String: Any] ?? [:]
            payload["top_hidden"] = true
            result["payload"] = payload
        }
        return result
    }

    private func perform(_ session: PilotSession, command: String, params: [String: Any]) async -> [String: Any] {
        switch command {
        case "camera.capture":
            return await captureCamera(session, params: params)
        case "phone.screen":
            return await captureScreen(session, params: params)
        default:
            break
        }

        if command != "phone.type" { lastTapPoint = nil }
        defer { if command == "phone.type" { lastTapPoint = nil } }
        guard session.prepared, let cal = session.calibration else {
            return fail("iPhone not ready: open \(AppName.display) and tap “Prepare and wait” (準備して待機する on a Japanese iPhone) (hid=\(session.link.hid), screen=\(session.screen.isSharing), calibrated=\(session.calibration != nil))")
        }

        switch command {
        case "phone.tap":
            return await tap(session, cal: cal, params: params)
        case "phone.type":
            var result = await focusAndType(session, cal: cal, params: params)
            if result["ok"] as? Bool == false {
                var payload = result["payload"] as? [String: Any] ?? [:]
                payload["keyboard_bridge_status"] = session.keyboard.lastStatus
                payload["keyboard_ext_seen"] = session.keyboard.extensionSeen
                result["payload"] = payload
            }
            IntentTrace.note(TypingFailureNote.traceLine(params: params, result: result))
            return result
        case "phone.key":
            return await pressKey(session, cal: cal, params: params)
        case "phone.swipe":
            return await swipe(session, cal: cal, params: params)
        case "phone.home":
            return await goHome(session, cal: cal)
        case "phone.back":
            return await goBack(session, cal: cal)
        case "phone.open":
            return await openApp(session, cal: cal, params: params)
        case "phone.run":
            return await runPlan(session, cal: cal, params: params)
        default:
            return fail("unknown command: \(command)")
        }
    }

    // MARK: - Observation

    private func healthPayload(_ session: PilotSession) -> [String: Any] {
        let size = screenSize(session)
        return [
            "ok": true,
            "payload": ([
                "ready": session.prepared,
                "hid_connected": session.link.hid,
                "screen_sharing": session.screen.isSharing,
                "calibrated": session.calibration != nil,
                "muse_connected": session.muse.connected,
                "keyboard_bridge_running": session.keyboard.running,
                "keyboard_ext_seen": session.keyboard.extensionSeen,
                "keyboard_bridge_status": session.keyboard.lastStatus,
                "keyboard_bridge_error": session.keyboard.lastError ?? "",
                "screen_width": Int(size.width.rounded()),
                "screen_height": Int(size.height.rounded()),
            ] as [String: Any]).merging(HiyoIconSwitcher.statusPayload) { _, new in new },
        ]
    }

    // MARK: - Actions

    /// Guides the pointer to `goal` using closed-loop visual tracking (fast grayscale grid diffs).
    /// Falls back to calibrated dead-reckoning if an animated screen prevents isolating the pointer.
    func movePointer(to goal: CGPoint, session: PilotSession, cal: PointerCalibration) async throws -> Bool {
        let size = cal.screen
        let timeline = PilotPerformance.timeline
        let interval = timeline.beginInterval("Pointer tracking", id: timeline.makeSignpostID())
        defer { timeline.endInterval("Pointer tracking", interval) }
        let probeUnits = 45
        let slack = CGSize(width: 10, height: 10)
        let pointerWindow = CGSize(width: 0.14, height: 0.08)
        let reach = Double(probeUnits) * cal.gainX
        let fromLeft = goal.x - reach >= cal.home.x + 4
        let step = fromLeft ? probeUnits : -probeUnits

        var expected = try await park(at: CGPoint(x: goal.x - (fromLeft ? reach : -reach), y: goal.y), session: session, cal: cal)
        let barRow = !PhoneCommand.pageRows.contains(goal.y / size.height)
        for round in 0..<4 {
            if timing.rounds != nil { timing.rounds = round + 1 }
            let start = session.clock.now
            await session.screen.waitForQuiet(after: start, probe: true, anyFrame: barRow)
            let before = await session.screen.heldGrid()
            let beforeWait = session.clock.now - start
            try await session.link.send("move \(step) 0 \(PointerCalibration.speed)")
            let moved = session.clock.now
            let after = await session.screen.captureGrid(afterMove: moved, timeout: 0.5)
            timing.grids.append((beforeWait, session.clock.now - moved))
            let landing = CGPoint(x: expected.x + Double(step) * cal.gainX, y: expected.y)
            guard let a = before, let b = after?.grid,
                  let seen = PointerMath.pointerShift(
                    before: a, after: b,
                    expectedStart: CGPoint(x: expected.x / size.width, y: expected.y / size.height),
                    expectedEnd: CGPoint(x: landing.x / size.width, y: landing.y / size.height),
                    radius: pointerWindow
                  ) else {
                // Animated screen or edge: fall back to direct calibrated dead-reckoning onto goal.
                _ = try await park(at: goal, session: session, cal: cal)
                await session.clock.sleep(0.1)
                return false
            }
            let at = CGPoint(x: seen.end.x * size.width, y: seen.end.y * size.height)
            // 20 pt = the calibration's largest residual: a change farther from where the pointer should be may be an
            // animation, which proves nothing about AssistiveTouch.
            if abs(at.x - landing.x) <= 20, abs(at.y - landing.y) <= 20 { session.notePointerSeen() }
            if abs(goal.x - at.x) <= slack.width, abs(goal.y - at.y) <= slack.height {
                return true
            }
            if round == 3 {
                let fix = PointerMath.correction(from: at, to: goal, cal)
                if fix.dx != 0 || fix.dy != 0 {
                    try await session.link.send("move \(fix.dx) \(fix.dy) \(PointerCalibration.speed)")
                    await session.clock.sleep(0.08)
                }
                return true
            }
            let fix = PointerMath.correction(from: at, to: goal, cal)
            try await session.link.send("move \(fix.dx - step) \(fix.dy) \(PointerCalibration.speed)")
            expected = CGPoint(x: at.x + Double(fix.dx - step) * cal.gainX, y: at.y + Double(fix.dy) * cal.gainY)
        }
        return false
    }

    @discardableResult
    func park(at point: CGPoint, session: PilotSession, cal: PointerCalibration) async throws -> CGPoint {
        let way = PointerMath.approach(to: point, cal)
        try await session.link.send(way.fromHomeDown ? "home down" : "home")
        if way.dx != 0 { try await session.link.send("move \(way.dx) 0 \(PointerCalibration.speed)") }
        if way.dy != 0 { try await session.link.send("move 0 \(way.dy) \(PointerCalibration.speed)") }
        return way.lands
    }

    private func focusAndType(_ session: PilotSession, cal: PointerCalibration, params: [String: Any]) async -> [String: Any] {
        guard let target = PhoneCommand.focus(params), let text = params["text"] as? String, !text.isEmpty else {
            return await typeText(session, cal: cal, params: params)
        }
        guard PhoneCommand.focusIsComplete(target) else { return fail("phone.type needs both x and y, or a label, to tap first") }
        lastTapPoint = nil
        let focus = await tap(session, cal: cal, params: target, focus: true)
        guard focus["ok"] as? Bool == true, let tapped = focus["payload"] as? [String: Any] else { return focus }
        var result = await typeText(session, cal: cal, params: params)
        var payload = result["payload"] as? [String: Any] ?? [:]
        payload["tapped_x"] = tapped["tapped_x"]
        payload["tapped_y"] = tapped["tapped_y"]
        result["payload"] = payload
        return result
    }

    private func typeText(_ session: PilotSession, cal: PointerCalibration, params: [String: Any]) async -> [String: Any] {
        guard let text = params["text"] as? String, !text.isEmpty else {
            return fail("phone.type requires non-empty text")
        }
        let enter = (params["enter"] as? Bool) ?? false
        let clear = (params["clear"] as? Bool) ?? false
        let convert = (params["convert"] as? Bool) ?? true
        let commit = (params["commit"] as? Bool) ?? true
        let refocus = (params["refocus"] as? Bool) ?? true
        let requestedMethod = ((params["method"] as? String) ?? "auto").lowercased()
        let pureASCII = JapaneseRomaji.isPureASCII(text)

        do {
            // Foreground direct paste: works cleanly when Adv Pilot itself is already active.
            if UIApplication.shared.applicationState == .active,
               requestedMethod == "paste" || (!pureASCII && requestedMethod == "auto") {
                if clear {
                    do { try await clearTypingField(session) }
                    catch { return clearFailure() }
                }
                UIPasteboard.general.string = text
                if UIPasteboard.general.string == text {
                    await session.clock.sleep(0.12)
                    try await session.link.send("key cmd+v")
                    if enter {
                        await session.clock.sleep(0.15)
                        try await session.link.send("key enter")
                    }
                    await session.clock.sleep(0.45)
                    let after = await session.screen.captureSnapshot(includeImage: false)
                    return [
                        "ok": true,
                        "payload": [
                            "method": "paste",
                            "pasteboard_changed": true,
                            "length": text.count,
                            "texts": after.map { formatTexts($0.texts, screenSize: cal.screen) } ?? [],
                        ] as [String: Any],
                    ]
                }
            }

            // 1. Zero-app-switch Custom Keyboard Extension (`AgentFlickKeyboard`):
            // Preferred for Japanese, Kanji, Emoji, spaces, newlines when requested or in `auto` mode.
            let hasNewline = text.contains("\n") || text.contains("\r")
            let wantKeyboardExt = requestedMethod == "keyboard_ext"
                || (requestedMethod == "auto" && (!pureASCII || hasNewline))
            if wantKeyboardExt {
                return await keyboardExtensionInsert(text: text, clear: clear, enter: enter,
                    auto: requestedMethod == "auto", refocus: refocus, session: session, cal: cal)
            }

            // 2. Explicit clipboard_hop / paste fallback:
            // briefly foreground Adv Pilot to write UIPasteboard cleanly (iOS 27 ignores background writes),
            // swipe back to the previous app, optionally re-tap before clearing, and paste with hardware Cmd+V.
            let wantClipboardHop = requestedMethod == "clipboard_hop"
                || requestedMethod == "paste"
            if wantClipboardHop {
                return await clipboardHopPaste(
                    text: text,
                    clear: clear,
                    enter: enter,
                    refocus: refocus,
                    session: session,
                    cal: cal
                )
            }

            if clear {
                do { try await clearTypingField(session) }
                catch { return clearFailure() }
            }

            var usedMethod = "hid"
            var switchedKeyboard = false
            var romajiLog = [String]()

            if requestedMethod == "hid", pureASCII {
                let switched = try await typeASCIISegment(text, session: session)
                switchedKeyboard = switchedKeyboard || switched
                usedMethod = "hid"
            } else if requestedMethod == "romaji", pureASCII {
                // Caller explicitly passed raw romaji to feed into Japanese IME.
                let switched = try await typeJapaneseSegment(
                    romaji: text,
                    needsConvert: convert,
                    commit: commit,
                    session: session
                )
                switchedKeyboard = switchedKeyboard || switched
                romajiLog.append(text)
                usedMethod = "romaji"
            } else {
                let segments = JapaneseRomaji.segments(of: text)
                guard !segments.isEmpty else {
                    return fail("no typeable characters in text (use method='clipboard_hop' for emoji/Unicode)")
                }
                for seg in segments {
                    switch seg {
                    case .newline:
                        try await session.link.send("key enter")
                        await session.clock.sleep(0.15)
                    case .ascii(let str):
                        let switched = try await typeASCIISegment(str, session: session)
                        switchedKeyboard = switchedKeyboard || switched
                    case .japanese(_, _, let romaji, let needsConvert):
                        usedMethod = "romaji"
                        romajiLog.append(romaji)
                        let switched = try await typeJapaneseSegment(
                            romaji: romaji,
                            needsConvert: convert && needsConvert,
                            commit: commit,
                            session: session
                        )
                        switchedKeyboard = switchedKeyboard || switched
                    }
                }
            }

            if enter {
                await session.clock.sleep(0.15)
                try await session.link.send("key enter")
            }
            await session.clock.sleep(0.45)
            let after = await session.screen.captureSnapshot(includeImage: false)
            var payload: [String: Any] = [
                "method": usedMethod,
                "switched_keyboard": switchedKeyboard,
                "committed": false,
                "commit_requested": commit,
                "length": text.count,
                "texts": after.map { formatTexts($0.texts, screenSize: cal.screen) } ?? [],
            ]
            if !romajiLog.isEmpty {
                payload["romaji"] = romajiLog.joined(separator: " ")
            }
            return ["ok": true, "payload": payload]
        } catch {
            return fail("type failed. Check the field before retrying.")
        }
    }

    /// Sends ASCII text via the board HID. Because the firmware's `ble_link.cpp` calls `v.trim()` on every
    /// BLE line, leading/trailing spaces are sent as explicit `key space` commands so no space is lost.
    private func sendTypeChunked(_ ascii: String, session: PilotSession) async throws {
        var idx = ascii.startIndex
        while idx < ascii.endIndex {
            if ascii[idx] == " " {
                try await session.link.send("key space")
                idx = ascii.index(after: idx)
                if idx < ascii.endIndex { await session.clock.sleep(0.05) }
                continue
            }
            var end = ascii.index(idx, offsetBy: 36, limitedBy: ascii.endIndex) ?? ascii.endIndex
            // Avoid ending a `type` chunk on a space (which the firmware's `v.trim()` would strip).
            while end > idx, ascii[ascii.index(before: end)] == " " {
                end = ascii.index(before: end)
            }
            let chunk = String(ascii[idx..<end])
            if !chunk.isEmpty {
                try await session.link.send("type \(chunk)")
            }
            idx = end
            if idx < ascii.endIndex { await session.clock.sleep(0.06) }
        }
    }

    /// Types ASCII text via the board HID. If iOS hardware keyboard was left in Japanese Romaji mode
    /// (causing kana instead of ASCII to appear), cancels the composition with Esc, toggles language
    /// via Ctrl+Space, and retypes cleanly.
    private func typeASCIISegment(_ str: String, session: PilotSession) async throws -> Bool {
        let letters = str.filter { $0.isASCII && $0.isLetter }
        guard letters.count >= 2 else {
            try await sendTypeChunked(str, session: session)
            await session.clock.sleep(0.12)
            return false
        }
        let beforeSnap = await session.screen.captureSnapshot(includeImage: false)
        let beforeFolded = Set((beforeSnap?.texts ?? []).map { ScreenText.fold($0.text) })
        let probe = String(ScreenText.fold(str).prefix(8))

        var switched = false
        for attempt in 0..<3 {
            try await sendTypeChunked(str, session: session)
            await session.clock.sleep(0.25)
            let afterSnap = await session.screen.captureSnapshot(includeImage: false)
            let afterRaw = (afterSnap?.texts ?? []).map(\.text)
            let afterFolded = afterRaw.map(ScreenText.fold)
            if afterFolded.contains(where: { $0.contains(probe) }) {
                return switched
            }
            let newJapanese = zip(afterRaw, afterFolded).contains { raw, folded in
                !beforeFolded.contains(folded) && JapaneseRomaji.containsJapanese(raw)
            }
            guard newJapanese, attempt < 2 else { return switched }
            // Cancel the uncommitted Japanese IME composition and toggle hardware keyboard language.
            try await session.link.send("key esc")
            await session.clock.sleep(0.15)
            try await session.link.send("key ctrl+space")
            await session.clock.sleep(0.35)
            switched = true
        }
        return switched
    }

    /// Types Japanese text as ASCII romaji into iOS's hardware Japanese Romaji IME.
    /// If the hardware keyboard is currently in English mode (raw romaji appears verbatim on screen),
    /// erases just those characters, switches keyboard language via Ctrl+Space, and retypes.
    private func typeJapaneseSegment(
        romaji: String,
        needsConvert: Bool,
        commit: Bool,
        session: PilotSession
    ) async throws -> Bool {
        let beforeSnap = await session.screen.captureSnapshot(includeImage: false)
        let beforeFolded = Set((beforeSnap?.texts ?? []).map { ScreenText.fold($0.text) })
        let probeLetters = String(romaji.filter { $0.isASCII && $0.isLetter }.lowercased().prefix(8))

        var switched = false
        for attempt in 0..<3 {
            try await sendTypeChunked(romaji, session: session)
            await session.clock.sleep(0.25)
            guard probeLetters.count >= 2, attempt < 2 else { break }
            let afterSnap = await session.screen.captureSnapshot(includeImage: false)
            let afterFolded = (afterSnap?.texts ?? []).map { ScreenText.fold($0.text) }
            let rawEnglishAppeared = afterFolded.contains { text in
                !beforeFolded.contains(text) && text.contains(probeLetters)
            }
            if !rawEnglishAppeared { break }
            // Erase only the characters we just typed, toggle hardware keyboard language, and retry.
            for _ in 0..<romaji.count {
                try await session.link.send("key backspace")
            }
            await session.clock.sleep(0.12)
            try await session.link.send("key ctrl+space")
            await session.clock.sleep(0.35)
            switched = true
        }

        if needsConvert {
            try await session.link.send("key space")
            await session.clock.sleep(0.28)
        }
        if commit {
            try await session.link.send("key enter")
            await session.clock.sleep(0.22)
        }
        return switched
    }

    private func pressKey(_ session: PilotSession, cal: PointerCalibration, params: [String: Any]) async -> [String: Any] {
        guard let key = params["key"] as? String, !key.isEmpty,
              !key.unicodeScalars.contains(where: { $0.value < 0x21 || $0.value == 0x7F }) else {
            return fail("phone.key requires a valid key name (e.g. enter, backspace, cmd+v)")
        }
        let before = await session.screen.heldGrid()
        do {
            try await session.link.send("key \(key)")
            return await actionResult(session, cal: cal, before: before, fields: ["key": key])
        } catch {
            return fail("key failed: \(error.localizedDescription)")
        }
    }

    private func swipe(_ session: PilotSession, cal: PointerCalibration, params: [String: Any]) async -> [String: Any] {
        let size = cal.screen
        let speed = max(1, min(40, (params["speed"] as? NSNumber)?.intValue ?? 12))
        let start: CGPoint
        let end: CGPoint

        if let dir = (params["direction"] as? String)?.lowercased() {
            switch dir {
            case "down":
                // Scroll down the list (finger drags up)
                start = CGPoint(x: size.width * 0.5, y: size.height * 0.68)
                end = CGPoint(x: size.width * 0.5, y: size.height * 0.32)
            case "up":
                // Scroll up the list (finger drags down)
                start = CGPoint(x: size.width * 0.5, y: size.height * 0.32)
                end = CGPoint(x: size.width * 0.5, y: size.height * 0.68)
            case "left":
                start = CGPoint(x: size.width * 0.8, y: size.height * 0.5)
                end = CGPoint(x: size.width * 0.2, y: size.height * 0.5)
            case "right":
                start = CGPoint(x: size.width * 0.2, y: size.height * 0.5)
                end = CGPoint(x: size.width * 0.8, y: size.height * 0.5)
            default:
                return fail("unknown direction: \(dir) (use down, up, left, right)")
            }
        } else if let fx = params["from_x"] as? NSNumber, let fy = params["from_y"] as? NSNumber,
                  let tx = params["to_x"] as? NSNumber, let ty = params["to_y"] as? NSNumber {
            start = CGPoint(x: max(2, min(size.width - 2, fx.doubleValue)), y: max(2, min(size.height - 2, fy.doubleValue)))
            end = CGPoint(x: max(2, min(size.width - 2, tx.doubleValue)), y: max(2, min(size.height - 2, ty.doubleValue)))
        } else {
            return fail("phone.swipe requires direction or from_x/from_y/to_x/to_y")
        }

        let dx = max(-1500, min(1500, Int(((end.x - start.x) / max(0.2, cal.gainX)).rounded())))
        let dy = max(-1500, min(1500, Int(((end.y - start.y) / max(0.2, cal.gainY)).rounded())))
        let before = await session.screen.heldGrid()
        do {
            try await session.link.send("reset")
            _ = try await park(at: start, session: session, cal: cal)
            try await session.link.send("flick \(dx) \(dy) \(speed)")
            try await session.link.send("home down")
            return await actionResult(session, cal: cal, before: before)
        } catch {
            try? await session.link.send("reset")
            return fail("swipe failed: \(error.localizedDescription)")
        }
    }

    private func goHome(_ session: PilotSession, cal: PointerCalibration) async -> [String: Any] {
        let before = await session.screen.heldGrid()
        let report = await runNavigation(.home, session: session, cal: cal, limit: navigationLimit("phone.home", cap: 20))
        return await actionResult(session, cal: cal, before: before, plan: report,
                                  fields: ["outcome": report.outcome.rawValue, "reason": report.reason.rawValue])
    }

    private func runNavigation(_ step: PilotPlan.Step, session: PilotSession, cal: PointerCalibration,
                               limit: Double) async -> RunReport {
        let executor = PlanExecutor(hands: session.link, eyes: session.screen, clock: session.clock,
                                    calibration: cal, policy: SafetyPolicy(allowTyping: true))
        let report = await executor.run(PilotPlan(steps: [step]), deadline: session.clock.now + limit)
        IntentTrace.note(report.traceLine(of: 1))
        return report
    }

    private func goBack(_ session: PilotSession, cal: PointerCalibration) async -> [String: Any] {
        let size = cal.screen
        let before = await session.screen.heldGrid()
        do {
            try await session.link.send("reset")
            _ = try await park(at: CGPoint(x: cal.home.x, y: size.height * 0.105), session: session, cal: cal)
            try await session.link.send("move -180 0 \(PointerCalibration.speed)")
            try await session.link.send("flick 300 0 20")
            try await session.link.send("home down")
            return await actionResult(session, cal: cal, before: before)
        } catch {
            try? await session.link.send("reset")
            return fail("back failed: \(error.localizedDescription)")
        }
    }

    private func openApp(_ session: PilotSession, cal: PointerCalibration, params: [String: Any]) async -> [String: Any] {
        guard let name = (params["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return fail("phone.open requires app name")
        }
        let asciiQuery = name.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let before = await session.screen.heldGrid()
        if !asciiQuery.isEmpty {
            let report = await runNavigation(.open(names: [name]), session: session, cal: cal,
                                             limit: navigationLimit("phone.open", cap: 35))
            if report.outcome == .verified {
                return await actionResult(session, cal: cal, before: before, plan: report, fields: ["opened": name])
            }
            session.screen.want([])
            return fail(PhoneCommand.openFailure(name: name, reason: report.reason))
        }
        // Non-ASCII app name: Home -> Spotlight -> Romaji IME typing -> Enter
        let home = await runNavigation(.home, session: session, cal: cal, limit: navigationLimit("phone.open", cap: 20))
        session.screen.want([])
        guard home.outcome == .verified else { return fail("could not reach Home Screen") }
        do {
            try await session.link.send("key cmd+space")
            await session.clock.sleep(0.8)
            let romaji = JapaneseRomaji.toRomaji(name)
            guard !romaji.isEmpty else { return fail("cannot convert app name to romaji: \(name)") }
            _ = try await typeJapaneseSegment(
                romaji: romaji,
                needsConvert: JapaneseRomaji.needsConversion(name),
                commit: true,
                session: session
            )
            await session.clock.sleep(0.6)
            try await session.link.send("key enter")
            return await actionResult(session, cal: cal, before: before, fields: ["opened": name])
        } catch {
            return fail("open \(name) failed: \(error.localizedDescription)")
        }
    }

    private func runPlan(_ session: PilotSession, cal: PointerCalibration, params: [String: Any]) async -> [String: Any] {
        guard let planText = params["plan"] as? String else { return fail("phone.run requires plan") }
        let plan: PilotPlan
        do { plan = try PlanText.parse(planText) } catch { return fail("invalid plan: \(error)") }
        let report = await session.execute(plan, source: "Muse", limit: navigationLimit("phone.run", cap: 110))
        return await actionResult(session, cal: cal, before: nil, plan: report, planSteps: plan.steps.count,
                                  stoppedBy: session.stopCause, fields: [
            "outcome": report.outcome.rawValue, "reason": report.reason.rawValue, "failed_step": report.failedStep as Any
        ])
    }

    // MARK: - Helpers

    /// A plan's budget shortened by the time this command already spent in line, so its result reaches Muse in time.
    private func navigationLimit(_ command: String, cap: Double) -> Double {
        PhoneCommand.planLimit(timeout: MuseBridge.timeoutSeconds(command) ?? cap + 10,
                               elapsed: HostClock.seconds - arrival, cap: cap)
    }

    func screenSize(_ session: PilotSession) -> CGSize {
        if let screen = session.calibration?.screen { return screen }
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            return scene.screen.bounds.size
        }
        return CGSize(width: 390, height: 844)
    }

    func formatTexts(_ items: [ScreenFeed.TextItem], screenSize size: CGSize) -> [[String: Any]] {
        visibleTexts(items)
            .sorted { a, b in
                if abs(a.rect.midY - b.rect.midY) > 0.015 { return a.rect.midY < b.rect.midY }
                return a.rect.midX < b.rect.midX
            }
            .map { item in
                [
                    "text": item.text,
                    "x": Int((item.rect.midX * size.width).rounded()),
                    "y": Int((item.rect.midY * size.height).rounded()),
                    "w": Int((item.rect.width * size.width).rounded()),
                    "h": Int((item.rect.height * size.height).rounded()),
                ]
            }
    }

    func fail(_ message: String) -> [String: Any] {
        ["ok": false, "error": message]
    }
}
#endif
