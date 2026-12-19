#if !LAB_PAD
import SwiftUI

struct HomeSnapshot {
    var face: AgentFace
    var talkStatus: String
    var heard = "", reply = ""
    var phaseText: String
    var note: String
    var noteIsProblem = false
    var bridgeProblem: String?
    var hint: SetupProgress.Hint?
    var bubbleActive = false
    var bubbleStatus: String
    var showPrepareAgain = false
    var active = false
    var expiry: String?
}

struct HomeActions {
    var talk, primary, bubble, prepareAgain, openSetup: () -> Void
    var details: () -> Void = {}
}

struct HomeStage: View {
    let snapshot: HomeSnapshot
    let actions: HomeActions
    @State private var feedback = false
    @Environment(\.dynamicTypeSize) private var type

    static func face(for phase: PilotSession.Phase) -> AgentFace {
        switch phase {
        case .idle: .init(mood: .sleepy, eyeOpen: 0.35, mouthOpen: 0.05, ring: 0, caption: "")
        case .preparing: TalkPhase.preparing.activityFace(meter: nil)
        case .ready, .waiting: .init(mood: .resting, eyeOpen: 1, mouthOpen: 0.1, ring: 0, caption: "")
        case .running: .working
        }
    }

    var body: some View {
        GeometryReader { bounds in
            let footer = type <= .xLarge && bounds.reservedBottom >= 90 && bounds.size.width >= 360
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(AppName.full.lowercased()).font(.system(.headline, design: .monospaced, weight: .bold))
                            .lineLimit(1).minimumScaleFactor(0.36)
                        Spacer(minLength: 8)
                        Button("Details", action: actions.details).buttonStyle(InstrumentKey())
                            .font(.footnote.bold()).fixedSize().accessibilityIdentifier("details")
                    }
                    display(min(360, bounds.size.width - 48), height: bounds.size.height)
                    status
                    if avatarShown {
                        Divider()
                        keys
                        if !footer { micNote }
                    }
                }
                .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 16)
                .frame(maxWidth: 480)
            }
            // Keep 止める outside the scroll view so it stays visible at the largest text sizes.
            .safeAreaInset(edge: .bottom, spacing: 0) { primaryButton.padding(.top, 12).background(Theme.paper).scrollBoundary(Theme.paper) }
            .clipped().padding(.bottom, bounds.reservedBottom)
            .overlay(alignment: .bottom) {
                if footer, avatarShown {
                    micNote.padding(.top, 16).padding(.horizontal, 24)
                        .padding(.trailing, snapshot.bubbleActive ? 128 : 0)
                        .frame(height: bounds.reservedBottom, alignment: .top).allowsHitTesting(false)
                }
            }
        }
        .font(.footnote).foregroundStyle(Theme.ink)
        .toolbar(.hidden, for: .navigationBar)
        .background(Theme.paper.ignoresSafeArea())
        .sensoryFeedback(.impact(weight: .light), trigger: feedback)
    }

    private func display(_ width: CGFloat, height: CGFloat) -> some View {
        let bezel = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let side = max(80, min(width - 32, height * (type.isAccessibilitySize ? 0.19 : snapshot.hint == nil ? 0.32 : 0.25)))
        return Button {
            feedback.toggle()
            MuseDisplay.shared.tap()
            actions.talk()
        } label: {
            VStack(spacing: 0) {
                Image("HiyoWaiting").resizable().interpolation(.none).scaledToFit()
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.top, 16)
                DisplayStrip(face: snapshot.face, expiry: snapshot.expiry)
                    .padding(.horizontal, 16).padding(.bottom, 16)
            }
            .frame(width: max(80, width)).background(.black, in: bezel)
            .overlay(bezel.strokeBorder(Theme.hairline, lineWidth: 1))
            .overlay(bezel.inset(by: 1).strokeBorder(
                LinearGradient(colors: [.white.opacity(0.14), .clear], startPoint: .top, endPoint: .center), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).frame(maxWidth: .infinity)
        .accessibilityIdentifier("talk")
        .accessibilityLabel("Talk")
        .accessibilityValue(snapshot.expiry.map { String(localized: "Waiting until \($0)") } ?? "")
        .accessibilityHint("Prepares, then listens, in one go")
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(snapshot.phaseText).font(Theme.Typography.homePhase).monospacedDigit()
                .accessibilityIdentifier("phase")
            HStack(alignment: .firstTextBaseline) {
                if snapshot.noteIsProblem { warning }
                Text(snapshot.note).font(Theme.Typography.homeNote)
                    .foregroundStyle(snapshot.noteIsProblem ? Theme.caution : Theme.ink2)
                    .accessibilityIdentifier("note")
            }
            if let problem = snapshot.bridgeProblem { Text("Linked service: \(problem)").foregroundStyle(Theme.caution) }
            if let hint = snapshot.hint {
                Button(action: actions.openSetup) {
                    HStack {
                        warning
                        Text(hint.text).multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(Theme.ink2)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: Theme.Size.tap)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain).accessibilityIdentifier("setup-hint")
            }
            Text(snapshot.talkStatus).foregroundStyle(Theme.ink2).accessibilityIdentifier("talk-status")
            if !snapshot.heard.isEmpty { Text("You: “\(snapshot.heard)”").foregroundStyle(Theme.ink2) }
            if !snapshot.reply.isEmpty { Text("Muse: “\(snapshot.reply)”") }
        }
    }

    private var avatarShown: Bool { AgentBubble.offered || snapshot.bubbleActive }

    private var micNote: some View {
        Text("While the avatar is out, the microphone stays open (the orange dot at the top of the screen).")
            .font(.footnote).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
    }

    private var keys: some View {
        let stacked = type.isAccessibilitySize || snapshot.showPrepareAgain
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            avatarButtons
            Text(snapshot.bubbleStatus).font(.footnote).foregroundStyle(Theme.ink2)
                .accessibilityIdentifier("bubble-status")
        }
        .buttonStyle(InstrumentKey()).font(.subheadline.bold())
    }

    private var primaryButton: some View {
        Button {
            actions.primary()
        } label: {
            Text(snapshot.active ? "Stop" : "Prepare and wait")
                .font(Theme.Typography.button).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: Theme.Size.primary - 16)
        }
        .buttonStyle(InstrumentKey(fill: snapshot.active ? Theme.stop : Theme.hero))
        .accessibilityIdentifier("primary-action")
        .padding(.horizontal, Theme.Space.side).padding(.bottom, 3)
    }

    private var warning: some View {
        Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.caution).accessibilityHidden(true)
    }

    @ViewBuilder private var avatarButtons: some View {
        Button(action: actions.bubble) {
            HStack {
                let pose = MusePose(snapshot.face)
                let color = pose.mode == .off ? MusePose(HomeStage.face(for: .ready)).accent : pose.accent
                LED(color: Color(cgColor: color), lit: snapshot.bubbleActive)
                Text(snapshot.bubbleActive ? "Put the avatar away" : "Show the avatar")
            }
        }
        .fixedSize(horizontal: !type.isAccessibilitySize, vertical: true)
        .accessibilityIdentifier("bubble")
        if snapshot.showPrepareAgain {
            Button("Prepare again", action: actions.prepareAgain).accessibilityIdentifier("bubble-prepare")
        }
    }
}

private extension SetupProgress.Hint {
    var text: String {
        switch self {
        case .museNotPaired: String(localized: "Muse is not connected yet")
        case .assistiveTouchOff: String(localized: "Turn on AssistiveTouch. If this shows although it is on, check it with Details › Click test and it goes away.")
        case .microphoneDenied: String(localized: "The microphone is not allowed")
        case .liveActivitiesOff: String(localized: "Live Activities are off")
        }
    }
}
#endif
