#if !LAB_PAD
import UIKit

/// Fork customization: the app icon follows what Hiyo-chan is doing, using the stamp set v4.
/// idle = oyasumimi, preparing = junbi, ready/waiting = taiki (the primary icon),
/// running = sagyou, and a short kanryou flash when a run finishes.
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

    static func phaseChanged(from old: PilotSession.Phase, to new: PilotSession.Phase) {
        let target = iconName(for: new)
        let wasRunning = if case .running = old { true } else { false }
        let isRunning = if case .running = new { true } else { false }
        if wasRunning && !isRunning {
            // A run just finished: show kanryou briefly, then settle on the new state's icon.
            apply("HiyoKanryou")
            revertTask?.cancel()
            revertTask = Task {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                apply(target)
            }
            return
        }
        revertTask?.cancel()
        apply(target)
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
        guard UIApplication.shared.supportsAlternateIcons else { return }
        if UIApplication.shared.alternateIconName == name { pending = nil; return }
        if UIApplication.shared.applicationState == .active {
            pending = name
            observeResignActive()
            return
        }
        set(name)
    }

    private static func set(_ name: String?) {
        UIApplication.shared.setAlternateIconName(name) { error in
            if let error {
                IntentTrace.note("icon switch failed: \(error.localizedDescription)")
            } else {
                IntentTrace.note("icon switched to \(name ?? "primary")")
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
