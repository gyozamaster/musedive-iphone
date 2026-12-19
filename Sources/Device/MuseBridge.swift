// Portions translated from the Muse Gadget SDK (linux/src/musegadget/muse_api.py and link_client.py, commit 6a1630e),
// Copyright (c) Meta Platforms, Inc. and affiliates. Licensed under the Apache License, Version 2.0.
// Modified for MuseDive for iPhone. See NOTICE and THIRD_PARTY_NOTICES.md.

#if !LAB_PAD
import Combine
import Foundation
import Security

/// Connects Adv Pilot directly to the user's Muse VM as a Muse Gadget over Noise XX WebSocket.
/// Handles VM discovery, token rotation, `link.register`, `link.invoke` -> `link.result`,
/// and `POST /fs/upload` for full-resolution screen images.
@MainActor
final class MuseBridge: ObservableObject {
    @Published private(set) var paired = false
    @Published private(set) var connected = false
    @Published private(set) var status = String(localized: "Not paired")
    @Published private(set) var nodeId = "" {
        didSet { if oldValue != nodeId { invalidateCallProbe() } }
    }
    @Published private(set) var lastCommand = ""

    /// Callback invoked whenever Muse calls a registered command on this iPhone gadget.
    /// Returns a JSON-encodable `link.result` body (`["ok": true, "payload": ...]` or `["ok": false, "error": "..."]` with optional diagnostic payload).
    var onInvoke: (@MainActor (_ command: String, _ params: [String: Any]) async -> [String: Any])?

    @Published private(set) var probingCall = false
    @Published private(set) var lastCallProbe: MuseCallProbe.Verdict?
    private var pairingGeneration = 0

    private func invalidateCallProbe() {
        pairingGeneration += 1
        lastCallProbe = nil
    }

    func probeCall() async -> MuseCallProbe.Verdict {
        guard !probingCall else { return .cannotConnect("busy") }
        let generation = pairingGeneration
        lastCallProbe = nil
        probingCall = true
        defer { probingCall = false }
        let start = ProcessInfo.processInfo.systemUptime
        let verdict = await checkAdmission()
        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        IntentTrace.note("call probe \(verdict.trace) ms=\(ms)")
        if generation == pairingGeneration { lastCallProbe = verdict }
        return verdict
    }

    private(set) var record: MusePairingRecord?
    private var runTask: Task<Void, Never>?
    var activeSession: ActiveNoiseSession?
    private static let keychainService = "gg.neighbor.advpilot.muse-v1"
    private static let keychainAccount = "pairing"
    private static let version = "0.2.0"
    static let userAgent = "advpilot-ios/" + version

    private lazy var http: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    init() {
        loadFromKeychain()
        importStagedPairingIfPresent()
    }

    // MARK: - Pairing persistence

    func importPairingJSON(_ jsonText: String) -> String? {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(MusePairingRecord.self, from: data),
              !parsed.node_id.isEmpty, !parsed.access_token.isEmpty, !parsed.refresh_token.isEmpty else {
            return String(localized: "The pairing JSON is not in the right format")
        }
        guard saveToKeychain(parsed) else {
            return String(localized: "Could not save to the keychain")
        }
        invalidateCallProbe()
        record = parsed
        paired = true
        nodeId = parsed.node_id
        status = String(localized: "Paired (not connected)")
        return nil
    }

    func forget() {
        disconnect()
        SecItemDelete(Self.keychainQuery as CFDictionary)
        invalidateCallProbe()
        record = nil
        paired = false
        nodeId = ""
        status = String(localized: "Not paired")
    }

    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
    }

    private func loadFromKeychain() {
        var q = Self.keychainQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let parsed = try? JSONDecoder().decode(MusePairingRecord.self, from: data) {
            record = parsed
            paired = true
            nodeId = parsed.node_id
            status = String(localized: "Paired (not connected)")
        }
    }

    @discardableResult
    private func saveToKeychain(_ value: MusePairingRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        SecItemDelete(Self.keychainQuery as CFDictionary)
        var attrs = Self.keychainQuery
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attrs[kSecValueData as String] = data
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    /// Imports a pairing file staged into `Library/Caches/muse-pairing.json` (e.g. via USB dev copy)
    /// into Keychain and deletes the plaintext file immediately.
    private func importStagedPairingIfPresent() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let file = caches.appendingPathComponent("muse-pairing.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        _ = importPairingJSON(text)
    }

    // MARK: - Connection lifecycle

    func connect() {
        guard paired, runTask == nil else { return }
        runTask = Task { [weak self] in
            await self?.connectionLoop()
        }
    }

    func disconnect() {
        runTask?.cancel()
        runTask = nil
        activeSession?.close()
        activeSession = nil
        connected = false
        if paired { status = String(localized: "Paired (not connected)") }
    }

    /// Uploads a file (such as a full-resolution JPEG screenshot) into the user's Muse VM filesystem
    /// via `POST /fs/upload` over the active Noise session.
    func uploadFile(path: String, data: Data, filename: String = "screen.jpg",
                    mimeType: String = "image/jpeg") async -> Bool {
        guard let session = activeSession else { return false }
        return await session.uploadFile(path: path, data: data, filename: filename, mimeType: mimeType)
    }

    private func connectionLoop() async {
        var backoff: Double = 2
        while !Task.isCancelled {
            guard var current = record else {
                status = String(localized: "Not paired")
                connected = false
                runTask = nil
                return
            }
            status = String(localized: "Checking the Muse VM…")
            let (vms, httpStatus) = await fetchVMs(for: current)
            if Task.isCancelled { break }

            if httpStatus == 401 {
                status = String(localized: "Renewing the token…")
                if let refreshed = await refreshToken(for: current) {
                    current.access_token = refreshed.accessToken
                    current.refresh_token = refreshed.refreshToken
                    record = current
                    _ = saveToKeychain(current)
                    continue
                } else {
                    status = String(localized: "The token has expired. Pair again.")
                    connected = false
                    break
                }
            }

            #if DEBUG
            museVMsSeen = vms.map { vm in
                let sid = MuseVMSelector.sessionId(for: vm)
                return "\(sid.prefix(8))\(vm.isDefault ? "(default)" : "")\(sid == current.preferred_vm_id ? "(preferred)" : "")"
            }
            #endif
            guard let selected = MuseVMSelector.select(from: vms, preferred: current.preferred_vm_id) else {
                status = String(localized: "Cannot connect to the Muse VM (retrying soon)")
                connected = false
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 20)
                continue
            }

            status = String(localized: "Connecting to Muse (\(selected.sessionId))…")
            let session = ActiveNoiseSession(
                noiseHost: MuseServerHosts.noiseHost(current.noise_host),
                vmId: selected.sessionId,
                vmAuthToken: selected.vm.vmAuthToken,
                nodeId: current.node_id,
                commands: Self.registeredCommands(),
                guide: Self.deviceGuide,
                onRegistered: { [weak self] in
                    self?.connected = true
                    self?.status = String(localized: "Connected to Muse (waiting for instructions)")
                },
                onInvoke: { [weak self] command, params in
                    guard let self else { return ["ok": false, "error": "session closed"] }
                    self.lastCommand = command
                    if let handler = self.onInvoke {
                        return await handler(command, params)
                    }
                    return ["ok": false, "error": "no command handler installed"]
                }
            )
            activeSession = session
            let outcome = await session.run()
            activeSession = nil
            connected = false
            if Task.isCancelled { break }

            switch outcome {
            case .unpaired:
                forget()
                status = String(localized: "Muse removed this device")
                return
            case .authRejected:
                backoff = 2
                status = String(localized: "Signing in again…")
            case .forbidden:
                status = String(localized: "Muse refused (retrying soon)")
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 20)
            case .closed(let reason):
                status = String(localized: "Disconnected (\(reason)), reconnecting…")
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 20)
            }
        }
        runTask = nil
    }

    // MARK: - Muse REST API

    func fetchVMs(for rec: MusePairingRecord) async -> ([MuseVM], Int?) {
        let root = MuseServerHosts.apiRoot(rec.api_url_v2)
        guard let url = URL(string: root + "/fetch_vms") else { return ([], nil) }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(rec.access_token)", forHTTPHeaderField: "Authorization")
        req.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await http.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode
            guard code == 200,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let list = json["vm_list"] as? [[String: Any]] else {
                return ([], code)
            }
            let vms: [MuseVM] = list.compactMap { entry in
                let vmURL = (entry["vm_ws_url"] as? String) ?? (entry["vm_url"] as? String) ?? ""
                let token = (entry["vm_auth_token"] as? String) ?? ""
                guard !vmURL.isEmpty, !token.isEmpty else { return nil }
                return MuseVM(
                    vmId: (entry["vm_id"] as? String) ?? "",
                    vmName: (entry["vm_name"] as? String) ?? "",
                    vmURL: vmURL,
                    vmAuthToken: token,
                    isDefault: (entry["default"] as? Bool) ?? false
                )
            }
            return (vms, code)
        } catch {
            return ([], nil)
        }
    }

    private func refreshToken(for rec: MusePairingRecord) async -> (accessToken: String, refreshToken: String)? {
        let root = MuseServerHosts.apiRoot(rec.api_url_v2)
        guard let url = URL(string: root + "/device_token/refresh") else { return nil }
        let rawRefresh = rec.refresh_token.split(separator: ":").last.map(String.init) ?? rec.refresh_token
        var body: [String: Any] = ["device_id": rec.node_id]
        if let token = rec.sdk_token, !token.isEmpty { body["sdk_token"] = token }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("Bearer hatch_refresh:\(rawRefresh)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await http.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return nil
            }
            if let payload = obj["payload"] as? [String: Any] { obj = payload }
            guard let access = obj["access_token"] as? String, !access.isEmpty,
                  let refresh = obj["refresh_token"] as? String, !refresh.isEmpty else {
                return nil
            }
            return (access, refresh)
        } catch {
            return nil
        }
    }

    // MARK: - Registered gadget commands & guide

    static func registeredCommands() -> [String: Any] {
        let result = " Waits for the screen to settle. Returns OCR texts, settled and, when known, screen_changed."
        return [
            "camera.capture": [
                "description": "Get a JPEG of the screen for icons or images, without OCR.",
                "required": [String: Any](),
                "optional": [
                    "quality": ["type": "number", "description": "JPEG quality 0.3-0.85 (default 0.65)."],
                ],
                "timeout_ms": 30000,
            ],
            "phone.screen": [
                "description": "Read logical dimensions and OCR texts: x, y is each text's centre to tap, w, h its size. Use include_image=false, upload=false for text. Only request a JPEG for icons or images.",
                "required": [String: Any](),
                "optional": [
                    "include_image": ["type": "boolean", "description": "Include jpeg-base64 in payload (default true)."],
                    "upload": ["type": "boolean", "description": "Also upload JPEG to gadget-data/iphone-screen.jpg (default true)."],
                ],
                "timeout_ms": 30000,
            ],
            "phone.tap": [
                "description": "Tap a logical point (x, y) or an exact or partial OCR label." + result,
                "required": [String: Any](),
                "optional": [
                    "x": ["type": "number", "description": "Horizontal coordinate in logical points (0..width, e.g. 0..390)."],
                    "y": ["type": "number", "description": "Vertical coordinate in logical points (0..height, e.g. 0..844)."],
                    "label": ["type": "string", "description": "Visible text label to locate and tap instead of x,y."],
                    "index": ["type": "integer", "description": "0-based match index when multiple labels match (default 0)."],
                    "double": ["type": "boolean", "description": "Double-tap instead of single tap (default false)."],
                    "long_press_ms": ["type": "integer", "description": "Long-press duration in ms (100..2000)."],
                    "wait_s": ["type": "number", "description": "Fixed delay in seconds (0.1-5); omit to wait until the screen settles (recommended)."],
                ],
                "timeout_ms": 45000,
            ],
            "phone.type": [
                "description": "Type in the focused field or supply x,y or label with optional index to tap first. Use enter=true to tap, type and request Enter in one call. Returns tapped_x and tapped_y when tapped. Auto uses HID for single-line ASCII and tries keyboard_ext for Unicode/newlines. Auto can fall back to clipboard_hop only if the MuseDive keyboard never received the text or confirmed it skipped insertion. committed=true means verified insertion by document context or a new normalized OCR match in changed content (one OCR error per 8 characters; the last two must read exactly). False or missing is unconfirmed, not permission to retry. Check the field first. keyboard_ext and clipboard_hop failures include payload.stage. If verification fails, requested Enter is skipped (enter_sent=false). keyboard_ext reports cycles, used_globe_menu, claimed, acked and inserted (true/false/null for confirmed/skipped/unknown). clipboard_hop reports open_outcome, open_reason, failed_step, open_trace (stage names, counts and positions only), returned_to_app (screen match; return_* are codes, counts and ratios, never screen text; return_basis is text or keyboard, return_check is ok or the failed check) and verify_* counts and distance. On fallback see fallback_from and nested keyboard_ext. HID/romaji commit_requested is intent only.",
                "required": [
                    "text": ["type": "string", "description": "Exact UTF-8 text to enter (supports Japanese, Kanji, English, spaces, emoji, newlines)."],
                ],
                "optional": [
                    "x": ["type": "number", "description": "Field x in logical points, paired with y."],
                    "y": ["type": "number", "description": "Field y in logical points, paired with x."],
                    "label": ["type": "string", "description": "Tap this OCR label before typing."],
                    "index": ["type": "number", "description": "Zero-based label match (default 0)."],
                    "enter": ["type": "boolean", "description": "Press Enter/Return after entering text (default false)."],
                    "clear": ["type": "boolean", "description": "Select all and delete existing text before entering (default false)."],
                    "refocus": ["type": "boolean", "description": "Only with method clipboard_hop or paste and clear=true: after the app hop, repeat the last single phone.tap before selecting all, if no other input command came after it (default true). Auto never re-taps."],
                    "method": ["type": "string", "description": "auto (default) uses HID for single-line ASCII, otherwise keyboard_ext. It tries clipboard_hop only when the MuseDive keyboard did not receive the text or confirmed it skipped insertion. Explicit options are keyboard_ext, clipboard_hop, hid, paste and romaji."],
                ],
                "timeout_ms": 60000,
            ],
            "phone.key": [
                "description": "Press a key or shortcut (e.g. enter, backspace, cmd+v, ctrl+space)." + result,
                "required": [
                    "key": ["type": "string", "description": "Key name or modifier combo joined by +."],
                ],
                "optional": [String: Any](),
                "timeout_ms": 15000,
            ],
            "phone.swipe": [
                "description": "Swipe by direction or from (from_x, from_y) to (to_x, to_y)." + result,
                "required": [String: Any](),
                "optional": [
                    "direction": ["type": "string", "description": "Scroll/swipe direction: down, up, left, right."],
                    "from_x": ["type": "number", "description": "Start x in logical points."],
                    "from_y": ["type": "number", "description": "Start y in logical points."],
                    "to_x": ["type": "number", "description": "End x in logical points."],
                    "to_y": ["type": "number", "description": "End y in logical points."],
                    "speed": ["type": "integer", "description": "Gesture speed 1..40 (default 12)."],
                ],
                "timeout_ms": 30000,
            ],
            "phone.open": [
                "description": "Open an app by name through Home Screen Spotlight search." + result,
                "required": [
                    "name": ["type": "string", "description": "App name as shown under its icon on this iPhone. Apple's own apps follow the phone's language (メモ for Notes, 設定 for Settings)."],
                ],
                "optional": [String: Any](),
                "timeout_ms": 45000,
            ],
            "phone.home": [
                "description": "Return to the Home Screen." + result,
                "required": [String: Any](),
                "optional": [String: Any](),
                "timeout_ms": 30000,
            ],
            "phone.back": [
                "description": "Swipe back from the left edge." + result,
                "required": [String: Any](),
                "optional": [String: Any](),
                "timeout_ms": 20000,
            ],
            "phone.run": [
                "description": "Start with ADVPILOT 1, then up to 16 steps, then END. Separate by newlines or semicolons. HOME, OPEN name, TAP exact text label only, SEE label, BACK, SCROLL UP or DOWN, WAIT 0.2-5, TYPE text (ASCII only), ENTER. Use | for alternate names or labels. Verify the last action with SEE. Returns final OCR texts and settled.",
                "required": [
                    "plan": ["type": "string", "description": "ADVPILOT 1 plan text."],
                ],
                "optional": [String: Any](),
                "timeout_ms": 120000,
            ],
            "device.health": [
                "description": "Report iPhone MuseDive status: the ESP32 board's Bluetooth HID, ScreenCaptureKit, pointer calibration, and screen dimensions.",
                "required": [String: Any](),
                "optional": [String: Any](),
                "timeout_ms": 15000,
            ],
            "device.guide": [
                "description": "Return the Markdown guide explaining how to see and operate any app on this iPhone.",
                "required": [String: Any](),
                "optional": [String: Any](),
                "timeout_ms": 15000,
            ],
        ]
    }

    static func timeoutSeconds(_ command: String) -> Double? {
        ((registeredCommands()[command] as? [String: Any])?["timeout_ms"] as? Int).map { Double($0) / 1000 }
    }

    /// The name Muse lists this phone under.
    nonisolated static let displayName = "Adv Pilot iPhone"

    static let deviceGuide = """
    # Adv Pilot iPhone Controller

    This gadget is the MuseDive app (MuseDive for iPhone) running directly on the user's iPhone. It captures the iPhone's live screen via ScreenCaptureKit and operates any app on the iPhone through a paired ESP32 board (Cardputer, Stack-chan, or another board running the MuseDive firmware) acting as a Bluetooth mouse and keyboard.

    ## How to operate any app (Observe -> Act -> Verify)

    1. **Observe:** `phone.tap`, `phone.key`, `phone.swipe`, `phone.back`, `phone.open`, and `phone.home` return OCR `texts` after waiting for the screen to settle, plus `settled` and, when known, `screen_changed`. A quiet screen alone does not prove success. For a fresh text read use `phone.screen` with `include_image=false, upload=false`.
    2. **Open an app:** Call `phone.open` with the app name and inspect its returned texts.
    3. **Tap anything:**
       - Tap a `label` or a text's `x, y` (its centre) from the latest texts. Omit `wait_s` to wait until the screen settles (recommended).
       - For icons without text (such as LINE's paper-plane Send icon, text input fields, `+`, or back arrows), look at the screenshot from `phone.screen` / `camera.capture` and call `phone.tap` with logical point coordinates `(x, y)`.
    4. **Type Japanese, English, or emoji:** Use `phone.type` with x,y or label and optional index to tap first. Add enter=true to request Enter in the same call. Automatic keyboard switching may fail. If insertion is uncertain, inspect the field before retrying. If Enter failed after committed=true, do not type the text again.
    5. **Verify the result:** The last action’s texts usually suffice. Request an image with `phone.screen` or `camera.capture` only when you need to see icons or images.

    ## Notes
    - When top_hidden=true, the top 19% may contain a banner. OCR omits that strip and the JPEG remains unchanged. A `phone.tap` label found only there waits for the banner to go, then taps.
    - Screen coordinates are logical points with origin `(0, 0)` at top-left (typically `390 x 844`).
    - Commands require the MuseDive app to be actively waiting (ScreenCaptureKit sharing on and the ESP32 board's HID connected). Call `device.health` if an action reports not ready.
    - Never assume a previous screen layout is still open; apps reopen wherever they were left.
    """
}

// MARK: - Active Noise WebSocket Session

@MainActor
final class ActiveNoiseSession {
    enum Outcome {
        case closed(String)
        case authRejected
        case forbidden
        case unpaired
    }

    private let noiseHost: String
    private let vmId: String
    private let vmAuthToken: String
    private let nodeId: String
    private let commands: [String: Any]
    private let guide: String
    private let onRegistered: @MainActor () -> Void
    private let onInvoke: @MainActor (String, [String: Any]) async -> [String: Any]

    var ws: URLSessionWebSocketTask?
    var transport: MuseNoiseTransport?
    private var controlStreamId: Int64 = 0
    private var registerId = ""
    private var controlDecoder = MuseControlDecoder()
    private var pingTask: Task<Void, Never>?
    private final class Response {
        let waiter: CheckedContinuation<(Int32, Data), Never>
        var status: Int32 = 0
        var data = Data()
        var timer: Task<Void, Never>?

        init(_ waiter: CheckedContinuation<(Int32, Data), Never>) { self.waiter = waiter }
    }
    private var responses = [Int64: Response]()
    /// Streams read as they arrive (a reply subscription), by stream id.
    var streamHandlers = [Int64: (MuseServiceFrame) -> Void]()

    init(noiseHost: String, vmId: String, vmAuthToken: String, nodeId: String,
         commands: [String: Any], guide: String,
         onRegistered: @escaping @MainActor () -> Void,
         onInvoke: @escaping @MainActor (String, [String: Any]) async -> [String: Any]) {
        self.noiseHost = noiseHost
        self.vmId = vmId
        self.vmAuthToken = vmAuthToken
        self.nodeId = nodeId
        self.commands = commands
        self.guide = guide
        self.onRegistered = onRegistered
        self.onInvoke = onInvoke
    }

    func close() {
        pingTask?.cancel()
        pingTask = nil
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        for id in Array(responses.keys) { finishResponse(id, failed: true) }
        streamHandlers.removeAll()
    }

    func run() async -> Outcome {
        defer { close() }
        var comps = URLComponents()
        comps.scheme = "wss"
        comps.host = noiseHost
        comps.path = "/v1/noise"
        comps.queryItems = [URLQueryItem(name: "vm_id", value: vmId)]
        guard let url = comps.url else { return .closed("bad url") }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(vmAuthToken)", forHTTPHeaderField: "Authorization")
        req.setValue(MuseBridge.userAgent, forHTTPHeaderField: "User-Agent")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        let urlSession = URLSession(configuration: cfg)
        let task = urlSession.webSocketTask(with: req)
        task.maximumMessageSize = 4 * 1024 * 1024
        self.ws = task
        task.resume()

        // Noise XX Handshake
        let initiator = MuseNoiseXXInitiator()
        do {
            try initiator.initialize()
            let msg1 = try initiator.writeMessage1()
            try await task.send(.data(msg1))
            let msg2Raw = try await receiveBinary(task)
            _ = try initiator.readMessage2(msg2Raw)
            let msg3 = try initiator.writeMessage3()
            try await task.send(.data(msg3))
            let (sendState, recvState) = try initiator.split()
            self.transport = MuseNoiseTransport(send: sendState, recv: recvState)
        } catch {
            let status = (task.response as? HTTPURLResponse)?.statusCode
            #if DEBUG
            // The edge says why it refused the upgrade in Proxy-Status (no credentials in it).
            museHandshakeProxyStatus = String(((task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Proxy-Status") ?? "-").prefix(600))
            #endif
            if status == 401 { return .authRejected }
            if status == 403 { return .forbidden }
            return .closed("handshake: \(status.map { "HTTP \($0) " } ?? "")\(error.localizedDescription)")
        }

        // Open /api/gadget/control stream and send link.register
        do {
            guard let transport else { return .closed("no transport") }
            let opened = try transport.startStreamRequest(method: "POST", path: "/api/gadget/control", service: .gadget)
            controlStreamId = opened.streamId
            for frame in opened.frames { try await task.send(.data(frame)) }

            registerId = UUID().uuidString.lowercased()
            let registerMsg: [String: Any] = [
                "type": "req",
                "id": registerId,
                "method": "link.register",
                "params": [
                    "node_id": nodeId,
                    "display_name": MuseBridge.displayName,
                    "platform": "linux",
                    "version": "0.2.0",
                    "device_family": "gadget",
                    "model_id": "advpilot-iphone",
                    "metadata": ["model_name": "Adv Pilot iPhone"],
                    "is_wakeup_supported": false,
                    "commands_v2": commands,
                ] as [String: Any],
            ]
            try await sendControl(registerMsg)
        } catch {
            return .closed("register: \(error.localizedDescription)")
        }

        // Keepalive ping every 20s
        pingTask = Task { [weak task] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let task else { return }
                task.sendPing { _ in }
            }
        }

        // Read loop
        while !Task.isCancelled {
            let raw: Data
            do {
                raw = try await receiveBinary(task)
            } catch {
                return .closed(error.localizedDescription)
            }
            guard let transport else { return .closed("no transport") }
            let frame: MuseServiceFrame?
            do {
                frame = try transport.decryptFrame(raw)
            } catch {
                return .closed("decrypt: \(error.localizedDescription)")
            }
            guard let frame else { continue }

            if frame.streamId != controlStreamId {
                handleAuxiliaryFrame(frame)
                continue
            }

            switch frame.payload {
            case .reset(let r):
                return .closed("stream reset: \(r.reason)")
            case .response(let resp):
                if !(200..<300).contains(resp.status) {
                    return resp.status == 403 ? .forbidden : .closed("control HTTP \(resp.status)")
                }
                if let outcome = try? processControlBytes(resp.body) { return outcome }
                if resp.endBody { return .closed("control ended") }
            case .bodyChunk(let chunk):
                if let outcome = try? processControlBytes(chunk.data) { return outcome }
                if chunk.endBody { return .closed("control ended") }
            case .request, nil:
                break
            }
        }
        return .closed("cancelled")
    }

    func uploadFile(path: String, data: Data, filename: String, mimeType: String) async -> Bool {
        guard let ws, let transport else { return false }
        let boundary = "advpilot-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data(capacity: data.count + 1024)
        func addField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        addField("path", path)
        addField("overwrite", "true")
        addField("create_parent", "true")
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let headers = [MuseHeader(key: "content-type", value: "multipart/form-data; boundary=\(boundary)")]
        do {
            let sent = try transport.encryptHttpRequest(method: "POST", path: "/fs/upload", body: body, service: .daemon, headers: headers)
            let result = await exchange(sent, over: ws, timeout: 8)
            return (200..<300).contains(result.0)
        } catch {
            return false
        }
    }

    // Register before sending. A reply can arrive while the last send is still suspended.
    // Keep the timer separate so it never holds the encrypted payload while awaiting the ACK.
    func exchange(_ request: (streamId: Int64, frames: [Data]), over socket: URLSessionWebSocketTask,
                  timeout: Double) async -> (Int32, Data) {
        let id = request.streamId
        return await withCheckedContinuation { waiter in
            let response = Response(waiter)
            responses[id] = response
            Task { @MainActor [weak self] in
                do {
                    for frame in request.frames { try await socket.send(.data(frame)) }
                } catch {
                    self?.finishResponse(id, failed: true)
                    return
                }
                guard self?.responses[id] === response else { return }
                response.timer = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    self?.finishResponse(id, failed: true)
                }
            }
        }
    }

    private func finishResponse(_ id: Int64, failed: Bool = false) {
        guard let response = responses.removeValue(forKey: id) else { return }
        response.timer?.cancel()
        response.waiter.resume(returning: failed ? (0, Data()) : (response.status, response.data))
    }

    private func handleAuxiliaryFrame(_ frame: MuseServiceFrame) {
        let sid = frame.streamId
        if let handler = streamHandlers[sid] {
            handler(frame)
            return
        }
        guard let response = responses[sid] else { return }
        switch frame.payload {
        case .response(let resp):
            response.status = resp.status
            response.data.append(resp.body)
            if resp.endBody { finishResponse(sid) }
        case .bodyChunk(let chunk):
            response.data.append(chunk.data)
            if chunk.endBody { finishResponse(sid) }
        case .reset:
            finishResponse(sid, failed: true)
        case .request, nil:
            break
        }
    }

    private func processControlBytes(_ data: Data) throws -> Outcome? {
        let messages = try controlDecoder.feed(data)
        for msg in messages {
            if let id = msg["id"] as? String, id == registerId, msg["method"] == nil {
                if msg["error"] != nil || (msg["ok"] as? Bool) == false {
                    return .forbidden
                }
                onRegistered()
                continue
            }
            if let event = msg["event"] as? String, event == "link.unpaired" || event == "node.unpaired" {
                return .unpaired
            }
            if (msg["method"] as? String) == "link.invoke" {
                handleInvoke(msg)
            }
        }
        return nil
    }

    private func handleInvoke(_ message: [String: Any]) {
        guard let invokeId = message["id"] as? String, !invokeId.isEmpty else { return }
        guard let command = message["command"] as? String else {
            Task { try? await sendControl(["method": "link.result", "id": invokeId, "ok": false, "error": "command must be a string"]) }
            return
        }
        let params = (message["params"] as? [String: Any]) ?? [:]
        if command == "device.guide" {
            let reply: [String: Any] = [
                "method": "link.result",
                "id": invokeId,
                "ok": true,
                "payload": ["format": "markdown", "guide": guide],
            ]
            Task { try? await sendControl(reply) }
            return
        }
        // Reserve in WebSocket order before the receive loop can dispatch the next invocation.
        Task.immediate { [weak self] in
            guard let self else { return }
            var result = await self.onInvoke(command, params)
            result["method"] = "link.result"
            result["id"] = invokeId
            if let encoded = try? MuseControlFraming.encode(result), encoded.count <= MuseControlFraming.maxControlMessageBytes {
                try? await self.sendControl(result)
            } else {
                // Retry without inline image if payload exceeded 256 KiB budget
                if var payload = result["payload"] as? [String: Any] {
                    payload.removeValue(forKey: "data_base64")
                    payload["image_omitted"] = "exceeded_256kb_budget"
                    result["payload"] = payload
                }
                try? await self.sendControl(result)
            }
        }
    }

    private func sendControl(_ object: [String: Any]) async throws {
        guard let ws, let transport else { throw MuseNoiseError.protocolError("not connected") }
        let framed = try MuseControlFraming.encode(object)
        guard framed.count <= MuseControlFraming.maxControlMessageBytes else {
            throw MuseNoiseError.payloadTooLarge(framed.count)
        }
        let wireFrames = try transport.encryptBodyChunk(streamId: controlStreamId, data: framed, service: .gadget, endBody: false)
        for frame in wireFrames {
            try await ws.send(.data(frame))
        }
    }

    private func receiveBinary(_ task: URLSessionWebSocketTask) async throws -> Data {
        while true {
            let msg = try await task.receive()
            switch msg {
            case .data(let d): return d
            case .string: continue
            @unknown default: continue
            }
        }
    }
}
#endif
