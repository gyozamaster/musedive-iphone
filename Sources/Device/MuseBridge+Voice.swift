#if !LAB_PAD
import Foundation

/// A spoken turn with Muse over the gadget's own Noise session (MuseVoice.swift has the formats): the reply
/// subscription opens first, then the note goes up; each finished reply is handed to `onReply` as it arrives.
enum MuseVoiceOutcome: Equatable {
    case replied(count: Int)
    case noReply
    case failed(String)
}

extension MuseBridge {
    func voiceTurn(pcm16k: [Int16], onHeard: @escaping @MainActor (String) -> Void,
                   onReply: @escaping @MainActor (String) -> Void) async -> MuseVoiceOutcome {
        guard let session = activeSession, connected else { return .failed(String(localized: "Not connected to Muse")) }
        PilotPerformance.timeline.emitEvent("Voice recording finished")
        let sessionId = MuseVoiceNote.sideChatSessionId
        let body = await Task.detached(priority: .userInitiated) { [nodeId] in
            MuseVoiceNote.body(nodeId: nodeId, pcm16k: pcm16k, sessionId: sessionId)
        }.value
        guard !Task.isCancelled, activeSession === session, connected else {
            return .failed(String(localized: "Not connected to Muse"))
        }
        return await session.voiceTurn(body: body, sessionId: sessionId,
                                       onHeard: onHeard, onReply: onReply)
    }
}

/// The event names (no text) of the last turn's subscription, for diagnosing a turn that got no reply.
@MainActor var museVoiceEventsSeen: [String] = []
/// Debug builds: the VMs Muse listed at the last connection (id prefix, default, preferred), for device tests.
@MainActor var museVMsSeen: [String] = []
/// Debug builds: the edge's Proxy-Status of the last refused connection.
@MainActor var museHandshakeProxyStatus = ""

extension ActiveNoiseSession {
    /// Seconds Muse may take to start answering, and the quiet after its last reply that ends the turn (it may
    /// say more than once while it works the phone).
    static let replyTimeout = 60.0
    static let settleAfterReply = 4.0

    @MainActor
    func voiceTurn(body: Data, sessionId: String = MuseVoiceNote.sideChatSessionId,
                   onHeard: @escaping @MainActor (String) -> Void,
                   onReply: @escaping @MainActor (String) -> Void) async -> MuseVoiceOutcome {
        guard let ws, let transport else { return .failed(String(localized: "Not connected to Muse")) }
        func headers(accept: String) -> [MuseHeader] {
            [MuseHeader(key: "x-request-id", value: "advpilot-\(UUID().uuidString.lowercased())"),
             MuseHeader(key: "x-app-id", value: "hatch-web"),
             MuseHeader(key: "content-type", value: "application/json"),
             MuseHeader(key: "accept", value: accept)]
        }

        var turn = MuseChatTurn(sessionId: sessionId)
        museVoiceEventsSeen = []
        var pending = Data()
        var subscribed = false
        var activeSub: Int64?
        var lastReply: Date?
        var heardShown = ""
        let subscribeBody = MuseVoiceNote.subscribeBody(sessionId: sessionId)

        func take(_ data: Data) {
            pending.append(data)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...newline)
                guard let row = MuseChatRow.parse(line) else { continue }
                if museVoiceEventsSeen.count < 40 { museVoiceEventsSeen.append(row.event) }
                if let reply = turn.accept(row) {
                    lastReply = Date()
                    onReply(reply)
                }
                if !turn.heard.isEmpty, turn.heard != heardShown {
                    heardShown = turn.heard
                    onHeard(turn.heard)
                }
            }
        }

        func closeSubscription() {
            guard let sub = activeSub else { return }
            activeSub = nil
            subscribed = false
            streamHandlers.removeValue(forKey: sub)
            if let frames = try? transport.encryptReset(streamId: sub, reason: "turn over") {
                Task { for f in frames { try? await ws.send(.data(f)) } }
            }
        }

        /// Opens `/chat/subscribe` and waits for the HTTP response status (200 = live, 404 = side chat not created yet, 0 = failed).
        func openSubscription() async -> Int32 {
            closeSubscription()
            pending.removeAll(keepingCapacity: true)
            let subscription: (streamId: Int64, frames: [Data])
            do {
                subscription = try transport.encryptHttpRequest(method: "POST", path: "/chat/subscribe", body: subscribeBody,
                                                                headers: headers(accept: "application/x-ndjson"))
            } catch {
                return 0
            }
            let sub = subscription.streamId
            activeSub = sub
            subscribed = true
            var statusCode: Int32?
            var statusWaiter: CheckedContinuation<Int32, Never>?
            func resolveStatus(_ code: Int32) {
                guard statusCode == nil else { return }
                statusCode = code
                if let waiter = statusWaiter {
                    statusWaiter = nil
                    waiter.resume(returning: code)
                }
            }
            streamHandlers[sub] = { frame in
                switch frame.payload {
                case .response(let resp):
                    if !(200..<300).contains(resp.status) { subscribed = false }
                    resolveStatus(resp.status)
                    if (200..<300).contains(resp.status) { take(resp.body) }
                    if resp.endBody { subscribed = false }
                case .bodyChunk(let chunk):
                    take(chunk.data)
                    if chunk.endBody { subscribed = false }
                case .reset:
                    subscribed = false
                    resolveStatus(0)
                case .request, nil:
                    break
                }
            }
            do {
                for f in subscription.frames { try await ws.send(.data(f)) }
            } catch {
                closeSubscription()
                return 0
            }
            let code = await withCheckedContinuation { (waiter: CheckedContinuation<Int32, Never>) in
                if let existing = statusCode {
                    waiter.resume(returning: existing)
                    return
                }
                statusWaiter = waiter
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(10))
                    resolveStatus(0)
                }
            }
            if !(200..<300).contains(code) {
                closeSubscription()
            }
            return code
        }

        defer { closeSubscription() }

        let initialSubStatus = await openSubscription()
        let freshSideChat = !sessionId.isEmpty && initialSubStatus == 404
        if !(200..<300).contains(initialSubStatus) && !freshSideChat {
            return .failed(String(localized: "Cannot start receiving the reply"))
        }

        // The note, answered with its message id (creates the side chat if this is its first turn).
        let note: (streamId: Int64, frames: [Data])
        do {
            note = try transport.encryptHttpRequest(method: "POST", path: "/chat/stream", body: body,
                                                    headers: headers(accept: "application/json"))
        } catch {
            return .failed(String(localized: "Cannot send your voice"))
        }
        PilotPerformance.timeline.emitEvent("Voice request ready")
        let (status, ackBody) = await exchange(note, over: ws, timeout: 20)
        guard (200..<300).contains(status), let ack = MuseChatAck.parse(ackBody) else {
            return .failed(status == 0 ? String(localized: "No answer from Muse") : String(localized: "Muse did not accept it (\(Int(status)))"))
        }
        PilotPerformance.timeline.emitEvent("Voice acknowledged")
        let early = turn.acknowledged(ack)
        // What Muse heard may have come before the acknowledgement, with or before an early reply.
        if !turn.heard.isEmpty, turn.heard != heardShown {
            heardShown = turn.heard
            onHeard(turn.heard)
        }
        for reply in early {
            lastReply = Date()
            onReply(reply)
        }

        // First-ever turn on this side chat: now that Muse created it, subscribe for its replies.
        if freshSideChat {
            let reopened = await openSubscription()
            guard (200..<300).contains(reopened) else {
                return .failed(String(localized: "Cannot start receiving the reply"))
            }
        }

        // Replies, until Muse has been quiet for a while after its last one.
        let began = Date()
        while !Task.isCancelled, subscribed {
            try? await Task.sleep(for: .milliseconds(200))
            if let lastReply {
                if Date().timeIntervalSince(lastReply) >= Self.settleAfterReply { break }
            } else if Date().timeIntervalSince(began) >= Self.replyTimeout {
                break
            }
        }
        return turn.replies.isEmpty ? .noReply : .replied(count: turn.replies.count)
    }
}
#endif
