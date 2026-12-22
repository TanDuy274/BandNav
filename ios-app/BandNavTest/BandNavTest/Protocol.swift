// Protocol.swift — Mi Wear protocol core (vela-v5 + interconnect type 20).
// A close port of tools/band_hello.py (verified with the test vectors in selfTest()).
import Foundation
import CryptoKit
import CommonCrypto
import CoreLocation

// MARK: - Single-block AES (ECB) via CommonCrypto; CTR/CCM are built on top of it.
enum AES {
    static func ecbBlock(_ key: Data, _ block: Data) -> Data {
        precondition(key.count == 16 && block.count == 16)
        var out = Data(count: 16)
        var moved = 0
        let st = out.withUnsafeMutableBytes { ob in
            key.withUnsafeBytes { kb in
                block.withUnsafeBytes { bb in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode),
                            kb.baseAddress, 16, nil,
                            bb.baseAddress, 16,
                            ob.baseAddress, 16, &moved)
                }
            }
        }
        precondition(st == kCCSuccess && moved == 16)
        return out
    }

    // CTR with IV = the key itself, 128-bit big-endian counter +1 per block (matches Python modes.CTR(key)).
    static func ctr(key: Data, data: Data) -> Data {
        var counter = [UInt8](key)
        var out = Data(capacity: data.count)
        var i = 0
        while i < data.count {
            let ks = ecbBlock(key, Data(counter))
            let n = min(16, data.count - i)
            for j in 0..<n { out.append(data[data.startIndex + i + j] ^ ks[j]) }
            // increment the big-endian counter
            var k = 15
            while k >= 0 { counter[k] = counter[k] &+ 1; if counter[k] != 0 { break }; k -= 1 }
            i += 16
        }
        return out
    }

    // AES-128-CCM, 12-byte nonce, 4-byte tag, no AAD (matches Python AESCCM(tag_length=4)).
    static func ccmEncrypt(key: Data, nonce12: Data, plaintext: Data) -> Data {
        precondition(nonce12.count == 12)
        let tagLen = 4, L = 3
        func xor(_ a: Data, _ b: [UInt8]) -> Data {
            var r = Data(count: 16); for i in 0..<16 { r[i] = a[a.startIndex + i] ^ b[i] }; return r
        }
        // B0
        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = UInt8(((tagLen - 2) / 2) << 3) | UInt8(L - 1) // 0x0A
        for i in 0..<12 { b0[1 + i] = nonce12[nonce12.startIndex + i] }
        let plen = plaintext.count
        b0[13] = UInt8((plen >> 16) & 0xFF); b0[14] = UInt8((plen >> 8) & 0xFF); b0[15] = UInt8(plen & 0xFF)
        // CBC-MAC
        var x = ecbBlock(key, Data(b0))
        var padded = [UInt8](plaintext)
        while padded.count % 16 != 0 { padded.append(0) }
        var off = 0
        while off < padded.count {
            x = ecbBlock(key, xor(x, Array(padded[off..<off+16])))
            off += 16
        }
        // Counter A_i
        func ctrBlock(_ i: Int) -> [UInt8] {
            var a = [UInt8](repeating: 0, count: 16)
            a[0] = UInt8(L - 1) // 0x02
            for j in 0..<12 { a[1 + j] = nonce12[nonce12.startIndex + j] }
            a[13] = UInt8((i >> 16) & 0xFF); a[14] = UInt8((i >> 8) & 0xFF); a[15] = UInt8(i & 0xFF)
            return a
        }
        let s0 = ecbBlock(key, Data(ctrBlock(0)))
        var tag = Data(count: tagLen)
        for i in 0..<tagLen { tag[i] = x[x.startIndex + i] ^ s0[i] }
        // encrypt
        var cipher = Data(capacity: plen)
        var i = 0, ctr = 1
        while i < plen {
            let s = ecbBlock(key, Data(ctrBlock(ctr)))
            let n = min(16, plen - i)
            for j in 0..<n { cipher.append(plaintext[plaintext.startIndex + i + j] ^ s[j]) }
            i += 16; ctr += 1
        }
        return cipher + tag
    }
}

// MARK: - HMAC / HKDF / key derivation
enum Crypto {
    static func hmac(_ key: Data, _ msg: Data) -> Data {
        let k = SymmetricKey(data: key)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: k))
    }
    static func sha1(_ d: Data) -> Data { Data(Insecure.SHA1.hash(data: d)) }

    // returns (decKey, encKey, decNonce, encNonce)
    static func deriveKeys(authKey: Data, phoneNonce: Data, watchNonce: Data)
        -> (Data, Data, Data, Data) {
        let prk = hmac(phoneNonce + watchNonce, authKey) // key = the 2 nonces, msg = authKey
        let info = Data("miwear-auth".utf8)
        let t1 = hmac(prk, info + Data([0x01]))
        let t2 = hmac(prk, t1 + info + Data([0x02]))
        let okm = t1 + t2
        return (okm.sub(0, 16), okm.sub(16, 16), okm.sub(32, 4), okm.sub(36, 4))
    }
}

extension Data {
    func sub(_ start: Int, _ len: Int) -> Data { subdata(in: (startIndex+start)..<(startIndex+start+len)) }
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex: String) {
        let s = hex.filter { !$0.isWhitespace }
        guard s.count % 2 == 0 else { return nil }
        var d = Data(capacity: s.count/2); var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        self = d
    }
}

// MARK: - Khung A5A5 + CRC16/ARC
enum Frame {
    static let ACK: UInt8 = 1, SESSION: UInt8 = 2, DATA: UInt8 = 3
    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for b in data { crc ^= UInt16(b)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1 } }
        return crc
    }
    static func make(_ type: UInt8, _ seq: UInt8, _ body: Data = Data()) -> Data {
        var d = Data([0xA5, 0xA5, type & 0x0F, seq])
        let len = UInt16(body.count), crc = body.isEmpty ? 0 : crc16(body)
        d.append(UInt8(len & 0xFF)); d.append(UInt8(len >> 8))
        d.append(UInt8(crc & 0xFF)); d.append(UInt8(crc >> 8))
        d.append(body); return d
    }
}

final class FrameParser {
    private var buf = Data()
    var crcFails = 0     // frames dropped because of a bad CRC (for diagnostics)
    // Returns (unmasked type & 0x0F, seq, body, the 8 RAW unmasked header bytes).
    func feed(_ chunk: Data) -> [(UInt8, UInt8, Data, Data)] {
        buf.append(chunk)
        var out: [(UInt8, UInt8, Data, Data)] = []
        var i = 0
        while buf.count - i >= 8 {
            if buf[buf.startIndex+i] != 0xA5 || buf[buf.startIndex+i+1] != 0xA5 { i += 1; continue }
            let type = buf[buf.startIndex+i+2] & 0x0F
            let seq = buf[buf.startIndex+i+3]
            let len = Int(buf[buf.startIndex+i+4]) | (Int(buf[buf.startIndex+i+5]) << 8)
            let crc = UInt16(buf[buf.startIndex+i+6]) | (UInt16(buf[buf.startIndex+i+7]) << 8)
            if i + 8 + len > buf.count { break }
            let body = buf.subdata(in: (buf.startIndex+i+8)..<(buf.startIndex+i+8+len))
            if len > 0 && Frame.crc16(body) != crc { crcFails += 1; i += 1; continue }
            let hdr = buf.subdata(in: (buf.startIndex+i)..<(buf.startIndex+i+8))
            out.append((type, seq, body, hdr)); i += 8 + len
        }
        if i > 0 { buf.removeSubrange(buf.startIndex..<(buf.startIndex+i)) }
        return out
    }
}

// MARK: - L1 layer (type=2 frame / "SESSION"): Start/Stop session commands
// Payload: [cmd u8] then TLVs [key u8][len u16 LE][value]. cmd 1=StartReq 2=StartRsp 3=StopReq 4=StopRsp.
// TLV: 1 version(3B) 2 mps(u16) 3 tx_win(u16) 4 send_timeout ms(u16) 5 device_type 6 device_name 7 os_version.
// (Approach learned from AstroBox-NG packet/v2/layer1cmd.rs; rewritten from scratch.)
enum L1 {
    static let START_REQ: UInt8 = 1, START_RSP: UInt8 = 2, STOP_REQ: UInt8 = 3, STOP_RSP: UInt8 = 4
    static func name(_ c: UInt8) -> String {
        switch c { case 1: return "StartReq"; case 2: return "StartRsp"; case 3: return "StopReq"; case 4: return "StopRsp"
        default: return "?" }
    }
    static func parse(_ body: Data) -> (code: UInt8, cfg: [UInt8: Data])? {
        let b = [UInt8](body)
        guard let first = b.first else { return nil }
        var cfg: [UInt8: Data] = [:], i = 1
        while i + 3 <= b.count {
            let key = b[i], n = Int(b[i+1]) | (Int(b[i+2]) << 8)
            i += 3
            guard i + n <= b.count else { break }
            cfg[key] = Data(b[i..<i+n]); i += n
        }
        return (first, cfg)
    }
    // StartReq/StartRsp carry our session parameters (exactly Cmd.sessionConfigBody); Stop has no TLVs.
    static func build(_ code: UInt8) -> Data {
        if code == START_REQ || code == START_RSP { return Data([code]) + Cmd.sessionConfigBody.dropFirst() }
        return Data([code])
    }
    static func describe(_ cfg: [UInt8: Data]) -> String {
        func u16(_ k: UInt8) -> String {
            guard let d = cfg[k], d.count == 2 else { return "-" }
            return String(Int(d[d.startIndex]) | (Int(d[d.startIndex+1]) << 8))
        }
        func ver(_ k: UInt8) -> String {
            guard let d = cfg[k], d.count == 3 else { return "-" }
            return d.map { String($0) }.joined(separator: ".")
        }
        var out = "ver=\(ver(1)) mps=\(u16(2)) win=\(u16(3)) timeout=\(u16(4))"
        if cfg[7] != nil { out += " os=\(ver(7))" }
        if let d = cfg[5] { out += " dev_type=\(d.hexString)" }
        if let d = cfg[6] { out += " dev_name=\(String(data: d, encoding: .utf8) ?? d.hexString)" }
        for k in cfg.keys.sorted() where ![1,2,3,4,5,6,7].contains(k) { out += " tlv\(k)=\(cfg[k]!.hexString)" }
        return out
    }
}

// MARK: - Minimal Protobuf
enum PB {
    static func varint(_ n: Int) -> Data {
        var v = n, out = Data()
        repeat { var b = UInt8(v & 0x7F); v >>= 7; if v != 0 { b |= 0x80 }; out.append(b) } while v != 0
        return out
    }
    static func fVarint(_ field: Int, _ value: Int) -> Data { varint(field << 3) + varint(value) }
    static func fBytes(_ field: Int, _ value: Data) -> Data {
        varint((field << 3) | 2) + varint(value.count) + value
    }
    static func fString(_ field: Int, _ s: String) -> Data { fBytes(field, Data(s.utf8)) }
    static func fFixed32(_ field: Int, _ raw4: Data) -> Data { varint((field << 3) | 5) + raw4 }

    // lenient raw decoding: stops on corrupt/missing data instead of crashing the app.
    static func decode(_ data: Data) -> [Int: [Any]] {
        let b = [UInt8](data)
        var out: [Int: [Any]] = [:], i = 0
        func rv() -> Int? {
            var n = 0, s = 0
            while i < b.count && s < 64 {
                let x = b[i]; i += 1
                n |= Int(x & 0x7F) << s
                if x & 0x80 == 0 { return n }
                s += 7
            }
            return nil
        }
        while i < b.count {
            guard let key = rv() else { break }
            let field = key >> 3, wt = key & 7
            switch wt {
            case 0:
                guard let v = rv() else { return out }
                out[field, default: []].append(v)
            case 2:
                guard let ln = rv(), ln >= 0, i + ln <= b.count else { return out }
                out[field, default: []].append(Data(b[i..<i+ln])); i += ln
            case 5:
                guard i + 4 <= b.count else { return out }
                out[field, default: []].append(Data(b[i..<i+4])); i += 4
            case 1:
                guard i + 8 <= b.count else { return out }
                out[field, default: []].append(Data(b[i..<i+8])); i += 8
            default:
                return out
            }
        }
        return out
    }
    static func firstData(_ d: [Int:[Any]], _ f: Int) -> Data? { d[f]?.first as? Data }
    static func firstInt(_ d: [Int:[Any]], _ f: Int) -> Int? { d[f]?.first as? Int }
}

// MARK: - Building authentication + interconnect commands
enum Cmd {
    static let sessionConfigBody = Data(hex: "0101030001000002020000fc03020020000402001027")!  // test-vector: public frame constant
    // CompanionDevice (wear_account.proto): 1=device_type (0 ANDROID, 1 IOS), 2=system_version (float, optional),
    // 3=device_name, 4=app_capability, 5=region (optional). Optional fields that are nil are not written.
    // Defaults = the old values (Android, 36.0, region CN) so the SelfTest "deviceInfo"/"ccm" stay unchanged.
    static func deviceInfo(deviceType: Int = 0, name: String, capability: UInt32 = 25171686,
                           systemVersion: Float? = 36.0, region: String? = "CN") -> Data {
        var out = PB.fVarint(1, deviceType)
        if let v = systemVersion {
            var f = Data()
            withUnsafeBytes(of: v.bitPattern.littleEndian) { f.append(contentsOf: $0) }
            out += PB.fFixed32(2, f)
        }
        out += PB.fString(3, name) + PB.fVarint(4, Int(capability))
        if let r = region { out += PB.fString(5, r) }
        return out
    }
    static func authStep1(phoneNonce: Data) -> Data {
        PB.fVarint(1,1) + PB.fVarint(2,26) + PB.fBytes(3, PB.fBytes(30, PB.fBytes(1, phoneNonce)))
    }
    static func authStep3(encNonces: Data, encInfo: Data) -> Data {
        PB.fVarint(1,1) + PB.fVarint(2,27) + PB.fBytes(3, PB.fBytes(32, PB.fBytes(1, encNonces) + PB.fBytes(2, encInfo)))
    }
    static func basicInfo(_ pkg: String, _ fp: Data) -> Data { PB.fString(1, pkg) + PB.fBytes(2, fp) }
    static func cmd20(_ sub: Int, _ tp: Data) -> Data {
        PB.fVarint(1,20) + PB.fVarint(2,sub) + (tp.isEmpty ? Data() : PB.fBytes(22, tp))
    }
    static func phoneStatus(_ pkg: String, _ fp: Data, _ status: Int = 1) -> Data {
        cmd20(7, PB.fBytes(8, PB.fBytes(1, basicInfo(pkg, fp)) + PB.fVarint(2, status)))
    }
    static func phoneMessage(_ pkg: String, _ fp: Data, _ text: String) -> Data {
        cmd20(8, PB.fBytes(9, PB.fBytes(1, basicInfo(pkg, fp)) + PB.fString(2, text)))
    }
    // Install rpk (docs/rpk-install-spec.md). Both are WearPackets; sent ENCRYPTED like every Pb command.
    /// 20/1 PREPARE_INSTALL_APP: ThirdpartyApp.field2 = AppInstaller.Request { 1 package_name, 2 version_code, 3 package_size }.
    static func prepareInstall(package: String, versionCode: Int, size: Int) -> Data {
        cmd20(1, PB.fBytes(2, PB.fString(1, package) + PB.fVarint(2, versionCode) + PB.fVarint(3, size)))
    }
    /// 22/0 MASS PREPARE: Mass.field1 = PrepareRequest { 1 data_type, 2 data_id (MD5 16B), 3 data_length }.
    static func massPrepare(dataType: Int, md5: Data, length: Int) -> Data {
        PB.fVarint(1, 22) + PB.fVarint(2, 0) + PB.fBytes(24, PB.fBytes(1, PB.fVarint(1, dataType) + PB.fBytes(2, md5) + PB.fVarint(3, length)))
    }
    static func launch(_ pkg: String, _ fp: Data, _ uri: String) -> Data {
        cmd20(4, PB.fBytes(6, PB.fBytes(1, basicInfo(pkg, fp)) + PB.fString(2, uri)))
    }
}

// MARK: - Self-check with test vectors (called when the app opens)
enum SelfTest {
    static func run() -> [String] {
        var r: [String] = []
        func chk(_ name: String, _ ok: Bool) { r.append((ok ? "OK  " : "FAIL ") + name) }
        let ak = Data(hex: "000102030405060708090a0b0c0d0e0f")!  // test-vector: BandBoxTests
        let pn = Data(hex: "101112131415161718191a1b1c1d1e1f")!  // test-vector: BandBoxTests
        let wn = Data(hex: "202122232425262728292a2b2c2d2e2f")!  // test-vector: BandBoxTests
        let (dec, enc, dn, en) = Crypto.deriveKeys(authKey: ak, phoneNonce: pn, watchNonce: wn)
        chk("decKey", dec.hexString == "d738074e6570abb50d001db70f497a37")  // test-vector: BandBoxTests
        chk("encKey", enc.hexString == "923e295e02aecb7619a8e1b9f574c988")  // test-vector: BandBoxTests
        chk("nonces", dn.hexString == "8676d225" && en.hexString == "23869a15")
        chk("watchHmac", Crypto.hmac(dec, wn+pn).hexString == "17aa8eecac21d9d71cba6ea653d126d77abc2f4d0357f1cce01d433d40e42235")  // test-vector: BandBoxTests
        chk("encNonces", Crypto.hmac(enc, pn+wn).hexString == "7e6e4d786282c1af4441b2ed315da93c8ae2c820a72df584d62315d73913a9dc")  // test-vector: BandBoxTests
        let di = Cmd.deviceInfo(name: "PLZ110", region: "CN")
        chk("deviceInfo", di.hexString == "080015000010421a06504c5a31313020e6ad800c2a02434e")  // test-vector: BandBoxTests
        let ccm = AES.ccmEncrypt(key: enc, nonce12: en + Data(count: 8), plaintext: di)
        chk("ccm", ccm.hexString == "806dad1c239f04c0437a027abe1c94b6561390eac2b2e7338c933848")  // test-vector: BandBoxTests
        let l1 = L1.parse(L1.build(L1.START_RSP))
        chk("l1Parse", l1?.code == 2 && L1.describe(l1?.cfg ?? [:]) == "ver=1.0.0 mps=64512 win=32 timeout=10000"
            && L1.build(L1.START_REQ) == Cmd.sessionConfigBody && L1.build(L1.STOP_REQ) == Data([3]))
        // Turn-type inference (NavGeo): North then X
        func turn(_ outBearing: Double) -> String {
            let a = CLLocationCoordinate2D(latitude: 10.0, longitude: 106.0)
            let b = NavGeo.offset(a, bearing: 0, meters: 100)
            let c = NavGeo.offset(b, bearing: outBearing, meters: 100)
            return NavGeo.maneuver(forAngle: Polyline([a, b, c]).turnAngle(at: 100) ?? 0)
        }
        chk("turn North->East = right", turn(90) == "right")
        chk("turn North->West = left", turn(270) == "left")
        chk("turn North->NE30° = slight-right", turn(30) == "slight-right")
        chk("turn North->South = uturn", turn(180) == "uturn")
        chk("turn North->North = straight", turn(0) == "straight")
        chk("turn North->SE150° = sharp-right", turn(150) == "sharp-right")
        // Fixed geometry (checks the original bug): bearing/turnAngle, positive = turn right
        let o = CLLocationCoordinate2D(latitude: 10.0, longitude: 106.0)
        let eastOfO = NavGeo.offset(o, bearing: 90, meters: 100), northOfO = NavGeo.offset(o, bearing: 0, meters: 100), westOfO = NavGeo.offset(o, bearing: 270, meters: 100)
        chk("bearing North/East/West", abs(NavGeo.bearing(o, northOfO) - 0) < 0.5 && abs(NavGeo.bearing(o, eastOfO) - 90) < 0.5 && abs(NavGeo.bearing(o, westOfO) - 270) < 0.5)
        chk("turnAngle North->East = +90", abs(NavGeo.turnAngle(from: 0, to: 90) - 90) < 1e-9)
        chk("turnAngle North->West = -90", abs(NavGeo.turnAngle(from: 0, to: 270) + 90) < 1e-9)
        chk("turnAngle West->North = +90 (across the 360 wrap)", abs(NavGeo.turnAngle(from: 270, to: 0) - 90) < 1e-9 && abs(NavGeo.turnAngle(from: 10, to: 350) + 20) < 1e-9)
        func polyAngle(_ out: Double) -> Double {
            let b = NavGeo.offset(o, bearing: 0, meters: 100)
            return Polyline([o, b, NavGeo.offset(b, bearing: out, meters: 100)]).turnAngle(at: 100) ?? .nan
        }
        chk("Polyline.turnAngle North->East = +90, North->West = -90", abs(polyAngle(90) - 90) < 1 && abs(polyAngle(270) + 90) < 1)
        // textManeuver: the text decides the direction
        let tm: [(String, String?)] = [
            ("Rẽ trái vào Nguyễn Văn Bảo", "left"), ("Rẽ phải vào Phạm Văn Đồng", "right"), // vi-keyword
            ("Chếch sang trái vào Võ Văn Kiệt", "slight-left"), ("Giữ bên phải", "slight-right"), // vi-keyword
            ("Rẽ ngoặt sang trái", "sharp-left"), ("Rẽ gắt sang phải vào X", "sharp-right"), // vi-keyword
            ("Quay đầu", "uturn"), ("Vào vòng xoay, đi theo lối ra thứ 2", "roundabout"), // vi-keyword
            ("Rẽ trái vào Đường Bên Phải", "left"), ("Đi thẳng vào Đường Bên Trái", "straight"), // vi-keyword
            ("Vào Đường Bên Phải", nil), ("Rẽ phải vào Vòng Xoay Dân Chủ", "right"), // vi-keyword
            ("Turn right onto Main St", "right"), ("Turn left onto Right St", "left"),
            ("Bear left onto Oak Ave", "slight-left"), ("Make a sharp right onto X", "sharp-right"),
            ("Turn slightly left", "slight-left"), ("Make a U-turn onto Main", "uturn"),
            ("At the roundabout, take the 2nd exit onto X", "roundabout"),
            ("Đi thẳng", "straight"), ("Tiếp tục đi", "straight"), ("Continue onto Left Rd", "straight"), // vi-keyword
            ("Head north on Main St", "straight"), ("Đi về hướng bắc trên Đường Phải", nil), ("", nil), // vi-keyword
            // English sentences (MapKit with an English device language)
            ("Turn right", "right"), ("Turn left", "left"), ("Turn sharp left onto X", "sharp-left"),
            ("Keep right at the fork", "slight-right"), ("Slight right onto Y", "slight-right"), ("Continue straight", "straight"),
            ("Enter the roundabout and take the 3rd exit", "roundabout"), ("Turn around when possible", "uturn"),
        ]
        var tmBad: [String] = []
        for (txt, want) in tm where NavGeo.textManeuver(txt) != want { tmBad.append("\(txt) -> \(NavGeo.textManeuver(txt) ?? "nil")") }
        chk("textManeuver \(tm.count) cases" + (tmBad.isEmpty ? "" : " FAIL: " + tmBad.joined(separator: "; ")), tmBad.isEmpty)
        chk("side(of:)", NavGeo.side(of: "slight-left") == -1 && NavGeo.side(of: "right") == 1 && NavGeo.side(of: "uturn") == nil && NavGeo.side(of: "straight") == nil)
        chk("keywords", NavGeo.keywordManeuver("Vào vòng xuyến, đi theo lối ra thứ 2") == "roundabout" // vi-keyword
            && NavGeo.keywordManeuver("Make a U-turn") == "uturn" && NavGeo.keywordManeuver("Quay đầu xe") == "uturn" // vi-keyword
            && NavGeo.keywordManeuver("Bùng binh Ngã Sáu") == "roundabout" && NavGeo.keywordManeuver("Rẽ phải") == nil) // vi-keyword
        chk("exit number", NavGeo.exitNumber("Vào vòng xuyến, đi theo lối ra thứ 2") == 2 // vi-keyword
            && NavGeo.exitNumber("Đi theo lối ra thứ ba") == 3 && NavGeo.exitNumber("lối ra thứ nhất") == 1 // vi-keyword
            && NavGeo.exitNumber("Take the 3rd exit") == 3 && NavGeo.exitNumber("take the second exit") == 2
            && NavGeo.exitNumber("Rẽ phải") == nil) // vi-keyword
        chk("road/txt", NavGeo.extractRoad("Rẽ phải vào Nguyễn Huệ.") == "Nguyễn Huệ" // vi-keyword
            && NavGeo.extractRoad("Turn left onto Main St") == "Main St" && NavGeo.extractRoad("Đi thẳng") == "" // vi-keyword
            && NavGeo.truncate(String(repeating: "abcd ", count: 30), 60).count <= 60)
        chk("English keywords + exit", NavGeo.keywordManeuver("Enter the roundabout") == "roundabout" 
            && NavGeo.keywordManeuver("Turn around") == "uturn" && NavGeo.exitNumber("Take exit 2 at the roundabout") == 2
            && NavGeo.exitNumber("Enter the roundabout and take the 4th exit") == 4 && NavGeo.exitNumber("Turn right") == nil)
        let pl = Polyline([CLLocationCoordinate2D(latitude: 10, longitude: 106), NavGeo.offset(CLLocationCoordinate2D(latitude: 10, longitude: 106), bearing: 0, meters: 200)])
        let pr = pl.project(NavGeo.offset(pl.coordinate(at: 80), bearing: 90, meters: 30), segments: 0, 0)
        chk("projection onto the route", pr != nil && abs(pr!.along - 80) < 1 && abs(pr!.lateral - 30) < 1)
        // Destination link (DestinationLink.parse, no network needed)
        func lk(_ u: String) -> ParsedLink { DestinationLink.parse(URL(string: u)!) }
        func at(_ p: ParsedLink, _ la: Double, _ lo: Double) -> Bool {
            guard let c = p.coordinate else { return false }
            return abs(c.latitude - la) < 1e-6 && abs(c.longitude - lo) < 1e-6
        }
        let gLong = lk("https://www.google.com/maps/place/Nh%C3%A0+h%C3%A0ng+B%E1%BA%BFn+Th%C3%A0nh/@10.7725,106.6980,17z/data=!3m1!4b1!4m6!3m5!1s0x31752f3a:0xabc!8m2!3d10.7721234!4d106.6989876!16s%2Fg%2F11abc?entry=ttu")
        chk("long Google link: !3d!4d beats @, name from /place/", at(gLong, 10.7721234, 106.6989876) && gLong.name == "Nhà hàng Bến Thành" && gLong.vendor == .google && !gLong.isShort) // vi-keyword
        chk("Google link with @ only", at(lk("https://www.google.com/maps/@10.7725,106.6980,17z"), 10.7725, 106.6980))
        chk("Google place link + @ (no !3d)", at(lk("https://www.google.com/maps/place/Ch%E1%BB%A3+L%E1%BB%9Bn/@10.7506,106.6616,15z"), 10.7506, 106.6616)
            && lk("https://www.google.com/maps/place/Ch%E1%BB%A3+L%E1%BB%9Bn/@10.7506,106.6616,15z").name == "Chợ Lớn") // vi-keyword
        chk("Google link with negative coordinates", at(lk("https://www.google.com/maps/place/Sydney/data=!4m2!3d-33.8688!4d151.2093"), -33.8688, 151.2093))
        chk("link Google q=lat,lng", at(lk("https://maps.google.com/?q=10.77,106.69"), 10.77, 106.69))
        chk("link Google query=%2C", at(lk("https://www.google.com/maps/search/?api=1&query=10.77%2C106.69"), 10.77, 106.69))
        chk("link Google destination=", at(lk("https://www.google.com/maps/dir/?api=1&destination=10.77,106.69&travelmode=driving"), 10.77, 106.69))
        chk("Google link q=name (no coordinates)", { let p = lk("https://www.google.com/maps?q=Cafe+Ph%C6%B0%E1%BB%A3ng"); return p.coordinate == nil && p.name == "Cafe Phượng" }()) // vi-keyword
        chk("Google link dir: does not take @ as the destination", { let p = lk("https://www.google.com/maps/dir/Nh%C3%A0+A/Ch%E1%BB%A3+B%E1%BA%BFn+Th%C3%A0nh/@10.77,106.69,14z"); return p.coordinate == nil && p.name == "Chợ Bến Thành" }()) // vi-keyword
        chk("short Google link", lk("https://maps.app.goo.gl/AbCdEf123").isShort && lk("https://goo.gl/maps/AbCdEf").isShort
            && !lk("https://www.google.com/maps/@10.7,106.6,15z").isShort)
        chk("Apple link ll + q", { let p = lk("https://maps.apple.com/?ll=10.77,106.69&q=Caf%C3%A9+A"); return at(p, 10.77, 106.69) && p.name == "Café A" && p.vendor == .apple }()) // vi-keyword
        chk("Apple link place coordinate + name", { let p = lk("https://maps.apple.com/place?coordinate=10.7721,106.6989&name=B%E1%BA%BFn%20Th%C3%A0nh&address=1+Le+Loi"); return at(p, 10.7721, 106.6989) && p.name == "Bến Thành" && p.address == "1 Le Loi" }()) // vi-keyword
        chk("Apple link address (no coordinates)", { let p = lk("https://maps.apple.com/?address=1+L%C3%AA+L%E1%BB%A3i,+Qu%E1%BA%ADn+1"); return p.coordinate == nil && p.address == "1 Lê Lợi, Quận 1" }()) // vi-keyword
        chk("Apple link daddr coordinates / text", at(lk("https://maps.apple.com/?daddr=10.77,106.69&dirflg=d"), 10.77, 106.69)
            && lk("https://maps.apple.com/?daddr=Ben+Thanh").address == "Ben Thanh")
        chk("short Apple link", lk("https://maps.apple/p/AbC123").isShort && lk("https://maps.apple.com/p/AbC123").isShort && !lk("https://maps.apple.com/?ll=1,2").isShort)
        chk("link geo:", at(lk("geo:10.77,106.69?q=Cafe"), 10.77, 106.69) && lk("geo:10.77,106.69").vendor == .geo)
        chk("link with an unknown host is rejected", lk("https://example.com/maps?ll=10.77,106.69").vendor == nil && lk("https://evil.google.com.example.org/maps/@1,2,3z").vendor == nil
            && lk("https://www.google.com/search?q=10.7,106.6").vendor == nil)
        chk("out-of-range / (0,0) coordinates are dropped", lk("https://maps.google.com/?q=95.0,106.0").coordinate == nil && lk("https://maps.google.com/?q=0,0").coordinate == nil)
        chk("shared text with extra words", DestinationLink.firstURL(in: "Quán Cà Phê A\n12 Lê Lợi\nhttps://maps.app.goo.gl/AbCdEf123?g_st=ic\n")?.host == "maps.app.goo.gl" // vi-keyword
            && DestinationLink.nameLine(in: "Quán Cà Phê A\n12 Lê Lợi\nhttps://maps.app.goo.gl/AbCdEf123") == "Quán Cà Phê A" // vi-keyword
            && DestinationLink.firstURL(in: "chỉ chữ, không có link") == nil) // vi-keyword
        chk("URL with raw Vietnamese text", DestinationLink.firstURL(in: "https://maps.apple.com/?q=Bến+Thành&ll=10.77,106.69").map { at(DestinationLink.parse($0), 10.77, 106.69) } == true) // vi-keyword
        chk("consent.google.com -> continue", DestinationLink.unwrapConsent(URL(string: "https://consent.google.com/ml?continue=https://www.google.com/maps/place/X/@1.5,2.5,17z&gl=VN")!)?.host == "www.google.com"
            && DestinationLink.unwrapConsent(URL(string: "https://www.google.com/maps")!) == nil)
        chk("hosts allowed for fetch", DestinationLink.fetchAllowed(URL(string: "https://maps.app.goo.gl/x")!) && DestinationLink.fetchAllowed(URL(string: "https://www.google.com.vn/maps/x")!)
            && !DestinationLink.fetchAllowed(URL(string: "https://example.com/x")!) && !DestinationLink.fetchAllowed(URL(string: "https://google.com.evil.io/x")!))
        chk("bandnav://go?url=", DestinationLink.linkFromAppURL(URL(string: "bandnav://go?url=https%3A%2F%2Fmaps.app.goo.gl%2FAbC%3Fg_st%3Dic")!) == "https://maps.app.goo.gl/AbC?g_st=ic"
            && DestinationLink.linkFromAppURL(URL(string: "bandnav://go?text=10.77%2C106.69")!) == "10.77,106.69"
            && DestinationLink.linkFromAppURL(URL(string: "bandnav://other?url=x")!) == nil && DestinationLink.linkFromAppURL(URL(string: "https://x.com/go?url=y")!) == nil)
        // Install rpk: hashes, zip, MASS packaging, window, PB
        chk("crc32(\"123456789\") = 0xCBF43926", CRC32.checksum(Data("123456789".utf8)) == 0xCBF4_3926 && CRC32.checksum(Data()) == 0)
        chk("md5(\"\") and md5(\"abc\")", Digest5.md5(Data()).hexString == "d41d8cd98f00b204e9800998ecf8427e"  // test-vector: RFC 1321
            && Digest5.md5(Data("abc".utf8)).hexString == "900150983cd24fb0d6963f7d28e17f72")  // test-vector: RFC 1321
        let zipDeflate = Data(base64Encoded: RpkTestData.deflateZip)!, zipStored = Data(base64Encoded: RpkTestData.storedZip)!
        let inf1 = try? RpkReader.inspect(zipDeflate), inf2 = try? RpkReader.inspect(zipStored)
        chk("zip Deflate -> manifest", inf1 == RpkInfo(package: "com.example.demo", versionName: "1.2.3", versionCode: 45, size: zipDeflate.count))
        chk("zip Stored -> manifest", inf2 == RpkInfo(package: "com.example.stored", versionName: "0.1", versionCode: 7, size: zipStored.count))
        var badStored = zipStored
        if let r = badStored.range(of: Data("com.example.stored".utf8)) { badStored[r.lowerBound] ^= 0x01 }   // modify the content -> CRC mismatch
        let truncated = [0, 10, 22, 30, 60, zipDeflate.count - 30, zipDeflate.count - 1].allSatisfy { (try? RpkReader.inspect(Data(zipDeflate.prefix($0)))) == nil }
        chk("corrupt/truncated/non-zip: reports an error, no crash", (try? RpkReader.inspect(badStored)) == nil && truncated
            && (try? RpkReader.inspect(Data("not a zip".utf8))) == nil)
        let file = Data((0..<50).map { UInt8($0) }), md = Digest5.md5(file)
        let pkt = MassPacket.build(file: file, md5: md)
        chk("MASS packet: structure + CRC", pkt.count == 1 + 1 + 16 + 4 + 50 + 4 && pkt[0] == 0 && pkt[1] == 64 && pkt.sub(2, 16) == md
            && pkt.sub(18, 4) == Data([50, 0, 0, 0]) && pkt.sub(22, 50) == file
            && pkt.sub(72, 4) == MassPacket.le32(CRC32.checksum(pkt.prefix(72))))
        let resumed = MassPacket.build(file: file, md5: md, from: 20)
        chk("MASS packet resumes from byte 20", resumed.sub(18, 4) == Data([30, 0, 0, 0]) && resumed.sub(22, 30) == file.suffix(30) && resumed.sub(2, 16) == md)
        let frs = (try? MassPacket.fragments(of: pkt, slice: 16)) ?? []
        chk("slice 16 fragmenting: total/order/first bytes", frs.count == 8 && frs.allSatisfy { $0.count <= 16 && $0[0] == 2 && $0[1] == 1 }
            && frs.enumerated().allSatisfy { i, f in f.sub(2, 2) == Data([8, 0]) && f.sub(4, 2) == Data([UInt8(i + 1), 0]) }
            && frs[0].sub(6, 10) == pkt.prefix(10) && frs.reduce(Data()) { $0 + $1.dropFirst(6) } == pkt
            && (try? MassPacket.fragments(of: pkt, slice: 6)) == nil)
        chk("resolveSlice", MassPacket.resolveSlice(mass: 1024, install: 2048) == 1024 && MassPacket.resolveSlice(mass: 0, install: 2048) == 2048
            && MassPacket.resolveSlice(mass: nil, install: nil) == 4096 && MassPacket.resolveSlice(mass: 0, install: 0) == 4096)
        let pi = PB.decode(Cmd.prepareInstall(package: "com.x.y", versionCode: 114514, size: 70000))
        let pir = PB.firstData(pi, 22).map(PB.decode).flatMap { PB.firstData($0, 2) }.map(PB.decode)
        chk("Cmd.prepareInstall (20/1)", PB.firstInt(pi, 1) == 20 && PB.firstInt(pi, 2) == 1 && pir.flatMap { PB.firstData($0, 1) } == Data("com.x.y".utf8)
            && pir.flatMap { PB.firstInt($0, 2) } == 114514 && pir.flatMap { PB.firstInt($0, 3) } == 70000)
        let mp = PB.decode(Cmd.massPrepare(dataType: 64, md5: md, length: 70000))
        let mpr = PB.firstData(mp, 24).map(PB.decode).flatMap { PB.firstData($0, 1) }.map(PB.decode)
        chk("Cmd.massPrepare (22/0)", PB.firstInt(mp, 1) == 22 && PB.firstInt(mp, 2) == 0 && mpr.flatMap { PB.firstInt($0, 1) } == 64
            && mpr.flatMap { PB.firstData($0, 2) } == md && mpr.flatMap { PB.firstInt($0, 3) } == 70000)
        // band responses (built from the proto, then read back)
        let rsp = PB.fVarint(1, 20) + PB.fVarint(2, 1) + PB.fBytes(22, PB.fBytes(3, PB.fVarint(1, 0) + PB.fVarint(2, 2048)))
        let mrsp = PB.fVarint(1, 22) + PB.fVarint(2, 0) + PB.fBytes(24, PB.fBytes(2, PB.fBytes(1, md) + PB.fVarint(2, 0) + PB.fVarint(4, 100) + PB.fVarint(5, 1024)))
        let rres = PB.fVarint(1, 20) + PB.fVarint(2, 2) + PB.fBytes(22, PB.fBytes(4, PB.fVarint(1, 1) + PB.fString(2, "com.x.y")))
        chk("read 20/1, 22/0, 20/2", InstallMsg.installResponse(PB.decode(rsp)) == InstallMsg.Response(status: 0, slice: 2048)
            && InstallMsg.massPrepare(PB.decode(mrsp)) == InstallMsg.MassPrep(dataID: md, status: 0, compress: nil, remained: 100, slice: 1024)
            && InstallMsg.installResult(PB.decode(rres)) == InstallMsg.Result(code: 1, package: "com.x.y", versionCode: nil)
            && InstallMsg.installResponse(PB.decode(Cmd.cmd20(1, Data()))) == nil)
        chk("PrepareStatus name + hint", InstallMsg.statusName(5) == "DOWNGRADE" && InstallMsg.statusMessage(5).1?.contains("version_code") == true
            && InstallMsg.statusMessage(2).1?.contains("version_code") == true && InstallMsg.statusMessage(1).0 == "Band busy")
        // Mass send window: stop-and-wait, cumulative ACK, AstroBox-style NAK, ACK deadline counted from the end of the write
        let tt = Date(timeIntervalSince1970: 5000)
        func win(_ n: Int, _ seqs: [UInt8], written: Bool = false) -> TxWindow {
            var w = TxWindow(size: n)
            for (i, s) in seqs.enumerated() { w.sent(part: i, seq: s, frame: Data([s]), bytes: 10, at: tt); if written { w.markWritten(seq: s, at: tt) } }
            return w
        }
        var w1 = win(1, [6])
        chk("window 1: when full nothing more is sent; ACK(>=seq) acknowledges, old ACK ignored", !w1.canSend() && w1.outstanding == 1 && w1.ack(5).isEmpty && w1.ack(6).count == 1 && w1.canSend() && w1.ackedParts == 1)
        var w3 = win(3, [254, 255, 0])
        chk("cumulative ACK across the 255->0 wrap (window 3)", !w3.canSend() && w3.ack(250).isEmpty && w3.ack(255).count == 2 && w3.outstanding == 1 && w3.canSend() && w3.ackedBytes == 20 && w3.ack(0).count == 1 && w3.outstanding == 0)
        var wnak = win(1, [6], written: true)
        let r7 = wnak.nak(7, now: tt.addingTimeInterval(1), holdoff: 4)
        chk("NAK(7) acknowledges frame 6, nothing resent", r7.confirmed.map(\.seq) == [6] && r7.resend.isEmpty && wnak.outstanding == 0 && wnak.ackedParts == 1)
        var wr = win(1, [6], written: true)
        let n1 = wr.nak(6, now: tt.addingTimeInterval(1), holdoff: 4)
        chk("NAK(6) when 6 is fully written: resend 6 (attempt 1)", n1.resend.map(\.seq) == [6] && n1.confirmed.isEmpty && wr.items[0].resends == 1 && wr.items[0].writtenAt == nil)
        let n2 = wr.nak(6, now: tt.addingTimeInterval(2), holdoff: 4)
        chk("NAK(6) when 6 is not fully written again: no duplicate send", n2.resend.isEmpty && n2.note?.contains("not fully written yet") == true)
        wr.markWritten(seq: 6, at: tt.addingTimeInterval(2))
        let n3 = wr.nak(6, now: tt.addingTimeInterval(3), holdoff: 4)
        chk("repeated NAK of the same seq within the holdoff (send_timeout/4) is dropped", n3.resend.isEmpty && n3.note?.contains("holdoff") == true)
        let n4 = wr.nak(6, now: tt.addingTimeInterval(6), holdoff: 4)
        chk("after the holdoff it resends (attempt 2)", n4.resend.count == 1 && wr.items[0].resends == 2)
        var wx = win(1, [6], written: true)
        var okResends = 0, exhausted = false
        for k in 0..<6 {
            let r = wx.nak(6, now: tt.addingTimeInterval(Double(10 * (k + 1))), holdoff: 4)
            if !r.resend.isEmpty { okResends += 1; wx.markWritten(seq: 6, at: tt.addingTimeInterval(Double(10 * (k + 1)))) }
            if r.exhausted { exhausted = true; break }
        }
        chk("at most 3 resends, then reports exhaustion", okResends == 3 && exhausted)
        var wm = win(3, [10, 11, 12], written: true)
        let m = wm.nak(11, now: tt.addingTimeInterval(1), holdoff: 4)
        chk("NAK(11) window 3: acknowledges 10, resends 11 and 12", m.confirmed.map(\.seq) == [10] && m.resend.map(\.seq) == [11, 12] && wm.ackedParts == 1)
        // ACK deadline counted from the end of the write
        var wt = win(1, [10])
        chk("not fully written means no ACK deadline yet (even when queued for long)", { if case .none = wt.checkExpiry(now: tt.addingTimeInterval(10), ackTimeout: 4) { return true }; return false }())
        var wt2 = win(1, [10])
        chk("not fully written: stuck over 30 s then resend", { if case .resend(let r) = wt2.checkExpiry(now: tt.addingTimeInterval(31), ackTimeout: 4) { return r.map(\.seq) == [10] }; return false }())
        wt.markWritten(seq: 10, at: tt.addingTimeInterval(10))
        chk("ACK deadline of 4 s counted from the end of the write", { if case .none = wt.checkExpiry(now: tt.addingTimeInterval(13), ackTimeout: 4) { return true }; return false }()
            && { if case .resend(let r) = wt.checkExpiry(now: tt.addingTimeInterval(14.5), ackTimeout: 4) { return r.map(\.seq) == [10] && wt.items[0].writtenAt == nil && wt.items[0].resends == 1 }; return false }())
        var rs = 1, gone = false
        for k in 0..<6 {
            let now = tt.addingTimeInterval(20 + Double(k) * 10)
            wt.markWritten(seq: 10, at: now)
            switch wt.checkExpiry(now: now.addingTimeInterval(5), ackTimeout: 4) {
            case .resend: rs += 1
            case .exhausted(let it): gone = it.seq == 10
            case .none: break
            }
            if gone { break }
        }
        chk("expired: resends at most 3 times, then reports session mismatch (exhausted)", rs == 3 && gone && wt.items[0].resends == 3)
        // shared Pb + Mass queue (reliable L1)
        var wp = TxWindow(pbSize: 2, massSize: 1, capacity: 3)
        for q in 0..<4 { wp.submit(channel: .pb, seq: UInt8(q), frame: Data([UInt8(q)]), bytes: 5, at: tt) }
        let adm1 = wp.admit(now: tt)
        chk("Pb window 2: 4 frames queued -> 2 in the window, 2 waiting (none dropped)", adm1.map(\.seq) == [0, 1] && wp.pending.map(\.seq) == [2, 3] && wp.backlog == 4)
        chk("ACK(0) acknowledges frame 0 and admits frame 2, in order", wp.ack(0).map(\.seq) == [0] && wp.admit(now: tt).map(\.seq) == [2] && wp.items.map(\.seq) == [1, 2] && wp.pending.map(\.seq) == [3])
        chk("Pb ACK is not counted in Mass ackedParts/ackedBytes", wp.ackedParts == 0 && wp.ackedBytes == 0)
        var wc = TxWindow(pbSize: 5, massSize: 5, capacity: 3)
        for q in 0..<5 { wc.submit(channel: .pb, seq: UInt8(q), frame: Data(), bytes: 1, at: tt) }
        chk("never exceeds the band's tx_win (capacity 3 even when window 5 is chosen)", wc.admit(now: tt).count == 3 && wc.limit(for: .pb) == 3)
        var wm2 = TxWindow(pbSize: 2, massSize: 1, capacity: 3)
        wm2.submit(channel: .mass, part: 0, seq: 20, frame: Data(), bytes: 100, at: tt)
        wm2.submit(channel: .mass, part: 1, seq: 21, frame: Data(), bytes: 100, at: tt)
        wm2.submit(channel: .pb, seq: 22, frame: Data(), bytes: 5, at: tt)
        chk("Mass window 1: fragment 2 also waits for the Pb frame behind it (keeps seq order)", wm2.admit(now: tt).map(\.seq) == [20] && wm2.massOutstanding == 2 && wm2.pending.map(\.seq) == [21, 22])
        chk("Mass ACK adds ackedParts/ackedBytes; fragment 2 and the Pb frame behind it enter the window", wm2.ack(20).count == 1 && wm2.ackedParts == 1 && wm2.ackedBytes == 100 && wm2.admit(now: tt).map(\.seq) == [21, 22])
        // Pb: NAK + holdoff + resend; cumulative ACK of 2 Pb frames
        var wpn = TxWindow(pbSize: 2, massSize: 1, capacity: 3)
        wpn.submit(channel: .pb, seq: 72, frame: Data([1]), bytes: 5, at: tt); wpn.submit(channel: .pb, seq: 73, frame: Data([2]), bytes: 5, at: tt)
        _ = wpn.admit(now: tt); wpn.markWritten(seq: 72, at: tt); wpn.markWritten(seq: 73, at: tt)
        let pn1 = wpn.nak(72, now: tt.addingTimeInterval(1), holdoff: 4)
        chk("Pb: NAK(72) -> resend 72 and 73 (attempt 1), channel Pb", pn1.resend.map(\.seq) == [72, 73] && pn1.resend.allSatisfy { $0.channel == .pb && $0.resends == 1 })
        wpn.markWritten(seq: 72, at: tt.addingTimeInterval(1)); wpn.markWritten(seq: 73, at: tt.addingTimeInterval(1))
        chk("Pb: repeated NAK(72) within the holdoff is dropped; after the holdoff it resends (attempt 2)", wpn.nak(72, now: tt.addingTimeInterval(2), holdoff: 4).resend.isEmpty
            && wpn.nak(72, now: tt.addingTimeInterval(6), holdoff: 4).resend.map(\.resends) == [2, 2])
        chk("Pb: cumulative ACK(73) acknowledges both 72 and 73", wpn.ack(73).map(\.seq) == [72, 73] && wpn.outstanding == 0)
        // expiry with window 2: resends every frame already written; after 3 attempts -> exhausted -> reset returns every frame to report the error
        var we = TxWindow(pbSize: 2, massSize: 1, capacity: 3)
        we.submit(channel: .pb, seq: 5, frame: Data(), bytes: 1, at: tt); we.submit(channel: .pb, seq: 6, frame: Data(), bytes: 1, at: tt); we.submit(channel: .pb, seq: 7, frame: Data(), bytes: 1, at: tt)
        _ = we.admit(now: tt); we.markWritten(seq: 5, at: tt); we.markWritten(seq: 6, at: tt)
        var firstResend: [UInt8] = []
        var exhaustedSeq: UInt8?
        for k in 0..<4 {
            let now = tt.addingTimeInterval(10 + Double(k) * 10)
            switch we.checkExpiry(now: now, ackTimeout: 4) {
            case .resend(let r): if k == 0 { firstResend = r.map(\.seq) }; for it in r { we.markWritten(seq: it.seq, at: now) }
            case .exhausted(let it): exhaustedSeq = it.seq
            case .none: break
            }
        }
        chk("ACK expiry (window 2): resends both 5 and 6; after 3 attempts reports session mismatch", firstResend == [5, 6] && exhaustedSeq == 5)
        chk("reset returns every frame (window + queue) to report the error, then is empty", we.reset().map(\.seq) == [5, 6, 7] && we.backlog == 0 && we.pending.isEmpty)
        chk("InstallProgress.text", InstallProgress(phase: .sending, fraction: 0.37, kbps: 12.34).text.replacingOccurrences(of: ",", with: ".") == "Sending 37% · 12.3 KB/s"
            && InstallProgress(phase: .done).text == "Installed" && InstallProgress(phase: .busy).text == "Band busy")
        // Share Extension -> main app
        let shareText = "Quán Cà Phê A\n12 Lê Lợi & Bến Thành\nhttps://maps.app.goo.gl/AbC?g_st=ic&x=1+2" // vi-keyword
        chk("ShareHandoff.goURL round-trip", ShareHandoff.goURL(text: shareText).flatMap { DestinationLink.linkFromAppURL($0) } == shareText
            && ShareHandoff.goURL(text: shareText).map { DestinationLink.queryItems($0).contains { $0.0 == "src" && $0.1 == "share" } } == true)
        chk("ShareHandoff.focusURL carries no link", ShareHandoff.focusURL.flatMap { DestinationLink.linkFromAppURL($0) } == nil && ShareHandoff.focusURL?.host == "share")
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        chk("ShareHandoff 10-minute expiry", ShareHandoff.parse(["text": "x", "savedAt": t0.timeIntervalSince1970], now: t0.addingTimeInterval(599)) == "x"
            && ShareHandoff.parse(["text": "x", "savedAt": t0.timeIntervalSince1970], now: t0.addingTimeInterval(601)) == nil
            && ShareHandoff.parse(["text": "  ", "savedAt": t0.timeIntervalSince1970], now: t0) == nil
            && ShareHandoff.parse(["savedAt": t0.timeIntervalSince1970], now: t0) == nil)
        chk("ShareHandoff.groupID", ShareHandoff.groupID.hasPrefix("group.") && !ShareHandoff.groupID.hasSuffix(".share"))
        chk("bare coordinates", DestinationLink.parseLatLng(" 10.77 , 106.69 ") != nil && DestinationLink.parseLatLng("10.77") == nil && DestinationLink.parseLatLng("abc,def") == nil)
        chk("sessionFrame", Frame.make(Frame.SESSION, 0, Cmd.sessionConfigBody).hexString == "a5a5020016001d4d0101030001000002020000fc03020020000402001027")  // test-vector: public frame constant
        chk("ackFrame", Frame.make(Frame.ACK, 7).hexString == "a5a5010700000000")
        // CTR round trip: decoding must return the original
        let msg = Data("xin chao".utf8)
        chk("ctrRoundtrip", AES.ctr(key: dec, data: AES.ctr(key: dec, data: msg)) == msg)
        r += imageLab()
        r += mapFrame()
        r += routeBuild()
        return r
    }
}

/// Test data for SelfTest (a small zip created with Python zipfile: manifest.json + one extra entry).
enum RpkTestData {
    static let deflateZip = "UEsDBBQAAAAIALKekl2ma8t+BgAAAMgAAAARAAAATUVUQS1JTkYvbm90ZS50eHSrqBgeAABQSwMEFAAAAAgAsp6SXTcEd/VWAAAAcwAAAA0AAABtYW5pZmVzdC5qc29uq1YqSEzOTkxPVbJSUErOz9VLrUjMLchJ1UtJzc1X0lFQykvMBcu5QPllqUXFmfl5flBhQz0jPWMkcef8FJC4iSlQKDczLyAnsSQtvyg3DCILlDGsBQBQSwECFAMUAAAACACynpJdpmvLfgYAAADIAAAAEQAAAAAAAAAAAAAAgAEAAAAATUVUQS1JTkYvbm90ZS50eHRQSwECFAMUAAAACACynpJdNwR39VYAAABzAAAADQAAAAAAAAAAAAAAgAE1AAAAbWFuaWZlc3QuanNvblBLBQYAAAAAAgACAHoAAAC2AAAAAAA="
    static let storedZip = "UEsDBBQAAAAAALKekl0VJtv7AQAAAAEAAAARAAAATUVUQS1JTkYvbm90ZS50eHR5UEsDBBQAAAAAALKekl2N9NRdSwAAAEsAAAANAAAAbWFuaWZlc3QuanNvbnsicGFja2FnZSI6ICJjb20uZXhhbXBsZS5zdG9yZWQiLCAidmVyc2lvbk5hbWUiOiAiMC4xIiwgInZlcnNpb25Db2RlIjogIjcifVBLAQIUAxQAAAAAALKekl0VJtv7AQAAAAEAAAARAAAAAAAAAAAAAACAAQAAAABNRVRBLUlORi9ub3RlLnR4dFBLAQIUAxQAAAAAALKekl2N9NRdSwAAAEsAAAANAAAAAAAAAAAAAACAATAAAABtYW5pZmVzdC5qc29uUEsFBgAAAAACAAIAegAAAKYAAAAAAA=="
}
