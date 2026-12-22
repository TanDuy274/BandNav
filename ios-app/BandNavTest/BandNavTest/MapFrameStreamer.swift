// MapFrameStreamer.swift — MAP mode for the navigation page (prompt 37: SPARSE background image + arrow moved in place).
// The background image rotates with the heading (MKMapSnapshotter + MKMapCamera), does NOT draw the position arrow, and is sent with an `img` use=map message plus an anchor (clat, clng, rx, ry, brg, mpp);
// between two images only a small `pos` message is sent ~once per second, and the band moves the arrow over the image it holds. The band asks for a new image with `mapreq`. (docs/nav-protocol.md)
// The decisions (camera, anchor, sending policy) live in MapFrameCore.swift.
import Foundation
import MapKit
import UIKit

/// Everything needed to draw ONE frame (already computed in NavEngine).
struct MapFrameInput {
    var coord: CLLocationCoordinate2D            // the REAL position (no `lead` any more: the position between two images is handled by the pos message)
    var heading: Double
    var speed: Double                            // m/s (≥ 0), goes into the pos message
    var route: Int
    var remaining: [CLLocationCoordinate2D]      // the REMAINING part of the route (from the projected point forward)
    var turn: CLLocationCoordinate2D?            // the next turn point (nil for the last step)
    var turnBearing: Double?                     // heading right after the turn point
}

/// Settings (AppStorage in NavView, same keys).
enum MapSettings {
    static var defaultView: String { UserDefaults.standard.string(forKey: "map.defaultView") == "text" ? "text" : "map" }
    static var zoom: MapZoom { MapZoom(rawValue: UserDefaults.standard.string(forKey: "map.zoom") ?? "") ?? .mid }
    static var style: MapStyle { MapStyle(rawValue: UserDefaults.standard.string(forKey: "map.style") ?? "") ?? .dark }
    /// jpg quality (30/35/40/50 %, default 35 %): a lighter image reaches the band faster (target 4-6 KB per frame).
    static var quality: Double {
        let v = UserDefaults.standard.object(forKey: "map.quality") as? Int ?? 35
        return Double([30, 35, 40, 50].contains(v) ? v : 35) / 100
    }
    /// Safety net: after 80 background images in one BLE session, reset the connection (default ON).
    static var autoReset: Bool { UserDefaults.standard.object(forKey: "map.autoReset") as? Bool ?? true }
}

/// A drawn background frame: a 212x720 px image (scale 1), anchor measured with snapshot.point(for:) and the lateral offset of the point 100 m ahead (must be ≈ 0 if the image is heading-up).
struct RenderedFrame {
    var image: UIImage
    var anchor: MapAnchor
    var aheadDX: Double
}

@MainActor
enum MapFrameRenderer {
    /// Camera distance / metres visible vertically. The first value is an estimate; the first capture measures it again with snapshot.point(for:) and adjusts.
    static var distancePerMeter = 1.9
    private static var calibrations = 0
    private static let blue = UIColor(red: 0.16, green: 0.52, blue: 1.0, alpha: 1)

    private static func snapshot(_ inp: MapFrameInput, zoom: MapZoom, style: MapStyle) async throws -> (MKMapSnapshotter.Snapshot, CLLocationCoordinate2D) {
        let center = MapCameraMath.center(position: inp.coord, heading: inp.heading, spanMeters: zoom.imageSpanMeters)
        let opts = MKMapSnapshotter.Options()
        opts.size = CGSize(width: MapCameraMath.imgW, height: MapCameraMath.imgH)
        opts.scale = 1
        opts.camera = MKMapCamera(lookingAtCenter: center, fromDistance: zoom.imageSpanMeters * distancePerMeter, pitch: 0, heading: inp.heading)
        opts.traitCollection = UITraitCollection(userInterfaceStyle: style == .dark ? .dark : .light)
        opts.pointOfInterestFilter = .excludingAll
        opts.mapType = .mutedStandard          // muted colours, little detail -> lighter jpg
        opts.showsBuildings = false
        return (try await MKMapSnapshotter(options: opts).start(), center)
    }

    /// Captures 212x720 + draws the route (does NOT draw the position arrow: the band overlays it). The user's position is at (106, 590) (81.9% of the height);
    /// rx, ry, mpp are measured for real with snapshot.point(for:) (the user's position and the point 100 m along the camera heading), converted to pixels of the exported jpg.
    static func render(_ inp: MapFrameInput, zoom: MapZoom, style: MapStyle) async throws -> RenderedFrame {
        var (snap, center) = try await snapshot(inp, zoom: zoom, style: style)
        for _ in 0..<2 {
            // measure the real scale: how many pixels the point 100 m ahead lies from the centre
            let p0 = snap.point(for: center), p1 = snap.point(for: NavGeo.offset(center, bearing: inp.heading, meters: 100))
            let ppm = hypot(p1.x - p0.x, p1.y - p0.y) / 100
            guard ppm > 0.01 else { break }
            let actual = Double(MapCameraMath.imgH) / ppm
            if abs(actual - zoom.imageSpanMeters) / zoom.imageSpanMeters <= 0.04 { break }
            distancePerMeter = min(max(distancePerMeter * zoom.imageSpanMeters / actual, 0.3), 8)
            calibrations += 1
            (snap, center) = try await snapshot(inp, zoom: zoom, style: style)
        }
        // snapshot point -> jpg pixel: the exported image MUST be exactly 212x720 px (scale 1); the snapshot scale is 1 so k = 1, but convert anyway to be safe
        let k = CGFloat(MapCameraMath.imgW) / snap.image.size.width
        func pt(_ c: CLLocationCoordinate2D) -> CGPoint { let p = snap.point(for: c); return CGPoint(x: p.x * k, y: p.y * k) }
        let me = pt(inp.coord), ahead = pt(NavGeo.offset(inp.coord, bearing: inp.heading, meters: 100))
        let px100 = hypot(ahead.x - me.x, ahead.y - me.y)
        guard px100 > 1 else { throw NSError(domain: "MapFrame", code: 2, userInfo: [NSLocalizedDescriptionKey: "could not measure metres per pixel"]) }
        let anchor = MapAnchor(clat: inp.coord.latitude, clng: inp.coord.longitude, rx: Int(me.x.rounded()), ry: Int(me.y.rounded()),
                               brg: inp.heading, mpp: 100 / Double(px100)).rounded()
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1; fmt.opaque = true
        let size = CGSize(width: MapCameraMath.imgW, height: MapCameraMath.imgH)
        let image = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            snap.image.draw(in: CGRect(origin: .zero, size: size))
            let g = ctx.cgContext
            // remaining route: 8 px white outline + 5 px blue core
            if inp.remaining.count > 1 {
                let path = UIBezierPath()
                for (n, c) in inp.remaining.enumerated() {
                    let p = pt(c)
                    if n == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                path.lineCapStyle = .round; path.lineJoinStyle = .round
                path.lineWidth = 8; UIColor.white.setStroke(); path.stroke()
                path.lineWidth = 5; blue.setStroke(); path.stroke()
            }
            // a small white chevron at the next turn point, pointing only along the heading after the turn (relative to the map heading)
            if let t = inp.turn {
                let p = pt(t)
                if p.x > -10 && p.x < size.width + 10 && p.y > -10 && p.y < size.height + 10 {
                    g.saveGState()
                    g.translateBy(x: p.x, y: p.y)
                    g.rotate(by: NavGeo.rad((inp.turnBearing ?? inp.heading) - inp.heading))
                    let c = UIBezierPath()
                    c.move(to: CGPoint(x: -6, y: 3)); c.addLine(to: CGPoint(x: 0, y: -4)); c.addLine(to: CGPoint(x: 6, y: 3))
                    c.lineWidth = 3; c.lineCapStyle = .round; c.lineJoinStyle = .round
                    UIColor.white.setStroke(); c.stroke()
                    g.restoreGState()
                }
            }
            // do NOT draw the position marker: the quick app draws the position arrow on top, moved by the pos messages.
        }
        return RenderedFrame(image: image, anchor: anchor, aheadDX: Double(ahead.x - me.x))
    }
}

@MainActor
final class MapStreamer: ObservableObject {
    @Published private(set) var statusText = String(localized: "Map on the band: not in use.")
    @Published private(set) var statsText = String(localized: "Background images: none sent · pos sent: 0")
    private(set) var bandView = "text"                  // "map" | "text": from the band's {"t":"view"} message
    private let ble: BLEClient
    private var policy = MapAnchorPolicy()
    private var slot = LatestSlot<MapFrameInput>()
    private var pendingRequest: String?                  // reason of a band mapreq not yet served (4 s pace / busy)
    private var lastInput: MapFrameInput?
    private var busy = false
    private var frameNo = 0, sentOK = 0, failedFrames = 0, droppedBusy = 0
    private var lastID = 0
    // waiting for the imgok/imgerr reply
    private var curID = 0
    private var waiter: CheckedContinuation<ImgReply?, Never>?
    private var waitTask: Task<Void, Never>?
    private var finalReply: ImgReply?
    private var attemptToken = 0
    private var l1Lost = false
    // pos message: only one unsent at a time; a message arriving later keeps the NEWEST
    private struct PosSample { var lat: Double, lng: Double, brg: Double, spd: Double }
    private var posInFlight = false
    private var posInFlightSince = Date.distantPast
    private var posPending: PosSample?
    private var lastPosAt = Date.distantPast
    private var posSent = 0
    // safety net + statistics
    private var sessionImages = 0                        // background images fully sent in the current BLE session
    private var seenRun = 0
    private var resetting = false
    private var lastResetFail = Date.distantPast
    private var imageTimes: [Date] = []                  // when each background image finished sending (the last 60 s, for images/minute)
    /// Metres to the next turn (provided by NavEngine); nil if unknown. The safety net only resets the connection while it is > 200 m.
    var turnDistance: (() -> Int?)?

    static let chunkChars = 8 * 1024
    static let ackTimeout: TimeInterval = 8
    static let maxRetry = 1
    static let resetAfter = 80
    static let resetMinTurnMeters = 200
    static let posEvery: TimeInterval = 0.8              // minimum pos pace when there is a new position
    static let posKeepAlive: TimeInterval = 2.5          // with no new position, repeat the last position after this long

    init(ble: BLEClient) { self.ble = ble; seenRun = ble.runCount }

    private func log(_ s: String) { ble.log(s) }
    private static func f1(_ v: Double) -> String { String(format: "%.1f", v).replacingOccurrences(of: ".", with: ",") }

    // MARK: entry points from NavEngine
    /// A new position (every fix). Only does anything while the band is in map mode: sends pos (~once per second) and checks whether a new background image is needed.
    func offer(_ inp: MapFrameInput) {
        lastInput = inp
        guard bandView == "map", !resetting else { return }
        if Date().timeIntervalSince(lastPosAt) >= Self.posEvery { queuePos(inp) }
        evaluate(inp)
    }

    /// Every second (NavEngine.tick): pushes the waiting image, re-evaluates the time-based conditions (heading deviation ≥ 2 s, 4 s pace met), repeats pos, safety net, statistics.
    func tick() {
        if ble.runCount != seenRun { seenRun = ble.runCount; sessionImages = 0 }     // new BLE session (reconnected) -> count again
        pumpSlot()
        if bandView == "map", !resetting, let l = lastInput {
            if slot.isEmpty, !busy { evaluate(l) }
            if Date().timeIntervalSince(lastPosAt) >= Self.posKeepAlive { queuePos(l) }
        }
        maybeResetConnection()
        updateStats()
    }

    /// Navigation stopped / arrived: drop the waiting image, forget the image sent (the next navigation sends the first image right away).
    func reset() {
        slot.clear(); policy.reset(); lastInput = nil; pendingRequest = nil; posPending = nil
    }

    /// The band's {"t":"view","m":"map"|"text"} message (on a tap that switches and when the page opens).
    func bandViewChanged(_ m: String) {
        let v = m == "map" ? "map" : "text"
        guard v != bandView else { return }
        bandView = v
        log("MAP band switched to \(v == "map" ? "MAP" : "TEXT") mode.")
        statusText = v == "map" ? String(localized: "Band is in map mode.") : String(localized: "Band is in text mode (no images, no pos).")
        if v == "map" {
            policy.reset(); pendingRequest = nil          // the first image is needed
            if !resetting, let l = lastInput { evaluate(l) }
        } else {
            slot.clear(); posPending = nil
        }
    }

    /// The band's {"t":"hi"} message: the page just opened/reappeared (the old image on the band may be gone) -> the first image is needed. Ignored if the first image is already on its way (view=map arrived just before hi).
    func bandReopened() {
        guard bandView == "map" else { return }
        if busy || (policy.lastStart.map { Date().timeIntervalSince($0) < 3 } ?? false) { return }
        policy.reset(); pendingRequest = nil
        if !resetting, let l = lastInput { evaluate(l) }
    }

    /// The band's {"t":"mapreq","why":"edge|turn|stale|none"}: the band asks for a new background image (≤ once per 3 s). It still has to pass the 4 s pace; standing still it is dropped (except none).
    func bandRequested(_ why: String) {
        log("MAP band asked for a new image (mapreq \(why))")
        guard bandView == "map" else { return }
        if pendingRequest != "none" { pendingRequest = why }
        if !resetting, let l = lastInput { evaluate(l) }
    }

    /// UI language for the quick app: "vi" when the iPhone language is Vietnamese, otherwise "en" (docs/nav-protocol.md, `cfg.lang`).
    static var bandLang: String { Locale.current.language.languageCode?.identifier == "vi" ? "vi" : "en" }

    /// Sends only the UI language (usable while not navigating, e.g. when the band answers hi).
    func sendLang() {
        ble.sendToBand("{\"t\":\"cfg\",\"lang\":\"\(Self.bandLang)\"}")
    }

    /// Sends the default configuration (the band ignores `view` if the user already chose on the band) plus the UI language.
    func sendConfig() {
        ble.sendToBand("{\"t\":\"cfg\",\"view\":\"\(MapSettings.defaultView)\",\"lang\":\"\(Self.bandLang)\"}")
        log("MAP sending cfg view=\(MapSettings.defaultView) lang=\(Self.bandLang) (if the user taps to switch on the band, the band wins).")
    }

    // MARK: deciding to send a background image
    private func evaluate(_ inp: MapFrameInput) {
        guard bandView == "map", !resetting else { return }
        switch policy.decide(now: Date(), coord: inp.coord, heading: inp.heading, speed: inp.speed, route: inp.route, request: pendingRequest) {
        case .send(let why):
            if busy { slot.clear(); slot.offer(inp); return }       // busy: only keep the newest waiting image (not counted as "dropped" because evaluate runs twice per second)
            start(inp, why: why)
        case .skip(let why):
            if why == "standing still" { log("MAP dropped mapreq \(pendingRequest ?? "?"): standing still, the background image is still valid."); pendingRequest = nil }
        }
    }

    private func pumpSlot() {
        guard !busy, !resetting, let n = slot.value else { return }
        switch policy.decide(now: Date(), coord: n.coord, heading: n.heading, speed: n.speed, route: n.route, request: pendingRequest) {
        case .send(let why): _ = slot.take(); start(n, why: why)
        case .skip(let why): if !why.hasPrefix("not yet") { slot.clear() }
        }
    }

    private func start(_ inp: MapFrameInput, why: String) {
        busy = true
        pendingRequest = nil
        let now = Date()
        let gap = policy.lastStart.map { now.timeIntervalSince($0) }
        policy.didStart(now: now, route: inp.route)
        Task { [weak self] in
            await self?.send(inp, why: why, gap: gap)
            self?.busy = false
            self?.pumpSlot()
        }
    }

    private static func kb(_ n: Int) -> String { String(format: "%.1f", Double(n) / 1024).replacingOccurrences(of: ".", with: ",") }

    private func send(_ inp: MapFrameInput, why: String, gap: TimeInterval?) async {
        frameNo += 1
        let n = frameNo
        let frame: RenderedFrame
        do { frame = try await MapFrameRenderer.render(inp, zoom: MapSettings.zoom, style: MapSettings.style) }
        catch { failedFrames += 1; log("MAP background image #\(n) map capture failed: \(error.localizedDescription)"); return }
        guard let data = frame.image.jpegData(compressionQuality: MapSettings.quality) else { log("MAP background image #\(n): could not encode the jpg."); return }
        policy.didRender(frame.anchor)
        if abs(frame.aheadDX) > 3 { log("MAP warning: the point 100 m ahead is off sideways by \(Self.f1(frame.aheadDX)) px (is the image really heading-up?)") }
        let parts = ImgChunking.split(base64: data.base64EncodedString(), size: Self.chunkChars)
        guard !parts.isEmpty else { return }
        lastID = max(lastID + 1, Int(Date().timeIntervalSince1970 * 10) % 100_000_000)    // monotonically increasing (the band ignores ids older than the image on screen)
        let id = lastID
        curID = id; finalReply = nil
        // PIPELINE (p:1): sends all chunks back to back (the L1 layer keeps order, resends on NAK/expiry), without waiting for imgack per chunk;
        // the band only returns imgok/imgerr. On expiry the whole image is resent ONCE (the band ignores duplicate chunks; if the image is already done the band returns imgok again).
        let t0 = Date()
        var final: ImgReply?
        for attempt in 0...Self.maxRetry {
            attemptToken += 1; l1Lost = false
            let token = attemptToken
            for (i, d) in parts.enumerated() {
                let msg = ImgChunking.message(id: id, n: parts.count, i: i, fmt: .jpg, w: MapCameraMath.imgW, h: MapCameraMath.imgH, d: d, use: "map", pipeline: true, anchor: frame.anchor)
                let queued = ble.sendToBand(msg) { [weak self] ok in
                    guard !ok, let self, self.attemptToken == token else { return }
                    self.l1Lost = true; self.fire(nil)
                }
                guard queued else { log("MAP background image #\(n): band not ready or the L1 queue is full, image dropped."); return }
            }
            final = finalReply
            if final == nil && !l1Lost { let r = await wait(Self.ackTimeout); final = finalReply ?? r }
            if l1Lost { log("MAP background image #\(n): L1 layer reports a session mismatch, image dropped."); return }
            if final != nil { break }
            log("MAP background image #\(n) no imgok/imgerr within \(Int(Self.ackTimeout))s (attempt \(attempt + 1)/\(Self.maxRetry + 1))")
        }
        guard final != nil else {
            failedFrames += 1
            bandView = "text"            // the band does not answer: stop sending images and pos until the band reports view=map again (page reopened)
            posPending = nil
            statusText = String(localized: "Band is not receiving images: map sending paused.")
            log("MAP background image #\(n): the band returned no imgok -> pausing image sending until the band reports view=map again.")
            return
        }
        let secs = Date().timeIntervalSince(t0)
        let tail = " · gap since previous image \(gap.map { Self.f1($0) + " s" } ?? "— (first image)") · rx=\(frame.anchor.rx) ry=\(frame.anchor.ry) mpp=\(String(format: "%.3f", frame.anchor.mpp))"
        switch final {
        case .ok?:
            sentOK += 1; sessionImages += 1; imageTimes.append(Date())
            log("MAP background image #\(n) \(MapCameraMath.imgW)x\(MapCameraMath.imgH) \(Self.kb(data.count)) KB (\(why))" + tail + " · sent in \(Self.f1(secs)) s")
        case .err(_, let step, let code, let m)?:
            droppedBusy += 1; log("MAP background image #\(n) band reported imgerr step=\(step) code=\(code) \(m) (\(why))" + tail)
        default:
            sentOK += 1; sessionImages += 1; imageTimes.append(Date())
            log("MAP background image #\(n) \(MapCameraMath.imgW)x\(MapCameraMath.imgH) \(Self.kb(data.count)) KB (\(why))" + tail + " · sent in \(Self.f1(secs)) s, no imgok seen")
        }
        statusText = String(localized: "Map: \(sentOK) background images sent, \(failedFrames) failed. Last image \(Self.kb(data.count)) KB.")
        updateStats()
    }

    // MARK: pos message (~once per second, ~70 bytes)
    private func queuePos(_ inp: MapFrameInput) {
        guard ble.linkReady, !resetting else { return }
        let s = PosSample(lat: inp.coord.latitude, lng: inp.coord.longitude, brg: inp.heading, spd: inp.speed)
        lastPosAt = Date()
        if posInFlight && Date().timeIntervalSince(posInFlightSince) < 10 { posPending = s; return }   // the previous message is not finished: only keep the newest
        transmitPos(s)
    }

    private func transmitPos(_ s: PosSample) {
        let msg = MapPosMessage.json(lat: s.lat, lng: s.lng, brg: s.brg, spd: s.spd)
        let queued = ble.sendToBand(msg) { [weak self] _ in self?.posDone() }
        guard queued else { return }
        posInFlight = true; posInFlightSince = Date()
        posSent += 1
        if posSent % 10 == 0 {
            var xy = "x=?, y=?"
            if let a = policy.anchor { let p = MapAnchorMath.project(a, lat: s.lat, lng: s.lng); xy = "x=\(Int(p.x.rounded())), y=\(Int(p.y.rounded()))" }
            log("MAP pos ×10, \(xy) (total \(posSent))")
        }
    }

    private func posDone() {
        posInFlight = false
        if let p = posPending, bandView == "map", !resetting { posPending = nil; transmitPos(p) } else { posPending = nil }
    }

    // MARK: statistics + safety net
    private func updateStats() {
        let now = Date()
        imageTimes.removeAll { now.timeIntervalSince($0) > 60 }
        let session = MapSettings.autoReset ? String(localized: "\(sessionImages)/\(Self.resetAfter) images") : String(localized: "\(sessionImages) images")
        let t = String(localized: "Background images: \(imageTimes.count)/min (total \(sentOK)) · pos sent: \(posSent) · BLE session: \(session)")
        if t != statsText { statsText = t }
    }

    /// After 80 background images in one BLE session, reset the connection (suspected: the band accumulates BLE receive state: docs/findings.md). Only while the next turn is > 200 m away.
    private func maybeResetConnection() {
        guard MapSettings.autoReset, !resetting, !busy, sessionImages >= Self.resetAfter, ble.linkReady,
              Date().timeIntervalSince(lastResetFail) > 60 else { return }
        guard let d = turnDistance?(), d > Self.resetMinTurnMeters else { return }      // a turn is near (or unknown): wait
        resetting = true
        log("MAP resetting connection after \(Self.resetAfter) images")
        statusText = String(localized: "Resetting the connection after \(Self.resetAfter) images…")
        slot.clear(); posPending = nil
        Task { [weak self] in await self?.resetConnection() }
    }

    /// Does what tapping Stop does (20/7 status=2, L1StopReq, disconnect GATT), waits 2 s, reconnects as if Start was tapped (BLEClient.restartLast), waits for the quick app to report presence (bandSignals).
    private func resetConnection() async {
        var ok = false
        ble.stop()
        var t = Date()
        while ble.running && Date().timeIntervalSince(t) < 15 { try? await Task.sleep(nanoseconds: 100_000_000) }
        if !ble.running {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let before = ble.bandSignals
            if ble.restartLast() {
                t = Date()
                while !(ble.linkReady && ble.bandSignals > before) && Date().timeIntervalSince(t) <= 20 { try? await Task.sleep(nanoseconds: 100_000_000) }
                ok = ble.linkReady && ble.bandSignals > before
            }
        }
        resetting = false
        if ok {
            sessionImages = 0; seenRun = ble.runCount
            posInFlight = false
            log("MAP reconnected after the reset, sending the first background image.")
            policy.reset(); pendingRequest = nil
            if bandView == "map", let l = lastInput { evaluate(l) }
        } else {
            lastResetFail = Date()
            log("MAP connection reset did NOT finish (not ready after 20 s); retrying in 60 s.")
        }
        statusText = ok ? String(localized: "Connection reset.") : String(localized: "Connection reset failed.")
    }

    // MARK: waiting for imgok/imgerr
    func handleReply(_ text: String) {
        guard let r = ImgReply.parse(text), r.id == curID, curID != 0 else { return }
        switch r {
        case .ack: break                              // pipeline images have no imgack; a stray imgack (older band build) is ignored
        case .ok, .err: finalReply = r; fire(r)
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
}
