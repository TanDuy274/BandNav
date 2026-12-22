// MapFrameCore.swift — the PURE part (no MapKit/UIKit/CoreBluetooth) of the MAP mode on the navigation page, so SelfTest can check it on a Mac.
// Protocol: docs/nav-protocol.md ("view", "cfg", "img use=map" + anchor, "pos", "mapreq", "Background image policy").
// Architecture (prompt 37): a SPARSE background image with an anchor; between two images only a small `pos` message ~once per second, and the band moves the position arrow over the image it holds.
import Foundation
import CoreLocation

enum MapZoom: String, CaseIterable, Identifiable {
    case near, mid, far
    var id: String { rawValue }
    var label: String { self == .near ? String(localized: "Near") : (self == .mid ? String(localized: "Mid") : String(localized: "Far")) }
    /// Metres visible vertically in the 400 px VIEWPORT (so mpp = spanMeters / 400: 0.625 / 1.125 / 2).
    var spanMeters: Double { self == .near ? 250 : (self == .mid ? 450 : 800) }
    /// Metres the whole 212x720 background image covers vertically (same mpp as the viewport): used for the camera.
    var imageSpanMeters: Double { spanMeters * MapAnchorMath.imgH / MapAnchorMath.viewH }
}

enum MapStyle: String, CaseIterable, Identifiable {
    case dark, light
    var id: String { rawValue }
    var label: String { self == .dark ? String(localized: "Dark") : String(localized: "Light") }
}

enum MapCameraMath {
    /// Background image 212x720 (prompt 38: taller than the 400 viewport, only slides vertically). The user is at (106, 590) at capture time (≈ 81.9% of the height, from the top):
    /// 590 px remain ahead; the position arrow stays at y=270 in the viewport while the image slides underneath.
    static let imgW = 212, imgH = 720
    static let anchorY = 590.0 / 720.0
    static let targetRX = 106, targetRY = 590

    /// Camera centre: shifted AHEAD (along the heading) of the position by `(anchorY - 0.5) * span` metres (span = metres covered by the whole 720 px image), so the position lands at ry ≈ 590.
    static func center(position: CLLocationCoordinate2D, heading: Double, spanMeters: Double) -> CLLocationCoordinate2D {
        NavGeo.offset(position, bearing: heading, meters: (anchorY - 0.5) * spanMeters)
    }

    /// Inverse: at what fraction of the height (0 = top edge, 1 = bottom edge) the `position` lies when the camera is at `center`, rotated by `heading`
    /// (the map rotates with the heading: ahead = up on screen), seeing `spanMeters` vertically.
    static func yFraction(position: CLLocationCoordinate2D, center: CLLocationCoordinate2D, heading: Double, spanMeters: Double) -> Double {
        let d = NavGeo.dist(center, position)
        guard d > 0 else { return 0.5 }
        let forward = d * cos(NavGeo.rad(NavGeo.bearing(center, position) - heading))
        return 0.5 - forward / spanMeters
    }

    /// Map heading: the GPS course if valid and speed > 1 m/s; otherwise the route heading at the projected point; otherwise the previous heading (or 0).
    static func chooseHeading(course: Double?, speed: Double?, routeHeading: Double?, last: Double?) -> Double {
        if let c = course, c >= 0, let s = speed, s > 1 { return c }
        return routeHeading ?? last ?? 0
    }

    /// Smallest difference between two headings (0...180).
    static func angleDiff(_ a: Double, _ b: Double) -> Double {
        let d = abs((a - b).truncatingRemainder(dividingBy: 360))
        return d > 180 ? 360 - d : d
    }
}

extension Polyline {
    /// The route points from distance `from` to `to` (clamped to [0,total]), start/end points interpolated. Used to draw the REMAINING part of the route.
    func slice(from: Double, to: Double) -> [CLLocationCoordinate2D] {
        guard pts.count > 1 else { return pts }
        let a = min(max(from, 0), total), b = min(max(to, a), total)
        var out = [coordinate(at: a)]
        for (k, c) in pts.enumerated() where cum[k] > a && cum[k] < b { out.append(c) }
        if b > a { out.append(coordinate(at: b)) }
        return out
    }
}

extension Polyline {
    /// Moves `meters` further along the route from distance `along` (round corners fine; past the end it stops at the end). Returns the new distance, coordinate and heading there.
    /// Used to draw the map frame at the EXPECTED position after `lead` seconds (speed × lead = meters).
    func advance(from along: Double, by meters: Double) -> (along: Double, coord: CLLocationCoordinate2D, heading: Double?) {
        let a = min(max(along + max(0, meters), 0), total)
        return (a, coordinate(at: a), headingAfter(a) ?? headingBefore(a))
    }
}

/// Anchor of a background image: the point (clat, clng) lies at pixel (rx, ry) of the 212x400 image; the image is heading-up so the bearing `brg` (degrees, 0 = North, clockwise)
/// points straight UP on the image; mpp = metres per pixel. Carried in every chunk of the `img` message (clat, clng, rx, ry, brg, mpp).
struct MapAnchor: Equatable {
    var clat: Double, clng: Double
    var rx: Int, ry: Int
    var brg: Double
    var mpp: Double

    /// Rounded exactly as on the wire (clat/clng 6 digits, brg 1, mpp 3) so the iPhone and the band use the SAME anchor.
    func rounded() -> MapAnchor {
        MapAnchor(clat: (clat * 1e6).rounded() / 1e6, clng: (clng * 1e6).rounded() / 1e6, rx: rx, ry: ry,
                  brg: MapAnchorMath.norm((MapAnchorMath.norm(brg) * 10).rounded() / 10), mpp: (mpp * 1000).rounded() / 1000)
    }
}

/// Formulas shared by the iPhone ↔ band (docs/nav-protocol.md). Band-side version: watch-app/band-nav/src/common/anchor.js; cross-checked by tools/anchor_test.js
/// (the "golden" reference values in the SelfTest below are identical to the ones there). Change one side and change both.
enum MapAnchorMath {
    static let metersPerDegree = 111_320.0
    // Constants shared with watch-app/band-nav/src/common/anchor.js (prompt 38)
    static let imgW = 212.0, imgH = 720.0          // background image
    static let viewH = 400.0                       // viewport on the band (overflow: hidden)
    static let rx0 = 106.0, ry0 = 590.0            // the user's position at capture time
    static let arrowY = 270.0                      // the arrow stays at this y in the viewport
    static let arrowXRange: ClosedRange<Double> = 30...182
    static let newYMargin = 20.0                   // y < arrowY + 20 needs a new image (top is about to become positive, exposing a gap above)
    static let xLimit = 60.0                       // |x - 106| > 60 needs a new image
    static let turnLimit = 35.0

    /// Normalise to [0, 360).
    static func norm(_ d: Double) -> Double { let r = d.truncatingRemainder(dividingBy: 360); return r < 0 ? r + 360 : r }
    /// Normalise to (-180, 180].
    static func signed(_ d: Double) -> Double { let r = norm(d); return r > 180 ? r - 360 : r }

    /// Arrow angle on the image = current heading − image heading, in [0, 360). 0 = the arrow points up.
    static func arrowAngle(anchorBrg: Double, brg: Double) -> Double { norm(brg - anchorBrg) }

    /// Projects the position onto the anchor's image (floating point, may lie outside the image).
    static func project(_ a: MapAnchor, lat: Double, lng: Double) -> (x: Double, y: Double) {
        let dN = (lat - a.clat) * metersPerDegree
        let dE = (lng - a.clng) * metersPerDegree * cos(a.clat * .pi / 180)
        let b = a.brg * .pi / 180
        let fwd = dE * sin(b) + dN * cos(b)        // metres toward the top of the image
        let right = dE * cos(b) - dN * sin(b)      // metres toward the right of the image
        return (Double(a.rx) + right / a.mpp, Double(a.ry) - fwd / a.mpp)
    }

    /// Inverse of `project`: pixel -> coordinate.
    static func unproject(_ a: MapAnchor, x: Double, y: Double) -> (lat: Double, lng: Double) {
        let right = (x - Double(a.rx)) * a.mpp, fwd = (Double(a.ry) - y) * a.mpp
        let b = a.brg * .pi / 180
        let dE = right * cos(b) + fwd * sin(b), dN = fwd * cos(b) - right * sin(b)
        return (a.clat + dN / metersPerDegree, a.clng + dE / (metersPerDegree * cos(a.clat * .pi / 180)))
    }

    /// The background image's `top` in the viewport: arrowY - y, clamped to [viewH - imgH, 0] = [-320, 0]. At capture y = 590 so top = -320; moving forward y decreases, top rises toward 0.
    /// If no new image has arrived yet and top > 0, top is clamped to 0 (the image never exposes a gap) and the arrow moves up away from arrowY.
    static func panTop(y: Double) -> Double { min(max(arrowY - y, viewH - imgH), 0) }

    /// Is a new background image needed (POSITION condition)? nil = no; "stale" = out of image (y < 270: top > 0; y > 720 or x outside 0...212);
    /// "edge" = nearly out of image (y < 290) or too far sideways (|x - 106| > 60).
    static func positionReason(x: Double, y: Double) -> String? {
        if x < 0 || x > imgW || y < arrowY || y > imgH { return "stale" }
        if y < arrowY + newYMargin || abs(x - rx0) > xLimit { return "edge" }
        return nil
    }

    /// Is a new background image needed? nil = no; "stale"/"edge" by position (see positionReason); "turn" = |arrow angle| > 35°.
    static func needsNewAnchor(x: Double, y: Double, angle: Double) -> String? {
        if let r = positionReason(x: x, y: y) { return r }
        if abs(signed(angle)) > turnLimit { return "turn" }
        return nil
    }

    /// The same thing but from a real coordinate + heading.
    static func needsNewAnchor(_ a: MapAnchor, lat: Double, lng: Double, brg: Double) -> String? {
        let p = project(a, lat: lat, lng: lng)
        return needsNewAnchor(x: p.x, y: p.y, angle: arrowAngle(anchorBrg: a.brg, brg: brg))
    }
}

/// Policy for sending the BACKGROUND image (replaces the old MapSendPolicy ≥10 m/20°/2 s). Send when ONE of these holds:
/// the projected position is nearly out of image (y < 290, or |x-106| > 60) · heading deviates > 35° continuously ≥ 2 s · a new route (reroute) · the band sends `mapreq` · no image yet (the band just switched to
/// map mode / reopened: `reset()`). Constraints: ≥ 4 s since the previous image (counted from when sending STARTED); standing still it does not resend for `mapreq` (except `none`: the band has no image);
/// there is no longer a "refresh after 10 s standing still".
struct MapAnchorPolicy {
    enum Decision: Equatable { case send(String), skip(String) }
    static let minGap: TimeInterval = 4
    static let turnHold: TimeInterval = 2
    static let stillSpeed = 0.5, stillMove = 3.0, stillTurn = 10.0

    private(set) var anchor: MapAnchor?                  // anchor of the most recently captured image
    private var lastStartAt: Date?
    private var lastRoute = 0
    private var devSince: Date?                          // when the heading deviation > 35° began (nil = not deviating)

    var hasSent: Bool { lastStartAt != nil }
    var lastStart: Date? { lastStartAt }

    mutating func decide(now: Date, coord: CLLocationCoordinate2D, heading: Double, speed: Double, route: Int, request: String? = nil) -> Decision {
        guard let at = lastStartAt else { return .send("first image") }
        var why: String?
        if route != lastRoute { why = "new route" }
        if let a = anchor {
            let p = MapAnchorMath.project(a, lat: coord.latitude, lng: coord.longitude)
            let ang = MapAnchorMath.arrowAngle(anchorBrg: a.brg, brg: heading)
            if abs(MapAnchorMath.signed(ang)) > MapAnchorMath.turnLimit {
                if devSince == nil { devSince = now }
            } else { devSince = nil }
            if why == nil, let r = MapAnchorMath.positionReason(x: p.x, y: p.y) { why = r == "stale" ? "out of image ahead" : (p.y < MapAnchorMath.arrowY + MapAnchorMath.newYMargin ? "running out of image ahead (y<290)" : "sideways offset >60 px") }
            if why == nil, let d = devSince, now.timeIntervalSince(d) >= Self.turnHold { why = "heading deviation >35° for ≥2 s" }
            if why == nil, let r = request {
                let still = speed < Self.stillSpeed && NavGeo.dist(CLLocationCoordinate2D(latitude: a.clat, longitude: a.clng), coord) < Self.stillMove
                    && MapCameraMath.angleDiff(a.brg, heading) < Self.stillTurn
                if r != "none" && still { return .skip("standing still") }
                why = "band asked (\(r))"
            }
        } else if why == nil {
            // the first image started sending but capture did not finish / failed (no anchor yet): retry every time, still subject to the 4 s pace
            why = request.map { "band asked (\($0))" } ?? "first image (retry)"
        }
        guard let w = why else { return .skip("not needed") }
        if now.timeIntervalSince(at) < Self.minGap { return .skip("not yet \(Int(Self.minGap))s") }
        return .send(w)
    }

    /// Records an image that just STARTED sending (the pace counts from the start).
    mutating func didStart(now: Date, route: Int) { lastStartAt = now; lastRoute = route; devSince = nil }
    /// The image has been captured: from now on the position is projected onto this anchor.
    mutating func didRender(_ a: MapAnchor) { anchor = a }
    /// Forget the image sent: the next decision sends the first image right away (the band just entered map mode / reopened the page / a new navigation).
    mutating func reset() { lastStartAt = nil; anchor = nil; devSince = nil }
}

/// Small position message (~70 bytes) sent ~once per second while the band is in map mode: {"t":"pos","lat":..,"lng":..,"brg":..,"spd":..}.
enum MapPosMessage {
    static func json(lat: Double, lng: Double, brg: Double, spd: Double) -> String {
        String(format: "{\"t\":\"pos\",\"lat\":%.6f,\"lng\":%.6f,\"brg\":%.1f,\"spd\":%.1f}", lat, lng, MapAnchorMath.norm((MapAnchorMath.norm(brg) * 10).rounded() / 10), max(0, spd))
    }
}

/// The band's request for a new image: {"t":"mapreq","why":"edge|turn|stale|none"}. nil if it is not a mapreq; an unknown `why` counts as "stale".
enum MapReq {
    static func parse(_ o: [String: Any]) -> String? {
        guard o["t"] as? String == "mapreq" else { return nil }
        let w = o["why"] as? String ?? "stale"
        return ["edge", "turn", "stale", "none"].contains(w) ? w : "stale"
    }
}

/// A slot holding ONE waiting frame: when a new frame arrives the old waiting frame is dropped (no backlog queue).
struct LatestSlot<T> {
    private(set) var value: T?
    private(set) var dropped = 0
    var isEmpty: Bool { value == nil }
    mutating func offer(_ v: T) { if value != nil { dropped += 1 }; value = v }
    mutating func take() -> T? { defer { value = nil }; return value }
    mutating func clear() { value = nil }
}

extension SelfTest {
    /// Test cases for MAP mode (called from SelfTest.run).
    static func mapFrame() -> [String] {
        var r: [String] = []
        func chk(_ name: String, _ ok: Bool) { r.append((ok ? "OK  " : "FAIL ") + name) }
        // FIXED origin of the case set: the anchors/"golden" values below and tools/anchor_test.js are computed from exactly these coordinates; do not switch to DemoLocation.fallback.
        let here = CLLocationCoordinate2D(latitude: 10.8221, longitude: 106.6869)
        // camera (prompt 38): 212x720 image, the user at ry = 590 (≈ 81.9% of the height), every heading and every zoom level (span = metres covered by the whole image)
        var maxErr = 0.0
        for z in MapZoom.allCases {
            for h in stride(from: 0.0, to: 360.0, by: 37.0) {
                let c = MapCameraMath.center(position: here, heading: h, spanMeters: z.imageSpanMeters)
                maxErr = max(maxErr, abs(MapCameraMath.yFraction(position: here, center: c, heading: h, spanMeters: z.imageSpanMeters) - 590.0 / 720.0))
            }
        }
        chk("camera: position at 590/720 of the height = ry 590 (every heading/zoom, error < 0.005)", maxErr < 0.005 && Int((Double(MapCameraMath.imgH) * MapCameraMath.anchorY).rounded()) == MapCameraMath.targetRY && MapCameraMath.targetRY == 590 && MapCameraMath.imgH == 720)
        chk("zoom: imageSpanMeters = spanMeters × 720/400 (mpp stays 0.625/1.125/2)", MapZoom.allCases.map(\.imageSpanMeters) == [450, 810, 1440])
        let c0 = MapCameraMath.center(position: here, heading: 90, spanMeters: MapZoom.mid.imageSpanMeters)
        chk("camera: centre shifted 258.75 m ahead at zoom Mid (heading East -> longitude increases, latitude barely changes)", NavGeo.dist(here, c0) > 258 && NavGeo.dist(here, c0) < 259.5 && c0.longitude > here.longitude && abs(c0.latitude - here.latitude) < 1e-4)
        let ahead = NavGeo.offset(here, bearing: 0, meters: 400)   // 400 m ahead of the position = 141.25 m ahead of the image centre -> y = 0.5 - 141.25/810
        let cN = MapCameraMath.center(position: here, heading: 0, spanMeters: 810)
        chk("camera: a point 400 m ahead (zoom Mid) lies at y ≈ 0.3256", abs(MapCameraMath.yFraction(position: ahead, center: cN, heading: 0, spanMeters: 810) - 0.3256) < 0.005)
        chk("zoom Near/Mid/Far = 250/450/800 m", MapZoom.allCases.map(\.spanMeters) == [250, 450, 800])
        chk("heading: course when speed > 1 m/s", MapCameraMath.chooseHeading(course: 120, speed: 5, routeHeading: 30, last: 10) == 120)
        chk("heading: slow (≤ 1 m/s) or negative course uses the route heading, then the previous heading, then 0",
            MapCameraMath.chooseHeading(course: 120, speed: 0.5, routeHeading: 30, last: 10) == 30
            && MapCameraMath.chooseHeading(course: -1, speed: 10, routeHeading: 30, last: 10) == 30
            && MapCameraMath.chooseHeading(course: -1, speed: 10, routeHeading: nil, last: 10) == 10
            && MapCameraMath.chooseHeading(course: nil, speed: nil, routeHeading: nil, last: nil) == 0)
        chk("angleDiff across the 360 wrap", MapCameraMath.angleDiff(350, 10) == 20 && MapCameraMath.angleDiff(10, 350) == 20 && MapCameraMath.angleDiff(0, 180) == 180)

        // ---- anchor + pos (prompt 37): shared formulas; the band-side version is watch-app/band-nav/src/common/anchor.js (tools/anchor_test.js) ----
        func anc(_ brg: Double) -> MapAnchor { MapAnchor(clat: 10.8221, clng: 106.6869, rx: 106, ry: 590, brg: brg, mpp: 1.125) }
        func at(_ a: MapAnchor, _ bearing: Double, _ m: Double) -> (x: Double, y: Double) {
            let c = NavGeo.offset(CLLocationCoordinate2D(latitude: a.clat, longitude: a.clng), bearing: bearing, meters: m)
            return MapAnchorMath.project(a, lat: c.latitude, lng: c.longitude)
        }
        func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }
        let aN = anc(0), aE = anc(90)
        let n15 = at(aN, 0, 15), e15 = at(aE, 90, 15), s15 = at(aE, 180, 15)
        chk("anchor brg 0: 15 m North decreases y by 15/mpp, x unchanged", near(n15.y, 590 - 15 / 1.125, 0.05) && near(n15.x, 106, 0.05))
        chk("anchor brg 90: 15 m East decreases y by 15/mpp, x unchanged", near(e15.y, 590 - 15 / 1.125, 0.05) && near(e15.x, 106, 0.05))
        chk("anchor brg 90: 15 m South increases x by 15/mpp, y unchanged", near(s15.x, 106 + 15 / 1.125, 0.05) && near(s15.y, 590, 0.05))
        chk("anchor arrowAngle across the 360 wrap: (37.5→350)=312.5, (350→10)=20, (10→350)=340, equal = 0",
            MapAnchorMath.arrowAngle(anchorBrg: 37.5, brg: 350) == 312.5 && MapAnchorMath.arrowAngle(anchorBrg: 350, brg: 10) == 20
            && MapAnchorMath.arrowAngle(anchorBrg: 10, brg: 350) == 340 && MapAnchorMath.arrowAngle(anchorBrg: 123, brg: 123) == 0)
        chk("anchor signed: 340 -> -20, 20 -> 20, 180 -> 180, 181 -> -179",
            MapAnchorMath.signed(340) == -20 && MapAnchorMath.signed(20) == 20 && MapAnchorMath.signed(180) == 180 && MapAnchorMath.signed(181) == -179)
        var worst = 0.0, worstRound = 0.0
        for cam in [0.0, 37.5, 90, 133, 200, 271, 359] {
            for dir in [0.0, 25, 90, 147, 180, 233, 270, 340] {
                let a = anc(cam)
                let c = NavGeo.offset(CLLocationCoordinate2D(latitude: a.clat, longitude: a.clng), bearing: dir, meters: 100)
                let p = MapAnchorMath.project(a, lat: c.latitude, lng: c.longitude)
                let rel = NavGeo.rad(dir - cam)
                worst = max(worst, hypot(p.x - (106 + 100 / 1.125 * sin(rel)), p.y - (590 - 100 / 1.125 * cos(rel))))
                let back = MapAnchorMath.unproject(a, x: p.x, y: p.y)
                worstRound = max(worstRound, abs(back.lat - c.latitude) * 111_320, abs(back.lng - c.longitude) * 111_320)
            }
        }
        chk("anchor round trip: 100 m in every direction (7 image headings × 8 travel headings) lands on the right pixel (< 0.6 px)", worst < 0.6)
        chk("anchor round trip: unproject(project(p)) = p (< 1 cm)", worstRound < 0.01)
        // golden values shared with tools/anchor_test.js (band side)
        let a375 = anc(37.5)
        let g1 = MapAnchorMath.project(a375, lat: 10.8226, lng: 106.6875), g2 = MapAnchorMath.project(a375, lat: 10.8215, lng: 106.6860)
        let g0 = MapAnchorMath.project(a375, lat: 10.8221, lng: 106.6869)
        chk("anchor golden (matches tools/anchor_test.js, ry 590): (10.8226,106.6875)->(122.14539458, 515.24863006); (10.8215,106.6860)->(72.74626517, 690.35157572); origin -> (106, 590)",
            near(g1.x, 122.14539458, 1e-6) && near(g1.y, 515.24863006, 1e-6) && near(g2.x, 72.74626517, 1e-6) && near(g2.y, 690.35157572, 1e-6) && g0.x == 106 && g0.y == 590)
        chk("anchor panTop: y=590 -> -320 (at capture); y=450 -> -180; y=270 -> 0; y<270 clamps to 0; y>590 clamps to -320",
            MapAnchorMath.panTop(y: 590) == -320 && MapAnchorMath.panTop(y: 450) == -180 && MapAnchorMath.panTop(y: 270) == 0 && MapAnchorMath.panTop(y: 100) == 0 && MapAnchorMath.panTop(y: 700) == -320)
        chk("anchor positionReason: (106,590)/(106,290)/(166,400)/(46,400) -> nil; y 289.9 or |x-106| > 60 -> edge; y < 270, y > 720, x outside 0...212 -> stale",
            MapAnchorMath.positionReason(x: 106, y: 590) == nil && MapAnchorMath.positionReason(x: 106, y: 290) == nil && MapAnchorMath.positionReason(x: 166, y: 400) == nil && MapAnchorMath.positionReason(x: 46, y: 400) == nil
            && MapAnchorMath.positionReason(x: 106, y: 289.9) == "edge" && MapAnchorMath.positionReason(x: 106, y: 270) == "edge" && MapAnchorMath.positionReason(x: 166.1, y: 400) == "edge" && MapAnchorMath.positionReason(x: 45.9, y: 400) == "edge"
            && MapAnchorMath.positionReason(x: 106, y: 269.9) == "stale" && MapAnchorMath.positionReason(x: 106, y: 720.1) == "stale" && MapAnchorMath.positionReason(x: -1, y: 400) == "stale" && MapAnchorMath.positionReason(x: 212.1, y: 400) == "stale")
        chk("anchor needsNewAnchor: good position + angle 0 -> nil; angle > 35 (also 324) -> turn; exactly 35/325 -> nil; a bad position beats the angle",
            MapAnchorMath.needsNewAnchor(x: 106, y: 590, angle: 0) == nil && MapAnchorMath.needsNewAnchor(x: 106, y: 590, angle: 36) == "turn" && MapAnchorMath.needsNewAnchor(x: 106, y: 590, angle: 324) == "turn"
            && MapAnchorMath.needsNewAnchor(x: 106, y: 590, angle: 35) == nil && MapAnchorMath.needsNewAnchor(x: 106, y: 590, angle: 325) == nil
            && MapAnchorMath.needsNewAnchor(x: 106, y: 280, angle: 90) == "edge" && MapAnchorMath.needsNewAnchor(x: 106, y: 200, angle: 0) == "stale")
        let n350 = NavGeo.offset(here, bearing: 0, meters: 350)
        chk("anchor needsNewAnchor from a coordinate: 350 m ahead (y≈279) -> edge; 50 m -> nil; heading off by 40° -> turn",
            MapAnchorMath.needsNewAnchor(aN, lat: n350.latitude, lng: n350.longitude, brg: 0) == "edge"
            && MapAnchorMath.needsNewAnchor(aN, lat: here.latitude, lng: here.longitude, brg: 0) == nil
            && MapAnchorMath.needsNewAnchor(aN, lat: here.latitude, lng: here.longitude, brg: 40) == "turn")

        // ---- background image sending policy ----
        let t0 = Date(timeIntervalSince1970: 7000)
        var p = MapAnchorPolicy()
        func isSend(_ d: MapAnchorPolicy.Decision) -> Bool { if case .send = d { return true }; return false }
        chk("policy: no image yet (band just entered the map / reopened) -> send the first image right away", p.decide(now: t0, coord: here, heading: 0, speed: 0, route: 1) == .send("first image"))
        p.didStart(now: t0, route: 1); p.didRender(aN)
        let n50 = NavGeo.offset(here, bearing: 0, meters: 50)
        chk("policy: 50 m moved (y≈545, plenty of image ahead), straight heading -> not needed", p.decide(now: t0.addingTimeInterval(30), coord: n50, heading: 0, speed: 5, route: 1) == .skip("not needed"))
        var q = p
        chk("policy: running out of image ahead (350 m, y≈279 < 290): only 3 s -> wait for 4 s; at 4 s -> send",
            q.decide(now: t0.addingTimeInterval(3), coord: n350, heading: 0, speed: 5, route: 1) == .skip("not yet 4s")
            && q.decide(now: t0.addingTimeInterval(4), coord: n350, heading: 0, speed: 5, route: 1) == .send("running out of image ahead (y<290)"))
        let e70 = NavGeo.offset(here, bearing: 90, meters: 70 * 1.125)     // heading-up with a North-facing image: 70 px to the right -> |x-106| > 60
        var qx = p
        chk("policy: sideways offset 70 px (> 60) -> send (after 4 s); 50 px does not", qx.decide(now: t0.addingTimeInterval(5), coord: e70, heading: 0, speed: 5, route: 1) == .send("sideways offset >60 px")
            && qx.decide(now: t0.addingTimeInterval(5), coord: NavGeo.offset(here, bearing: 90, meters: 50 * 1.125), heading: 0, speed: 5, route: 1) == .skip("not needed"))
        // heading deviation > 35° must be continuous for ≥ 2 s
        q = p
        chk("policy: heading off by 40° for less than 2 s -> not needed; at 2 s -> send", q.decide(now: t0.addingTimeInterval(10), coord: here, heading: 40, speed: 5, route: 1) == .skip("not needed")
            && q.decide(now: t0.addingTimeInterval(11.9), coord: here, heading: 40, speed: 5, route: 1) == .skip("not needed")
            && q.decide(now: t0.addingTimeInterval(12), coord: here, heading: 40, speed: 5, route: 1) == .send("heading deviation >35° for ≥2 s"))
        q = p
        _ = q.decide(now: t0.addingTimeInterval(10), coord: here, heading: 40, speed: 5, route: 1)           // deviation begins
        _ = q.decide(now: t0.addingTimeInterval(11), coord: here, heading: 10, speed: 5, route: 1)           // straight again -> count restarts
        _ = q.decide(now: t0.addingTimeInterval(11.5), coord: here, heading: 40, speed: 5, route: 1)
        chk("policy: a heading deviation interrupted midway restarts the 2 s count", q.decide(now: t0.addingTimeInterval(13), coord: here, heading: 40, speed: 5, route: 1) == .skip("not needed")
            && isSend(q.decide(now: t0.addingTimeInterval(13.5), coord: here, heading: 40, speed: 5, route: 1)))
        q = p
        chk("policy: a heading deviation of exactly 35° does not count; 36° does (across the 360 wrap: image 0°, travelling 325° = -35)", { var z = p
            _ = z.decide(now: t0.addingTimeInterval(10), coord: here, heading: 35, speed: 5, route: 1)
            let a = z.decide(now: t0.addingTimeInterval(20), coord: here, heading: 35, speed: 5, route: 1)
            _ = z.decide(now: t0.addingTimeInterval(30), coord: here, heading: 324, speed: 5, route: 1)
            let b = z.decide(now: t0.addingTimeInterval(40), coord: here, heading: 324, speed: 5, route: 1)
            return a == .skip("not needed") && isSend(b) }())
        q = p
        chk("policy: a new route (reroute) sends, but still waits for 4 s", q.decide(now: t0.addingTimeInterval(2), coord: here, heading: 0, speed: 0, route: 2) == .skip("not yet 4s")
            && q.decide(now: t0.addingTimeInterval(4), coord: here, heading: 0, speed: 0, route: 2) == .send("new route"))
        q = p
        chk("policy: mapreq while standing still (edge/turn/stale) -> dropped; mapreq none -> send", q.decide(now: t0.addingTimeInterval(10), coord: here, heading: 0, speed: 0, route: 1, request: "edge") == .skip("standing still")
            && q.decide(now: t0.addingTimeInterval(10), coord: here, heading: 0, speed: 0.2, route: 1, request: "stale") == .skip("standing still")
            && q.decide(now: t0.addingTimeInterval(10), coord: here, heading: 0, speed: 0, route: 1, request: "none") == .send("band asked (none)"))
        chk("policy: mapreq while moving (≥ 0.5 m/s) or after ≥ 3 m or a heading change ≥ 10° -> send (after 4 s)",
            isSend(q.decide(now: t0.addingTimeInterval(10), coord: here, heading: 0, speed: 3, route: 1, request: "edge"))
            && isSend(q.decide(now: t0.addingTimeInterval(10), coord: NavGeo.offset(here, bearing: 0, meters: 5), heading: 0, speed: 0, route: 1, request: "edge"))
            && isSend(q.decide(now: t0.addingTimeInterval(10), coord: here, heading: 12, speed: 0, route: 1, request: "turn"))
            && q.decide(now: t0.addingTimeInterval(3), coord: here, heading: 0, speed: 3, route: 1, request: "none") == .skip("not yet 4s"))
        chk("policy: standing still for long no longer does the '10 s refresh' (60 s still not needed)", p.decide(now: t0.addingTimeInterval(60), coord: here, heading: 0, speed: 0, route: 1) == .skip("not needed"))
        chk("policy: the pace counts from when the previous image STARTED sending (new didStart -> count 4 s again)", { var z = p
            z.didStart(now: t0.addingTimeInterval(20), route: 1)
            return z.decide(now: t0.addingTimeInterval(23), coord: n350, heading: 0, speed: 5, route: 1) == .skip("not yet 4s") && isSend(z.decide(now: t0.addingTimeInterval(24), coord: n350, heading: 0, speed: 5, route: 1)) }())
        var pf = MapAnchorPolicy()
        pf.didStart(now: t0, route: 1)                       // the first image started but capture failed: no anchor yet
        chk("policy: first image capture failed (no anchor yet) -> retry after 4 s", pf.decide(now: t0.addingTimeInterval(1), coord: here, heading: 0, speed: 0, route: 1) == .skip("not yet 4s")
            && pf.decide(now: t0.addingTimeInterval(4), coord: here, heading: 0, speed: 0, route: 1) == .send("first image (retry)")
            && pf.decide(now: t0.addingTimeInterval(4), coord: here, heading: 0, speed: 0, route: 1, request: "none") == .send("band asked (none)"))
        p.reset()
        chk("policy: reset -> send the first image", p.decide(now: t0, coord: here, heading: 0, speed: 0, route: 1) == .send("first image") && !p.hasSent)

        // ---- pos / mapreq / img messages with an anchor ----
        let pj = MapPosMessage.json(lat: 10.8221, lng: 106.6869, brg: -10.14, spd: 1.44)
        let po = (try? JSONSerialization.jsonObject(with: Data(pj.utf8))) as? [String: Any]
        chk("pos message: {t,lat,lng,brg,spd}, brg normalised to [0,360), spd 1 digit, < 100 bytes (~70)", po?["t"] as? String == "pos" && near(po?["lat"] as? Double ?? 0, 10.8221, 1e-9)
            && near(po?["lng"] as? Double ?? 0, 106.6869, 1e-9) && near(po?["brg"] as? Double ?? 0, 349.9, 1e-9) && near(po?["spd"] as? Double ?? -1, 1.4, 1e-9)
            && pj == "{\"t\":\"pos\",\"lat\":10.822100,\"lng\":106.686900,\"brg\":349.9,\"spd\":1.4}" && pj.utf8.count < 100 && pj.utf8.count > 60)
        chk("pos message: negative spd -> 0; brg 360 and 359.96 -> 0.0 (never writes 360.0)", MapPosMessage.json(lat: 1, lng: 2, brg: 360, spd: -3).contains("\"brg\":0.0,\"spd\":0.0") && MapPosMessage.json(lat: 1, lng: 2, brg: 359.96, spd: 1).contains("\"brg\":0.0,"))
        chk("mapreq: parse why edge/turn/stale/none; unknown or missing why -> stale; other messages -> nil",
            MapReq.parse(["t": "mapreq", "why": "edge"]) == "edge" && MapReq.parse(["t": "mapreq", "why": "none"]) == "none" && MapReq.parse(["t": "mapreq", "why": "turn"]) == "turn"
            && MapReq.parse(["t": "mapreq", "why": "xyz"]) == "stale" && MapReq.parse(["t": "mapreq"]) == "stale" && MapReq.parse(["t": "hi"]) == nil)
        chk("img + anchor: EVERY chunk has clat, clng, rx, ry, brg, mpp (6 decimals; mpp 3)", (0..<3).allSatisfy { i in
            let m = ImgChunking.message(id: 5, n: 3, i: i, fmt: .jpg, w: 212, h: 720, d: "AAAA", use: "map", pipeline: true, anchor: MapAnchor(clat: 10.8221, clng: 106.6869, rx: 106, ry: 590, brg: 37.54, mpp: 1.1254))
            let o = (try? JSONSerialization.jsonObject(with: Data(m.utf8))) as? [String: Any]
            return near(o?["clat"] as? Double ?? 0, 10.8221, 1e-9) && near(o?["clng"] as? Double ?? 0, 106.6869, 1e-9) && o?["rx"] as? Int == 106 && o?["ry"] as? Int == 590
                && near(o?["brg"] as? Double ?? 0, 37.5, 1e-9) && near(o?["mpp"] as? Double ?? 0, 1.125, 1e-9) && m.contains("\"clat\":10.822100,\"clng\":106.686900") && o?["i"] as? Int == i
        })
        chk("anchor.rounded(): 6/6/1/3 digits, brg 359.96 -> 0", MapAnchor(clat: 10.82210049, clng: 106.68690051, rx: 106, ry: 590, brg: 359.96, mpp: 1.12549).rounded()
            == MapAnchor(clat: 10.822100, clng: 106.686901, rx: 106, ry: 590, brg: 0, mpp: 1.125))
        chk("img without an anchor has no clat/mpp (LAB unchanged)", { let m = ImgChunking.message(id: 5, n: 2, i: 0, fmt: .jpg, w: 212, h: 400, d: "AAAA", use: "map"); return !m.contains("clat") && !m.contains("mpp") }())
        chk("Polyline.advance is kept (no longer used for the background image, lead removed)", Polyline([here, NavGeo.offset(here, bearing: 0, meters: 100)]).advance(from: 10, by: 20).along == 30)
        // drop the old frame
        var slot = LatestSlot<Int>()
        slot.offer(1); slot.offer(2); slot.offer(3)
        chk("LatestSlot: 3 frames arrive while busy -> keeps the newest, drops 2 old ones", slot.dropped == 2 && slot.take() == 3 && slot.isEmpty && slot.take() == nil)
        // cut the remaining route
        let line = Polyline([here, NavGeo.offset(here, bearing: 0, meters: 100), NavGeo.offset(here, bearing: 0, meters: 300)])
        let s1 = line.slice(from: 50, to: 200)
        chk("Polyline.slice: interpolates start/end, keeps the middle point (50 -> 200 m)", s1.count == 3 && abs(NavGeo.dist(s1[0], s1[2]) - 150) < 1 && abs(NavGeo.dist(s1[1], line.pts[1])) < 0.01)
        chk("Polyline.slice: clamps outside the route, from > to", line.slice(from: 290, to: 9999).count == 2 && line.slice(from: 400, to: 500).count == 1)
        // advance along the route: 100 m North then 100 m East
        let corner = NavGeo.offset(here, bearing: 0, meters: 100)
        let lnE = Polyline([here, corner, NavGeo.offset(corner, bearing: 90, meters: 100)])
        let ad0 = lnE.advance(from: 50, by: 30)
        chk("advance: within one segment (50 -> 80 m), heading North", abs(ad0.along - 80) < 0.01 && abs((ad0.heading ?? -1) - 0) < 1 && NavGeo.dist(ad0.coord, NavGeo.offset(here, bearing: 0, meters: 80)) < 1)
        let ad1 = lnE.advance(from: 50, by: 100)
        chk("advance: around a corner (50 + 100 = 150 m): 50 m East of the corner, heading East", abs(ad1.along - 150) < 0.01 && abs((ad1.heading ?? -1) - 90) < 1 && abs(NavGeo.dist(ad1.coord, corner) - 50) < 1)
        let ad2 = lnE.advance(from: 150, by: 5000)
        chk("advance: past the end of the route stops at the end, still has a heading", abs(ad2.along - lnE.total) < 0.01 && NavGeo.dist(ad2.coord, lnE.pts[2]) < 0.5 && abs((ad2.heading ?? -1) - 90) < 1)
        let ad3 = lnE.advance(from: 60, by: -30)
        chk("advance: negative metres count as 0; lead 0 keeps the point", abs(ad3.along - 60) < 0.01 && abs(lnE.advance(from: 60, by: 0).along - 60) < 0.01)
        chk("img message pipeline (p:1) and stress", {
            let m = ImgChunking.message(id: 5, n: 2, i: 1, fmt: .jpg, w: 212, h: 400, d: "AAAA", use: "map", pipeline: true)
            let o = (try? JSONSerialization.jsonObject(with: Data(m.utf8))) as? [String: Any]
            let ms = ImgChunking.message(id: 6, n: 1, i: 0, fmt: .jpg, w: 212, h: 400, d: "AAAA", stress: "R", sn: 42)
            let os = (try? JSONSerialization.jsonObject(with: Data(ms.utf8))) as? [String: Any]
            return o?["p"] as? Int == 1 && o?["use"] as? String == "map" && os?["stress"] as? String == "R" && os?["sn"] as? Int == 42 && os?["p"] == nil
                && !ImgChunking.message(id: 5, n: 2, i: 1, fmt: .jpg, w: 212, h: 400, d: "AAAA").contains("\"p\"")
        }())
        chk("img message has use=map", {
            let m = ImgChunking.message(id: 5, n: 2, i: 0, fmt: .jpg, w: 212, h: 400, d: "AAAA", use: "map")
            let o = (try? JSONSerialization.jsonObject(with: Data(m.utf8))) as? [String: Any]
            return o?["use"] as? String == "map" && o?["w"] as? Int == 212 && o?["h"] as? Int == 400 && o?["d"] as? String == "AAAA"
        }())
        chk("img message without use has no use field (LAB unchanged)", !ImgChunking.message(id: 5, n: 2, i: 0, fmt: .jpg, w: 212, h: 400, d: "AAAA").contains("\"use\""))
        return r
    }
}
