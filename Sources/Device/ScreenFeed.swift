// Portions adapted from ESP32 iPhone Agent (ios/IPhoneAgent/Video/ScreenCaptureFeed.swift, commit 5e47d3b),
// Copyright (c) 2026 Henry Yuan. Licensed under the MIT License; see THIRD_PARTY_NOTICES.md.

// ScreenCaptureKit is absent from the simulator SDK; SimulatorScreenFeed.swift stands in there.
#if !targetEnvironment(simulator)
import Combine
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import UIKit
import Vision
@preconcurrency import ScreenCaptureKit

/// The phone's own screen, captured and read on the device. Frames arrive only while something on the screen changes.
@MainActor
final class ScreenFeed: ObservableObject {
    @Published private(set) var isSharing = false
    @Published private(set) var choosing = false
    @Published private(set) var message = String(localized: "Screen sharing is off")
    let store = ScreenStore()
    /// Timing of a wait that never saw the screen come to rest (counts and ages only), for diagnosing a run.
    var onUnsettled: ((String) -> Void)?
    private let picker = SCContentSharingPicker.shared
    private lazy var receiver = PickerBridge(self)
    private var stream: SCStream?
    private var sink: FrameSink?
    private var generation: UUID?
    private var observing = false
    private var stoppedAt = -Double.infinity

    /// iOS does not show the sharing sheet again right after a capture has ended: asked at once it shows nothing, and
    /// keeps showing nothing for the next minute; asked 1 s later it does. 2 s leaves a margin.
    var mayAsk: Bool { HostClock.seconds - stoppedAt >= 2 }

    func start() {
        guard !isSharing, !choosing, UIApplication.shared.applicationState == .active else { return }
        guard picker.isAvailable else {
            message = String(localized: "Screen sharing is not available. Check iOS and the device's restrictions.")
            return
        }
        store.reset(); generation = UUID(); choosing = true
        message = String(localized: "On the iOS sheet, choose “\(SystemPath.shareEntireScreen())”")
        var settings = SCContentSharingPickerConfiguration()
        settings.showsMicrophoneControl = false
        picker.defaultConfiguration = settings
        picker.add(receiver); observing = true
        picker.isActive = true
        picker.present(using: .display)
    }

    var selectionPending: Bool { choosing && stream == nil }
    var awaitingSelection: Bool { selectionPending && observing && picker.isActive }

    func selected(_ filter: SCContentFilter) async {
        guard choosing, stream == nil, let id = generation else { return }
        guard filter.style == .display else {
            await stop(String(localized: "Share the entire screen: choose “\(SystemPath.shareEntireScreen())”"))
            return
        }
        let shape = filter.contentRect.size
        guard shape.width > 0, shape.height > 0 else { await stop(String(localized: "Cannot get the screen size")); return }
        let c = SCStreamConfiguration()
        let scale = min(1, 768 / max(shape.width, shape.height))
        c.width = max(2, Int(shape.width * scale) / 2 * 2)
        c.height = max(2, Int(shape.height * scale) / 2 * 2)
        c.capturesAudio = false
        c.captureDynamicRange = .SDR
        let output = FrameSink(store)
        let run = SCStream(filter: filter, configuration: c, delegate: receiver)
        sink = output; stream = run
        do {
            try run.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try await run.startCapture()
            guard id == generation else { try? await run.stopCapture(); return }
            choosing = false; isSharing = true
            message = String(localized: "Sharing the screen (the text read after each operation goes to Muse, and a picture when asked)")
        } catch {
            if id == generation { await stop(String(localized: "Cannot start screen sharing: \(error.localizedDescription)")) }
        }
    }

    func cancelled() async {
        guard choosing, stream == nil else { return }
        await stop(String(localized: "Screen sharing was cancelled"))
    }

    func failed(_ error: Error, stream candidate: SCStream? = nil) async {
        if let candidate, stream !== candidate { return }
        #if !LAB_PAD
        IntentTrace.note("stream error=\((error as NSError).code)")
        #endif
        await stop(String(localized: "Screen sharing ended: \(error.localizedDescription)"))
    }

    func stop(_ text: String = String(localized: "Screen sharing is off"), caller: StaticString = #function) async {
        #if !LAB_PAD
        if isSharing { IntentTrace.note("sharing stopped by \(caller)") }
        #endif
        generation = nil; choosing = false; isSharing = false
        let oldRun = stream; stream = nil; sink = nil
        store.reset()
        if observing { picker.isActive = false; picker.remove(receiver); observing = false }
        message = text
        try? await oldRun?.stopCapture()
        if oldRun != nil { stoppedAt = HostClock.seconds }
    }

    /// Red and green share of a region of the screen (fractions), for the in-app click test. nil stops measuring.
    func measureColour(in region: CGRect?) { store.setColourRegion(region) }
    var colour: ScreenStore.Colour? { store.colour }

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

    /// Captures the current screen on demand as JPEG + full OCR text boxes + grayscale grid.
    func captureSnapshot(maxDimension: CGFloat = 768, quality: CGFloat = 0.65,
                         includeImage: Bool = true, recognize: Bool = true,
                         onJPEG: (@Sendable (Data) -> Void)? = nil, timeout: Double = 3.0) async -> Snapshot? {
        guard isSharing, let sink else { return nil }
        let timeline = PilotPerformance.timeline
        let interval = timeline.beginInterval("Screen snapshot", id: timeline.makeSignpostID())
        defer { timeline.endInterval("Screen snapshot", interval) }
        let result: Snapshot? = await withCheckedContinuation { cont in
            let box = OnceContinuation(cont)
            let options = FrameSink.Options(maxDimension: maxDimension, quality: quality, includeImage: includeImage,
                                            recognize: recognize, onJPEG: onJPEG)
            sink.requestSnapshot(id: ObjectIdentifier(box), options: options) { snap in
                box.resume(returning: snap)
            }
            box.after(timeout) {
                sink.expireSnapshot(ObjectIdentifier(box))
                box.resume(returning: nil)
            }
        }
        #if !LAB_PAD
        if let result { SnapshotTrace.record?(result) }
        #endif
        return result
    }

    /// `anyFrame` counts every frame, also those of the status bar and the home bar, which motion leaves out.
    func waitForQuiet(after start: Double, verified: Bool = false, probe: Bool = false, anyFrame: Bool = false) async {
        while isSharing && !Task.isCancelled {
            let latest = anyFrame ? store.newestFrame : store.newestMotion, now = HostClock.seconds
            let state = probe ? ActionSettle.probe(action: start, latest: latest, now: now)
                              : ActionSettle.decision(action: start, latest: latest, now: now, verified: verified)
            guard state == .waiting else { return }
            // Poll well below the quiet interval (10–50 ms), without requesting frames on a still screen.
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// While watched, frames are compared so that a blinking caret does not keep a wait for a still screen going.
    func watchMotion(_ on: Bool) { store.watchMotion(on) }
    var newestMotion: Double { store.newestMotion }
    var caretBlinks: Bool { store.caretBlinks }

    func heldGrid() async -> ProbeLogic.Grid? {
        guard isSharing, let sink else { return nil }
        return await withCheckedContinuation { continuation in
            sink.requestHeldGrid { continuation.resume(returning: $0) }
        }
    }

    /// Fast grayscale grid capture (no OCR) for closed-loop pointer tracking after a mouse move.
    func captureGrid(afterMove moved: Double, timeout: Double = 0.7) async -> (grid: ProbeLogic.Grid, frameAt: Double)? {
        guard isSharing, let sink else { return nil }
        return await withCheckedContinuation { cont in
            let box = OnceContinuation(cont)
            sink.requestGrid(id: ObjectIdentifier(box), afterMove: moved) { result in
                box.resume(returning: result)
            }
            box.after(timeout) {
                sink.fallbackGrid(ObjectIdentifier(box)) { fallback in
                    box.resume(returning: fallback)
                }
            }
        }
    }
}

private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
    private var timer: Task<Void, Never>?

    func after(_ timeout: Double, action: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard continuation != nil else { return }
        timer = Task {
            do { try await Task.sleep(for: .milliseconds(Int(timeout * 1000))) } catch { return }
            if !Task.isCancelled { action() }
        }
    }

    func resume(returning value: T) {
        lock.lock()
        let c = continuation
        continuation = nil
        let pending = timer
        timer = nil
        lock.unlock()
        pending?.cancel()
        c?.resume(returning: value)
    }
}

extension ScreenFeed: PilotEyes {
    var alive: Bool { isSharing }
    func want(_ labels: Set<String>) { store.want(labels) }
    func latest() -> ScreenReading? { store.reading() }

    func reading(newerThan stamp: Double, timeout: Double) async -> ScreenReading? {
        let until = HostClock.seconds + timeout
        while isSharing, !Task.isCancelled {
            if let reading = store.reading(), reading.frameAt > stamp { return reading }
            guard HostClock.seconds < until else { return nil }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return nil
    }

    func settled(quiet: Double, timeout: Double) async -> ScreenReading? {
        let began = HostClock.seconds
        let framesBefore = store.frameCount
        var earlier: ScreenReading?
        // A stopped run must not sit out the wait: its sleeps return at once, and the loop would spin.
        while isSharing, !Task.isCancelled {
            let now = HostClock.seconds
            if let reading = store.reading() {
                if reading.isNewest, now - reading.frameAt >= quiet { return reading }
                if reading.frameAt >= began, reading.frameAt > earlier?.frameAt ?? 0 {
                    if let earlier, earlier.agrees(with: reading) { return reading }
                    earlier = reading
                }
            }
            guard now < began + timeout else { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard isSharing else { return nil }
        let reading = store.reading()
        guard !Task.isCancelled else { return reading }
        onUnsettled?(String(format: "unsettled after %.1fs: %d frames, newest frame %.2fs old, reading %.2fs old",
                            timeout, store.frameCount - framesBefore, HostClock.seconds - store.newestFrame,
                            reading.map { HostClock.seconds - $0.frameAt } ?? -1))
        return reading
    }

    func colour(in rect: CGRect, newerThan stamp: Double, timeout: Double) async -> ScreenColour? {
        guard isSharing, let sink else { return nil }
        return await withCheckedContinuation { continuation in
            let box = OnceContinuation(continuation)
            sink.requestAverage(id: ObjectIdentifier(box), of: rect, newerThan: stamp) { box.resume(returning: $0) }
            box.after(timeout) {
                // A still screen sends no new frame: the frame held shows it as it is.
                sink.requestHeldAverage(id: ObjectIdentifier(box), of: rect) { box.resume(returning: $0) }
            }
        }
    }
}

/// What the capture queue and the main actor share. Every text line of the frame last read stays in here;
/// only the boxes of labels that were asked for are handed out.
final class ScreenStore: @unchecked Sendable {
    struct Colour: Sendable { let at: Double; let red: Double; let green: Double }
    private let lock = NSLock()
    private var wanted = Set<String>()
    private var lines = [ReadLine]()
    private var linesRisky = [Bool]()
    // Polling the same OCR frame should not refold every spelling or rebuild row geometry.
    // Cache only the matched labels. Freshness is checked against each incoming frame.
    private var matched: (hits: [TextBox], others: Int)?
    private var linesAt = 0.0
    private var linesGrid: ProbeLogic.Grid?
    private var newestFrameAt = 0.0
    private var frames = 0
    private var colourRegion: CGRect?
    private var lastColour: Colour?
    private var motionWatchers = 0
    private var motion = MotionTracker()
    /// Counts each new watch and reset, so that a comparison begun before one is not written back after it.
    private var motionRound = 0

    func reset() {
        lock.lock(); defer { lock.unlock() }
        matched = nil
        wanted = []; lines = []; linesRisky = []; linesAt = 0; linesGrid = nil; newestFrameAt = 0; colourRegion = nil; lastColour = nil
        motion = MotionTracker(); motionRound += 1
        readHeldFrame = nil; seedMotion = nil
    }

    /// Asks the capture side to read the frame it already holds: a still screen sends no new one.
    var readHeldFrame: (@Sendable () -> Void)?
    /// Asks the capture side to compare from the frame it already holds.
    var seedMotion: (@Sendable () -> Void)?

    /// Commands nest (a debug command can run beside Muse's), so watching is counted.
    func watchMotion(_ on: Bool) {
        lock.lock()
        let starting = on && motionWatchers == 0
        motionWatchers = max(0, motionWatchers + (on ? 1 : -1))
        if starting { motion = MotionTracker(); motionRound += 1 }
        let kick = starting ? seedMotion : nil
        lock.unlock()
        kick?()
    }
    var watchingMotion: Bool { lock.lock(); defer { lock.unlock() }; return motionWatchers > 0 }
    /// The comparison runs outside the lock: the main actor reads `newestMotion` while frames arrive.
    func compared(_ grid: ProbeLogic.Grid, at stamp: Double) {
        lock.lock()
        guard motionWatchers > 0 else { lock.unlock(); return }
        var tracker = motion
        let round = motionRound
        lock.unlock()
        tracker.add(grid, at: stamp)
        lock.lock()
        if round == motionRound { motion = tracker }
        lock.unlock()
    }
    var caretBlinks: Bool { lock.lock(); defer { lock.unlock() }; return motionWatchers > 0 && motion.caretBlinks }
    /// The newest frame that moved the page while watched, otherwise the newest frame.
    var newestMotion: Double {
        lock.lock(); defer { lock.unlock() }
        return motionWatchers > 0 ? motion.lastChange : newestFrameAt
    }

    func want(_ labels: Set<String>) {
        lock.lock()
        if wanted != labels { matched = nil }
        wanted = labels
        if labels.isEmpty { lines = []; linesRisky = []; linesAt = 0; linesGrid = nil }
        let stale = !labels.isEmpty && linesAt < newestFrameAt || (!labels.isEmpty && linesAt == 0)
        let kick = readHeldFrame
        lock.unlock()
        if stale { kick?() }
    }

    var wantsText: Bool { lock.lock(); defer { lock.unlock() }; return !wanted.isEmpty }

    func setColourRegion(_ region: CGRect?) {
        lock.lock(); defer { lock.unlock() }
        colourRegion = region; lastColour = nil
    }
    var colourTarget: CGRect? { lock.lock(); defer { lock.unlock() }; return colourRegion }
    var colour: Colour? { lock.lock(); defer { lock.unlock() }; return lastColour }
    func measured(_ colour: Colour) { lock.lock(); lastColour = colour; lock.unlock() }

    func frameArrived(at stamp: Double) {
        lock.lock(); frames += 1; if stamp > newestFrameAt { newestFrameAt = stamp }; lock.unlock()
    }
    var frameCount: Int { lock.lock(); defer { lock.unlock() }; return frames }
    var newestFrame: Double { lock.lock(); defer { lock.unlock() }; return newestFrameAt }

    func read(at stamp: Double, lines found: [ReadLine], grid: ProbeLogic.Grid?) {
        let risky = ScreenText.risky(found)
        lock.lock(); defer { lock.unlock() }
        guard !wanted.isEmpty, stamp >= linesAt else { return }
        matched = nil
        lines = found; linesRisky = risky; linesAt = stamp; linesGrid = grid
    }

    #if DEBUG
    /// Why an asked-for label was not found: lines that contain it (every other letter masked) and how many letters
    /// off the lines that nearly spell it are. What a line really says stays in here.
    func nearMisses(_ labels: Set<String>) -> [String] {
        lock.lock(); defer { lock.unlock() }
        func distance(_ a: [Character], _ b: [Character]) -> Int {
            var row = Array(0...b.count)
            for i in 1...max(1, a.count) where i <= a.count {
                var previous = row[0]; row[0] = i
                for j in 1...max(1, b.count) where j <= b.count {
                    let old = row[j]
                    row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                    previous = old
                }
            }
            return row[b.count]
        }
        var out = [String]()
        for line in lines {
            let text = ScreenText.fold(line.spellings[0])
            for label in labels where label.count >= 3 {
                let where_ = String(format: "@%.2f,%.2f", line.rect.midX, line.rect.midY)
                if let range = text.range(of: label) {
                    let mask: (Substring) -> String = { String($0.map { $0.isLetter || $0.isNumber ? "•" : $0 }) }
                    out.append("'" + mask(text[..<range.lowerBound]) + "[" + label + "]" + mask(text[range.upperBound...]) + "'" + where_)
                } else if abs(text.count - label.count) <= 2, distance(Array(text), Array(label)) <= 2 {
                    out.append("~\(text.count) letters, \(distance(Array(text), Array(label))) off [" + label + "]" + where_)
                }
            }
        }
        return out
    }
    #endif

    func reading() -> ScreenReading? {
        lock.lock(); defer { lock.unlock() }
        guard linesAt > 0 else { return nil }
        if matched == nil {
            // Short labels are often the reader's second or third guess; a guess counts when it spells an asked-for label.
            let chosen = zip(lines, linesRisky).map { line, risky in
                TextBox(line.spellings.first { ScreenText.label(for: ScreenText.fold($0), among: wanted) != nil } ?? line.spellings[0],
                        line.rect, risky: risky)
            }
            matched = ScreenText.hits(in: chosen, wanted: wanted)
        }
        guard let found = matched else { return nil }
        return ScreenReading(frameAt: linesAt, isNewest: linesAt >= newestFrameAt, hits: found.hits,
                             others: found.others, grid: linesGrid)
    }
}

private final class PickerBridge: NSObject, SCContentSharingPickerObserver, SCStreamDelegate, @unchecked Sendable {
    weak var owner: ScreenFeed?
    init(_ owner: ScreenFeed) { self.owner = owner }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor [weak self] in await self?.owner?.selected(filter) }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in await self?.owner?.cancelled() }
    }
    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in await self?.owner?.failed(error) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in await self?.owner?.failed(error, stream: stream) }
    }
}

private final class FrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "AdvPilot.screen", qos: .userInitiated)
    // Each cache belongs to one serial queue and dies with this capture session.
    private let encoder = DispatchQueue(label: "AdvPilot.jpeg", qos: .userInitiated)
    private let jpegContext = CIContext(options: [.cacheIntermediates: false])
    private var encoded = FrameCache<(dimension: CGFloat, quality: CGFloat, bytes: Data)>()
    private var motionGrid = FrameCache<ProbeLogic.Grid>()
    private let reader = DispatchQueue(label: "AdvPilot.reader", qos: .userInitiated)
    private let store: ScreenStore
    private let colourContext = CIContext(options: [.cacheIntermediates: false])
    private let gridContext = CIContext(options: [.cacheIntermediates: false])
    private let motionQueue = DispatchQueue(label: "AdvPilot.motion", qos: .userInitiated)
    private let motionContext = CIContext(options: [.cacheIntermediates: false])
    private let averageQueue = DispatchQueue(label: "AdvPilot.average", qos: .userInitiated)
    // No colour management: the average is taken of the values as captured, which is what the switch thresholds in
    // SwitchState were set against.
    private let averageContext = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private var pendingAverages = [(id: ObjectIdentifier, rect: CGRect, after: Double, done: @Sendable (ScreenColour?) -> Void)]()
    private var motionWaiting: (pixels: CVPixelBuffer, stamp: Double)?
    private var motionBusy = false
    private var swatch = [UInt8](repeating: 0, count: 24 * 24 * 4)
    private var held: (pixels: CVPixelBuffer, stamp: Double)?
    private var waiting: (pixels: CVPixelBuffer, stamp: Double)?
    private var busy = false
    private var cache = FrameCache<(lines: [ReadLine], grid: ProbeLogic.Grid?, size: CGSize)>()
    struct Options: Sendable {
        let maxDimension, quality: CGFloat
        let includeImage, recognize: Bool
        let onJPEG: (@Sendable (Data) -> Void)?
    }
    private var pendingSnapshots = [(id: ObjectIdentifier, options: Options, done: @Sendable (ScreenFeed.Snapshot?) -> Void)]()
    private var pendingGrids = [(id: ObjectIdentifier, after: Double, done: @Sendable ((grid: ProbeLogic.Grid, frameAt: Double)?) -> Void)]()

    init(_ store: ScreenStore) {
        self.store = store
        super.init()
        store.readHeldFrame = { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, let held = self.held else { return }
                self.waiting = held
                self.readNewest()
            }
        }
        store.seedMotion = { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, let held = self.held else { return }
                self.motionWaiting = held
                self.compareNewest()
            }
        }
    }

    func requestSnapshot(id: ObjectIdentifier, options: Options,
                         done: @escaping @Sendable (ScreenFeed.Snapshot?) -> Void) {
        queue.async { [self] in
            if let held {
                deliverSnapshot(held, options: options, done: done)
            } else {
                pendingSnapshots.append((id, options, done))
            }
        }
    }

    // Expire requests on the capture queue so a later frame never starts obsolete work.
    func expireSnapshot(_ id: ObjectIdentifier) {
        queue.async { [self] in pendingSnapshots.removeAll { $0.id == id } }
    }

    func fallbackGrid(_ id: ObjectIdentifier, done: @escaping @Sendable ((grid: ProbeLogic.Grid, frameAt: Double)?) -> Void) {
        queue.async { [self] in
            pendingGrids.removeAll { $0.id == id }
            guard let held else { return done(nil) }
            deliverGrid(held, done: done)
        }
    }

    func requestHeldGrid(_ done: @escaping @Sendable (ProbeLogic.Grid?) -> Void) {
        queue.async { [self] in
            guard let held else { return done(nil) }
            deliverGrid(held) { done($0?.grid) }
        }
    }

    func requestGrid(id: ObjectIdentifier, afterMove moved: Double, done: @escaping @Sendable ((grid: ProbeLogic.Grid, frameAt: Double)?) -> Void) {
        let stamp = moved + 0.06
        queue.async { [self] in
            if let held, held.stamp > stamp {
                deliverGrid(held, done: done)
            } else {
                pendingGrids.append((id, stamp, done))
                // A short move may produce only one frame in the first 60 ms. ScreenCaptureKit
                // then stays silent. Accept it only after the normal probe quiet period, and
                // only if this request is still pending and the frame postdates the ACK.
                queue.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    guard let self, let index = self.pendingGrids.firstIndex(where: { $0.id == id && $0.after == stamp }),
                          let latest = self.held,
                          ActionSettle.probe(action: moved, latest: latest.stamp, now: HostClock.seconds) == .settled
                    else { return }
                    let request = self.pendingGrids.remove(at: index)
                    self.deliverGrid(latest, done: request.done)
                }
            }
        }
    }

    func requestAverage(id: ObjectIdentifier, of rect: CGRect, newerThan stamp: Double, done: @escaping @Sendable (ScreenColour?) -> Void) {
        queue.async { [self] in
            if let held, held.stamp > stamp { deliverAverage(held.pixels, rect, done) } else { pendingAverages.append((id, rect, stamp, done)) }
        }
    }

    func requestHeldAverage(id: ObjectIdentifier, of rect: CGRect, done: @escaping @Sendable (ScreenColour?) -> Void) {
        queue.async { [self] in
            pendingAverages.removeAll { $0.id == id }
            guard let held else { return done(nil) }
            deliverAverage(held.pixels, rect, done)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let rows = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = rows.first, let status = info[.status] as? Int,
              status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue,
              let pixels = CMSampleBufferGetImageBuffer(sample),
              let displayTime = info[.displayTime] as? NSNumber else { return }
        let stamp = CMClockMakeHostTimeFromSystemUnits(displayTime.uint64Value).seconds
        guard stamp.isFinite, stamp > 0, stamp <= HostClock.seconds + 0.05 else { return }
        store.frameArrived(at: stamp)
        held = (pixels, stamp)
        if !pendingGrids.isEmpty {
            let ready = pendingGrids.filter { stamp > $0.after }
            pendingGrids.removeAll { stamp > $0.after }
            for req in ready { deliverGrid((pixels, stamp), done: req.done) }
        }
        if !pendingSnapshots.isEmpty {
            let reqs = pendingSnapshots
            pendingSnapshots.removeAll()
            for req in reqs {
                deliverSnapshot((pixels, stamp), options: req.options, done: req.done)
            }
        }
        if !pendingAverages.isEmpty {
            let ready = pendingAverages.filter { stamp > $0.after }
            pendingAverages.removeAll { stamp > $0.after }
            for request in ready { deliverAverage(pixels, request.rect, request.done) }
        }
        if let region = store.colourTarget { measureColour(pixels, region, stamp) }
        if store.watchingMotion { motionWaiting = held; compareNewest() } else { motionWaiting = nil }
        guard store.wantsText else { waiting = nil; return }
        waiting = held
        readNewest()
    }

    private func deliverGrid(_ frame: (pixels: CVPixelBuffer, stamp: Double),
                             done: @escaping @Sendable ((grid: ProbeLogic.Grid, frameAt: Double)?) -> Void) {
        let handover = Handover(frame.pixels), stamp = frame.stamp
        motionQueue.async { [self] in
            let g = motionGrid.value(at: stamp) ?? handover.take().flatMap { grid($0, context: motionContext) }
            if let g { motionGrid.store(g, at: stamp) }
            done(g.map { ($0, stamp) })
        }
    }

    private func deliverSnapshot(_ frame: (pixels: CVPixelBuffer, stamp: Double),
                                 options: Options,
                                 done: @escaping @Sendable (ScreenFeed.Snapshot?) -> Void) {
        let stamp = frame.stamp
        let size = CGSize(width: CVPixelBufferGetWidth(frame.pixels), height: CVPixelBufferGetHeight(frame.pixels))
        let text = Handover(frame.pixels)
        guard options.includeImage else {
            recognize(text, stamp, size, options.recognize, done)
            return
        }
        // Both branches use the same sample. Each relinquishes its own reference before running Vision or uploading.
        let image = Handover(frame.pixels)
        let needsText = options.recognize
        if !needsText { _ = text.take() }
        Task.detached(priority: .userInitiated) { [self] in
            async let jpeg = self.compress(image, stamp, options)
            let result: ScreenFeed.Snapshot? = await withCheckedContinuation { continuation in
                recognize(text, stamp, size, needsText) { continuation.resume(returning: $0) }
            }
            let (bytes, elapsed) = await jpeg
            guard let result, !bytes.isEmpty else { return done(nil) }
            done(ScreenFeed.Snapshot(jpeg: bytes, pixelSize: result.pixelSize, texts: result.texts, grid: result.grid,
                                     frameAt: stamp, jpegSeconds: elapsed, ocrSeconds: result.ocrSeconds, ocrCached: result.ocrCached))
        }
    }

    private func recognize(_ source: Handover, _ stamp: Double, _ size: CGSize, _ enabled: Bool,
                           _ done: @escaping @Sendable (ScreenFeed.Snapshot?) -> Void) {
        guard enabled else {
            done(ScreenFeed.Snapshot(jpeg: Data(), pixelSize: size, texts: [], grid: nil, frameAt: stamp,
                                     jpegSeconds: nil, ocrSeconds: nil, ocrCached: false))
            return
        }
        reader.async { [self] in
            let cached = cache.value(at: stamp)
            let start = HostClock.seconds
            if cached == nil {
                let copy = source.take().flatMap { pixels in
                    let image = CIImage(cvPixelBuffer: pixels)
                    return gridContext.createCGImage(image, from: image.extent).map { ($0, grid(pixels)) }
                }
                guard let (picture, grid) = copy else { return done(nil) }
                cache.store((read(picture), grid, size), at: stamp)
            }
            guard let entry = cache.value(at: stamp) else { return done(nil) }
            let elapsed = cached == nil ? HostClock.seconds - start : 0
            let items = entry.lines.map { ScreenFeed.TextItem(text: $0.spellings[0], rect: $0.rect) }
            done(ScreenFeed.Snapshot(jpeg: Data(), pixelSize: entry.size, texts: items, grid: entry.grid,
                                     frameAt: stamp, jpegSeconds: nil, ocrSeconds: elapsed, ocrCached: cached != nil))
        }
    }

    private func compress(_ source: Handover, _ stamp: Double, _ options: Options) async -> (Data, Double) {
        await withCheckedContinuation { continuation in
            encoder.async { [self] in
                let start = HostClock.seconds
                let bytes: Data
                if let hit = encoded.value(at: stamp), hit.dimension == options.maxDimension, hit.quality == options.quality {
                    _ = source.take()
                    bytes = hit.bytes
                } else {
                    bytes = source.take().map { encodeJPEG($0, options) } ?? Data()
                    if !bytes.isEmpty { encoded.store((options.maxDimension, options.quality, bytes), at: stamp) }
                }
                let elapsed = HostClock.seconds - start
                if !bytes.isEmpty { options.onJPEG?(bytes) }
                continuation.resume(returning: (bytes, elapsed))
            }
        }
    }

    // Scale lazily in Core Image. The encoder only materializes the model-sized image.
    private func encodeJPEG(_ pixels: CVPixelBuffer, _ options: Options) -> Data {
        let image = CIImage(cvPixelBuffer: pixels)
        let w = image.extent.width, h = image.extent.height
        guard w > 0, h > 0 else { return Data() }
        var dim = max(240, min(options.maxDimension, max(w, h)))
        var q = max(0.3, min(0.85, options.quality))
        for _ in 0..<5 {
            let scale = min(1, dim / max(w, h))
            let width = max(2, floor(w * scale)), height = max(2, floor(h * scale))
            let small = image.transformed(by: CGAffineTransform(scaleX: width / w, y: height / h))
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            if let bytes = jpegContext.jpegRepresentation(of: small, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: q]),
               bytes.count <= 135_000 || dim <= 320 { return bytes }
            q = max(0.35, q - 0.12)
            dim = max(320, dim * 0.8)
        }
        return Data()
    }

    /// One frame is read at a time and always the newest: when a burst of frames ends, the last one is the one that gets read.
    private func readNewest() {
        guard store.wantsText else { waiting = nil; return }
        guard !busy, let job = waiting else { return }
        waiting = nil; busy = true
        // Only the handover holds the stream's buffer from here on; the closure must not keep it alive through `job`.
        let handover = Handover(job.pixels), stamp = job.stamp
        reader.async { [self] in
            if let cached = cache.value(at: stamp) {
                store.read(at: stamp, lines: cached.lines, grid: cached.grid)
            } else {
                // Release the stream buffer before Vision starts.
                let copy = handover.take().flatMap { pixels in
                    let image = CIImage(cvPixelBuffer: pixels)
                    return gridContext.createCGImage(image, from: image.extent).map { ($0, grid(pixels)) }
                }
                if let (picture, grid) = copy, store.wantsText {
                    let lines = read(picture)
                    cache.store((lines, grid, CGSize(width: picture.width, height: picture.height)), at: stamp)
                    store.read(at: stamp, lines: lines, grid: grid)
                }
            }
            queue.async { [self] in busy = false; readNewest() }
        }
    }

    /// Like reading: one frame at a time, always the newest. A skipped frame's change still shows against the reference.
    private func compareNewest() {
        guard !motionBusy, let job = motionWaiting else { return }
        motionWaiting = nil; motionBusy = true
        let handover = Handover(job.pixels), stamp = job.stamp
        motionQueue.async { [self] in
            if let grid = motionGrid.value(at: stamp) ?? handover.take().flatMap({ grid($0, context: motionContext) }) {
                motionGrid.store(grid, at: stamp)
                store.compared(grid, at: stamp)
            }
            queue.async { [self] in motionBusy = false; compareNewest() }
        }
    }

    private final class Handover: @unchecked Sendable {
        private var pixels: CVPixelBuffer?
        init(_ pixels: CVPixelBuffer) { self.pixels = pixels }
        func take() -> CVPixelBuffer? { defer { pixels = nil }; return pixels }
    }

    private func read(_ picture: CGImage) -> [ReadLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "ja-JP"]
        // Without detection the two-language list reads Japanese labels as Latin letters.
        request.automaticallyDetectsLanguage = true
        // The language model settles look-alike characters (調 read as 誷) that the picture alone leaves open.
        request.usesLanguageCorrection = true
        try? VNImageRequestHandler(cgImage: picture, orientation: .up).perform([request])
        var lines = [ReadLine]()
        for item in request.results ?? [] {
            // 0.3 is the reader's lowest grade and the one it gives many correct short Japanese labels. A wrong
            // reading only matters if it spells an asked-for label exactly, so nothing is gained by dropping these.
            let candidates = item.topCandidates(5)
            guard let best = candidates.first, best.confidence >= 0.3 else { continue }
            let guesses = candidates.map(\.string)
            let b = item.boundingBox
            lines.append(ReadLine(spellings: guesses, rect: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)))
        }
        return lines
    }

    private func grid(_ pixels: CVPixelBuffer, context: CIContext? = nil) -> ProbeLogic.Grid? {
        let image = CIImage(cvPixelBuffer: pixels)
        guard image.extent.width > 0, image.extent.height > 0 else { return nil }
        let w = 96
        let h = max(24, Int(Double(w) * image.extent.height / image.extent.width))
        var gray = [UInt8](repeating: 0, count: w * h)
        let scaled = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: Double(w) / image.extent.width, y: Double(h) / image.extent.height))
        gray.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                (context ?? gridContext).render(scaled, toBitmap: base, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                   format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
            }
        }
        return ProbeLogic.Grid(width: w, height: h, gray: gray)
    }

    /// The mean colour of `region` (screen fractions, origin top-left), worked out off the capture queue.
    private func deliverAverage(_ pixels: CVPixelBuffer, _ region: CGRect, _ done: @escaping @Sendable (ScreenColour?) -> Void) {
        let handover = Handover(pixels)
        averageQueue.async { [self] in done(handover.take().flatMap { average($0, region) }) }
    }

    private func average(_ pixels: CVPixelBuffer, _ region: CGRect) -> ScreenColour? {
        let image = CIImage(cvPixelBuffer: pixels)
        let e = image.extent
        let rect = CGRect(x: e.minX + region.minX * e.width, y: e.minY + (1 - region.maxY) * e.height,
                          width: region.width * e.width, height: region.height * e.height).intersection(e)
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        let mean = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
        guard !mean.extent.isInfinite, !mean.extent.isEmpty else { return nil }
        var rgba = [UInt8](repeating: 0, count: 4)
        averageContext.render(mean, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(origin: mean.extent.origin, size: CGSize(width: 1, height: 1)),
                              format: .RGBA8, colorSpace: nil)
        return ScreenColour(red: Double(rgba[0]) / 255, green: Double(rgba[1]) / 255, blue: Double(rgba[2]) / 255)
    }

    private func measureColour(_ pixels: CVPixelBuffer, _ region: CGRect, _ stamp: Double) {
        let image = CIImage(cvPixelBuffer: pixels)
        let e = image.extent
        // 0.15: stay clear of the region's rounded corners and its edge.
        let inner = region.insetBy(dx: region.width * 0.15, dy: region.height * 0.15)
        let rect = CGRect(x: e.minX + inner.minX * e.width, y: e.minY + (1 - inner.maxY) * e.height,
                          width: inner.width * e.width, height: inner.height * e.height).intersection(e)
        guard rect.width > 2, rect.height > 2 else { return }
        let patch = image.cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .transformed(by: CGAffineTransform(scaleX: 24 / rect.width, y: 24 / rect.height))
        swatch.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            colourContext.render(patch, toBitmap: base, rowBytes: 24 * 4, bounds: CGRect(x: 0, y: 0, width: 24, height: 24),
                                 format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        store.measured(.init(at: stamp, red: ProbeLogic.redShare(swatch), green: ProbeLogic.greenShare(swatch)))
    }
}
#endif
