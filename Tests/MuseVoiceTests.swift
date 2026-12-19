import Foundation

// MARK: The voice note's request body

let pcm: [Int16] = [0, 1000, -1000, 32767, -32768, 7]
let body = MuseVoiceNote.body(nodeId: "gadget-000000", pcm16k: pcm)
let json = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
expectEqual(json["node_id"] as? String, "gadget-000000", "the note names the gadget")
expectEqual(json["session_id"] as? String, MuseVoiceNote.sideChatSessionId, "voice turns default to the reusable side chat")
expect(UUID(uuidString: MuseVoiceNote.sideChatSessionId) != nil, "side-chat session_id must be a valid UUID for Muse /chat/subscribe")
expectEqual(json["message"] as? String, "", "a voice note carries no typed text")
expectEqual(json["output_modality"] as? String, "text")
expectEqual(json["device"] as? String, "mcu-wearable", "spoken turns ask for short plain replies, as the SDK's gadgets do")
let items = json["items"] as! [[String: Any]]
expectEqual(items.count, 1)
expectEqual(items[0]["type"] as? String, "file")
expectEqual(items[0]["mime_type"] as? String, "audio/wav")
expectEqual(items[0]["filename"] as? String, "voice_note.wav")
let wav = Data(base64Encoded: items[0]["data_base64"] as! String)!
expectEqual(wav.count, 44 + pcm.count * 2, "a 44-byte header, then the samples")
expectEqual(String(data: wav[0..<4], encoding: .ascii), "RIFF")
expectEqual(String(data: wav[8..<16], encoding: .ascii), "WAVEfmt ")
func le32(_ d: Data, _ at: Int) -> UInt32 { d[at..<(at + 4)].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) } }
func le16(_ d: Data, _ at: Int) -> UInt16 { UInt16(d[at]) | UInt16(d[at + 1]) << 8 }
expectEqual(le16(wav, 20), 1, "PCM")
expectEqual(le16(wav, 22), 1, "mono")
expectEqual(le32(wav, 24), 16000, "16 kHz")
expectEqual(le32(wav, 28), 32000, "bytes per second")
expectEqual(le16(wav, 34), 16, "16-bit")
expectEqual(le32(wav, 40), UInt32(pcm.count * 2), "the data size is known: the whole note is sent at once")
expectEqual(le32(wav, 4), UInt32(36 + pcm.count * 2))
expectEqual(Int16(bitPattern: le16(wav, 44 + 6)), 32767, "samples are little-endian (the 4th is 32767)")
expectEqual(Int16(bitPattern: le16(wav, 44 + 8)), -32768)
expect(MuseVoiceNote.body(nodeId: "a\"b\\c", pcm16k: []).count > 0, "a node id with quotes still makes valid JSON")
expect((try? JSONSerialization.jsonObject(with: MuseVoiceNote.body(nodeId: "a\"b\\c", pcm16k: []))) != nil)
let mainBody = MuseVoiceNote.body(nodeId: "gadget-000000", pcm16k: [], sessionId: nil)
let mainJson = try! JSONSerialization.jsonObject(with: mainBody) as! [String: Any]
expect(mainJson["session_id"] == nil, "nil sessionId targets the main chat")
let subJson = try! JSONSerialization.jsonObject(with: MuseVoiceNote.subscribeBody()) as! [String: Any]
expectEqual(subJson["session_id"] as? String, MuseVoiceNote.sideChatSessionId, "subscribe targets the same side chat")
let mainSubJson = try! JSONSerialization.jsonObject(with: MuseVoiceNote.subscribeBody(sessionId: nil)) as! [String: Any]
expect(mainSubJson["session_id"] == nil, "nil subscribe targets the main chat")

// MARK: The acknowledgement of the note

expectEqual(MuseChatAck.parse(Data(#"{"result":{"message_id":"m1","reply_to_message_id":"p0"}}"#.utf8)), MuseChatAck(noteId: "m1", parentId: "p0"))
expectEqual(MuseChatAck.parse(Data(#"{"message_id":"m2"}"#.utf8)), MuseChatAck(noteId: "m2", parentId: ""), "the ids may sit at the top")
expectEqual(MuseChatAck.parse(Data(#"{"result":{}}"#.utf8)), nil, "no message id: not taken")
expectEqual(MuseChatAck.parse(Data("not json".utf8)), nil)

// MARK: Rows of the reply subscription

func row(_ s: String) -> MuseChatRow? { MuseChatRow.parse(s) }
let assistant = row(#"{"type":"event","seq":12,"payload":{"event":"message.assistant","message_id":"a1","reply_to_message_id":"m1","display_text":"はい、開きます。","text":"raw","display_text_ready":true}}"#)
expectEqual(assistant?.event, "message.assistant")
expectEqual(assistant?.messageId, "a1")
expectEqual(assistant?.replyTo, "m1")
expectEqual(assistant?.text, "はい、開きます。", "display_text wins over text")
expectEqual(assistant?.ready, true)
expectEqual(row(#"{"type":"event","payload":{"event_name":"message.assistant","id":"a2","parent_message_id":"m1","content":"c"}}"#)?.replyTo, "m1", "the other spellings")
expectEqual(row(#"{"type":"event","payload":{"event":"message.assistant","id":"a2","content":"c"}}"#)?.ready, true, "no readiness flag: ready")
expectEqual(row(#"{"type":"event","payload":{"event":"message.assistant","id":"a2","display_text_ready":false}}"#)?.ready, false)
expectEqual(row(#"{"type":"keepalive"}"#), nil, "only events are rows")
let outside = row(#"{"type":"event","seq":3,"event":"delta.text_append","payload":{"message_id":"d9","text":"や"}}"#)
expectEqual(outside?.event, "delta.text_append", "the event's name beside the payload, where the service puts it")
expectEqual(outside?.messageId, "d9")
expectEqual(outside?.text, "や")
expectEqual(row("garbage"), nil)

// MARK: Following one turn

var turn = MuseChatTurn()
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","message_id":"x","reply_to_message_id":"zz","display_text":"他の会話"}}"#)!), nil,
            "before the acknowledgement nothing is handed out")
expectEqual(turn.acknowledged(MuseChatAck(noteId: "m1", parentId: "p0")), [], "and a reply to something else is not taken afterwards")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.user","message_id":"m1","text":"メモを開いて\n[file:audio/wav x]"}}"#)!), nil)
expectEqual(turn.heard, "メモを開いて", "what Muse heard, without the attachment line")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","message_id":"a1","reply_to_message_id":"m1","display_text":"途中","display_text_ready":false}}"#)!), nil,
            "a reply still being written is not spoken")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","message_id":"a1","reply_to_message_id":"m1","display_text":"メモを開きます。","display_text_ready":true}}"#)!), "メモを開きます。")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","message_id":"a1","reply_to_message_id":"m1","display_text":"メモを開きます。","display_text_ready":true}}"#)!), nil,
            "the same message twice is spoken once")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","message_id":"a2","reply_to_message_id":"other","display_text":"別の話"}}"#)!), nil,
            "a reply to another message is not this turn's")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","message_id":"a3","display_text":"書きました。"}}"#)!), "書きました。",
            "an unparented reply after the note belongs to it")
expectEqual(turn.replies, ["メモを開きます。", "書きました。"])

// A reply in pieces.
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"delta.message_start","message_id":"d1","reply_to_message_id":"m1"}}"#)!), nil)
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"delta.text_append","message_id":"d1","text":"今日は"}}"#)!), nil)
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"delta.text_append","message_id":"d1","text":"日曜日です。"}}"#)!), nil)
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"delta.message_done","message_id":"d1"}}"#)!), "今日は日曜日です。", "the pieces make the reply")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","message_id":"d1","reply_to_message_id":"m1","display_text":"今日は日曜日です。"}}"#)!), nil,
            "the whole message that follows its pieces is not said again")
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"delta.message_start","message_id":"d2","reply_to_message_id":"elsewhere"}}"#)!), nil)
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"delta.text_append","message_id":"d2","text":"x"}}"#)!), nil)
expectEqual(turn.accept(row(#"{"type":"event","payload":{"event":"delta.message_done","message_id":"d2"}}"#)!), nil, "pieces of another conversation's reply")

// Rows that come before the acknowledgement wait for it.
var quick = MuseChatTurn()
_ = quick.accept(row(#"{"type":"event","payload":{"event":"delta.message_start","message_id":"q1","reply_to_message_id":"n1"}}"#)!)
_ = quick.accept(row(#"{"type":"event","payload":{"event":"delta.text_append","message_id":"q1","text":"はい。"}}"#)!)
_ = quick.accept(row(#"{"type":"event","payload":{"event":"delta.message_done","message_id":"q1"}}"#)!)
expectEqual(quick.acknowledged(MuseChatAck(noteId: "n1", parentId: "")), ["はい。"], "a reply quicker than the acknowledgement is still said")

// Side-chat session filtering.
var sideTurn = MuseChatTurn(sessionId: MuseVoiceNote.sideChatSessionId)
_ = sideTurn.acknowledged(MuseChatAck(noteId: "s1", parentId: ""))
expectEqual(sideTurn.accept(row(#"{"type":"event","payload":{"event":"message.assistant","session_id":"00000000-0000-4000-8000-000000000000","message_id":"o1","reply_to_message_id":"s1","display_text":"別のサイドチャット"}}"#)!), nil,
            "events from a different side chat are ignored")
expectEqual(sideTurn.accept(row("{\"type\":\"event\",\"payload\":{\"event\":\"message.assistant\",\"session_id\":\"\(MuseVoiceNote.sideChatSessionId)\",\"message_id\":\"o2\",\"reply_to_message_id\":\"s1\",\"display_text\":\"了解です。\"}}")!), "了解です。",
            "events from the same side chat are accepted")

// MARK: End of speech

var vad = VoiceEndDetector(rate: 16000)
let silence = [Int16](repeating: 0, count: 1600)       // 0.1 s
let speech = (0..<1600).map { Int16(8000 * sin(Double($0) * 0.3)) }
for _ in 0..<20 { expect(!vad.feed(silence), "silence before speaking never ends the turn (it waits for the first word)") }
expect(!vad.heardSpeech)
for _ in 0..<10 { expect(!vad.feed(speech)) }
expect(vad.heardSpeech)
var ended = false
var tenths = 0
while !ended && tenths < 40 { ended = vad.feed(silence); tenths += 1 }
expect(ended, "silence after speech ends the turn")
expect(tenths >= 10 && tenths <= 16, "after about 1.2 s of silence (\(tenths) tenths)")
var quietRoom = VoiceEndDetector(rate: 16000)
let hum = (0..<1600).map { Int16(300 * sin(Double($0) * 0.05)) }
for _ in 0..<30 { _ = quietRoom.feed(hum) }
expect(!quietRoom.heardSpeech, "a quiet hum is not speech")
var longTalk = VoiceEndDetector(rate: 16000)
var stopped = false
for _ in 0..<300 where !stopped { stopped = longTalk.feed(speech) }
expect(stopped, "a turn ends at the length limit however long one talks")

finish("MuseVoice")
