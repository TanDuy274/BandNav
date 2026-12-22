// MapImageProtocol.swift — the PURE part (no MapKit/CoreBluetooth) of the "map image on the band" LAB, so SelfTest can check it on a Mac.
// Protocol: docs/nav-protocol.md, section "img (experimental)".
//   iPhone -> band: {"t":"img","v":1,"id":N,"n":total chunks,"i":0..n-1,"fmt":"jpg"|"png","w":..,"h":..,["use":"map",]"d":"<base64>"}
//   band -> iPhone: {"t":"imgack","id":N,"i":k} | {"t":"imgok","id":N,"ms":..,"bytes":..} | {"t":"imgerr","id":N,"step":"decode|write|show","code":..,"msg":".."}
import Foundation

enum ImgFormat: String, CaseIterable {
    case jpg, png
}

/// One encoding to try: format + JPEG quality (png ignores quality).
struct ImgEncoding: Hashable {
    let format: ImgFormat
    let quality: Double
    var label: String { format == .png ? "png" : "jpg \(String(format: "%.1f", quality))" }
    static let all = [ImgEncoding(format: .jpg, quality: 0.5), ImgEncoding(format: .jpg, quality: 0.7), ImgEncoding(format: .png, quality: 1)]
}

enum ImgChunking {
    /// Splits a base64 string into chunks of `size` characters (size is a multiple of 4 so each chunk decodes on its own).
    static func split(base64: String, size: Int) -> [String] {
        precondition(size > 0 && size % 4 == 0, "base64 chunk size must be a multiple of 4")
        guard !base64.isEmpty else { return [] }
        var out: [String] = []
        var idx = base64.startIndex
        while idx < base64.endIndex {
            let end = base64.index(idx, offsetBy: size, limitedBy: base64.endIndex) ?? base64.endIndex
            out.append(String(base64[idx..<end]))
            idx = end
        }
        return out
    }

    /// Joins back: decodes EACH chunk then concatenates the bytes (exactly what the quick app does). nil if any chunk is broken.
    static func join(_ parts: [String]) -> Data? {
        var out = Data()
        for p in parts {
            guard let d = Data(base64Encoded: p) else { return nil }
            out.append(d)
        }
        return out
    }

    /// The img message (does not use JSONSerialization, to keep key order and not escape the "/" of base64).
    /// `use`: nil = the LAB test image (debug page); "map" = a map frame for the navigation page (no page switch, only the image is updated).
    /// `pipeline` (field `p:1`): chunks are sent back to back without waiting for imgack; the band only returns imgok/imgerr.
    /// `stress` + `sn`: stress-test type ("U"|"R"|"S"|"N") and frame count (only the "Stress test" lab, read by the debug page).
    /// `anchor` (map background image, prompt 37): writes `clat, clng, rx, ry, brg, mpp` into EVERY chunk (the band only needs to read chunk 0).
    static func message(id: Int, n: Int, i: Int, fmt: ImgFormat, w: Int, h: Int, d: String, use: String? = nil,
                        pipeline: Bool = false, stress: String? = nil, sn: Int? = nil, anchor: MapAnchor? = nil) -> String {
        var extra = use.map { ",\"use\":\"\($0)\"" } ?? ""
        if pipeline { extra += ",\"p\":1" }
        if let a = anchor {
            extra += String(format: ",\"clat\":%.6f,\"clng\":%.6f,\"rx\":%d,\"ry\":%d,\"brg\":%.1f,\"mpp\":%.3f", a.clat, a.clng, a.rx, a.ry, MapAnchorMath.norm((MapAnchorMath.norm(a.brg) * 10).rounded() / 10), a.mpp)
        }
        if let s = stress { extra += ",\"stress\":\"\(s)\",\"sn\":\(sn ?? 0)" }
        return "{\"t\":\"img\",\"v\":1,\"id\":\(id),\"n\":\(n),\"i\":\(i),\"fmt\":\"\(fmt.rawValue)\",\"w\":\(w),\"h\":\(h)\(extra),\"d\":\"\(d)\"}"
    }
}

/// Messages the band sends back to the image LAB.
enum ImgReply: Equatable {
    case ack(id: Int, i: Int)
    /// files / fbytes: number of files and total bytes in internal://files/ attached by the debug page (Stress test lab); -1 if absent.
    case ok(id: Int, ms: Int, bytes: Int, files: Int, fbytes: Int)
    case err(id: Int, step: String, code: Int, msg: String)

    var id: Int {
        switch self {
        case .ack(let id, _), .ok(let id, _, _, _, _), .err(let id, _, _, _): return id
        }
    }

    /// nil if it is not imgack/imgok/imgerr.
    static func parse(_ text: String) -> ImgReply? {
        guard text.contains("\"img"),
              let d = text.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let t = o["t"] as? String else { return nil }
        func int(_ k: String) -> Int? { (o[k] as? NSNumber)?.intValue }
        switch t {
        case "imgack":
            guard let id = int("id"), let i = int("i") else { return nil }
            return .ack(id: id, i: i)
        case "imgok":
            guard let id = int("id") else { return nil }
            return .ok(id: id, ms: int("ms") ?? -1, bytes: int("bytes") ?? -1, files: int("files") ?? -1, fbytes: int("fbytes") ?? -1)
        case "imgerr":
            guard let id = int("id") else { return nil }
            return .err(id: id, step: o["step"] as? String ?? "?", code: int("code") ?? -1, msg: o["msg"] as? String ?? "")
        default: return nil
        }
    }
}

extension SelfTest {
    /// Test cases for the map image LAB (called from SelfTest.run).
    static func imageLab() -> [String] {
        var r: [String] = []
        func chk(_ name: String, _ ok: Bool) { r.append((ok ? "OK  " : "SAI ") + name) }
        // standard base64: RFC 4648 §10
        chk("base64 RFC4648", ["": "", "f": "Zg==", "fo": "Zm8=", "foo": "Zm9v", "foob": "Zm9vYg==", "fooba": "Zm9vYmE=", "foobar": "Zm9vYmFy"]
            .allSatisfy { Data($0.key.utf8).base64EncodedString() == $0.value })
        // split/join chunks: every chunk size, every length (including ones not divisible by 3)
        var ok = true
        var seed: UInt32 = 12345
        for len in [0, 1, 2, 3, 4, 5, 100, 1023, 1024, 4099] {
            var bytes = [UInt8](); bytes.reserveCapacity(len)
            for _ in 0..<len { seed = seed &* 1664525 &+ 1013904223; bytes.append(UInt8(truncatingIfNeeded: seed >> 24)) }
            let data = Data(bytes)
            for size in [1024, 2048, 4096, 8192, 4] {
                let parts = ImgChunking.split(base64: data.base64EncodedString(), size: size)
                let want = len == 0 ? 0 : (data.base64EncodedString().count + size - 1) / size
                if parts.count != want || parts.dropLast().contains(where: { $0.count != size }) || ImgChunking.join(parts) != data { ok = false }
            }
        }
        chk("img split/join chunks", ok)
        chk("img broken chunk", ImgChunking.join(["Zm9v", "@@@@"]) == nil)
        let m = ImgChunking.message(id: 7, n: 3, i: 1, fmt: .jpg, w: 212, h: 260, d: "Zm9v/+==")
        let mo = (try? JSONSerialization.jsonObject(with: Data(m.utf8))) as? [String: Any]
        chk("img message JSON", mo?["t"] as? String == "img" && mo?["id"] as? Int == 7 && mo?["n"] as? Int == 3 && mo?["i"] as? Int == 1
            && mo?["fmt"] as? String == "jpg" && mo?["w"] as? Int == 212 && mo?["h"] as? Int == 260 && mo?["d"] as? String == "Zm9v/+==")
        chk("ImgReply ack", ImgReply.parse("{\"t\":\"imgack\",\"id\":7,\"i\":2}") == .ack(id: 7, i: 2))
        chk("ImgReply ok", ImgReply.parse("{\"t\":\"imgok\",\"id\":7,\"ms\":812,\"bytes\":9000}") == .ok(id: 7, ms: 812, bytes: 9000, files: -1, fbytes: -1))
        chk("ImgReply ok with files/fbytes", ImgReply.parse("{\"t\":\"imgok\",\"id\":7,\"ms\":812,\"bytes\":9000,\"files\":4,\"fbytes\":36000}") == .ok(id: 7, ms: 812, bytes: 9000, files: 4, fbytes: 36000))
        chk("ImgReply err", ImgReply.parse("{\"t\":\"imgerr\",\"id\":7,\"step\":\"write\",\"code\":300,\"msg\":\"io\"}") == .err(id: 7, step: "write", code: 300, msg: "io"))
        chk("ImgReply ignores other messages", ImgReply.parse("{\"t\":\"hi\"}") == nil && ImgReply.parse("{\"t\":\"imgack\",\"id\":1}") == nil && ImgReply.parse("not img json") == nil)
        return r
    }
}
