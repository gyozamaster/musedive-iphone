#if !LAB_PAD
import UIKit

/// Fork customization: the app icon follows what Hiyo-chan is doing, using the stamp set v4.
/// idle = oyasumimi, preparing = junbi, ready/waiting = taiki (the primary icon),
/// working = sagyou, and a short kanryou flash when work finishes.
///
/// Two things count as work: a plan run (PilotSession.Phase.running) and a single gadget
/// command (phone.tap / home / type / ...). The gadget commands bypass the session phase
/// entirely — PhoneController performs them directly — so they report in through
/// commandBegan/commandEnded; without that the icon never left taiki during normal operation.
///
/// iOS shows a system alert for an icon change made while the app is in the foreground
/// (the long-standing setAlternateIconName behaviour), so a change wanted while active is
/// held and applied as the app resigns active. While Muse is operating other apps this app
/// is in the background, so switches land silently and are visible on the Home Screen.
@MainActor
enum HiyoIconSwitcher {
    private static var pending: String??
    private static var revertTask: Task<Void, Never>?
    private static var observing = false
    /// The icon the session phase alone wants; command work overrides it with sagyou.
    private static var baseTarget: String??
    private static var commandDepth = 0
    /// Last switch outcome, surfaced in device.health so a stuck icon is diagnosable remotely.
    private(set) static var lastResult = "none yet"

    static func phaseChanged(from old: PilotSession.Phase, to new: PilotSession.Phase) {
        let target = iconName(for: new)
        baseTarget = target
        // While a gadget command is running the icon stays sagyou; commandEnded settles it.
        guard commandDepth == 0 else { return }
        let wasRunning = if case .running = old { true } else { false }
        let isRunning = if case .running = new { true } else { false }
        if wasRunning && !isRunning {
            flashKanryou(then: target)
            return
        }
        revertTask?.cancel()
        apply(target)
    }

    /// A gadget action command started (tap/type/swipe/home/back/open/run).
    static func commandBegan() {
        commandDepth += 1
        revertTask?.cancel()
        apply("HiyoSagyou")
    }

    /// A gadget action command finished: kanryou for a few seconds, then back to the phase icon.
    static func commandEnded() {
        commandDepth = max(0, commandDepth - 1)
        guard commandDepth == 0 else { return }
        flashKanryou(then: baseTarget ?? nil)
    }

    private static func flashKanryou(then target: String?) {
        apply("HiyoKanryou")
        revertTask?.cancel()
        revertTask = Task {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, commandDepth == 0 else { return }
            apply(target)
        }
    }

    static var statusPayload: [String: Any] {
        [
            "icon_supports_alternate": UIApplication.shared.supportsAlternateIcons,
            "icon_current": UIApplication.shared.alternateIconName ?? "primary(taiki)",
            "icon_pending": pending.map { $0 ?? "primary(taiki)" } ?? "none",
            "icon_command_depth": commandDepth,
            "icon_last_result": lastResult,
        ]
    }

    private static func iconName(for phase: PilotSession.Phase) -> String? {
        switch phase {
        case .idle: return "HiyoOyasumimi"
        case .preparing: return "HiyoJunbi"
        case .ready, .waiting: return nil // primary icon: taiki
        case .running: return "HiyoSagyou"
        }
    }

    private static func apply(_ name: String?) {
        guard UIApplication.shared.supportsAlternateIcons else {
            lastResult = "alternate icons unsupported"
            return
        }
        if UIApplication.shared.alternateIconName == name { pending = nil; return }
        if UIApplication.shared.applicationState == .active {
            pending = name
            lastResult = "held until resign active: \(name ?? "primary")"
            observeResignActive()
            return
        }
        set(name)
    }

    private static func set(_ name: String?) {
        UIApplication.shared.setAlternateIconName(name) { error in
            Task { @MainActor in
                if let error {
                    lastResult = "failed \(name ?? "primary"): \(error.localizedDescription)"
                    IntentTrace.note("icon switch failed: \(error.localizedDescription)")
                } else {
                    lastResult = "switched to \(name ?? "primary")"
                    IntentTrace.note("icon switched to \(name ?? "primary")")
                }
            }
        }
    }

    private static func observeResignActive() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                guard let name = pending else { return }
                pending = nil
                if UIApplication.shared.alternateIconName != name { set(name) }
            }
        }
    }
}
#endif
