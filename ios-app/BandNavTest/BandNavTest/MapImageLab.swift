// MapImageLab.swift — a feasibility LAB: captures an Apple Maps map (MKMapSnapshotter), encodes jpg/png, splits into base64 chunks,
// sends it to the quick app stop-and-wait on imgack. NOT yet tied to the navigation page. Protocol: docs/nav-protocol.md "img (experimental)".
import Foundation
import MapKit
import UIKit

/// Stress-test types: U = a new file name per frame + two cards A/B (like the nav page); R = overwrite map_a/map_b + remove/recreate the card with if;
/// S = a new file name + one card removed/recreated with if; N = receive, decode, write the file, delete the old file, do NOT show the image.
/// N0 = only receive chunks, reply imgack/imgok, drop the string (no base64 decode, no file write); N1 = receive + decode base64 to a Uint8Array then drop (no file write);
/// N2 = like N but overwrites ONE fixed name stress.jpg, no deletion.
enum StressKind: String, CaseIterable, Identifiable {
    case u = "U", r = "R", s = "S", n = "N", n0 = "N0", n1 = "N1", n2 = "N2"
    var id: String { rawValue }
}

enum LabSize: String, CaseIterable, Identifiable {
    case s192x192, s212x260, s212x400
    var id: String { rawValue }
    var label: String { String(rawValue.dropFirst()) }
    var w: Int { self == .s192x192 ? 192 : 212 }
    var h: Int { self == .s192x192 ? 192 : (self == .s212x260 ? 260 : 400) }
}

@MainActor
final class MapImageLab: ObservableObject {
    // choices (remembered between launches)
    @Published var size: LabSize = LabSize(rawValue: UserDefaults.standard.string(forKey: "lab.size") ?? "") ?? .s212x260 { didSet { UserDefaults.standard.set(size.rawValue, forKey: "lab.size") } }
    @Published var encodingIndex: Int = UserDefaults.standard.object(forKey: "lab.enc.v2") as? Int ?? 0 { didSet { UserDefaults.standard.set(encodingIndex, forKey: "lab.enc.v2") } }   // 0 = jpg 0.5
    @Published var chunkKB: Int = UserDefaults.standard.object(forKey: "lab.chunkKB.v2") as? Int ?? 8 { didSet { UserDefaults.standard.set(chunkKB, forKey: "lab.chunkKB.v2") } }   // 8 KB chunks are fastest (~6-9 KB/s)

    // state
    @Published var busy = false
    @Published var progress = 0.0
    @Published var statusText = ""
    @Published var resultLines: [String] = []
    @Published var preview: UIImage?
    @Published var ok: Bool?                      // nil = no result yet

    // STRESS TEST (docs/nav-protocol.md "stress"): sends frames continuously, the next frame goes as soon as the previous one gets imgok, to find why the band restarts by itself.
    @Published var stressKind: StressKind = StressKind(rawValue: UserDefaults.standard.string(forKey: "lab.stress") ?? "") ?? .u { didSet { UserDefaults.standard.set(stressKind.rawValue, forKey: "lab.stress") } }
    /// Separate jpg quality for the stress test (30/35/50 = 0.3/0.35/0.5), default 35 as on the nav page.
    @Published var stressQ: Int = UserDefaults.standard.object(forKey: "lab.stress.q") as? Int ?? 35 { didSet { UserDefaults.standard.set(stressQ, forKey: "lab.stress.q") } }
    /// Stress-test options (stored in UserDefaults, apply to every type): rest between frames (seconds, counted from receiving imgok), base64 chunk size (KB),
    /// reset the connection every K frames (0 = off).
    @Published var stressRest: Int = UserDefaults.standard.object(forKey: "lab.stress.rest") as? Int ?? 0 { didSet { UserDefaults.standard.set(stressRest, forKey: "lab.stress.rest") } }
    @Published var stressChunk: Int = UserDefaults.standard.object(forKey: "lab.stress.chunk") as? Int ?? 8 { didSet { UserDefaults.standard.set(stressChunk, forKey: "lab.stress.chunk") } }
    @Published var stressReset: Int = UserDefaults.standard.object(forKey: "lab.stress.reset") as? Int ?? 0 { didSet { UserDefaults.standard.set(stressReset, forKey: "lab.stress.reset") } }
    @Published var stressRunning = false
    @Published var stressCount = 0
    @Published var stressText = ""
    private var stressTask: Task<Void, Never>?

    static let kbChoices = [1, 2, 4, 8]
    static let defaultCenter = DemoLocation.fallback   // Notre-Dame Cathedral
    // BLEClient's L1 layer already resends frames when the band NAKs/does not ACK (up to 3 times); the image layer is only a safety net: 1 resend, 8 s deadline.
    static let ackTimeout: TimeInterval = 8
    static let maxRetry = 1
    static let finalTimeout: TimeInterval = 15      // wait for imgok/imgerr after the last chunk (base64 decoding + file writing can take a few seconds)

    var encoding: ImgEncoding { ImgEncoding.all[min(max(encodingIndex, 0), ImgEncoding.all.count - 1)] }

    // waiting for replies
    private var curID = 0
    private var waiter: CheckedContinuation<ImgReply?, Never>?
    private var waitTask: Task<Void, Never>?
    private var finalReply: ImgReply?               // imgok/imgerr that arrived before we started waiting
    private var sendTask: Task<Void, Never>?
    private var logFn: ((String) -> Void) = { _ in }
    private var attemptToken = 0                    // tells the sends apart: a late L1 error from an old attempt must not interrupt a new one
    private var l1Lost = false                      // L1 reported dropping a frame of the current send (session mismatch/resyncing)

    // MARK: receiving messages from the band (BLEClient.onImageReply)
    func handleReply(_ text: String) {
        guard let r = ImgReply.parse(text) else { return }
        guard busy || stressRunning, r.id == curID else { logFn("IMG <- band (id \(r.id), not the send in progress \(curID)): \(text.prefix(120))"); return }
        switch r {
        case .ack: fire(r)
        case .ok, .err:
            finalReply = r
            fire(r)
        }
    }

    private func fire(_ r: ImgReply?) {
        waitTask?.cancel(); waitTask = nil
        if let w = waiter { waiter = nil; w.resume(returning: r) }
    }

    private func wait(_ timeout: TimeInterval) async -> ImgReply? {
        await withCheckedContinuation { (c: CheckedContinuation<ImgReply?, Never>) in
            waiter = c
            waitTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if !Task.isCancelled { self?.fire(nil) }
            }
        }
    }

    /// Waits for the imgack of chunk `i`; an imgack of another chunk (late, from a resend) is ignored and the wait continues until the deadline.
    private func waitAck(_ i: Int, timeout: TimeInterval) async -> ImgReply? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return nil }
            let r = await wait(left)
            if case .ack(_, let ai)? = r, ai != i { logFn("IMG ignoring the late imgack of chunk \(ai)"); continue }
            return r
        }
    }

    // MARK: capturing the map
    /// Captures around `center`, draws a position dot in the middle and the route (if any). scale = 1 -> 1 point = 1 real band pixel.
    func snapshot(center: CLLocationCoordinate2D, route: [CLLocationCoordinate2D], forceSize: LabSize? = nil) async throws -> UIImage {
        let sz = forceSize ?? size
        let w = Double(sz.w), h = Double(sz.h)
        let opts = MKMapSnapshotter.Options()
        opts.size = CGSize(width: w, height: h)
        opts.scale = 1
        let widthMeters = 300.0
        opts.region = MKCoordinateRegion(center: center, latitudinalMeters: widthMeters * h / w, longitudinalMeters: widthMeters)
        opts.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        opts.pointOfInterestFilter = .excludingAll
        let snap = try await MKMapSnapshotter(options: opts).start()

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt)
        return renderer.image { ctx in
            snap.image.draw(at: .zero)
            if route.count > 1 {
                let path = UIBezierPath()
                for (k, c) in route.enumerated() {
                    let p = snap.point(for: c)
                    if k == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                path.lineWidth = 4
                path.lineCapStyle = .round; path.lineJoinStyle = .round
                UIColor(red: 0.25, green: 0.9, blue: 1.0, alpha: 1).setStroke()
                path.stroke()
            }
            let p = snap.point(for: center)
            UIColor.white.setFill()
            UIBezierPath(arcCenter: p, radius: 9, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
            UIColor(red: 0.12, green: 0.42, blue: 1.0, alpha: 1).setFill()
            UIBezierPath(arcCenter: p, radius: 6.5, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
        }
    }

    func encode(_ image: UIImage) -> Data? {
        switch encoding.format {
        case .jpg: return image.jpegData(compressionQuality: encoding.quality)
        case .png: return image.pngData()
        }
    }

    // MARK: sending
    func cancel() { sendTask?.cancel(); fire(nil) }

    func start(ble: BLEClient, nav: NavEngine) {
        guard !busy else { return }
        busy = true; ok = nil; progress = 0; resultLines = []; statusText = String(localized: "Capturing the map…")
        finalReply = nil
        logFn = { [weak ble] in ble?.log($0) }
        sendTask = Task { [weak self] in
            await self?.run(ble: ble, nav: nav)
        }
    }

    private func line(_ s: String) { resultLines.append(s); logFn("IMG " + s) }

    private func fail(_ s: String) {
        line("ERROR: " + s)
        statusText = String(localized: "Error: \(s)")
        ok = false; busy = false
    }

    private func run(ble: BLEClient, nav: NavEngine) async {
        let enc = encoding, sz = size, chunkChars = chunkKB * 1024
        let center = nav.hereCoordinate ?? Self.defaultCenter
        let usingDefault = nav.hereCoordinate == nil
        let route = nav.routeCoordinates
        line("Captured \(sz.label) around \(usingDefault ? "Notre-Dame Cathedral (no GPS yet)" : "the current position"), route \(route.count) points, encoding \(enc.label), chunk \(chunkKB) KB.")

        let t0 = Date()
        let image: UIImage
        do { image = try await snapshot(center: center, route: route) } catch { return fail("MKMapSnapshotter: \(error.localizedDescription)") }
        guard let data = encode(image) else { return fail("could not encode the image") }
        let tSnap = Date().timeIntervalSince(t0)
        preview = UIImage(data: data) ?? image         // preview exactly the compressed image that was sent
        let b64 = data.base64EncodedString()
        let parts = ImgChunking.split(base64: b64, size: chunkChars)
        let id = Int(Date().timeIntervalSince1970) % 1_000_000
        curID = id; finalReply = nil
        line("id \(id): capture+encode \(Int(tSnap * 1000)) ms, file \(data.count) B (\(String(format: "%.1f", Double(data.count) / 1024)) KB), base64 \(b64.count) B, \(parts.count) chunks.")
        guard !parts.isEmpty else { return fail("empty image") }

        let tStart = Date()
        var chunkMs: [Int] = []
        var retries = 0
        for (i, d) in parts.enumerated() {
            if Task.isCancelled { statusText = String(localized: "Cancelled"); line("Cancelled at chunk \(i)/\(parts.count)."); ok = false; busy = false; return }
            let msg = ImgChunking.message(id: id, n: parts.count, i: i, fmt: enc.format, w: sz.w, h: sz.h, d: d)
            var acked = false
            for attempt in 0...Self.maxRetry {
                let ts = Date()
                attemptToken += 1; l1Lost = false
                let token = attemptToken
                let queued = ble.sendToBand(msg) { [weak self] ok in
                    guard !ok, let self, self.attemptToken == token, self.busy else { return }
                    self.l1Lost = true; self.fire(nil)           // L1 dropped the frame (session mismatch/resyncing): no need to wait for the imgack deadline
                }
                guard queued else { return fail("could not send chunk \(i) (band not ready, resyncing the session or installing an app). Message size \(msg.utf8.count) B.") }
                if attempt == 0 && i == 0 { ble.log("IMG -> chunk 0/\(parts.count) (message \(msg.utf8.count) B)") }
                let r = await waitAck(i, timeout: Self.ackTimeout)
                if Task.isCancelled { break }
                if case .ok? = r { acked = true; break }          // imgok arrived early = the band already has every chunk
                if case .ack(_, let ai)? = r, ai == i {
                    let ms = Int(Date().timeIntervalSince(ts) * 1000)
                    chunkMs.append(ms)
                    ble.log("IMG chunk \(i + 1)/\(parts.count) (\(msg.utf8.count) B) -> imgack after \(ms) ms\(attempt > 0 ? " (attempt \(attempt + 1))" : "")")
                    acked = true
                    break
                }
                if case .err(_, let step, let code, let m)? = r { return fail("band reported imgerr step=\(step) code=\(code) \(m)") }
                if l1Lost { return fail("the L1 layer reported a session mismatch while sending chunk \(i) (the band keeps not ACKing/NAKing, the app is resyncing the session). Try again in a few seconds.") }
                if r == nil {
                    retries += 1
                    ble.log("IMG chunk \(i) no imgack within \(Int(Self.ackTimeout)) s (attempt \(attempt + 1)/\(Self.maxRetry + 1))")
                }
            }
            if Task.isCancelled { statusText = String(localized: "Cancelled"); line("Cancelled at chunk \(i)/\(parts.count)."); ok = false; busy = false; return }
            guard acked else { return fail("chunk \(i) was not acknowledged by the band after \(Self.maxRetry + 1) sends (message \(msg.utf8.count) B). If every large chunk fails, try a smaller chunk.") }
            progress = Double(i + 1) / Double(parts.count)
            statusText = String(localized: "Sent \(i + 1)/\(parts.count) chunks")
        }
        let tSend = Date().timeIntervalSince(tStart)
        let kbps = Double(data.count) / 1024 / max(tSend, 0.001)
        statusText = String(localized: "Waiting for the band to write the file and show the image…")
        let avg = chunkMs.isEmpty ? 0 : chunkMs.reduce(0, +) / chunkMs.count
        line("Sent all \(parts.count) chunks: \(Int(tSend * 1000)) ms, \(String(format: "%.1f", kbps)) KB/s (file), average \(avg) ms/chunk, slowest \(chunkMs.max() ?? 0) ms, resent \(retries) times.")

        var final = finalReply
        if final == nil {
            let r = await wait(Self.finalTimeout)
            final = finalReply ?? r
        }
        switch final {
        case .ok(_, let ms, let bytes, _, _)?:
            line("imgok: the band finished writing after \(ms) ms from the first chunk, \(bytes) B\(bytes == data.count ? " (match)" : " (MISMATCH, the iPhone sent \(data.count) B)").")
            statusText = String(localized: "Band reported imgok (\(ms) ms). Look at the image on the band.")
            ok = true
        case .err(_, let step, let code, let m)?:
            fail("imgerr step=\(step) code=\(code) \(m)"); return
        default:
            line("No imgok/imgerr received within \(Int(Self.finalTimeout)) s after the last chunk.")
            statusText = String(localized: "No imgok/imgerr seen")
            ok = false
        }
        busy = false
    }

    // MARK: stress test
    func stopStress() { stressTask?.cancel(); fire(nil) }

    func startStress(ble: BLEClient, nav: NavEngine) {
        guard !stressRunning, !busy else { return }
        stressRunning = true; stressCount = 0; stressText = String(localized: "Running…")
        logFn = { [weak ble] in ble?.log($0) }
        stressTask = Task { [weak self] in await self?.runStress(ble: ble, nav: nav) }
    }

    /// Draws the frame number very large (60pt, white background) in the middle of the image: one look at the band tells whether the image changed.
    private func drawFrameNumber(_ n: Int, on image: UIImage) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1; fmt.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: fmt).image { _ in
            image.draw(at: .zero)
            let text = "\(n)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: 60, weight: .regular), .foregroundColor: UIColor.black]
            let ts = text.size(withAttributes: attrs)
            let box = CGRect(x: (image.size.width - ts.width) / 2 - 8, y: (image.size.height - ts.height) / 2 - 4, width: ts.width + 16, height: ts.height + 8)
            UIColor.white.setFill(); UIBezierPath(rect: box).fill()
            text.draw(at: CGPoint(x: box.minX + 8, y: box.minY + 4), withAttributes: attrs)
        }
    }

    /// Does what tapping Stop does (20/7 status=2, L1StopReq, disconnect GATT) then waits 2 s, reconnects as if Start was tapped (authenticates again).
    /// Done when linkReady and the quick app reports presence (20/6 or hi/view from the debug page); false after 20 s.
    private func resetConnection(ble: BLEClient, count: Int, after n: Int) async -> Bool {
        ble.log("STRESS resetting the connection #\(count) after frame #\(n)…")
        stressText = String(localized: "resetting the connection #\(count)…")
        ble.stop()
        var t = Date()
        while ble.running && !Task.isCancelled && Date().timeIntervalSince(t) < 15 { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !ble.running, !Task.isCancelled else { return false }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard !Task.isCancelled else { return false }
        let before = ble.bandSignals
        guard ble.restartLast() else { return false }
        t = Date()
        while !(ble.linkReady && ble.bandSignals > before) {
            if Task.isCancelled { return false }
            if Date().timeIntervalSince(t) > 20 { ble.log("STRESS reconnect: not ready after 20 s (linkReady=\(ble.linkReady), new presence messages=\(ble.bandSignals - before))"); return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        ble.log("STRESS reconnected after \(String(format: "%.1f", Date().timeIntervalSince(t))) s, continuing")
        return true
    }

    private func runStress(ble: BLEClient, nav: NavEngine) async {
        let kind = stressKind, chunkChars = stressChunk * 1024
        let restSec = stressRest, resetEvery = stressReset
        var resets = 0
        let q = Double(stressQ) / 100
        let enc = ImgEncoding(format: .jpg, quality: q)
        let qText = String(format: "%.2f", q).replacingOccurrences(of: ".", with: ",")
        var totalKB = 0.0
        func kbText(_ v: Double) -> String { String(format: "%.1f", v).replacingOccurrences(of: ".", with: ",") }
        let base = nav.hereCoordinate ?? Self.defaultCenter
        let route = nav.routeCoordinates
        let t0 = Date()
        var n = 0, lastID = 0, errRun = 0
        var stopWhy = "Stop tapped"
        ble.log("STRESS config type=\(kind.rawValue) q=\(qText) chunk=\(stressChunk)KB rest=\(restSec)s reset=\(resetEvery > 0 ? "every \(resetEvery) frames" : "off")")
        line("STRESS TEST type=\(kind.rawValue) · jpg \(qText) · chunk \(stressChunk) KB · rest \(restSec) s · reset \(resetEvery > 0 ? String(resetEvery) : "off") · 212x400. Open the debug page on the band; tap Stop to finish.")
        frames: while !Task.isCancelled {
            n += 1
            let tf = Date()
            guard ble.linkReady else { stopWhy = "lost the connection to the band (linkReady=false)"; break }
            // each frame shifts the map centre 4 m North so the images differ; the frame number is drawn on top
            let c = NavGeo.offset(base, bearing: 0, meters: Double(n) * 4)
            guard let snap = try? await snapshot(center: c, route: route, forceSize: .s212x400), let data = drawFrameNumber(n, on: snap).jpegData(compressionQuality: q) else {
                stopWhy = "could not capture/encode the image"; break
            }
            let b64 = data.base64EncodedString()
            let parts = ImgChunking.split(base64: b64, size: chunkChars)
            lastID = max(lastID + 1, Int(Date().timeIntervalSince1970 * 10) % 100_000_000)
            curID = lastID; finalReply = nil
            let ts = Date()
            for (i, d) in parts.enumerated() {
                let msg = ImgChunking.message(id: lastID, n: parts.count, i: i, fmt: enc.format, w: 212, h: 400, d: d, stress: kind.rawValue, sn: n)
                var acked = false
                for attempt in 0...Self.maxRetry {
                    attemptToken += 1; l1Lost = false
                    let token = attemptToken
                    guard ble.sendToBand(msg, done: { [weak self] ok in
                        guard !ok, let self, self.attemptToken == token else { return }
                        self.l1Lost = true; self.fire(nil)
                    }) else { stopWhy = "sendToBand refused (band not ready/resyncing)"; break frames }
                    let r = await waitAck(i, timeout: Self.ackTimeout)
                    if Task.isCancelled { break frames }
                    if l1Lost { stopWhy = "L1 layer reported a session mismatch at frame \(n)"; break frames }
                    if case .ok? = r { acked = true; break }
                    if case .ack(_, let ai)? = r, ai == i { acked = true; break }
                    if case .err? = r { acked = true; break }          // imgerr: handled below through finalReply
                    ble.log("STRESS frame #\(n) chunk \(i) no imgack within \(Int(Self.ackTimeout)) s (attempt \(attempt + 1)/\(Self.maxRetry + 1))")
                }
                guard acked else { stopWhy = "the band did not imgack chunk \(i) of frame \(n)"; break frames }
            }
            var final = finalReply
            if final == nil { let r = await wait(Self.finalTimeout); final = finalReply ?? r }
            if Task.isCancelled { break }
            let secs = Date().timeIntervalSince(ts)
            stressCount = n
            switch final {
            case .ok(_, let ms, _, let files, let fbytes)?:
                errRun = 0
                totalKB += Double(data.count) / 1024
                var msg = "STRESS type=\(kind.rawValue) frame #\(n) \(kbText(Double(data.count) / 1024)) KB (total \(kbText(totalKB)) KB) sent \(kbText(secs)) s band \(ms) ms"
                if files >= 0 { msg += " · band: \(files) files, \(kbText(Double(fbytes) / 1024)) KB" }
                ble.log(msg); stressText = String(localized: "frame #\(n) · \(Int(Date().timeIntervalSince(t0) / 60)) min")
            case .err(_, let step, let code, let m)?:
                errRun += 1
                ble.log("STRESS type=\(kind.rawValue) frame #\(n) band reported imgerr step=\(step) code=\(code) \(m) (consecutive \(errRun))")
                if errRun >= 5 { stopWhy = "5 frames in a row got an error from the band"; break frames }
            default:
                ble.log("STRESS type=\(kind.rawValue) frame #\(n): all chunks sent (\(String(format: "%.1f", secs)) s) but no imgok within \(Int(Self.finalTimeout)) s")
                stopWhy = "the band returned no imgok at frame \(n)"; break frames
            }
            preview = UIImage(data: data)
            _ = tf
            // reset the connection every K frames (the frame count continues, no reset)
            if resetEvery > 0, n % resetEvery == 0 {
                resets += 1
                guard await resetConnection(ble: ble, count: resets, after: n) else {
                    stopWhy = Task.isCancelled ? "Stop tapped" : "reconnect failed"; break frames
                }
            }
            // rest between frames: from receiving imgok to sending the next frame
            if restSec > 0 { try? await Task.sleep(nanoseconds: UInt64(restSec) * 1_000_000_000) }
        }
        let mins = Date().timeIntervalSince(t0) / 60
        ble.log("STRESS STOPPED at frame #\(n) after \(kbText(mins)) minutes, \(kbText(totalKB)) KB sent in total, connection reset \(resets) times (\(stopWhy)).")
        stressText = String(localized: "Stopped at frame #\(n) after \(kbText(mins)) min, total \(kbText(totalKB)) KB: \(stopWhy)")
        stressRunning = false
    }
}
