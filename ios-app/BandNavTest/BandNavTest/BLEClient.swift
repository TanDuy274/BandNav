// BLEClient.swift — BLE FE95 connection to the Mi Band, vela-v5 authentication, sending/receiving interconnect.
import Foundation
import CoreBluetooth

private let FE95 = CBUUID(string: "FE95")
private let CHAR_5E = CBUUID(string: "005E")
private let CHAR_5F = CBUUID(string: "005F")

enum AfterAuthMode: String { case normal, ackOnly }
// CompanionDevice style sent in Step 3. astrobox: iOS, name "BandNav", capability 0xFFFFFFFF, no system_version/region.
enum Step3Style: String { case astrobox, legacy }

struct BandParams {
    var authKey: Data
    var fingerprint: Data
    var package: String
    var peripheralUUID: UUID?   // from registerList (peripheralID)
    var model: String = "iPhone"
    var region: String = "CN"
    var writeUUID: String = "005F"        // write characteristic during authentication: "005F" (default) or "005E"
    var switchAfterAuth = false           // after authentication (seq>=2) write to the other characteristic (hidden in the UI: configuration C makes the band restart)
    var step3: Step3Style = .astrobox
    var afterAuth: AfterAuthMode = .normal  // .ackOnly: stay quiet for 20 s after authentication, only Ack (hidden in the UI)
    var verbose = false                   // "Verbose log": logs the raw 8-byte header of every frame
    var keepAlive = true                  // true: keep the connection until Stop is tapped / the link drops; no hello
}

@MainActor
final class BLEClient: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var logLines: [String] = []
    @Published var running = false
    @Published var runCount = 0
    /// Authentication done and a fingerprint is known (real or fallback) -> 20/8 can be sent.
    @Published var linkReady = false
    /// Called with the content (UTF-8) of each 20/9 from the quick app.
    var onBandMessage: (@MainActor (String) -> Void)?
    /// Called with imgack/imgok/imgerr (the map image LAB); these messages do NOT go into onBandMessage.
    var onImageReply: (@MainActor (String) -> Void)?
    /// Called when a 20/6 of our own package arrives (the quick app just opened interconnect).
    var onBandAppOpened: (@MainActor () -> Void)?
    /// Asks the outside (NavEngine) whether to reconnect by itself when the link drops (while navigating).
    var shouldAutoReconnect: (@MainActor () -> Bool)?
    /// Counts how many times the quick app "reports presence": a 20/6 of our own package, or any 20/9 message that is not imgack/imgok/imgerr (hi, view…).
    /// The Stress test lab uses it to know the page on the band is ready after a connection reset.
    private(set) var bandSignals = 0
    private var userStopped = false
    private var autoRetry = 0
    private var reconnectToken = 0
    private var lastDropLog = Date.distantPast

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var writeChar: CBCharacteristic?        // the characteristic currently used to write (frames queued from now on)
    private var authChar: CBCharacteristic?         // the characteristic written during authentication
    private var altChar: CBCharacteristic?          // the other characteristic (only when switching after authentication is on)
    private var notifyTargets: [CBCharacteristic] = []
    private var parsers: [CBUUID: FrameParser] = [:]  // one frame reassembler per characteristic
    private var switched = false
    private var authDone = false
    private var authDoneAt: Date?
    private var resendFirst20 = 0       // frames the band resent in the first 20 s after authentication
    private var resendAfter20 = 0       // ... and after 20 s
    private let quietSeconds = 20
    private var ackRx: [String: Int] = [:]          // ACKs received from the band AFTER authentication, per characteristic
    private var dataRx: [String: Int] = [:]         // DATA frames received AFTER authentication, per characteristic
    // L1 session / finish / per-run statistics
    private var l1Inbox: [UInt8] = []               // L1 codes the band sent (2=StartRsp, 4=StopRsp)
    private var abortError: Err?                    // set when we must stop at once (the band reset the session, Stop tapped, link lost)
    private var sessionBroken = false               // the band reset/stopped the L1 session by itself -> send nothing more when finishing
    private var disconnectCont: CheckedContinuation<Void, Never>?
    private var fpNow: Data?                        // fingerprint in use (to send 20/7 DISCONNECTED when finishing)
    private var runResults: [String] = []
    private var statL1Rsp = false, statAuth = false, statAttempts = 0
    private var statStopRsp = "not sent", statEnd = ""
    private let listenSeconds = 120.0
    private var seq: UInt8 = 0
    // installing the .rpk (see installRpk): the band's L1 session parameters, the send window, reply events
    private var peerTxWin = 3, peerSendTimeoutMs = 16000     // from L1StartRsp (default from the Band 10 log: win=3, timeout=16000)
    @Published private(set) var installing = false
    @Published private(set) var installProgress = InstallProgress()
    private var installCancel = false
    private var installFatal: String?
    // Reliable sending at the L1 layer (see "MARK: reliable L1 sending"): one shared window for every DATA frame (Pb and Mass)
    private var tx = TxWindow(pbSize: 2, massSize: 1, capacity: 3)
    private var txDone: [UInt8: @MainActor (Bool) -> Void] = [:]    // reports the L1 result (true = the band ACKed, false = dropped because of a session mismatch/reset) by seq
    private var txStat = TxStat()
    private var txTicker: Task<Void, Never>?
    private var massActive = false                       // a MASS packet is being sent: use the compact MASS log instead of the per-frame L1 log
    private var resyncing = false
    private struct TxStat { var pb = 0, mass = 0, ack = 0, nak = 0, resendNak = 0, resendTimeout = 0, failed = 0, resync = 0 }
    private var installEvents: [InstallEvent] = []
    private var massAckCount = 0, massNakCount = 0, massResendCount = 0
    private var massChunk = 244                 // BLE write fragment ONLY for Mass-channel frames (authentication and Pb use csize as before)
    private var massTotalParts = 0
    private var needResync = false              // the L1 session may be out of step (install failed/Cancel): resync before the next install
    private var resyncReplySeen = false         // set when a 20/0 arrives from the band (checks whether the band still answers after a resync)
    private var curStartAt: Date?
    private enum InstallEvent {
        case response(InstallMsg.Response), prepare(InstallMsg.MassPrep), result(InstallMsg.Result), rpcError(tag: String, code: Int)
        var tag: String {
            switch self { case .response: return "20/1"; case .prepare: return "22/0"; case .result: return "20/2"; case .rpcError(let t, _): return t }
        }
    }
    private var decKey: Data?, encKey: Data?
    private var params: BandParams!
    // background commands (e.g. 20/6) arriving while waiting for Step 3 -> kept for interconnect() to handle, not lost
    private var deferred: [[Int:[Any]]] = []

    // bridging callbacks -> async
    private var inbox: [(UInt8, UInt8, Data)] = []
    private var inboxWaiter: CheckedContinuation<(UInt8, UInt8, Data), Error>?
    private var waitGen: UInt64 = 0
    private var poweredOn: CheckedContinuation<Void, Never>?
    private var connectedCont: CheckedContinuation<Void, Error>?
    private var discovered: CheckedContinuation<Void, Error>?
    private var notifyReady: CheckedContinuation<Void, Error>?
    private var notifyPending: Set<CBUUID> = []
    private var notifyOK = 0

    private func short(_ c: CBCharacteristic) -> String { c.uuid.uuidString }
    private func wtype(_ c: CBCharacteristic) -> CBCharacteristicWriteType { c.properties.contains(.write) ? .withResponse : .withoutResponse }
    private func csize(_ c: CBCharacteristic) -> Int {
        guard let p = peripheral else { return 20 }
        return max(20, min(p.maximumWriteValueLength(for: wtype(c)), 512))
    }
    private func canWrite(_ c: CBCharacteristic) -> Bool { c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) }
    private func canNotify(_ c: CBCharacteristic) -> Bool { c.properties.contains(.notify) || c.properties.contains(.indicate) }
    private func parser(for c: CBCharacteristic) -> FrameParser {
        if let p = parsers[c.uuid] { return p }
        let p = FrameParser(); parsers[c.uuid] = p; return p
    }
    // the 8-byte A5A5 header as "a5a5 01 02 0000 0000" = magic type seq len crc (contains no key)
    private func fmtHdr(_ h: Data) -> String {
        let b = [UInt8](h)
        guard b.count >= 8 else { return h.hexString }
        func x(_ r: ClosedRange<Int>) -> String { Data(b[r]).hexString }
        return "\(x(0...1)) \(x(2...2)) \(x(3...3)) \(x(4...5)) \(x(6...7))"
    }

    // Switches the write characteristic to the other one (only once; frames queued from now on go to the new characteristic).
    private func switchWriteChar(_ why: String) {
        guard !switched, let alt = altChar else { return }
        switched = true; writeChar = alt
        log("WRITE CHAR CHANGED -> \(short(alt)) (\(why)); from now on 20/x commands and Acks are written to \(short(alt))")
    }

    private static let fmt: DateFormatter = { let t = DateFormatter(); t.dateFormat = "HH:mm:ss"; return t }()
    static var logFile: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("last_run_log.txt")
    }
    func log(_ s: String) {
        let line = BLEClient.fmt.string(from: Date()) + "  " + s
        logLines.append(line)
        if logLines.count > 2200 { logLines.removeFirst(200) }   // keep the latest ~2000 lines on screen (the file still has everything)
        print("[BandNav] " + line)
        // write to the file right away so it can still be read if the app crashes
        if let h = try? FileHandle(forWritingTo: BLEClient.logFile) {
            h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        } else {
            try? Data((line + "\n").utf8).write(to: BLEClient.logFile)
        }
    }

    func start(_ p: BandParams) {
        guard !running else { return }
        running = true
        runCount += 1
        params = p
        if runCount == 1 {
            logLines.removeAll()
            try? FileManager.default.removeItem(at: BLEClient.logFile)
        } else {
            log("")
            log("========== RUN #\(runCount) (Bluetooth not toggled) ==========")
        }
        resetWriteQueue(); recentData.removeAll(); resendCount = 0
        chars.removeAll(); parsers.removeAll(); notifyTargets.removeAll(); notifyPending.removeAll()
        writeChar = nil; authChar = nil; altChar = nil; switched = false; authDone = false
        authDoneAt = nil; resendFirst20 = 0; resendAfter20 = 0
        ackRx = [:]; dataRx = [:]
        decKey = nil; encKey = nil; inbox.removeAll(); deferred.removeAll()
        l1Inbox.removeAll(); abortError = nil; sessionBroken = false; fpNow = nil
        userStopped = false; linkReady = false; reconnectToken += 1
        installCancel = false; installFatal = nil; installEvents.removeAll(); needResync = false
        tx = TxWindow(pbSize: 2, massSize: 1, capacity: peerTxWin); txDone.removeAll(); txStat = TxStat(); massActive = false; resyncing = false
        startTxTicker()
        statL1Rsp = false; statAuth = false; statAttempts = 0; statStopRsp = "not sent"; statEnd = ""
        log("Starting. The iPhone's Bluetooth should stay ON (the iPhone is the band's known phone).")
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        Task { await flow() }
    }

    /// Reconnects with the parameters of the previous Start (Stress test lab: connection reset). false if running or never run.
    @discardableResult
    func restartLast() -> Bool {
        guard !running, let p = params else { return false }
        start(p)
        return true
    }

    // Tapping "Stop": finishes early but still cleans up (20/7 DISCONNECTED, L1StopReq, GATT disconnect) so it can run again right away.
    func stop() {
        userStopped = true
        reconnectToken += 1          // cancels a pending auto-reconnect (if any)
        autoRetry = 0
        guard running else { return }
        log("User tapped Stop.")
        abort(Err("User tapped Stop"))
    }

    // MARK: sending instructions to the band (20/8)
    /// Sends one JSON message (UTF-8) to the quick app. If not ready it is dropped with one log line. Returns true if it was queued for sending.
    /// `done` (optional) is called exactly once: true when the band ACKs the L1 frame carrying this message; false when the message is dropped because the L1 session is out of step
    /// (resent more than 3 times without an ACK from the band, or resyncing/link lost). An L1 ACK only says the band RECEIVED the frame, not that the quick app handled it.
    @discardableResult
    func sendToBand(_ json: String, done: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        guard !installing else {
            if Date().timeIntervalSince(lastDropLog) > 5 { lastDropLog = Date(); log("NAV: installing an app on the band, dropping the message for now.") }
            return false
        }
        guard linkReady, authDone, encKey != nil, let fp = fpNow else {
            if Date().timeIntervalSince(lastDropLog) > 5 {
                lastDropLog = Date()
                log("NAV: band not ready (linkReady=false), dropping the message.")
            }
            return false
        }
        guard !resyncing else {
            if Date().timeIntervalSince(lastDropLog) > 5 { lastDropLog = Date(); log("NAV: resyncing the L1 session, dropping the message for now.") }
            return false
        }
        guard tx.backlog < Self.txBacklogMax else {
            if Date().timeIntervalSince(lastDropLog) > 5 { lastDropLog = Date(); log("NAV: the L1 send queue is full (\(tx.backlog) frames not yet ACKed by the band), dropping the message.") }
            return false
        }
        sendPB(Cmd.phoneMessage(params.package, fp, json), encrypted: true, done: done)
        if !json.hasPrefix("{\"t\":\"img\"") && !json.hasPrefix("{\"t\":\"pos\"") { log(Self.navLogLine(json)) }   // image messages are logged by LAB/MapStreamer themselves; pos ~1/s is only logged once per 10 messages (MapStreamer)
        return true
    }

    /// Compact log line for nav/state/end messages.
    private static func navLogLine(_ json: String) -> String {
        let n = json.utf8.count
        guard let d = json.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
            return "NAV -> band (\(n)B)"
        }
        switch o["t"] as? String {
        case "nav": return "NAV -> band #\(o["i"] ?? "?") m=\(o["m"] ?? "?") d=\(o["d"] ?? "?") vib=\(o["vib"] ?? 0) (\(n)B)"
        case "state": return "NAV -> band state=\(o["s"] ?? "?") (\(n)B)"
        case "end": return "NAV -> band end (\(n)B)"
        default: return "NAV -> band \(o["t"] ?? "?") (\(n)B)"
        }
    }
    private func abort(_ e: Err) {
        if abortError == nil { abortError = e }
        if let w = inboxWaiter { inboxWaiter = nil; w.resume(throwing: e) }
    }

    // MARK: main flow
    private func flow() async {
        do {
            await waitPoweredOn()
            try await connect()
            try await discover()
            try await enableNotify()
            try await authenticate()
            if params.afterAuth == .ackOnly {
                log("ACK-ONLY MODE: quiet for \(quietSeconds)s — not sending 20/0, 20/7, 20/8; only Acking the band's frames.")
                for _ in 0..<quietSeconds where abortError == nil { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                log("ACK-ONLY MODE: finished \(quietSeconds)s; the band resent \(resendFirst20) frames while we were quiet. Running interconnect as before.")
            }
            try await interconnect()
            statEnd = "listening time ran out, normal"
        } catch {
            statEnd = error.localizedDescription
            log("STOPPED: \(error.localizedDescription)")
        }
        linkReady = false
        await shutdown()
        logTxTotals()
        dropTx("session ended")
        txTicker?.cancel(); txTicker = nil
        let line = "run #\(runCount): authentication=\(statAuth ? "OK" : "NO") (Step 1 tried \(statAttempts) times; L1StartRsp \(statL1Rsp ? "yes" : "NO")); L1StopRsp on finishing: \(statStopRsp); the band resent \(resendCount) frames; finished: \(statEnd)"
        runResults.append(line)
        if runResults.count > 5 { runResults.removeFirst(runResults.count - 5) }
        for r in runResults { log("SUMMARY " + r) }
        running = false
        log("Finished.")
        scheduleAutoReconnect()
    }

    // Link lost midway while navigating: automatically "Run again" up to 3 times in a row, 5 s apart.
    private func scheduleAutoReconnect() {
        guard !userStopped, shouldAutoReconnect?() == true else { autoRetry = 0; return }
        guard autoRetry < 3 else {
            log("Auto-reconnect failed 3 times -> giving up. Go to the Connect tab and tap \"Run again\".")
            autoRetry = 0
            return
        }
        autoRetry += 1
        let n = autoRetry, token = reconnectToken, p = params!
        log("AUTO RECONNECT #\(n) in 5s...")
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard token == self.reconnectToken, !self.running, self.shouldAutoReconnect?() == true else { return }
            self.start(p)
        }
    }
    // Reports that a usable link exists (fingerprint known): resets the auto-reconnect counter.
    private func markLinkReady(_ why: String) {
        guard !linkReady else { return }
        linkReady = true; autoRetry = 0
        log("LINK READY (\(why)) — instructions can be sent.")
    }

    // MARK: clean finish + L1 session
    private func drainWrites(_ seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while (!writeQueue.isEmpty || !curChunks.isEmpty || awaitingResponse) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    private func sendL1(_ code: UInt8, priority: Bool = false) {
        log("-> L1 \(L1.name(code))")
        enqueue("SESSION", 0, Frame.make(Frame.SESSION, 0, L1.build(code)), priority: priority)
    }
    private func waitL1(_ code: UInt8, _ seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let i = l1Inbox.firstIndex(of: code) { l1Inbox.remove(at: i); return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }
    // send/receive seq and the resend detector back to the start of the session
    private func resetSeqState() { seq = 0; recentData.removeAll(); inbox.removeAll(); dropTx("reset seq") }

    // Sends L1StartReq and waits for L1StartRsp (3 s per attempt). With no Rsp it still goes on (the old way) but warns.
    @discardableResult
    private func l1Handshake(tries: Int) async throws -> Bool {
        for n in 1...tries {
            if let e = abortError { throw e }
            l1Inbox.removeAll()
            log("Sending L1StartReq (attempt \(n)/\(tries)), waiting up to 3 s for L1StartRsp...")
            sendL1(L1.START_REQ)
            if await waitL1(L1.START_RSP, 3) {
                resetSeqState(); statL1Rsp = true
                log("Received L1StartRsp -> send/receive seq reset.")
                return true
            }
            log("  no L1StartRsp yet")
        }
        resetSeqState()
        log("WARNING: no L1StartRsp after \(tries) attempts -> trying Step 1 anyway (as before).")
        return false
    }

    private func handleL1(_ code: UInt8, _ cfg: [UInt8: Data]) {
        log("<- L1 CMD code=\(code)(\(L1.name(code))) \(L1.describe(cfg))")
        switch code {
        case L1.START_RSP, L1.STOP_RSP:
            if code == L1.START_RSP {
                func u16(_ k: UInt8) -> Int? { cfg[k].flatMap { $0.count == 2 ? Int($0[$0.startIndex]) | (Int($0[$0.startIndex + 1]) << 8) : nil } }
                if let w = u16(3), w > 0 { peerTxWin = w; tx.capacity = w }
                if let t = u16(4), t > 0 { peerSendTimeoutMs = t }
            }
            l1Inbox.append(code)
        case L1.START_REQ:
            log("  the band sent L1StartReq -> answering L1StartRsp (same parameters as ours), seq reset.")
            sendL1(L1.START_RSP, priority: true)
            let wasAuthed = authDone
            resetSeqState()
            if wasAuthed {
                sessionBroken = true
                abort(Err("The band restarted the L1 session by itself midway -> the session is lost, authenticate again (tap Run again)."))
            }
        case L1.STOP_REQ:
            sendL1(L1.STOP_RSP, priority: true)
            sessionBroken = true
            abort(Err("The band asked to stop the L1 session (L1StopReq)."))
        default: break
        }
    }

    private func shutdown() async {
        guard let p = peripheral else { return }
        if p.state == .connected, writeChar != nil, !sessionBroken {
            if authDone, encKey != nil, let fp = fpNow {
                sendPB(Cmd.phoneStatus(params.package, fp, 2), encrypted: true)
                log("Sending 20/7 DISCONNECTED (status=2) so the quick app shows \"Not connected\".")
                await drainWrites(1.5)
            }
            l1Inbox.removeAll()
            sendL1(L1.STOP_REQ)
            let ok = await waitL1(L1.STOP_RSP, 2)
            statStopRsp = ok ? "yes" : "NO (after 2 s)"
            log(ok ? "Received L1StopRsp." : "No L1StopRsp after 2 s.")
            await drainWrites(0.5)
        } else if sessionBroken {
            statStopRsp = "skipped (the band already reset the session)"
        }
        if p.state != .disconnected {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                disconnectCont = c
                central.cancelPeripheralConnection(p)
                Task { try? await Task.sleep(nanoseconds: 2_000_000_000)
                       if let w = self.disconnectCont { self.disconnectCont = nil; w.resume() } }
            }
        }
        log("GATT disconnected (state: \(p.state == .disconnected ? "disconnected" : "not confirmed")).")
    }

    private func waitPoweredOn() async {
        if central.state == .poweredOn { return }
        await withCheckedContinuation { c in poweredOn = c }
    }

    private func connect() async throws {
        // 1) try the band the system already has connected (Mi Fitness)
        var target: CBPeripheral?
        let connected = central.retrieveConnectedPeripherals(withServices: [FE95])
        if let p = connected.first { target = p; log("Using the band that is already connected: \(p.name ?? "?")") }
        // 2) by peripheralID from registerList
        if target == nil, let uuid = params.peripheralUUID {
            if let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
                target = p; log("Found by peripheralID: \(p.name ?? "?")")
            }
        }
        // 3) scan
        if target == nil {
            log("Scanning BLE for FE95 (up to 15 s)...")
            target = try await scan()
        }
        guard let p = target else { throw Err("Band not found.") }
        peripheral = p; p.delegate = self
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connectedCont = c
            central.connect(p, options: nil)
            Task { try? await Task.sleep(nanoseconds: 20_000_000_000)
                   if self.connectedCont != nil { self.connectedCont?.resume(throwing: Err("GATT connect timed out")); self.connectedCont = nil } }
        }
        log("GATT connected.")
    }

    private var scanCont: CheckedContinuation<CBPeripheral, Error>?
    private func scan() async throws -> CBPeripheral {
        try await withCheckedThrowingContinuation { c in
            scanCont = c
            central.scanForPeripherals(withServices: [FE95], options: nil)
            Task { try? await Task.sleep(nanoseconds: 15_000_000_000)
                   if self.scanCont != nil { self.central.stopScan(); self.scanCont?.resume(throwing: Err("Scan did not find the band")); self.scanCont = nil } }
        }
    }

    private func discover() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            discovered = c; peripheral?.discoverServices([FE95])
        }
    }

    private func enableNotify() async throws {
        guard let p = peripheral, !notifyTargets.isEmpty, let w = authChar else { throw Err("Missing characteristic") }
        log("BLE: maximumWriteValueLength withoutResponse=\(p.maximumWriteValueLength(for: .withoutResponse)) withResponse=\(p.maximumWriteValueLength(for: .withResponse))")
        log("Write during authentication: \(short(w)) (\(wtype(w) == .withResponse ? "withResponse" : "noResponse"), fragment \(csize(w))B)"
            + (altChar.map { "; after authentication: \(short($0)) (switch characteristic: ON)" } ?? "; after authentication: characteristic unchanged"))
        log("Enabling notify on \(notifyTargets.map(short).joined(separator: " + ")) (waiting for all \(notifyTargets.count) callbacks)...")
        notifyOK = 0
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            notifyReady = c
            notifyPending = Set(notifyTargets.map { $0.uuid })
            for n in notifyTargets { p.setNotifyValue(true, for: n) }
            Task { try? await Task.sleep(nanoseconds: 8_000_000_000)
                   if let w = self.notifyReady { self.notifyReady = nil; self.notifyPending.removeAll()
                       w.resume(throwing: Err("Enabling notify timed out (the band did not respond)")) } }
        }
        log("Notify enabled.")
    }

    // MARK: write/read — sequential write queue
    // Every A5A5 frame goes through this queue (writeValue is not called directly anywhere else).
    //  - Only the fragments of ONE frame are written at a time; an Ack frame is inserted at the FRONT of the queue but never in the middle
    //    of a frame being written (that would corrupt the A5A5 stream on the band side).
    //  - .withoutResponse: only writes when canSendWriteWithoutResponse == true, otherwise waits for peripheralIsReady.
    //  - .withResponse: waits for didWriteValueFor before writing the next fragment.
    private struct OutFrame { let kind: String; let seq: UInt8; let data: Data; let char: CBCharacteristic; var chunk: Int? = nil }
    private var writeQueue: [OutFrame] = []
    private var curFrame: OutFrame?
    private var curChunks: [Data] = []
    private var curParts = 0
    private var curType: CBCharacteristicWriteType = .withoutResponse
    private var curStarted = false
    private var awaitingResponse = false
    private var stalled = false        // paused, waiting for peripheralIsReady
    private var writeStalls = 0        // how many times it had to pause and wait during the whole session

    private func resetWriteQueue() {
        writeQueue.removeAll(); curFrame = nil; curChunks.removeAll()
        curParts = 0; curStarted = false; awaitingResponse = false; stalled = false; writeStalls = 0
    }

    private func enqueue(_ kind: String, _ seq: UInt8, _ data: Data, priority: Bool = false, chunk: Int? = nil) {
        guard let ch = writeChar else { log("DROPPING frame \(kind) seq=\(seq): no write characteristic yet"); return }
        // the characteristic is fixed AT QUEUING TIME: an Ack always goes to the characteristic in use for writing at that moment
        let f = OutFrame(kind: kind, seq: seq, data: data, char: ch, chunk: chunk)
        if priority {
            // before every normal frame, but after the Acks queued earlier (keeps the Ack order)
            let idx = writeQueue.firstIndex { $0.kind != "ACK" } ?? writeQueue.count
            writeQueue.insert(f, at: idx)
        } else {
            writeQueue.append(f)
        }
        pumpWrites()
    }

    private func pumpWrites() {
        guard let p = peripheral else { return }
        while !awaitingResponse {
            if curChunks.isEmpty {
                guard !writeQueue.isEmpty else { curFrame = nil; return }
                let f = writeQueue.removeFirst()
                var parts: [Data] = []
                var i = 0
                let size = max(20, min(csize(f.char), f.chunk ?? Int.max))    // never above maximumWriteValueLength
                curType = wtype(f.char)
                while i < f.data.count {
                    let n = min(size, f.data.count - i)
                    parts.append(f.data.subdata(in: (f.data.startIndex+i)..<(f.data.startIndex+i+n)))
                    i += n
                }
                curFrame = f; curChunks = parts; curParts = parts.count; curStarted = false
            }
            if curType == .withoutResponse && !p.canSendWriteWithoutResponse {
                if !stalled {
                    stalled = true; writeStalls += 1
                    if !installing { log("  (write: canSendWriteWithoutResponse=false -> waiting for peripheralIsReady; holding \(curChunks.count) fragments + \(writeQueue.count) frames)") }    // while installing: only count, print the total at the end
                }
                return
            }
            if !curStarted, let f = curFrame {
                curStarted = true; curStartAt = Date()
                if f.kind == "Pb" {
                    log("L1 -> seq=\(f.seq) channel Pb \(f.data.count)B (\(curParts) fragment\(curParts == 1 ? "" : "s"))" + (params.verbose ? " [\(short(f.char))] hdr=\(fmtHdr(f.data.prefix(8))) \(curType == .withResponse ? "withResponse" : "noResponse") canSendWriteWithoutResponse=\(p.canSendWriteWithoutResponse)" : ""))
                } else if f.kind != "MASS" || params.verbose {
                    log("-> [\(short(f.char))] \(f.kind) seq=\(f.seq) \(params.verbose ? "hdr=\(fmtHdr(f.data.prefix(8))) " : "")len \(f.data.count)B (\(curParts) fragments, \(curType == .withResponse ? "withResponse" : "noResponse")) canSendWriteWithoutResponse=\(p.canSendWriteWithoutResponse)")
                }
            }
            if let f = curFrame {
                p.writeValue(curChunks.removeFirst(), for: f.char, type: curType)
                if curType == .withResponse { awaitingResponse = true }
                else if curChunks.isEmpty { frameDidFinishWriting(f) }          // noResponse: the last fragment has been handed to BLE
            }
        }
    }

    // Writes a ready-made frame (SESSION/DATA) in order.
    private func rawWrite(_ data: Data, kind: String, seq s: UInt8) {
        enqueue(kind, s, data)
    }

    /// Sends a DATA frame on the Pb channel. With `seqOverride` (authentication, seq 0/1): written straight as before, the authentication step waits/resends by itself.
    /// Otherwise (after authentication): goes through the shared L1 window, held until the band ACKs/NAKs, resent if the deadline passes.
    private func sendPB(_ payload: Data, encrypted: Bool, seqOverride: UInt8? = nil, done: (@MainActor (Bool) -> Void)? = nil) {
        let s = seqOverride ?? seq
        if seqOverride == nil { seq = seq &+ 1 }
        var body = Data([1, encrypted ? 2 : 1]) // channel Pb, opcode
        body.append(encrypted ? AES.ctr(key: encKey!, data: payload) : payload)
        let frame = Frame.make(Frame.DATA, s, body)
        if seqOverride != nil { rawWrite(frame, kind: "DATA", seq: s); done?(true); return }
        submitTx(.pb, seq: s, frame: frame, bytes: payload.count, done: done)
    }

    // MARK: reliable L1 sending (every DATA frame after authentication: Pb and Mass)
    // Approach learned from the SAR in AstroBox-NG (sar/mod.rs: tx_queue, handle_ack, handle_nak, try_run_next, MAX_PACKET_RETRIES, restart_session), rewritten from scratch.
    // The pure part (window, cumulative ACK, NAK + holdoff, ACK deadline, resend counting) lives in TxWindow (RpkInstaller.swift) and is checked by SelfTest.
    // The ACK/NAK the iPhone sends to the band, SESSION/L1 cmd frames and authentication frames (seq 0/1) do NOT go through this window.
    static let txBacklogMax = 32                     // beyond this many frames not yet ACKed, sendToBand refuses (avoids unbounded buildup)
    private var txAckTimeout: TimeInterval { max(3.0, Double(peerSendTimeoutMs) / 4000) }   // max(3s, send_timeout/4)

    private func submitTx(_ ch: TxWindow.Channel, part: Int = -1, seq s: UInt8, frame: Data, bytes: Int, done: (@MainActor (Bool) -> Void)? = nil) {
        tx.submit(channel: ch, part: part, seq: s, frame: frame, bytes: bytes, at: Date())
        if let d = done { txDone[s] = d }
        pumpTx()
    }

    /// Moves the waiting frames into the window (if there is room) and queues them for writing.
    private func pumpTx() {
        for it in tx.admit(now: Date()) {
            if it.channel == .mass { txStat.mass += 1 } else { txStat.pb += 1 }
            enqueueTx(it)
        }
    }

    /// Queues a window frame for writing; first drops the NOT-yet-written copies of this same frame (avoids a duplicate send on resend).
    private func enqueueTx(_ it: TxWindow.Item) {
        let kind = it.channel == .mass ? "MASS" : "Pb"
        writeQueue.removeAll { $0.kind == kind && $0.seq == it.seq }
        enqueue(kind, it.seq, it.frame, chunk: it.channel == .mass ? massChunk : nil)
    }

    private func resendTx(_ it: TxWindow.Item, why: String) {
        if it.channel == .mass {
            massResendCount += 1
            log("MASS resend seq=\(it.seq) attempt \(it.resends) (\(why))")
        } else {
            log("L1 resend seq=\(it.seq) attempt \(it.resends)/\(TxWindow.maxResends) channel Pb (\(why)) [total resends \(txStat.resendNak + txStat.resendTimeout)]")
        }
        enqueueTx(it)
    }

    private func txOnAck(_ s: UInt8, cn: String) {
        txStat.ack += 1
        let done = tx.ack(s)
        if done.contains(where: { $0.channel == .mass }) { massAckCount += 1 }
        let rtt = done.last?.writtenAt.map { " (+\(Int(Date().timeIntervalSince($0) * 1000))ms sau khi ghi)" } ?? ""
        let n = done.count > 1 ? ", acknowledged \(done.count) frames" : ""
        if done.contains(where: { $0.channel == .mass }) { log("MASS <- ACK \(s)" + n + rtt) }
        else if done.isEmpty { if !massActive || params.verbose { log("L1 <- ACK seq=\(s) (outside the window, ignored) [\(cn)]") } }
        else if !massActive || params.verbose { log("L1 <- ACK seq=\(s)" + n + rtt) }
        for it in done { txDone.removeValue(forKey: it.seq)?(true) }
        pumpTx()
    }

    private func txOnNak(_ s: UInt8, cn: String) {
        txStat.nak += 1
        let r = tx.nak(s, now: Date(), holdoff: Double(peerSendTimeoutMs) / 4000)
        let massy = r.confirmed.contains { $0.channel == .mass } || tx.items.first?.channel == .mass
        if massy { massNakCount += 1 }
        if massy || massActive {
            log("MASS <- NAK \(s) (received up to \(s &- 1))" + (r.confirmed.isEmpty ? "" : ", acknowledged \(r.confirmed.count) frames") + (r.note.map { " — \($0)" } ?? ""))
        } else {
            log("L1 <- NAK seq=\(s) (received up to \(s &- 1))" + (r.confirmed.isEmpty ? "" : ", acknowledged \(r.confirmed.count) frames") + (r.note.map { " — \($0)" } ?? "") + " [\(cn)]")
        }
        for it in r.confirmed { txDone.removeValue(forKey: it.seq)?(true) }
        if r.exhausted {
            txFailed("The band keeps NAKing seq=\(s): resent \(TxWindow.maxResends) times and it still did not get through.")
            return
        }
        txStat.resendNak += r.resend.count
        for it in r.resend { resendTx(it, why: "NAK \(s)") }
        pumpTx()
    }

    /// 250 ms tick: when the first frame in the window passes its ACK deadline (counted from the end of the write) it is resent; after 3 resends the session counts as out of step.
    private func txTick() {
        guard !resyncing, tx.outstanding > 0 else { return }
        switch tx.checkExpiry(now: Date(), ackTimeout: txAckTimeout) {
        case .none: break
        case .resend(let items):
            txStat.resendTimeout += items.count
            for it in items { resendTx(it, why: "no ACK within \(Int(txAckTimeout))s") }
        case .exhausted(let it):
            let what = it.channel == .mass ? "fragment \(it.part + 1)/\(massTotalParts)" : "channel Pb"
            txFailed("The band did not ACK frame seq=\(it.seq) (\(what)) even after \(TxWindow.maxResends) resends (deadline \(Int(txAckTimeout))s each).")
        }
    }

    private func startTxTicker() {
        txTicker?.cancel()
        txTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.running else { return }
                self.txTick()
            }
        }
    }

    /// Drops every waiting frame (window + queue + unwritten copies in the write queue) and reports `false` to each sender. Returns the number of frames dropped.
    @discardableResult
    private func dropTx(_ why: String) -> Int {
        let dropped = tx.reset()
        writeQueue.removeAll { $0.kind == "Pb" || $0.kind == "MASS" }
        let cbs = dropped.compactMap { txDone[$0.seq] }
        txDone.removeAll()
        txStat.failed += dropped.count
        if !dropped.isEmpty { log("L1: dropped \(dropped.count) frames not yet ACKed by the band (\(why)).") }
        for c in cbs { c(false) }
        return dropped.count
    }

    /// A frame resent more than 3 times and the band still does not take it: the L1 session counts as out of step (our seq has gone further than the band's). Reports the error to every waiting frame;
    /// if no app install is running it resyncs the session (resyncSession). While installing, installRpk reports the error and resyncs itself in its error branch.
    private func txFailed(_ why: String) {
        log("L1 ERROR: \(why) -> treating the session as out of step.")
        logTxTotals()
        dropTx("session out of step")
        if installing { installFatal = why; return }
        guard !resyncing, abortError == nil, linkReady else { return }
        Task { [weak self] in _ = await self?.resyncSession() }
    }

    /// Summary of reliable sending in the session (one line).
    private func logTxTotals() {
        let t = txStat
        log("L1: session total: sent Pb \(t.pb), Mass \(t.mass); ACK \(t.ack), NAK \(t.nak); resends \(t.resendNak + t.resendTimeout) (NAK \(t.resendNak), timeout \(t.resendTimeout)); frames dropped \(t.failed); resyncs \(t.resync) times; pending \(tx.backlog).")
    }

    // Detects the band resending: seq -> (when last received, frame content)
    private var recentData: [UInt8: (at: Date, body: Data)] = [:]
    private var resendCount = 0

    private func recvCmd(timeout: UInt64) async throws -> [Int:[Any]] {
        if let e = abortError { throw e }
        let (ch, op, payload): (UInt8, UInt8, Data) = try await withCheckedThrowingContinuation { c in
            if !inbox.isEmpty { c.resume(returning: inbox.removeFirst()) }
            else {
                inboxWaiter = c
                waitGen &+= 1
                let myGen = waitGen
                Task { try? await Task.sleep(nanoseconds: timeout)
                       // only cancel our own wait, to avoid resuming the wrong one (which would crash the app)
                       if self.waitGen == myGen, let w = self.inboxWaiter {
                           self.inboxWaiter = nil; w.resume(throwing: Err("Timed out waiting for the band")) } }
            }
        }
        _ = op; _ = ch
        return PB.decode(payload)
    }

    // 20/9 (SEND_WEAR_MESSAGE): ThirdpartyApp.field9 = MessageContent { 1 BasicInfo, 2 bytes content }.
    // Logs the field list of each layer so the mismatch can be located if the content is not seen.
    private func logQuickAppMessage(_ r: [Int:[Any]], _ payload: Data) {
        func f(_ d: [Int:[Any]]?) -> String { "[" + (d?.keys.sorted().map(String.init).joined(separator: ",") ?? "-") + "]" }
        let tp = PB.firstData(r, 22).map(PB.decode)
        let mc = tp.flatMap { PB.firstData($0, 9) }.map(PB.decode)
        let bi = mc.flatMap { PB.firstData($0, 1) }.map(PB.decode)
        log("20/9: L0 fields=\(f(r)) L22(ThirdpartyApp) fields=\(f(tp)) L9(MessageContent) fields=\(f(mc)) BasicInfo fields=\(f(bi))")
        if let fpr = bi.flatMap({ PB.firstData($0, 2) }), let cur = fpNow, fpr != cur {
            log("  20/9 carries fp=\(fpr.hexString.prefix(8))… different from the fp in use!")
        }
        if let content = mc.flatMap({ PB.firstData($0, 2) }) {
            let text = String(data: content, encoding: .utf8)
            log("Received from the quick app (20/9): \(text ?? "(not UTF-8) " + content.prefix(48).hexString)")
            if let text = text {
                if ImgReply.parse(text) != nil { onImageReply?(text) } else { bandSignals += 1; onBandMessage?(text) }
            }
        } else {
            log("20/9: content NOT found (MessageContent.field2). payload(\(payload.count)B) start=\(payload.prefix(48).hexString)")
        }
    }

    // MARK: authentication
    private func authenticate() async throws {
        // Each attempt: L1StartReq (wait for L1StartRsp, reset seq) then Step 1. After 3 failures -> L1StopReq/StopRsp,
        // then one last attempt. (Before, you had to toggle the iPhone's Bluetooth off/on to escape the band's old session.)
        var pn = Data(count: 16)
        func step1() async -> Data? {
            _ = pn.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
            sendPB(Cmd.authStep1(phoneNonce: pn), encrypted: false, seqOverride: 0)
            guard let r = try? await recvCmd(timeout: 6_000_000_000) else { log("  no reply to Step 1"); return nil }
            if let auth = PB.firstData(r, 3), let w = PB.firstData(PB.decode(auth), 31) { return w }
            log("  unexpected reply (type=\(PB.firstInt(r,1) ?? -1) sub=\(PB.firstInt(r,2) ?? -1))")
            return nil
        }
        var wnFound: Data? = nil
        for attempt in 1...3 {
            if let e = abortError { throw e }
            log("Step 1 (attempt \(attempt)/3)...")
            try await l1Handshake(tries: attempt == 1 ? 3 : 1)
            statAttempts += 1
            wnFound = await step1()
            if wnFound != nil { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        if wnFound == nil {
            if let e = abortError { throw e }
            log("Step 1 failed 3 times -> sending L1StopReq, waiting for L1StopRsp, then starting over one last time.")
            l1Inbox.removeAll()
            sendL1(L1.STOP_REQ)
            let ok = await waitL1(L1.STOP_RSP, 2)
            log(ok ? "Received L1StopRsp." : "No L1StopRsp after 2 s.")
            try await Task.sleep(nanoseconds: 300_000_000)
            try await l1Handshake(tries: 3)
            statAttempts += 1
            log("Step 1 (last attempt)...")
            wnFound = await step1()
        }
        guard let wnMsg = wnFound else {
            throw Err("The band did not return a watchNonce (3 attempts + 1 after L1Stop). If it still fails: toggle the iPhone's Bluetooth off/on.")
        }
        let wnd = PB.decode(wnMsg)
        guard let watchNonce = PB.firstData(wnd, 1), let watchHmac = PB.firstData(wnd, 2) else { throw Err("Missing watchNonce/hmac") }
        log("Received watchNonce.")
        let (dec, enc, _, en) = Crypto.deriveKeys(authKey: params.authKey, phoneNonce: pn, watchNonce: watchNonce)
        guard Crypto.hmac(dec, watchNonce + pn) == watchHmac else {
            throw Err("The band's HMAC does NOT match: wrong key (was the band just unpaired?).")
        }
        log("HMAC matches: the key is correct.")
        decKey = dec; encKey = enc
        let encNonces = Crypto.hmac(enc, pn + watchNonce)
        let info: Data
        switch params.step3 {
        case .astrobox:
            info = Cmd.deviceInfo(deviceType: 1, name: "BandNav", capability: 0xFFFF_FFFF, systemVersion: nil, region: nil)
            log("Step 3 AstroBox style (iOS): device_type=1 name=BandNav capability=0xFFFFFFFF, no system_version/region.")
        case .legacy:
            info = Cmd.deviceInfo(deviceType: 0, name: params.model, capability: 25171686, systemVersion: 36.0, region: params.region)
            log("Step 3 old style (Android): device_type=0 name=\(params.model) capability=25171686 system_version=36.0 region=\(params.region).")
        }
        let encInfo = AES.ccmEncrypt(key: enc, nonce12: en + Data(count: 8), plaintext: info)
        sendPB(Cmd.authStep3(encNonces: encNonces, encInfo: encInfo), encrypted: false, seqOverride: 1)
        // Wait for exactly the authentication reply (type=1). Before, the first command of any kind was taken -> it could "swallow" a 20/6.
        deferred.removeAll()
        var r3: [Int:[Any]] = [:]
        let s3Deadline = Date().addingTimeInterval(12)
        while true {
            let left = s3Deadline.timeIntervalSinceNow
            guard left > 0 else { throw Err("Timed out waiting for the Step 3 reply") }
            let r = try await recvCmd(timeout: UInt64(left * 1_000_000_000))
            if PB.firstInt(r, 1) == 1 { r3 = r; break }
            log("  (kept a command type=\(PB.firstInt(r,1) ?? -1) sub=\(PB.firstInt(r,2) ?? -1) that arrived while waiting for Step 3)")
            deferred.append(r)
        }
        log("Step 3 reply (type=\(PB.firstInt(r3,1) ?? -1) sub=\(PB.firstInt(r3,2) ?? -1) err=\(PB.firstInt(r3,100) ?? 0)).")
        // Read DeviceConfirm: WearPacket.field3 = Account; Account.field33 = Auth.DeviceConfirm
        // { confirm_result (1, bool), device_capability (2), device_capability_2 (3) }. Account.field3 = error_code.
        func fields(_ d: [Int:[Any]]?) -> String { "[" + (d?.keys.sorted().map(String.init).joined(separator: ",") ?? "-") + "]" }
        let acctRaw = PB.firstData(r3, 3)
        let l1 = acctRaw.map(PB.decode)
        let l2 = l1.flatMap { PB.firstData($0, 33) }.map(PB.decode)
        log("Step 3: L0 fields=\(fields(r3)) L1 fields=\(fields(l1)) L2 fields=\(fields(l2))")
        log("Step 3: account payload(\(acctRaw?.count ?? 0)B)=\(acctRaw?.hexString ?? "-")")
        if let ec = l1.flatMap({ PB.firstInt($0, 3) }) { log("Step 3: account error_code=\(ec)") }
        let confirm = l2.flatMap { PB.firstInt($0, 1) }
        func capStr(_ f: Int) -> String { l2.flatMap { PB.firstInt($0, f) }.map(String.init) ?? "missing" }
        log("Step 3: confirm_result=\(confirm.map { $0 != 0 ? "true" : "false" } ?? "missing") cap=\(capStr(2)) cap2=\(capStr(3))")
        if confirm == 0 { throw Err("The band REJECTED the authentication (Step 3): confirm_result=false.") }
        seq = 2
        authDone = true; authDoneAt = Date(); statAuth = true
        log("AUTH DONE.")
        if params.switchAfterAuth { switchWriteChar("after authentication, from seq=2") }
    }

    // MARK: interconnect (a single loop, learns the real fingerprint from the band by itself)
    // Fingerprint = SHA-1 of the certificate that signs the rpk (public, not a secret key) -> logged in full to compare.
    private func interconnect() async throws {
        let pkg = params.package
        var fp = params.fingerprint       // provisional; replaced by the real fingerprint from the band
        var fpSource = "default (aiot-toolkit debug)"
        var fpConfirmed = false           // the real fingerprint was received from 20/0 or 20/6 (even when it equals the debug one)
        var helloSent = 0
        var got20_0 = false, got20_6 = false
        log("Initial fingerprint: \(fp.hexString) [\(fpSource)]")
        fpNow = fp

        func sendStatus(_ why: String) {
            sendPB(Cmd.phoneStatus(pkg, fp, 1), encrypted: true)
            log("Sending 20/7 CONNECTED (\(why)), fp=\(fp.hexString.prefix(8))…")
        }
        func sendHello() {
            guard !installing else { return }
            helloSent += 1
            let text = "{\"type\":\"hello\",\"n\":\(helloSent),\"text\":\"Hello from iPhone\"}"
            sendPB(Cmd.phoneMessage(pkg, fp, text), encrypted: true)
            log("Sending 20/8 #\(helloSent) fp=\(fp.hexString.prefix(8))…: \(text)")
        }
        // Returns true if the fingerprint changed (20/7 must be sent again).
        func learnFP(_ raw: Data?, _ from: String) -> Bool {
            guard let raw = raw else { log("\(from): no fingerprint field."); return false }
            guard raw.count == 20 else { log("\(from): fingerprint is \(raw.count)B long (need 20B), ignored."); return false }
            let changed = raw != fp, wasConfirmed = fpConfirmed
            fp = raw; fpConfirmed = true; fpSource = from; fpNow = raw
            markLinkReady("real fingerprint from \(from)")
            if changed {
                log("Real fingerprint from \(from): \(raw.hexString) — DIFFERENT from the one in use, switching to it.")
            } else if !wasConfirmed {
                log("Real fingerprint from \(from): \(raw.hexString) — matches the one in use.")
            }
            return changed
        }
        func appName(_ d: [Int:[Any]]) -> String? { PB.firstData(d, 1).flatMap { String(data: $0, encoding: .utf8) } }
        func handle(_ r: [Int:[Any]]) {
            let t = PB.firstInt(r, 1) ?? -1, sub = PB.firstInt(r, 2) ?? -1
            routeInstall(r)                                      // 20/1, 22/0, 20/2 -> installer (only while installing)
            if t == 20 && sub == 0 { resyncReplySeen = true }    // the band still answers (used after a session resync)
            guard t == 20 else { return }                        // other background commands (type=2/10/17...) are ignored
            let tp = PB.firstData(r, 22).map(PB.decode)
            switch sub {
            case 0:                                              // app list -> find our own fingerprint
                got20_0 = true
                guard let tp = tp else { log("20/0: the band returned no list (err=\(PB.firstInt(r,100) ?? 0))."); return }
                // ThirdpartyApp.field1 = AppItem.List; AppItem.List.field1 = repeated AppItem.
                // (The old version skipped the List layer so it never found the package.)
                let level1 = (tp[1] ?? []).compactMap { $0 as? Data }
                var items = level1.flatMap { (PB.decode($0)[1] ?? []).compactMap { $0 as? Data } }
                                  .map(PB.decode).filter { appName($0) != nil && PB.firstData($0, 2)?.count == 20 }
                if items.isEmpty { items = level1.map(PB.decode).filter { appName($0) != nil } }  // fallback: no List layer
                log("20/0: the band reports \(items.count) installed quick apps.")
                var found = false
                for ai in items {
                    let name = appName(ai) ?? "?"
                    log("  - \(name) v=\(PB.firstInt(ai, 3).map(String.init) ?? "-") fp=\(PB.firstData(ai, 2)?.hexString.prefix(8) ?? "-")…")
                    if name == pkg {
                        found = true
                        if learnFP(PB.firstData(ai, 2), "20/0") { sendStatus("new fingerprint from 20/0") }
                    }
                }
                if !found { log("20/0: \(pkg) NOT found in the list -> the app is not installed or the package is wrong.") }
            case 6:                                              // the quick app opened interconnect -> take the fingerprint, answer 20/7
                got20_6 = true
                guard let bi = tp.flatMap({ PB.firstData($0, 5) }).map(PB.decode) else {
                    log("20/6: BasicInfo missing, still answering 20/7."); sendStatus("answer to 20/6"); return
                }
                let name = appName(bi)
                log("20/6: quick app \(name ?? "?") just opened interconnect.")
                if let name = name, name != pkg { log("  (not \(pkg), ignored)"); return }
                _ = learnFP(PB.firstData(bi, 2), "20/6")
                sendStatus("answer to 20/6")
                if !params.keepAlive && helloSent < 3 { sendHello() }   // now the fingerprint is right
                bandSignals += 1
                onBandAppOpened?()
            case 9:                                              // message from the quick app: handled right away in the receive branch (logQuickAppMessage)
                break
            case 1, 2:                                           // rpk install replies: already handled by routeInstall
                break
            default:
                log("  (20/\(sub) has no handling of its own, ignored)")
            }
        }

        // commands arriving early during authentication (e.g. 20/6 when the quick app is already open)
        let early = deferred; deferred.removeAll()
        for r in early { handle(r) }

        sendPB(Cmd.cmd20(0, Data()), encrypted: true)   // 20/0 asks for the list of installed apps
        log("Sending 20/0 (asking for the fingerprint).")
        sendStatus("proactive after authentication")

        let start = Date()
        var fallback = false
        // the SUMMARY part also runs when leaving by throw (keepAlive only exits by abort)
        defer {
            log("fingerprint SUMMARY: using \(fp.hexString) (source: \(fpSource)); 20/0 \(got20_0 ? "answered" : "NOT answered"); 20/6 \(got20_6 ? "arrived" : "did NOT arrive"); sent \(helloSent) hello; the band resent \(resendCount) frames; writes had to wait for peripheralIsReady \(writeStalls) times.")
            func perChar(_ d: [String: Int]) -> String { "005E=\(d["005E"] ?? 0), 005F=\(d["005F"] ?? 0)" }
            log("mode SUMMARY: after authentication = \(params.afterAuth == .ackOnly ? "ACK ONLY \(quietSeconds)s" : "normal"); band resends: \(resendFirst20) frames in the first \(quietSeconds)s, \(resendAfter20) frames after that (total \(resendCount) including authentication); frames with a bad CRC: \(parsers.map { "\($0.key.uuidString)=\($0.value.crcFails)" }.sorted().joined(separator: ", ")).")
            log("characteristic SUMMARY: write during authentication \(authChar.map(short) ?? "?"); write after authentication \(writeChar.map(short) ?? "?")\(switched ? " (characteristic changed)" : " (unchanged)"); ACKs received from the band after authentication: \(perChar(ackRx)); DATA received after authentication: \(perChar(dataRx)).")
        }
        if params.keepAlive {
            log("Keeping the connection (keepAlive) — listening until Stop is tapped or the link drops.")
        } else {
            log("Listening for \(Int(listenSeconds))s — tap 'Send ping' on the band to test the reverse direction; tap Stop to finish early.")
        }
        while params.keepAlive || Date().timeIntervalSince(start) < listenSeconds {
            if let e = abortError { throw e }
            guard let r = try? await recvCmd(timeout: 4_000_000_000) else {
                if !fpConfirmed && !fallback && Date().timeIntervalSince(start) > 8 {
                    fallback = true
                    log("WARNING: no fingerprint from 20/0 or 20/6 after 8 s -> temporarily sending with the debug fingerprint. Try closing/reopening Band Nav on the band so the band sends 20/6.")
                    markLinkReady("fallback fingerprint debug")
                }
                if !params.keepAlive && (fpConfirmed || fallback) && helloSent < 3 { sendHello() }   // no frame -> keep sending hello
                continue
            }
            handle(r)
        }
    }

    // MARK: install an .rpk on the band (docs/rpk-install-spec.md; approach learned from AstroBox-NG install.rs/mass.rs, rewritten from scratch)
    // Sequence: 20/1 PREPARE_INSTALL_APP -> 22/0 MASS PREPARE -> send the MASS packet (Mass channel, not encrypted, tx_win window, cumulative ACK)
    // -> wait for 20/2 REPORT_INSTALL_RESULT. The file content is not logged; keys are not touched.

    /// Tapping Cancel: stops sending fragments (there is no cancel command to the band; the band may keep the part it received so a later send can resume).
    func cancelInstall() {
        guard installing, !installCancel else { return }
        installCancel = true
        log("INSTALL: the user tapped Cancel.")
    }

    private func frameDidFinishWriting(_ f: OutFrame) {
        guard f.kind == "MASS" || f.kind == "Pb", let it = tx.items.first(where: { $0.seq == f.seq }) else { return }
        let now = Date()
        tx.markWritten(seq: f.seq, at: now)
        guard f.kind == "MASS" else { return }
        let ms = Int(now.timeIntervalSince(curStartAt ?? now) * 1000)
        log("MASS -> seq=\(f.seq) fragment \(it.part + 1)/\(massTotalParts) \(f.data.count)B written +\(ms)ms")
    }

    /// Resyncs the L1 session after a failed/cancelled install (the band may still be stuck waiting for old frames): L1StopReq -> StopRsp, L1StartReq -> StartRsp,
    /// reset seq, resend 20/7 CONNECTED and 20/0, wait for the band to answer. No re-authentication; false if the band stays silent.
    private func resyncSession() async -> Bool {
        guard authDone, encKey != nil, abortError == nil, let fp = fpNow else { return false }
        guard !resyncing else { return false }
        resyncing = true; txStat.resync += 1
        defer { resyncing = false }
        log("RESYNC: resyncing the L1 session (L1StopReq -> L1StartReq, reset seq).")
        writeQueue.removeAll { $0.kind != "ACK" }
        dropTx("session resync")
        l1Inbox.removeAll()
        sendL1(L1.STOP_REQ)
        let gotStop = await waitL1(L1.STOP_RSP, 2)
        log(gotStop ? "RESYNC: received L1StopRsp." : "RESYNC: no L1StopRsp after 2 s (trying StartReq anyway).")
        try? await Task.sleep(nanoseconds: 300_000_000)
        var started = false
        for n in 1...3 {
            if abortError != nil { return false }
            l1Inbox.removeAll()
            sendL1(L1.START_REQ)
            if await waitL1(L1.START_RSP, 3) { started = true; break }
            log("RESYNC: no L1StartRsp yet (attempt \(n)/3).")
        }
        guard started else { log("RESYNC: FAILED — no L1StartRsp."); return false }
        resetSeqState()
        log("RESYNC: received L1StartRsp, seq reset; tx_win=\(peerTxWin) send_timeout=\(peerSendTimeoutMs)ms.")
        resyncReplySeen = false
        sendPB(Cmd.phoneStatus(params.package, fp, 1), encrypted: true)
        sendPB(Cmd.cmd20(0, Data()), encrypted: true)
        log("RESYNC: sending 20/7 CONNECTED and 20/0, waiting for the band to answer (up to 5 s)...")
        let deadline = Date().addingTimeInterval(5)
        while !resyncReplySeen && Date() < deadline {
            if abortError != nil { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard resyncReplySeen else { log("RESYNC: FAILED — the band did not answer 20/0 (re-authentication may be needed)."); return false }
        log("RESYNC: the band answered, the session is resynced.")
        return true
    }

    /// Passes 20/1, 22/0, 20/2 from interconnect's handle() to installRpk (only while installing).
    private func routeInstall(_ r: [Int: [Any]]) {
        guard installing else { return }
        let t = PB.firstInt(r, 1) ?? -1, sub = PB.firstInt(r, 2) ?? -1, err = PB.firstInt(r, 100) ?? 0
        switch (t, sub) {
        case (20, 1):
            if err != 0 { installEvents.append(.rpcError(tag: "20/1", code: err)) }
            else if let x = InstallMsg.installResponse(r) { installEvents.append(.response(x)) }
            else { log("INSTALL: 20/1 arrived but has no install_response, ignored.") }
        case (22, 0):
            if err != 0 { installEvents.append(.rpcError(tag: "22/0", code: err)) }
            else if let x = InstallMsg.massPrepare(r) { installEvents.append(.prepare(x)) }
            else { log("INSTALL: 22/0 arrived but has no prepare_response, ignored.") }
        case (20, 2):
            if err != 0 { installEvents.append(.rpcError(tag: "20/2", code: err)) }
            else if let x = InstallMsg.installResult(r) { installEvents.append(.result(x)) }
            else { log("INSTALL: 20/2 arrived but has no install_result, ignored.") }
        default: break
        }
    }

    /// Waits for the reply labelled `tag`; nil on timeout; throws InstallFailure if the link is lost or cancelled.
    private func waitInstall(_ tag: String, seconds: Double) async throws -> InstallEvent? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let e = abortError { throw InstallFailure(message: String(localized: "Connection lost or the session was stopped: \(e.localizedDescription)")) }
            if installCancel { throw InstallFailure(message: String(localized: "Cancelled."), cancelled: true) }
            if let f = installFatal { throw InstallFailure(message: f) }          // the L1 layer counted the session as out of step (Pb frame not ACKed)
            if let i = installEvents.firstIndex(where: { $0.tag == tag }) { return installEvents.remove(at: i) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    /// Installs an .rpk file that has already been read. Called when linkReady. While installing, sendToBand() temporarily returns false.
    /// `window`: the maximum number of unacknowledged Mass frames (default 1 = stop-and-wait, because the band drops frames when several 4 KB frames go back to back).
    /// `chunk`: the BLE write fragment size ONLY for Mass frames (never above maximumWriteValueLength).
    func installRpk(data: Data, packageName: String, versionCode: Int, window: Int = 1, chunk: Int = 244,
                    progress: @escaping @MainActor (InstallProgress) -> Void) async -> Result<InstallSuccess, InstallFailure> {
        guard !installing else { return .failure(InstallFailure(message: String(localized: "Another install is already running."))) }
        guard !resyncing else { return .failure(InstallFailure(message: String(localized: "Resyncing the L1 session with the band."), hint: String(localized: "Wait a few seconds and install again."))) }
        installing = true; installCancel = false; installFatal = nil
        installEvents.removeAll()
        massAckCount = 0; massNakCount = 0; massResendCount = 0; massTotalParts = 0
        defer { installing = false; massActive = false; tx.massSize = 1 }

        var prog = InstallProgress()
        var touchedBand = false, resyncTried = false, sendingStarted = false
        let stalls0 = writeStalls
        func report(_ p: InstallProgress) { prog = p; installProgress = p; progress(p) }
        func summary() {
            log("MASS: summary ACK \(massAckCount), NAK \(massNakCount), resends \(massResendCount); writes waited for peripheralIsReady \(writeStalls - stalls0) times.")
            logTxTotals()
        }
        func failed(_ f: InstallFailure) async -> Result<InstallSuccess, InstallFailure> {
            dropTx("install failed/cancelled")                               // drops the Mass fragments still waiting (window + write queue)
            var p = prog
            p.phase = f.cancelled ? .cancelled : (f.status == 1 ? .busy : .failed)
            p.message = f.message
            report(p)
            log("INSTALL: " + (f.cancelled ? "cancelled" : "ERROR \(f.message)") + (f.hint.map { " — hint: \($0)" } ?? ""))
            if sendingStarted { summary() }
            // the band may still be stuck waiting for old frames (log 2026-12-18: the second install got no reply) -> resync the session right away
            if touchedBand && !resyncTried {
                resyncTried = true
                needResync = true
                if abortError == nil { needResync = !(await resyncSession()) }
                else { log("RESYNC: skipped because the link is lost; reconnecting opens a new session.") }
            }
            return .failure(f)
        }
        func refused(_ status: Int) -> InstallFailure {
            let (m, h) = InstallMsg.statusMessage(status)
            return InstallFailure(message: m, hint: h, status: status)
        }

        do {
            guard linkReady, authDone, encKey != nil else {
                throw InstallFailure(message: String(localized: "Not connected/authenticated with the band."), hint: String(localized: "Tap Connect band, wait for LINK READY, then install."))
            }
            guard !data.isEmpty, let sizeU = UInt32(exactly: data.count) else { throw InstallFailure(message: String(localized: "The file is empty or too large.")) }
            guard let vcU = UInt32(exactly: versionCode) else { throw InstallFailure(message: String(localized: "version_code must be within 0…4294967295.")) }
            if needResync {
                touchedBand = true; resyncTried = true
                report(InstallProgress(phase: .asking))
                log("INSTALL: the previous install may have put the session out of step -> resyncing first.")
                guard await resyncSession() else {
                    throw InstallFailure(message: String(localized: "Could not resync the session with the band."), hint: String(localized: "Tap Stop, then Connect again."))
                }
                needResync = false
            }
            let md5 = Digest5.md5(data)
            let t0 = Date()
            let win = max(1, min(window, max(peerTxWin, 1), 16))
            let ackTimeout = max(3.0, Double(peerSendTimeoutMs) / 4000)       // max(3s, send_timeout/4)
            let wc = writeChar.map { csize($0) } ?? 20
            massChunk = max(20, min(chunk, 512))
            log("INSTALL: starting \(packageName) version_code=\(vcU), \(data.count) bytes, md5=\(md5.hexString), band tx_win=\(peerTxWin) -> window used \(win), send_timeout=\(peerSendTimeoutMs)ms -> ACK deadline \(Int(ackTimeout))s, Mass BLE fragment \(min(massChunk, wc))B (max \(wc)B)")
            report(InstallProgress(phase: .asking))

            // 1) 20/1 PREPARE_INSTALL_APP
            touchedBand = true
            sendPB(Cmd.prepareInstall(package: packageName, versionCode: Int(vcU), size: Int(sizeU)), encrypted: true)
            log("INSTALL: -> 20/1 PREPARE_INSTALL_APP")
            guard let e1 = try await waitInstall("20/1", seconds: 30) else {
                throw InstallFailure(message: String(localized: "The band did not answer 20/1 within 30 seconds."), hint: String(localized: "Unlock the band, keep it near the iPhone and try again."))
            }
            var sliceHint: Int?
            switch e1 {
            case .response(let r):
                log("INSTALL: <- 20/1 \(InstallMsg.statusName(r.status)) expected_slice_length=\(r.slice.map(String.init) ?? "-")")
                guard r.status == 0 else { throw refused(r.status) }
                sliceHint = r.slice
            case .rpcError(_, let c): throw InstallFailure(message: String(localized: "The band reported an error for 20/1 (error_code=\(c))."))
            default: break
            }

            // 2) 22/0 MASS PREPARE
            sendPB(Cmd.massPrepare(dataType: Int(MassPacket.thirdPartyApp), md5: md5, length: data.count), encrypted: true)
            log("INSTALL: -> 22/0 MASS PREPARE (data_type=64)")
            guard let e2 = try await waitInstall("22/0", seconds: 30) else {
                throw InstallFailure(message: String(localized: "The band did not answer MASS Prepare within 30 seconds."))
            }
            var slice = 4096, remained = 0
            switch e2 {
            case .prepare(let p):
                log("INSTALL: <- 22/0 \(InstallMsg.statusName(p.status)) slice=\(p.slice.map(String.init) ?? "-") remained=\(p.remained.map(String.init) ?? "-") compress=\(p.compress.map(String.init) ?? "-")")
                if let id = p.dataID, id != md5 { log("INSTALL: warning: the data_id in the reply differs from the file md5 (continuing anyway, like AstroBox).") }
                guard p.status == 0 else { throw refused(p.status) }
                slice = MassPacket.resolveSlice(mass: p.slice, install: sliceHint)
                remained = min(p.remained ?? 0, data.count)
            case .rpcError(_, let c): throw InstallFailure(message: String(localized: "The band reported an error for MASS Prepare (error_code=\(c))."))
            default: break
            }

            // 3) send the MASS packet: stop-and-wait (window `win`), the ACK deadline counts from the end of the frame's write
            let packet = MassPacket.build(file: data, md5: md5, from: remained)
            let frags = try MassPacket.fragments(of: packet, slice: slice)
            massTotalParts = frags.count
            tx.massSize = win; tx.clearMassStats(); massActive = true
            sendingStarted = true
            log("INSTALL: MASS packet \(packet.count)B, slice \(slice) -> \(frags.count) fragments" + (remained > 0 ? ", the band already holds \(remained)B -> resuming" : ""))
            var next = 0, lastDecile = 0
            let sendStart = Date()
            func speed(_ bytes: Int) -> Double { Double(bytes) / 1024 / max(Date().timeIntervalSince(sendStart), 0.001) }
            while tx.ackedParts < frags.count {
                if let e = abortError { throw InstallFailure(message: String(localized: "Connection lost or the session was stopped: \(e.localizedDescription)")) }
                if installCancel { throw InstallFailure(message: String(localized: "Cancelled."), cancelled: true) }
                if let f = installFatal {
                    throw InstallFailure(message: f, hint: String(localized: "Try Install window 1 and a smaller BLE fragment (182), keep the band near the iPhone, then install again."))
                }
                while next < frags.count, tx.massOutstanding < win {
                    let s = seq; seq = seq &+ 1                    // seq shared with the Pb channel
                    let frame = Frame.make(Frame.DATA, s, frags[next])
                    submitTx(.mass, part: next, seq: s, frame: frame, bytes: frags[next].count - 6)
                    next += 1
                }
                // the ACK deadline + resends + NAK are handled by txTick()/txOnNak() (shared with Pb)
                let ap = tx.ackedParts, ab = tx.ackedBytes
                if ap != prog.part {
                    let frac = Double(ap) / Double(frags.count)
                    report(InstallProgress(phase: .sending, fraction: frac, kbps: speed(ab), part: ap, total: frags.count))
                    let dec = Int(frac * 10)
                    if dec > lastDecile {
                        lastDecile = dec
                        log("INSTALL: sent \(dec * 10)% (\(ap)/\(frags.count) fragments) · \(String(format: "%.1f", speed(ab))) KB/s")
                    }
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            let sent = Date().timeIntervalSince(sendStart)
            log("INSTALL: all \(frags.count) fragments sent in \(String(format: "%.1f", sent))s (\(String(format: "%.1f", speed(data.count - remained))) KB/s).")
            summary()
            massActive = false

            // 4) wait for the install result (up to 60 s)
            report(InstallProgress(phase: .waitingResult, fraction: 1, part: frags.count, total: frags.count))
            guard let e3 = try await waitInstall("20/2", seconds: 60) else {
                sendPB(Cmd.cmd20(0, Data()), encrypted: true)          // still ask for the app list: it may have installed with the report missing
                log("INSTALL: -> 20/0 (checking the app list because there is no result yet)")
                throw InstallFailure(message: String(localized: "No install result from the band after 60 seconds."), hint: String(localized: "Look at the 20/0 lines in the log to see whether the app is on the band (v=…)."))
            }
            switch e3 {
            case .result(let res):
                log("INSTALL: <- 20/2 code=\(res.code) package=\(res.package ?? "-") version_code=\(res.versionCode.map(String.init) ?? "-")")
                guard res.code == 0 else {
                    let (m, h) = InstallMsg.resultMessage(res.code)
                    throw InstallFailure(message: m, hint: h)
                }
            case .rpcError(_, let c): throw InstallFailure(message: String(localized: "The band reported an error while installing (error_code=\(c))."))
            default: break
            }
            let total = Date().timeIntervalSince(t0)
            report(InstallProgress(phase: .done, fraction: 1, part: frags.count, total: frags.count))
            log("INSTALL: SUCCESS after \(String(format: "%.1f", total))s.")
            sendPB(Cmd.cmd20(0, Data()), encrypted: true)               // refresh the app list, log the version on the band (20/0)
            log("INSTALL: -> 20/0 (refreshing the app list)")
            return .success(InstallSuccess(seconds: total, bytes: data.count))
        } catch let f as InstallFailure {
            return await failed(f)
        } catch {
            return await failed(InstallFailure(message: error.localizedDescription))
        }
    }

    // MARK: delegate
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { poweredOn?.resume(); poweredOn = nil }
        else if c.state == .unauthorized { log("Bluetooth permission has not been granted to the app.") }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String:Any], rssi: NSNumber) {
        guard scanCont != nil else { return }
        c.stopScan()
        log("Seen: \(p.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "(unnamed)") RSSI \(rssi)")
        scanCont?.resume(returning: p); scanCont = nil
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log("GATT disconnected (\(error?.localizedDescription ?? "no error"))")
        if let w = disconnectCont { disconnectCont = nil; w.resume() }
        else if running { abort(Err("Lost the GATT connection to the band.")) }
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { connectedCont?.resume(); connectedCont = nil }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        connectedCont?.resume(throwing: Err("Connection failed: \(error?.localizedDescription ?? "?")")); connectedCont = nil
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == FE95 }) else {
            discovered?.resume(throwing: Err("The band has no FE95")); discovered = nil; return
        }
        p.discoverCharacteristics(nil, for: svc)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        for c in svc.characteristics ?? [] {
            var props: [String] = []
            if c.properties.contains(.write) { props.append("write") }
            if c.properties.contains(.writeWithoutResponse) { props.append("writeNR") }
            if c.properties.contains(.notify) { props.append("notify") }
            if c.properties.contains(.indicate) { props.append("indicate") }
            if c.properties.contains(.read) { props.append("read") }
            log("  char \(c.uuid.uuidString) [\(props.joined(separator: ","))]")
        }
        let found = svc.characteristics ?? []
        for c in found { chars[c.uuid] = c }
        // the write characteristic during authentication per the choice (005F default / 005E)
        let wantUUID = params.writeUUID.uppercased() == "005E" ? CHAR_5E : CHAR_5F
        let otherUUID = wantUUID == CHAR_5E ? CHAR_5F : CHAR_5E
        guard let w = chars[wantUUID], canWrite(w) else {
            discovered?.resume(throwing: Err("Write characteristic \(wantUUID.uuidString) is missing or does not support writing.")); discovered = nil; return
        }
        authChar = w; writeChar = w
        if params.switchAfterAuth {
            if let o = chars[otherUUID], canWrite(o) { altChar = o }
            else { log("WARNING: characteristic \(otherUUID.uuidString) is missing or does not support writing -> NOT switching characteristic after authentication.") }
        }
        // enable notify on BOTH characteristics 005E/005F (if supported); if none, take any characteristic that has notify
        notifyTargets = [CHAR_5E, CHAR_5F].compactMap { chars[$0] }.filter(canNotify)
        if notifyTargets.isEmpty, let any = found.first(where: canNotify) { notifyTargets = [any] }
        for c in [CHAR_5E, CHAR_5F].compactMap({ chars[$0] }) where !canNotify(c) {
            log("  (characteristic \(short(c)) has no notify/indicate -> not enabled)")
        }
        if notifyTargets.isEmpty { discovered?.resume(throwing: Err("Missing notify characteristic")); discovered = nil; return }
        log("Chosen write=\(short(w))(\(w.properties.contains(.write) ? "resp" : "noResp")) notify=\(notifyTargets.map(short).joined(separator: "+"))")
        discovered?.resume(); discovered = nil
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        log("notify callback: \(c.uuid.uuidString) isNotifying=\(c.isNotifying) err=\(error?.localizedDescription ?? "none")")
        if error == nil { notifyOK += 1 }
        notifyPending.remove(c.uuid)
        guard notifyPending.isEmpty, let w = notifyReady else { return }   // wait for every callback
        notifyReady = nil
        if notifyOK > 0 { w.resume() } else { w.resume(throwing: Err("Enabling notify failed on every characteristic")) }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if let e = error { log("ERROR on write (withResponse): \(e.localizedDescription)") }
        awaitingResponse = false
        if curChunks.isEmpty, curType == .withResponse, let f = curFrame { frameDidFinishWriting(f) }   // the last fragment has been confirmed written by the band
        pumpWrites()
    }
    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        if stalled && !installing { log("  (peripheralIsReady -> writing on)") }
        stalled = false
        pumpWrites()
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard let data = c.value else { return }
        let cn = short(c)
        for (type, s, body, hdr) in parser(for: c).feed(data) {
            // RAW header of every received frame; rawType is the type byte BEFORE masking & 0x0F
            let raw = hdr[hdr.startIndex + 2]
            let flagged = raw & 0xF0 != 0
            if params.verbose || flagged {    // raw header only with "Verbose log", unless an odd flag bit is present
                log("<- [\(cn)] hdr=\(fmtHdr(hdr)) rawType=0x\(String(format: "%02x", raw)) type=\(type) seq=\(s) len=\(body.count)"
                    + (flagged ? "  !! high nibble is not 0 (flag bits masked)" : ""))
            }
            if type == Frame.SESSION {
                // the band's reply to SessionConfig: session parameters (window/timeout), not keys
                log("<- [\(cn)] SESSION seq=\(s) body(\(body.count)B)=\(body.hexString)")
                if let cmd = L1.parse(body) { handleL1(cmd.code, cmd.cfg) } else { log("  (could not parse L1 CMD)") }
                continue
            }
            if type == Frame.ACK {
                if authDone { ackRx[cn, default: 0] += 1 }
                if params.verbose && !body.isEmpty { log("<- [\(cn)] ACK seq=\(s) has body \(body.count)B=\(body.prefix(24).hexString)") }
                txOnAck(s, cn: cn)
                continue
            }
            if type == 0 {                                  // NAK (L1DataType::Nak): the band is missing this seq frame
                txOnNak(s, cn: cn)
                continue
            }
            if type == Frame.DATA {
                if authDone { dataRx[cn, default: 0] += 1 }
                log("<- [\(cn)] DATA frame seq=\(s) len \(body.count)B channel \(body.first ?? 0)")
                // a DATA frame with seq>=2 proves authentication has been passed: if the characteristic was not switched yet (e.g. Step 3 not finished) switch now
                if params.switchAfterAuth && !switched && decKey != nil && s >= 2 { switchWriteChar("received DATA seq=\(s)") }
                // the Ack always goes to the FRONT of the queue, even for a frame the band resent.
                enqueue("ACK", s, Frame.make(Frame.ACK, s), priority: true)
                // Resent? (same seq, same content, within ~10 s) -> only log, do NOT process a second time.
                let now = Date()
                if let prev = recentData[s], now.timeIntervalSince(prev.at) < 10 {
                    recentData[s] = (now, body)
                    if prev.body == body {
                        resendCount += 1
                        if let t0 = authDoneAt { if now.timeIntervalSince(t0) < Double(quietSeconds) { resendFirst20 += 1 } else { resendAfter20 += 1 } }
                        log("BAND RESEND seq=\(s) -> Ack did not arrive (last time \(String(format: "%.1f", now.timeIntervalSince(prev.at)))s ago; Acked again, the duplicate command is ignored)")
                        continue
                    }
                    log("  (seq=\(s) repeated within 10 s but with different content -> treated as a new frame)")
                } else {
                    recentData[s] = (now, body)
                }
                let op = body.count > 1 ? body[body.startIndex+1] : 1
                var payload = body.count > 2 ? body.subdata(in: (body.startIndex+2)..<body.endIndex) : Data()
                if op == 2, let dk = decKey { payload = AES.ctr(key: dk, data: payload) }
                if decKey != nil {                                // after authentication: log every command, including type != 20
                    let r = PB.decode(payload)
                    let t = PB.firstInt(r, 1) ?? -1
                    var line = "<- command type=\(t) sub=\(PB.firstInt(r, 2) ?? -1) err=\(PB.firstInt(r, 100) ?? 0)"
                    // type=1 is the authentication step (nonce/hmac) -> payload not printed; only the decoded payload of types other than 20 is printed
                    if t != 20 && t != 1 {
                        line += " payload[\(min(24, payload.count))/\(payload.count)B]=\(payload.prefix(24).hexString)"
                    }
                    log(line)
                    if t == 20 && PB.firstInt(r, 2) == 9 { logQuickAppMessage(r, payload) }
                }
                let item: (UInt8, UInt8, Data) = (body.first ?? 1, op, payload)
                if let w = inboxWaiter { inboxWaiter = nil; w.resume(returning: item) } else { inbox.append(item) }
            }
        }
    }
}

struct Err: LocalizedError { let m: String; init(_ m: String) { self.m = m }; var errorDescription: String? { m } }
