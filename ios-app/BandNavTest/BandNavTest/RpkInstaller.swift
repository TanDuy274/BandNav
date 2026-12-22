// RpkInstaller.swift — the PURE part (no CoreBluetooth) of installing an .rpk on the band, so SelfTest can check it on a Mac:
// minimal zip reader, manifest.json, MD5/CRC-32, building the MASS packet + fragmenting, send/ACK window, reading PB replies.
// Protocol: docs/rpk-install-spec.md (approach learned from AstroBox-NG install.rs/mass.rs/packet/mass.rs; rewritten from scratch, no code copied).
import Foundation
import CryptoKit
import Compression

struct RpkError: LocalizedError {
    let m: String
    init(_ m: String) { self.m = m }
    var errorDescription: String? { m }
}

// MARK: - Hashing
enum CRC32 {
    /// Standard zlib / ISO-HDLC CRC-32: poly 0xEDB88320 (reflected), init and xorout 0xFFFFFFFF.
    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

enum Digest5 {
    /// Raw 16-byte MD5 (CryptoKit Insecure.MD5). Only used as the MASS data_id, not for security.
    static func md5(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }
}

// MARK: - Minimal zip (EOCD -> central directory -> local header)
enum Zip {
    private static func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | (Int(b[i + 1]) << 8) }
    private static func u32(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i]) | (Int(b[i + 1]) << 8) | (Int(b[i + 2]) << 16) | (Int(b[i + 3]) << 24)
    }

    /// Extracts ONE entry by its full name. Supports method 0 (stored) and 8 (Deflate, COMPRESSION_ZLIB = raw deflate).
    /// No zip64 / encryption. Every error throws RpkError (no crash).
    static func entry(named name: String, in data: Data, maxSize: Int = 4 << 20) throws -> Data {
        let b = [UInt8](data)
        guard b.count >= 22 else { throw RpkError(String(localized: "File too small, not a zip/rpk.")) }
        var e = -1
        var i = b.count - 22
        let lowest = max(0, b.count - 22 - 65535)
        while i >= lowest { if u32(b, i) == 0x0605_4B50 { e = i; break }; i -= 1 }
        guard e >= 0 else { throw RpkError(String(localized: "End of Central Directory not found: not a zip/rpk file.")) }
        let total = u16(b, e + 10), cdSize = u32(b, e + 12), cdOff = u32(b, e + 16)
        if total == 0xFFFF || cdOff == 0xFFFF_FFFF || cdSize == 0xFFFF_FFFF { throw RpkError(String(localized: "Zip64 is not supported.")) }
        guard cdOff >= 0, cdOff + cdSize <= b.count else { throw RpkError(String(localized: "Central directory lies outside the file (corrupt zip).")) }
        var p = cdOff
        for _ in 0..<total {
            guard p + 46 <= b.count, u32(b, p) == 0x0201_4B50 else { throw RpkError(String(localized: "Corrupt central directory.")) }
            let flags = u16(b, p + 8), method = u16(b, p + 10)
            let crc = UInt32(truncatingIfNeeded: u32(b, p + 16)), csize = u32(b, p + 20), usize = u32(b, p + 24)
            let nl = u16(b, p + 28), el = u16(b, p + 30), cl = u16(b, p + 32), lo = u32(b, p + 42)
            guard p + 46 + nl <= b.count else { throw RpkError(String(localized: "Entry name runs past the end of the file (corrupt zip).")) }
            let nm = String(decoding: b[(p + 46)..<(p + 46 + nl)], as: UTF8.self)
            p += 46 + nl + el + cl
            guard nm == name else { continue }
            if flags & 1 != 0 { throw RpkError(String(localized: "\(name) is encrypted and cannot be read.")) }
            guard usize <= maxSize else { throw RpkError(String(localized: "\(name) is too large (\(usize) bytes).")) }
            guard lo + 30 <= b.count, u32(b, lo) == 0x0403_4B50 else { throw RpkError(String(localized: "Corrupt local header of \(name).")) }
            let ds = lo + 30 + u16(b, lo + 26) + u16(b, lo + 28)
            guard ds >= 0, ds + csize <= b.count else { throw RpkError(String(localized: "Data of \(name) runs past the end of the file.")) }
            let out: Data
            switch method {
            case 0:
                out = Data(b[ds..<(ds + csize)])
            case 8:
                if usize == 0 { out = Data() } else {
                    let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: usize)
                    defer { dst.deallocate() }
                    let n = b.withUnsafeBufferPointer { src -> Int in
                        compression_decode_buffer(dst, usize, src.baseAddress! + ds, csize, nil, COMPRESSION_ZLIB)
                    }
                    guard n == usize else { throw RpkError(String(localized: "Decompressing \(name) failed (got \(n)/\(usize) bytes).")) }
                    out = Data(bytes: dst, count: usize)
                }
            default:
                throw RpkError(String(localized: "\(name) uses unsupported compression method \(method)."))
            }
            guard out.count == usize, CRC32.checksum(out) == crc else { throw RpkError(String(localized: "\(name) has a bad CRC after decompression (corrupt file).")) }
            return out
        }
        throw RpkError(String(localized: "\(name) not found in the file (not an rpk?)."))
    }
}

// MARK: - manifest.json
struct RpkInfo: Equatable {
    let package: String
    let versionName: String
    let versionCode: Int
    let size: Int
}

enum RpkReader {
    static func inspect(_ data: Data) throws -> RpkInfo {
        let raw = try Zip.entry(named: "manifest.json", in: data)
        guard let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
            throw RpkError(String(localized: "manifest.json is not valid JSON."))
        }
        guard let pkg = obj["package"] as? String, !pkg.isEmpty else { throw RpkError(String(localized: "manifest.json is missing \"package\".")) }
        func str(_ v: Any?) -> String? { (v as? String) ?? (v as? NSNumber).map { "\($0)" } }
        func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue ?? (v as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
        guard let vc = int(obj["versionCode"]), vc >= 0 else { throw RpkError(String(localized: "manifest.json is missing or has a bad \"versionCode\".")) }
        return RpkInfo(package: pkg, versionName: str(obj["versionName"]) ?? "?", versionCode: vc, size: data.count)
    }
}

// MARK: - MASS packet
enum MassPacket {
    static let thirdPartyApp: UInt8 = 64          // MassDataType::ThirdPartyApp

    /// `0x00 | data_type | md5(16) | length u32 LE | content | crc32 u32 LE` (crc32 over every preceding byte).
    /// `from` > 0 when the band says it already holds the first `from` bytes (remained_data_length): the md5 is still of the WHOLE file, the length is the remainder.
    static func build(file: Data, md5: Data, dataType: UInt8 = thirdPartyApp, from: Int = 0) -> Data {
        let start = min(max(from, 0), file.count)
        let rest = file.subdata(in: (file.startIndex + start)..<file.endIndex)
        var out = Data([0x00, dataType])
        out.append(md5)
        out.append(le32(UInt32(rest.count)))
        out.append(rest)
        out.append(le32(CRC32.checksum(out)))
        return out
    }

    /// Cuts into the L2 body of the Mass channel: `[0x02, 0x01] + total u16 LE + sequence number u16 LE (from 1) + fragment`.
    /// Each fragment ≤ slice - 6 bytes so the whole L2 body is ≤ slice.
    static func fragments(of packet: Data, slice: Int) throws -> [Data] {
        let maxFrag = slice - 6
        guard maxFrag > 0 else { throw RpkError(String(localized: "Slice length \(slice) is too small.")) }
        let total = (packet.count + maxFrag - 1) / maxFrag
        guard total >= 1, total <= 0xFFFF else { throw RpkError(String(localized: "Fragment count \(total) is invalid (packet \(packet.count)B, slice \(slice)).")) }
        var out: [Data] = []
        out.reserveCapacity(total)
        for i in 0..<total {
            let a = packet.startIndex + i * maxFrag, z = min(a + maxFrag, packet.endIndex)
            var body = Data([0x02, 0x01])
            body.append(le16(UInt16(total)))
            body.append(le16(UInt16(i + 1)))
            body.append(packet.subdata(in: a..<z))
            out.append(body)
        }
        return out
    }

    static func le16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8)]) }
    static func le32(_ v: UInt32) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]) }

    /// Slice: the MASS expected_slice_length if > 0, otherwise the one from 20/1, otherwise 4096.
    static func resolveSlice(mass: Int?, install: Int?) -> Int {
        if let m = mass, m > 0 { return m }
        if let i = install, i > 0 { return i }
        return 4096
    }
}

// MARK: - L1 send / ACK window, SHARED by Pb and Mass frames (pure, no system clock: `now` is passed in)
// Approach learned from the SAR in AstroBox-NG (sar/mod.rs: tx_queue, ack_through, handle_nak, try_run_next, MAX_PACKET_RETRIES), rewritten from scratch.
// Each DATA frame stays in the window until acknowledged by ACK(>=seq) (cumulative, across the 255->0 wrap) or NAK(>seq).
// A frame waiting because the window is full sits in `pending` (queued in seq order, never dropped). The Band 10 (log 2026-12-18) drops frames when several
// 4 KB frames go back to back, so Mass defaults to window 1; Pb frames are small so they default to 2. Never above `capacity` (= the band's tx_win).
struct TxWindow {
    enum Channel: String { case pb = "Pb", mass = "Mass" }
    struct Item {
        let channel: Channel
        let part: Int               // Mass fragment index; -1 for Pb
        let seq: UInt8
        let frame: Data
        let bytes: Int
        var queuedAt: Date
        var writtenAt: Date?        // when the last byte of the frame was written to BLE; nil = still queued / being written
        var resends = 0
    }
    struct NakResult {
        var confirmed: [Item] = []   // frames < n just acknowledged implicitly
        var resend: [Item] = []      // frames to resend (from n)
        var note: String?            // reason for skipping / out of resends
        var exhausted = false        // a frame was resent more than maxResends times
    }
    enum Expiry {
        case none
        case resend([Item])          // ACK deadline passed: resend the frames already written (and the first one)
        case exhausted(Item)         // a frame was resent maxResends times and still got no ACK: session mismatch
    }

    static let maxResends = 3
    var capacity: Int                // the band's tx_win (L1StartRsp), default 3
    var pbSize: Int                  // maximum unacknowledged frames when the next frame is Pb
    var massSize: Int                // ... when the next frame is Mass (chosen in the UI)
    private(set) var pending: [Item] = []     // not yet in the window (window full)
    private(set) var items: [Item] = []       // in the window, awaiting acknowledgement, in seq order
    private(set) var ackedParts = 0           // counts Mass frames only
    private(set) var ackedBytes = 0
    private var lastNak: (seq: UInt8, at: Date)?

    init(pbSize: Int = 2, massSize: Int = 1, capacity: Int = 3) {
        self.pbSize = max(1, pbSize); self.massSize = max(1, massSize); self.capacity = max(1, capacity)
    }
    /// One window size for both channels (used in SelfTest).
    init(size: Int) { self.init(pbSize: size, massSize: size, capacity: 16) }

    func limit(for c: Channel) -> Int { min(capacity, c == .pb ? pbSize : massSize) }
    var outstanding: Int { items.count }
    var backlog: Int { items.count + pending.count }
    /// Number of unacknowledged Mass frames (including those queued waiting for the window).
    var massOutstanding: Int { items.filter { $0.channel == .mass }.count + pending.filter { $0.channel == .mass }.count }
    /// There is room for a frame `c` right now (the queue is not counted).
    func canSend(_ c: Channel = .mass) -> Bool { pending.isEmpty && items.count < limit(for: c) }

    /// a <= b modulo u8 (the window is always << 128).
    static func seqLE(_ a: UInt8, _ b: UInt8) -> Bool { b &- a < 128 }

    /// Queues a frame. Call `admit` to get the frames that enter the window (to be written right away).
    mutating func submit(channel: Channel, part: Int = -1, seq: UInt8, frame: Data, bytes: Int, at: Date) {
        pending.append(Item(channel: channel, part: part, seq: seq, frame: frame, bytes: bytes, queuedAt: at, writtenAt: nil))
    }

    /// Moves frames from the head of the queue into the window while there is room (by the frame's own channel). Returns the frames that just entered the window.
    mutating func admit(now: Date) -> [Item] {
        var out: [Item] = []
        while let head = pending.first, items.count < limit(for: head.channel) {
            var it = pending.removeFirst()
            it.queuedAt = now
            items.append(it); out.append(it)
        }
        return out
    }

    /// submit + admit for one Mass frame (convenient for SelfTest).
    mutating func sent(part: Int, seq: UInt8, frame: Data, bytes: Int, at: Date) {
        submit(channel: .mass, part: part, seq: seq, frame: frame, bytes: bytes, at: at)
        _ = admit(now: at)
    }

    /// Reports that the last byte of frame `seq` was written: the ACK deadline counts from here.
    @discardableResult
    mutating func markWritten(seq: UInt8, at: Date) -> Bool {
        guard let k = items.firstIndex(where: { $0.seq == seq }) else { return false }
        items[k].writtenAt = at
        return true
    }

    /// CUMULATIVE ACK (like AstroBox's SarController::ack_through): ACK seq acknowledges every unacknowledged frame with seq <= ACK
    /// (compared modulo u8). Returns the frames just acknowledged. An old/unknown ACK (seq before the window) does nothing.
    @discardableResult
    mutating func ack(_ seq: UInt8) -> [Item] {
        var out: [Item] = []
        while let f = items.first, TxWindow.seqLE(f.seq, seq) {
            if f.part >= 0 { ackedParts += 1; ackedBytes += f.bytes }
            out.append(f)
            items.removeFirst()
        }
        return out
    }

    /// Marks the frames at index `idx` for resending: increments the count, drops the written mark, recomputes the deadline from `now`.
    private mutating func markForResend(_ idx: [Int], now: Date) -> [Item] {
        var out: [Item] = []
        for k in idx {
            items[k].resends += 1; items[k].writtenAt = nil; items[k].queuedAt = now
            out.append(items[k])
        }
        return out
    }

    /// AstroBox-style NAK(n) (handle_nak): the band has received every frame < n and is waiting for n. Acknowledges the frames < n; resends from n only if
    /// frame n is fully WRITTEN (if it is still queued it is about to go out anyway) and n was not resent within `holdoff` seconds
    /// (the band NAKs each out-of-order frame behind it). A frame already resent more than `maxResends` times gives `exhausted`.
    mutating func nak(_ n: UInt8, now: Date, holdoff: TimeInterval) -> NakResult {
        var r = NakResult()
        r.confirmed = ack(n &- 1)
        guard let first = items.first else { return r }                                   // implicit acknowledgement only, nothing left to resend
        guard first.seq == n else { r.note = "NAK \(n) does not match the first frame in the window (seq \(first.seq)), ignored"; return r }
        guard first.writtenAt != nil else { r.note = "frame \(n) not fully written yet, not resending"; return r }
        if let l = lastNak, l.seq == n, now.timeIntervalSince(l.at) < holdoff { r.note = "NAK \(n) repeated within the holdoff, ignored"; return r }
        let todo = items.indices.filter { items[$0].writtenAt != nil }
        if todo.contains(where: { items[$0].resends >= TxWindow.maxResends }) { r.exhausted = true; r.note = "frame already resent \(TxWindow.maxResends) times"; return r }
        lastNak = (n, now)
        r.resend = markForResend(todo, now: now)
        return r
    }

    /// ACK deadline: when the first frame in the window is more than `ackTimeout` seconds past the end of its write, resend the frames already written (AstroBox: the whole window);
    /// a frame not yet written is only considered stuck when queued longer than `writeStallLimit` seconds (BLE queue blocked).
    /// After `maxResends` resends it is `.exhausted`: the L1 session counts as mismatched and the caller must resync.
    mutating func checkExpiry(now: Date, ackTimeout: TimeInterval, writeStallLimit: TimeInterval = 30) -> Expiry {
        guard let f = items.first else { return .none }
        if let w = f.writtenAt { guard now.timeIntervalSince(w) > ackTimeout else { return .none } }
        else { guard now.timeIntervalSince(f.queuedAt) > writeStallLimit else { return .none } }
        let todo = items.indices.filter { $0 == 0 || items[$0].writtenAt != nil }
        if let k = todo.first(where: { items[$0].resends >= TxWindow.maxResends }) { return .exhausted(items[k]) }
        return .resend(markForResend(todo, now: now))
    }

    /// Drops every frame (in the window and in the queue) and returns them to report the error to the senders. Resets the NAK mark. The Mass count is kept.
    mutating func reset() -> [Item] {
        let all = items + pending
        items.removeAll(); pending.removeAll(); lastNak = nil
        return all
    }

    /// Resets the count of acknowledged Mass fragments (at the start of each install).
    mutating func clearMassStats() { ackedParts = 0; ackedBytes = 0 }
}

// MARK: - PB replies from the band
enum InstallMsg {
    struct Response: Equatable { let status: Int; let slice: Int? }
    struct MassPrep: Equatable { let dataID: Data?; let status: Int; let compress: Int?; let remained: Int?; let slice: Int? }
    struct Result: Equatable { let code: Int; let package: String?; let versionCode: Int? }

    /// WearPacket type=20 id=1: ThirdpartyApp (field 22) -> install_response (field 3) { 1 prepare_status, 2 expected_slice_length }.
    /// A missing prepare_status counts as 0 (READY), like AstroBox's prost reading an absent required field.
    static func installResponse(_ r: [Int: [Any]]) -> Response? {
        guard let tp = PB.firstData(r, 22).map(PB.decode), let resp = PB.firstData(tp, 3).map(PB.decode) else { return nil }
        return Response(status: PB.firstInt(resp, 1) ?? 0, slice: PB.firstInt(resp, 2))
    }

    /// WearPacket type=22 id=0: Mass (field 24) -> prepare_response (field 2) { 1 data_id, 2 prepare_status, 3 select_compress_mode,
    /// 4 remained_data_length, 5 expected_slice_length }.
    static func massPrepare(_ r: [Int: [Any]]) -> MassPrep? {
        guard let m = PB.firstData(r, 24).map(PB.decode), let p = PB.firstData(m, 2).map(PB.decode) else { return nil }
        return MassPrep(dataID: PB.firstData(p, 1), status: PB.firstInt(p, 2) ?? 0, compress: PB.firstInt(p, 3),
                        remained: PB.firstInt(p, 4), slice: PB.firstInt(p, 5))
    }

    /// WearPacket type=20 id=2: ThirdpartyApp -> install_result (field 4) { 1 code, oneof 2 package_name | 3 app_item(AppItem) }.
    static func installResult(_ r: [Int: [Any]]) -> Result? {
        guard let tp = PB.firstData(r, 22).map(PB.decode), let res = PB.firstData(tp, 4).map(PB.decode) else { return nil }
        let item = PB.firstData(res, 3).map(PB.decode)
        let pkg = PB.firstData(res, 2).flatMap { String(data: $0, encoding: .utf8) }
            ?? item.flatMap { PB.firstData($0, 1) }.flatMap { String(data: $0, encoding: .utf8) }
        return Result(code: PB.firstInt(res, 1) ?? 0, package: pkg, versionCode: item.flatMap { PB.firstInt($0, 3) })
    }

    static func statusName(_ s: Int) -> String {
        switch s {
        case 0: return "READY"; case 1: return "BUSY"; case 2: return "DUPLICATED"; case 3: return "LOW_STORAGE"
        case 4: return "LOW_BATTERY"; case 5: return "DOWNGRADE"; case 6: return "OP_NOT_SUPPORT"
        case 7: return "EXCEED_QUANTITY_LIMIT"; case 8: return "NETWORK_ERROR"; case 255: return "FAILED"
        default: return "status=\(s)"
        }
    }

    /// (message, hint)
    static func statusMessage(_ s: Int) -> (String, String?) {
        switch s {
        case 1: return (String(localized: "Band busy"), String(localized: "Close the screen open on the band (settings, call…) and try again."))
        case 2: return (String(localized: "Band reports a duplicate build (DUPLICATED)"), String(localized: "Raise the version_code and install again."))
        case 3: return (String(localized: "Band is out of storage (LOW_STORAGE)"), String(localized: "Remove some quick apps or data from the band."))
        case 4: return (String(localized: "Band battery is low (LOW_BATTERY)"), String(localized: "Charge the band and try again."))
        case 5: return (String(localized: "Band reports a lower version than the installed one (DOWNGRADE)"), String(localized: "Raise the version_code (the installed build may be 114514 from AstroBox)."))
        case 6: return (String(localized: "Band does not support this operation (OP_NOT_SUPPORT)"), nil)
        case 7: return (String(localized: "Band already has the maximum number of quick apps (EXCEED_QUANTITY_LIMIT)"), String(localized: "Remove a quick app."))
        case 8: return (String(localized: "Band reports a network error (NETWORK_ERROR)"), nil)
        case 255: return (String(localized: "Band reports failure (FAILED)"), nil)
        default: return (String(localized: "Band refused: \(statusName(s))"), nil)
        }
    }

    static func resultMessage(_ code: Int) -> (String, String?) {
        switch code {
        case 1: return (String(localized: "Band install failed (INSTALL_FAILED)"), String(localized: "Check that the rpk is right for the Band 10, or retry after restarting the band."))
        case 2: return (String(localized: "Band could not verify the signature (VERIFY_FAILED)"), String(localized: "The package must be signed (Package in AIoT-IDE), not an unsigned build."))
        default: return (String(localized: "Unknown install result (code=\(code))"), nil)
        }
    }
}

// MARK: - Progress for the UI
struct InstallProgress: Equatable {
    enum Phase { case idle, asking, busy, sending, waitingResult, done, failed, cancelled }
    var phase: Phase = .idle
    var fraction = 0.0
    var kbps = 0.0
    var part = 0
    var total = 0
    var message = ""

    var text: String {
        switch phase {
        case .idle: return ""
        case .asking: return String(localized: "Asking the band…")
        case .busy: return String(localized: "Band busy")
        case .sending: return String(localized: "Sending \(Int((fraction * 100).rounded()))% · \(kbps.formatted(.number.precision(.fractionLength(1)))) KB/s")
        case .waitingResult: return String(localized: "Waiting for the band to install…")
        case .done: return String(localized: "Installed")
        case .failed: return String(localized: "Error: \(message)")
        case .cancelled: return String(localized: "Cancelled")
        }
    }
    var active: Bool { [.asking, .sending, .waitingResult].contains(phase) }
}

struct InstallFailure: Error, LocalizedError {
    let message: String
    var hint: String? = nil
    var cancelled = false
    var status: Int? = nil          // PrepareStatus if the error is the band refusing (1 = BUSY)
    var errorDescription: String? { message }
}

struct InstallSuccess {
    let seconds: Double
    let bytes: Int
}
