import Foundation

/// A spoken turn with Muse from this iPhone, as the SDK's gadgets take one: a voice note goes up with
/// `POST /chat/stream`, and Muse's replies come back as rows of `POST /chat/subscribe`. Muse answers gadgets in
/// text; Muse may also call this gadget's commands while it works on the turn.
enum MuseVoiceNote {
    static let rate = 16000
    /// Dedicated side-chat session reused by all MuseDive voice turns so they stay out of Muse's main chat.
    static let sideChatSessionId = "7a4d2c9e-5f1b-4e8a-9c3d-1b6e4a8f2011"

    /// The `/chat/subscribe` body: targets `sessionId` when set, or the main chat when nil/empty.
    static func subscribeBody(sessionId: String? = sideChatSessionId) -> Data {
        guard let sessionId, !sessionId.isEmpty,
              let encoded = try? JSONEncoder().encode(sessionId) else {
            return Data("{}".utf8)
        }
        var body = Data(capacity: 16 + encoded.count)
        body.append(contentsOf: #"{"session_id":"#.utf8)
        body.append(encoded)
        body.append(contentsOf: "}".utf8)
        return body
    }

    /// The `/chat/stream` body: the note as a 16 kHz mono WAV, base64 in a file item. `mcu-wearable` asks for the
    /// short plain replies the SDK's voice gadgets get. When `sessionId` is set, the turn goes to that side chat.
    static func body(nodeId: String, pcm16k: [Int16], sessionId: String? = sideChatSessionId) -> Data {
        var wav = Data(capacity: 44 + pcm16k.count * 2)
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        let bytes = UInt32(pcm16k.count * 2)
        wav.append(contentsOf: Array("RIFF".utf8)); le32(36 + bytes)
        wav.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16); le16(1); le16(1)
        le32(UInt32(rate)); le32(UInt32(rate * 2)); le16(2); le16(16)
        wav.append(contentsOf: Array("data".utf8)); le32(bytes)
        #if _endian(little)
        pcm16k.withUnsafeBytes { wav.append(contentsOf: $0) }
        #else
        for sample in pcm16k { le16(UInt16(bitPattern: sample)) }
        #endif
        // Only the node ID (and optional session ID) need JSON escaping. Base64 without line wraps is already JSON string-safe.
        guard let node = try? JSONEncoder().encode(nodeId) else { return Data() }
        let encodedSession: Data? = if let sessionId, !sessionId.isEmpty {
            try? JSONEncoder().encode(sessionId)
        } else {
            nil
        }
        var body = Data(capacity: node.count + (encodedSession?.count ?? 0) + 216 + 4 * ((wav.count + 2) / 3))
        body.append(contentsOf: #"{"node_id":"#.utf8)
        body.append(node)
        if let encodedSession {
            body.append(contentsOf: #","session_id":"#.utf8)
            body.append(encodedSession)
        }
        body.append(contentsOf: #","message":"","output_modality":"text","device":"mcu-wearable","items":[{"type":"file","mime_type":"audio/wav","filename":"voice_note.wav","data_base64":""#.utf8)
        body.append(wav.base64EncodedData())
        body.append(contentsOf: #""}]}"#.utf8)
        return body
    }
}

/// Muse's answer to the note: the note's own message id, and the message it continues.
struct MuseChatAck: Equatable, Sendable {
    let noteId: String
    let parentId: String

    static func parse(_ data: Data) -> MuseChatAck? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let fields = (root["result"] as? [String: Any]) ?? root
        guard let id = fields["message_id"] as? String, !id.isEmpty else { return nil }
        return MuseChatAck(noteId: id, parentId: fields["reply_to_message_id"] as? String ?? "")
    }
}

/// One event row of the reply subscription (NDJSON), in the spellings the SDK accepts.
struct MuseChatRow: Equatable, Sendable {
    var event = ""
    var sessionId = ""
    var messageId = ""
    var replyTo = ""
    var text = ""
    var ready = true

    static func parse(_ line: String) -> MuseChatRow? {
        guard let root = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              root["type"] as? String == "event" else { return nil }
        let fields = (root["payload"] as? [String: Any]) ?? root
        var row = MuseChatRow()
        // The event's name sits beside the payload (as the SDK reads it); some rows carry it inside.
        row.event = (root["event"] as? String) ?? (root["event_name"] as? String)
            ?? (fields["event"] as? String) ?? (fields["event_name"] as? String) ?? ""
        row.sessionId = (fields["session_id"] as? String) ?? (root["session_id"] as? String) ?? ""
        row.messageId = (fields["message_id"] as? String) ?? (fields["id"] as? String) ?? ""
        row.replyTo = (fields["reply_to_message_id"] as? String) ?? (fields["parent_message_id"] as? String) ?? ""
        row.text = (fields["display_text"] as? String) ?? (fields["content"] as? String) ?? (fields["text"] as? String) ?? ""
        if let ready = fields["display_text_ready"] as? Bool { row.ready = ready }
        return row
    }
}

/// Which rows are this turn's replies: those to the note (or to the message it continues), and replies without a
/// parent once the note is acknowledged. A reply arrives whole (`message.assistant`, ready) or in pieces
/// (`delta.message_start`, `delta.text_append`..., `delta.message_done`); rows that come before the acknowledgement
/// wait for it. Each finished reply is handed out once.
struct MuseChatTurn: Sendable {
    let sessionId: String
    private(set) var ack: MuseChatAck?
    private(set) var heard = ""
    private(set) var replies: [String] = []
    private var spoken = Set<String>()
    private var early: [MuseChatRow] = []
    private var pieces: [String: (replyTo: String, text: String)] = [:]
    /// Rows kept while the acknowledgement is on its way; a busy conversation has more, and those are someone else's.
    static let earlyRows = 64

    init(sessionId: String = "") {
        self.sessionId = sessionId
    }

    /// The replies that finished before the acknowledgement came.
    mutating func acknowledged(_ ack: MuseChatAck) -> [String] {
        self.ack = ack
        let waiting = early
        early = []
        return waiting.compactMap { accept($0) }
    }

    /// The reply's text when the row finishes one of this turn's replies.
    mutating func accept(_ row: MuseChatRow) -> String? {
        if !sessionId.isEmpty, !row.sessionId.isEmpty, row.sessionId != sessionId {
            return nil
        }
        guard let ack else {
            early.append(row)
            if early.count > Self.earlyRows { early.removeFirst() }
            return nil
        }
        func ours(_ replyTo: String) -> Bool { replyTo.isEmpty || replyTo == ack.noteId || replyTo == ack.parentId }
        switch row.event {
        case "message.user":
            if row.messageId == ack.noteId || row.messageId == ack.parentId {
                let words = row.text.components(separatedBy: "\n[file:").first ?? ""
                if !words.isEmpty, words != "[Voice note]" { heard = words }
            }
            return nil
        case "delta.message_start", "delta.text_append":
            var piece = pieces[row.messageId] ?? ("", "")
            if !row.replyTo.isEmpty { piece.replyTo = row.replyTo }
            if row.event == "delta.text_append" { piece.text += row.text }
            pieces[row.messageId] = piece
            return nil
        case "delta.message_done", "message.assistant":
            if row.event == "message.assistant", !row.ready { return nil }
            let piece = pieces[row.messageId]
            let text = row.text.isEmpty ? piece?.text ?? "" : row.text
            let replyTo = row.replyTo.isEmpty ? piece?.replyTo ?? "" : row.replyTo
            guard !text.isEmpty, ours(replyTo), !spoken.contains(row.messageId) else { return nil }
            spoken.insert(row.messageId)
            pieces.removeValue(forKey: row.messageId)
            replies.append(text)
            return text
        default:
            return nil
        }
    }
}

/// When a spoken turn is over: once speech has been heard and the room has gone quiet again, or at the length limit.
struct VoiceEndDetector: Sendable {
    /// Mean absolute level (of 32768) above which a 0.1 s block counts as speech. Room noise on the iPhone's mic sits
    /// near 50...200; speech at arm's length is 1,000 and more.
    static let speechLevel = 700.0
    /// Quiet after the last speech that ends the turn.
    static let quietSeconds = 1.2
    static let maxSeconds = 20.0

    let rate: Int
    private(set) var heardSpeech = false
    private(set) var level = 0.0
    private var quiet = 0.0
    private var total = 0.0

    init(rate: Int) { self.rate = rate }

    /// Feeds the next samples; true when the turn should end.
    mutating func feed(_ samples: [Int16]) -> Bool {
        guard !samples.isEmpty else { return false }
        let seconds = Double(samples.count) / Double(rate)
        total += seconds
        level = samples.reduce(0.0) { $0 + abs(Double($1)) } / Double(samples.count)
        if level >= Self.speechLevel {
            heardSpeech = true
            quiet = 0
        } else if heardSpeech {
            quiet += seconds
        }
        return total >= Self.maxSeconds || (heardSpeech && quiet >= Self.quietSeconds)
    }
}
