// NavGeo.swift — pure geometry + turn-type inference (no MapKit/UIKit dependency) so SelfTest can check it.
// MKRoute.Step has NO turn type, so it must be inferred: the angle between the heading of the last ~20 m of the previous segment and the first ~20 m of the next
// (positive = turn right), then keywords in the instruction sentence override it (roundabout / u-turn).
import Foundation
import CoreLocation

/// Default position when there is no GPS (and the origin of a few SelfTest cases): Notre-Dame Cathedral, Saigon.
enum DemoLocation {
    static let fallback = CLLocationCoordinate2D(latitude: 10.7798, longitude: 106.6990)
}

enum NavGeo {
    static let earthR = 6_371_000.0
    static func rad(_ d: Double) -> Double { d * .pi / 180 }
    static func deg(_ r: Double) -> Double { r * 180 / .pi }

    static func dist(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = rad(b.latitude - a.latitude), dLon = rad(b.longitude - a.longitude)
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(rad(a.latitude)) * cos(rad(b.latitude)) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthR * asin(min(1, sqrt(h)))
    }

    /// Bearing from a to b, 0..360 (0 = North, 90 = East).
    static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let y = sin(rad(b.longitude - a.longitude)) * cos(rad(b.latitude))
        let x = cos(rad(a.latitude)) * sin(rad(b.latitude)) - sin(rad(a.latitude)) * cos(rad(b.latitude)) * cos(rad(b.longitude - a.longitude))
        return (deg(atan2(y, x)) + 360).truncatingRemainder(dividingBy: 360)
    }

    /// The point `meters` away from p along `bearing` (degrees).
    static func offset(_ p: CLLocationCoordinate2D, bearing: Double, meters: Double) -> CLLocationCoordinate2D {
        let br = rad(bearing), dr = meters / earthR, lat1 = rad(p.latitude), lon1 = rad(p.longitude)
        let lat2 = asin(sin(lat1) * cos(dr) + cos(lat1) * sin(dr) * cos(br))
        let lon2 = lon1 + atan2(sin(br) * sin(dr) * cos(lat1), cos(dr) - sin(lat1) * sin(lat2))
        return CLLocationCoordinate2D(latitude: deg(lat2), longitude: deg(lon2))
    }

    /// Turn angle normalised into (-180, 180]: positive = turn right.
    static func turnAngle(from bIn: Double, to bOut: Double) -> Double {
        var a = (bOut - bIn).truncatingRemainder(dividingBy: 360)
        if a > 180 { a -= 360 }
        if a <= -180 { a += 360 }
        return a
    }

    static func maneuver(forAngle a: Double) -> String {
        let m = abs(a), right = a > 0
        if m < 20 { return "straight" }
        if m < 45 { return right ? "slight-right" : "slight-left" }
        if m < 135 { return right ? "right" : "left" }
        if m < 170 { return right ? "sharp-right" : "sharp-left" }
        return "uturn"
    }

    // MARK: text normalisation + keywords
    /// Lowercase, strip diacritics (đ -> d) so Vietnamese/English keywords match regardless of accents. // vi-keyword
    static func fold(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US")).replacingOccurrences(of: "đ", with: "d")   // vi-keyword: Vietnamese đ must be folded to d
    }

    /// Override by keyword; nil if there is no keyword.
    static func keywordManeuver(_ instructions: String) -> String? {
        let t = fold(instructions)
        for k in ["vong xuyen", "vong xoay", "bung binh", "roundabout", "rotary"] where t.contains(k) { return "roundabout" }
        for k in ["quay dau", "u-turn", "u turn", "uturn", "turn around"] where t.contains(k) { return "uturn" }
        return nil
    }

    /// Splits into words (letters/digits), already folded. "u-turn" -> ["u","turn"].
    static func words(_ s: String) -> [String] {
        fold(s).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// The part of the sentence BEFORE the preposition that names the street ("vào/lên/trên/onto/on/toward(s)"), folded, joined with spaces. // vi-keyword
    /// Street names often contain left/right/roundabout words ("Đường Bên Phải"), so the part after it must not be examined. // vi-keyword
    static func headWords(_ instructions: String) -> [String] {
        let stops: Set<String> = ["vao", "len", "tren", "onto", "on", "toward", "towards"]
        let w = words(instructions)
        guard let i = w.firstIndex(where: { stops.contains($0) }) else { return w }
        return Array(w[..<i])
    }

    /// Turn type inferred from the TEXT of the instruction (more reliable than geometry). nil if not recognised.
    /// Order: roundabout/u-turn -> left/right direction (by whole word) + degree (sharp/slight) -> straight.
    static func textManeuver(_ instructions: String) -> String? {
        let head = headWords(instructions)
        // A sentence starting with a preposition ("Vào vòng xoay, đi theo lối ra thứ 2" / "Enter the roundabout, take the 2nd exit") gives an empty head: only roundabout/u-turn // vi-keyword
        // are examined on the whole sentence; left/right are not (avoids "Vào Đường Bên Phải" ("onto Right Side Street") becoming a right turn). // vi-keyword
        let joined = (head.isEmpty ? words(instructions) : head).joined(separator: " ")
        for k in ["vong xuyen", "vong xoay", "bung binh", "roundabout", "rotary"] where joined.contains(k) { return "roundabout" }
        for k in ["quay dau", "u turn", "uturn", "turn around"] where joined.contains(k) { return "uturn" }

        var dir: Int?                                       // -1 left, +1 right: taken from the first word that appears
        for w in head {
            if w == "trai" || w == "left" { dir = -1; break }
            if w == "phai" || w == "right" { dir = 1; break }
        }
        if let d = dir {
            let side = d < 0 ? "left" : "right"
            if head.contains(where: { ["gat", "ngoat"].contains($0) || $0.hasPrefix("sharp") }) { return "sharp-" + side }
            if head.contains(where: { ["chech", "giu", "nhap", "keep", "bear"].contains($0) || $0.hasPrefix("slight") }) { return "slight-" + side }
            return side
        }
        let hj = head.joined(separator: " ")
        if hj.contains("di thang") || hj.contains("tiep tuc") { return "straight" }
        if head.contains(where: { ["continue", "straight", "head", "thang"].contains($0) }) { return "straight" }
        return nil
    }

    /// -1 if m is left, +1 if right, nil for straight/uturn/roundabout/arrive.
    static func side(of m: String) -> Int? {
        m.hasSuffix("left") ? -1 : (m.hasSuffix("right") ? 1 : nil)
    }

    /// The exit number of a roundabout in the instruction ("lối ra thứ 2", "lối ra thứ ba", "3rd exit", "second exit", "exit 2"); 1...9 or nil. // vi-keyword
    static func exitNumber(_ instructions: String) -> Int? {
        let t = fold(instructions)
        let words: [String: Int] = ["nhat": 1, "hai": 2, "ba": 3, "tu": 4, "nam": 5,
                                    "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5]
        let patterns = ["loi ra thu (\\d+)", "loi ra thu (nhat|hai|ba|tu|nam)",
                        "(\\d+)(?:st|nd|rd|th) exit", "(first|second|third|fourth|fifth) exit", "exit (\\d+)"]
        let ns = t as NSString
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > 1 else { continue }
            let g = ns.substring(with: m.range(at: 1))
            if let n = Int(g) ?? words[g], n >= 1, n <= 9 { return n }
        }
        return nil
    }

    /// The part after "vào |lên |onto |on " (if any), with the trailing full stop removed. // vi-keyword
    static func extractRoad(_ instructions: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "(?:^|\\s)(?:vào|lên|onto|on)\\s+(.+)$", options: [.caseInsensitive]) else { return "" }   // vi-keyword: "vào"/"lên" = "onto"
        let ns = instructions as NSString
        guard let m = re.firstMatch(in: instructions, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > 1 else { return "" }
        var road = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        while road.hasSuffix(".") || road.hasSuffix(",") { road.removeLast() }
        return road
    }

    /// Cuts to ≤ limit characters at a word boundary (adds "…" when cut; the total stays ≤ limit).
    static func truncate(_ s: String, _ limit: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count <= limit { return t }
        let cut = String(t.prefix(limit - 1))
        if let sp = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: sp) >= limit / 2 {
            return String(cut[..<sp]) + "…"
        }
        return cut + "…"
    }

    static func defaultText(_ m: String) -> String {
        switch m {
        case "straight": return String(localized: "Go straight")
        case "slight-left": return String(localized: "Bear left")
        case "left": return String(localized: "Turn left")
        case "sharp-left": return String(localized: "Turn sharp left")
        case "slight-right": return String(localized: "Bear right")
        case "right": return String(localized: "Turn right")
        case "sharp-right": return String(localized: "Turn sharp right")
        case "uturn": return String(localized: "Make a U-turn")
        case "roundabout": return String(localized: "Enter the roundabout")
        case "arrive": return String(localized: "Arrived")
        default: return ""
        }
    }
}

/// A polyline + cumulative distance (metres).
struct Polyline {
    let pts: [CLLocationCoordinate2D]
    let cum: [Double]
    var total: Double { cum.last ?? 0 }

    init(_ raw: [CLLocationCoordinate2D]) {
        var p: [CLLocationCoordinate2D] = []
        for c in raw where p.isEmpty || NavGeo.dist(p[p.count - 1], c) > 0.5 { p.append(c) }   // drop duplicate points
        pts = p
        var c: [Double] = p.isEmpty ? [] : [0]
        if p.count > 1 { for i in 1..<p.count { c.append(c[i - 1] + NavGeo.dist(p[i - 1], p[i])) } }
        cum = c
    }

    /// Coordinate at distance `along` (clamped to [0,total]).
    func coordinate(at along: Double) -> CLLocationCoordinate2D {
        guard pts.count > 1 else { return pts.first ?? CLLocationCoordinate2D() }
        let a = min(max(along, 0), total)
        var j = 0
        while j < pts.count - 2 && cum[j + 1] < a { j += 1 }
        let len = cum[j + 1] - cum[j]
        let t = len > 0 ? (a - cum[j]) / len : 0
        return CLLocationCoordinate2D(latitude: pts[j].latitude + (pts[j + 1].latitude - pts[j].latitude) * t,
                                      longitude: pts[j].longitude + (pts[j + 1].longitude - pts[j].longitude) * t)
    }

    /// Heading of the ~`span` m immediately BEFORE `along`.
    func headingBefore(_ along: Double, span: Double = 20) -> Double? {
        let p0 = coordinate(at: max(0, along - span)), p1 = coordinate(at: along)
        return NavGeo.dist(p0, p1) < 1 ? nil : NavGeo.bearing(p0, p1)
    }

    /// Heading of the ~`span` m immediately AFTER `along`.
    func headingAfter(_ along: Double, span: Double = 20) -> Double? {
        let p0 = coordinate(at: along), p1 = coordinate(at: min(total, along + span))
        return NavGeo.dist(p0, p1) < 1 ? nil : NavGeo.bearing(p0, p1)
    }

    /// Turn angle at `along` (positive = right); nil if there is not enough geometry.
    func turnAngle(at along: Double) -> Double? {
        guard let a = headingBefore(along), let b = headingAfter(along) else { return nil }
        return NavGeo.turnAngle(from: a, to: b)
    }

    /// Projects point p onto the segments [lo, hi]; returns the nearest (distance along the route, lateral offset, segment index).
    func project(_ p: CLLocationCoordinate2D, segments lo: Int, _ hi: Int) -> (along: Double, lateral: Double, seg: Int)? {
        guard pts.count > 1 else { return nil }
        let l = max(0, lo), h = min(pts.count - 2, hi)
        guard l <= h else { return nil }
        var best: (Double, Double, Int)?
        for j in l...h {
            let a = pts[j], b = pts[j + 1]
            let k = cos(NavGeo.rad(a.latitude)) * NavGeo.earthR * .pi / 180, kLat = NavGeo.earthR * .pi / 180
            let dx = (b.longitude - a.longitude) * k, dy = (b.latitude - a.latitude) * kLat
            let px = (p.longitude - a.longitude) * k, py = (p.latitude - a.latitude) * kLat
            let len2 = dx * dx + dy * dy
            let t = len2 > 0 ? min(1, max(0, (px * dx + py * dy) / len2)) : 0
            let lat = hypot(px - t * dx, py - t * dy)
            if best == nil || lat < best!.1 { best = (cum[j] + t * sqrt(len2), lat, j) }
        }
        return best.map { (along: $0.0, lateral: $0.1, seg: $0.2) }
    }
}

// MARK: steps (NavStep/NavRoute) and pure route building (prompt 39)
struct NavStep: Identifiable {
    let id: Int
    var m: String          // maneuver of this step (inferred); since prompt 39: at the `start` point (under the text-at-end convention that is the END of the step's polyline)
    var txt: String
    var road: String
    var start: Double      // distance along the route at this step's turn (m)
    var ex: Int? = nil     // roundabout exit number (only when m == "roundabout")
    var angle: Double? = nil   // geometric angle at the `start` point (degrees, positive = right); nil if it could not be measured / first step
    var src: String = ""       // source of m: "text" | "angle" | "default"
}

struct NavRoute {
    let line: Polyline
    var steps: [NavStep]
    let expectedTime: TimeInterval
    var notes: [String] = []      // notes from building the route (text and angle disagree...), applyRoute puts them in the log
}


/// One MKRoute step in pure form: the instruction sentence, polyline coordinates, distance (m).
struct RouteStepInput {
    var instructions: String
    var coords: [CLLocationCoordinate2D]
    var distance: Double
    init(instructions: String, coords: [CLLocationCoordinate2D], distance: Double? = nil) {
        self.instructions = instructions; self.coords = coords
        self.distance = distance ?? Polyline(coords).total
    }
}

/// MKRoute convention: the instruction of step k is the turn at the START of step k's polyline (.start) or at its END (.end, = the start of step k+1).
/// With MapKit data in Vietnam (2026-12) it is .end (docs/findings.md). Detected per route; a tie gives .end.
enum StepConvention: String { case start = "start", end = "end" }

enum RouteBuilder {
    /// Merges the step polylines, detects the text-at-start/text-at-end convention, then infers each step's maneuver.
    static func build(_ input: [RouteStepInput], expectedTime: TimeInterval) -> NavRoute? {
        var st = input
        while st.count > 1 && st[0].distance == 0 { st.removeFirst() }         // drop a zero-distance step at the start
        var merged: [CLLocationCoordinate2D] = []
        var startIdx: [Int] = []
        for s in st {
            startIdx.append(max(merged.count - 1, 0))
            for c in s.coords where merged.isEmpty || NavGeo.dist(merged[merged.count - 1], c) > 0.5 { merged.append(c) }
        }
        let line = Polyline(merged)
        guard line.pts.count >= 2, !st.isEmpty else { return nil }
        let total = line.total
        let n = st.count
        // distance along the route at the START of each step; the end of step k = the start of step k+1 (last step: the end of the route)
        let starts: [Double] = (0..<n).map { line.cum[min(startIdx[$0], line.cum.count - 1)] }
        let texts: [String?] = st.map { NavGeo.textManeuver($0.instructions.trimmingCharacters(in: .whitespacesAndNewlines)) }

        // --- convention detection: only count |angle| >= 30° of steps whose text says left/right ---
        var evaluated = 0, matchA = 0, matchB = 0
        for k in 0..<n {
            guard let t = texts[k], let side = NavGeo.side(of: t) else { continue }
            let aAng: Double? = k > 0 ? line.turnAngle(at: starts[k]) : nil
            let bAng: Double? = k < n - 1 ? line.turnAngle(at: starts[k + 1]) : nil
            let aOK = aAng.map { abs($0) >= 30 } ?? false, bOK = bAng.map { abs($0) >= 30 } ?? false
            guard aOK || bOK else { continue }
            evaluated += 1
            if aOK, (aAng! > 0 ? 1 : -1) == side { matchA += 1 }
            if bOK, (bAng! > 0 ? 1 : -1) == side { matchB += 1 }
        }
        let conv: StepConvention = matchA > matchB ? .start : .end
        var notes = ["NAV step convention: \(conv.rawValue) (matches \(conv == .end ? matchB : matchA)/\(evaluated), \(conv == .end ? "start" : "end") matches \(conv == .end ? matchA : matchB)/\(evaluated))"]

        var out: [NavStep] = []
        func mismatch(_ k: Int, _ t: String, _ a: Double?) {
            if let a = a, let ts = NavGeo.side(of: t), abs(a) >= 20, (a > 0 ? 1 : -1) != ts {
                notes.append(String(format: "NAV: step %d text=%@ angle=%+.0f° -> following text", k, t, a))
            }
        }
        func make(_ k: Int, m: String, raw: String, start: Double, ang: Double?, src: String) -> NavStep {
            NavStep(id: out.count, m: m,
                    txt: NavGeo.truncate(raw.isEmpty ? NavGeo.defaultText(m) : raw, 60),
                    road: NavGeo.truncate(NavGeo.extractRoad(raw), 40), start: start,
                    ex: m == "roundabout" ? NavGeo.exitNumber(raw) : nil, angle: ang, src: src)
        }

        if conv == .start {
            // old convention: the turn of step k is at the start of step k's polyline
            let lastIsArrive = st[n - 1].distance == 0 || starts[n - 1] >= total - 30
            for k in 0..<n {
                let raw = st[k].instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                let ang: Double? = k > 0 ? line.turnAngle(at: starts[k]) : nil
                var m = "straight", src = "default"
                if let t = texts[k] { m = t; src = "text"; mismatch(k, t, ang) }
                else if let a = ang { m = NavGeo.maneuver(forAngle: a); src = "angle" }
                if k == n - 1 && lastIsArrive { m = "arrive" }
                out.append(make(k, m: m, raw: raw, start: starts[k], ang: ang, src: src))
            }
            if !lastIsArrive { out.append(NavStep(id: out.count, m: "arrive", txt: NavGeo.defaultText("arrive"), road: "", start: total)) }
        } else {
            // new convention: the turn of step k is at the END of step k's polyline (= the start of step k+1); the last step = arrival at the end of the route
            for k in 0..<n {
                let raw = st[k].instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                if k == n - 1 {
                    // "arrived" (also when n == 1: there is only the end point)
                    out.append(make(k, m: "arrive", raw: raw, start: total, ang: nil, src: "default"))
                    continue
                }
                if k == 0, texts[0] == nil || texts[0] == "straight" {
                    // "Head… / Đi về hướng…": the leg from the starting point = go straight at point 0 (keeps the "just started" display style) // vi-keyword
                    out.append(make(0, m: "straight", raw: raw, start: 0, ang: nil, src: texts[0] == nil ? "default" : "text"))
                    continue
                }
                let pt = starts[k + 1]
                let ang = line.turnAngle(at: pt)
                var m = "straight", src = "default"
                if let t = texts[k] { m = t; src = "text"; mismatch(k, t, ang) }
                else if let a = ang { m = NavGeo.maneuver(forAngle: a); src = "angle" }
                // drop a straight step coinciding with the previous step (< 5 m) so two steps do not overlap
                if m == "straight", let prev = out.last, pt - prev.start < 5 { continue }
                out.append(make(k, m: m, raw: raw, start: max(pt, out.last?.start ?? 0), ang: ang, src: src))
            }
                // the "arrive" step keeps the end point of the route; the step before it must not go past it
            for i in 0..<out.count where out[i].m != "arrive" { out[i].start = min(out[i].start, total) }
            for i in out.indices { out[i] = NavStep(id: i, m: out[i].m, txt: out[i].txt, road: out[i].road, start: out[i].start, ex: out[i].ex, angle: out[i].angle, src: out[i].src) }
        }
        return NavRoute(line: line, steps: out, expectedTime: expectedTime, notes: notes)
    }
}

// MARK: SelfTest: text-at-start / text-at-end convention (prompt 39)
extension SelfTest {
    static func routeBuild() -> [String] {
        var r: [String] = []
        func chk(_ name: String, _ ok: Bool) { r.append((ok ? "OK  " : "FAIL ") + name) }
        // coordinates from (x east, y north) in metres around an origin
        let lat0 = DemoLocation.fallback.latitude, lng0 = DemoLocation.fallback.longitude
        func P(_ x: Double, _ y: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: lat0 + y / 111_320, longitude: lng0 + x / (111_320 * cos(lat0 * .pi / 180)))
        }
        func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }
        // U-shaped road: P0 (0,0) -> P1 (0,200) turn RIGHT -> P2 (100,200) turn RIGHT -> P3 (100,0)
        let p0 = P(0, 0), p1 = P(0, 200), p2 = P(100, 200), p3 = P(100, 0)

        // case 1: text at the END of the polyline (MapKit VN style): step 0 "turn right" ends at P1, step 1 "turn right" ends at P2, step 2 = arrival
        let endText = [RouteStepInput(instructions: "Turn right onto B Street", coords: [p0, p1]),
                       RouteStepInput(instructions: "Turn right onto C Street", coords: [p1, p2]),
                       RouteStepInput(instructions: "Arrive at the destination", coords: [p2, p3])]
        if let rt = RouteBuilder.build(endText, expectedTime: 100) {
            let s = rt.steps
            let note = rt.notes.first ?? ""
            chk("end convention: picks 'end' (matches 2/2, start 1/2)", note == "NAV step convention: end (matches 2/2, start matches 1/2)")
            chk("end convention: 3 steps right@P1 (≈200 m), right@P2 (≈300 m), arrive@end of route",
                s.count == 3 && s[0].m == "right" && s[1].m == "right" && s[2].m == "arrive"
                    && near(s[0].start, 200, 1) && near(s[1].start, 300, 1) && near(s[2].start, rt.line.total, 0.01))
            chk("end convention: angle taken at the new point (≈ +90°), road follows the right step",
                s.count == 3 && near(s[0].angle ?? 0, 90, 5) && near(s[1].angle ?? 0, 90, 5) && s[0].road == "B Street" && s[1].road == "C Street")
            chk("end convention: start increases, id = index", zip(s, s.dropFirst()).allSatisfy { $0.start <= $1.start } && s.enumerated().allSatisfy { $0.offset == $0.element.id })
        } else { chk("end convention: route can be built", false) }

        // case 2: text at the START of the polyline: step 0 "Head north", step 1 "turn right" starts at P1, step 2 "turn right" starts at P2 -> picks 'start'
        let startText = [RouteStepInput(instructions: "Head north on A Street", coords: [p0, p1]),
                         RouteStepInput(instructions: "Turn right onto B Street", coords: [p1, p2]),
                         RouteStepInput(instructions: "Turn right onto C Street", coords: [p2, p3])]
        if let rt = RouteBuilder.build(startText, expectedTime: 100) {
            let s = rt.steps
            chk("start convention: picks 'start' (matches 2/2, end 1/2)", (rt.notes.first ?? "") == "NAV step convention: start (matches 2/2, end matches 1/2)")
            chk("start convention: straight@0, right@P1 (≈200), right@P2 (≈300), virtual arrive@end of route",
                s.count == 4 && s[0].m == "straight" && s[1].m == "right" && s[2].m == "right" && s[3].m == "arrive"
                    && near(s[1].start, 200, 1) && near(s[2].start, 300, 1) && near(s[3].start, rt.line.total, 0.01))
        } else { chk("start convention: route can be built", false) }

        // case 3: no data (text that gives no direction) -> tie -> 'end'
        let none = [RouteStepInput(instructions: "Continue", coords: [p0, p1]), RouteStepInput(instructions: "Arrive", coords: [p1, p2])]
        chk("no data: a tie picks 'end'", (RouteBuilder.build(none, expectedTime: 10)?.notes.first ?? "").hasPrefix("NAV step convention: end"))

        // case 4: end convention, a "Head…" step at the start = straight at point 0; turn right at P2, turn left at P3 (going south then east), arrive at the end of the route
        let p4 = P(200, 0)
        let headEnd = [RouteStepInput(instructions: "Head north on A Street", coords: [p0, p1]),
                       RouteStepInput(instructions: "Turn right onto B Street", coords: [p1, p2]),
                       RouteStepInput(instructions: "Turn left onto C Street", coords: [p2, p3]),
                       RouteStepInput(instructions: "Arrive", coords: [p3, p4])]
        if let rt = RouteBuilder.build(headEnd, expectedTime: 100) {
            let s = rt.steps
            chk("end convention + Head: picks 'end' (matches 2/2, start 1/2)", (rt.notes.first ?? "") == "NAV step convention: end (matches 2/2, start matches 1/2)")
            chk("end convention + Head: straight@0, right@≈300, left@≈500 (angle ≈ -90°), arrive@end of route",
                s.count == 4 && s[0].m == "straight" && s[0].start == 0 && s[1].m == "right" && near(s[1].start, 300, 1)
                    && s[2].m == "left" && near(s[2].start, 500, 1) && near(s[2].angle ?? 0, -90, 5) && s[3].m == "arrive" && near(s[3].start, rt.line.total, 0.01))
        } else { chk("end convention + Head: route can be built", false) }

        // case 5: a straight step coinciding (< 5 m) with the previous one is dropped: "Continue" ends 2 m after P2
        let p2b = P(100, 198)
        let dup = [RouteStepInput(instructions: "Head north on A Street", coords: [p0, p1]),
                   RouteStepInput(instructions: "Turn right onto B Street", coords: [p1, p2]),
                   RouteStepInput(instructions: "Continue on B Street", coords: [p2, p2b]),
                   RouteStepInput(instructions: "Arrive", coords: [p2b, p3])]
        if let rt = RouteBuilder.build(dup, expectedTime: 100) {
            let ms = rt.steps.map { $0.m }
            chk("drop a straight step coinciding < 5 m: [straight, right, arrive]", ms == ["straight", "right", "arrive"] && rt.steps.enumerated().allSatisfy { $0.offset == $0.element.id })
        } else { chk("drop coinciding straight step: route can be built", false) }
        return r
    }
}
