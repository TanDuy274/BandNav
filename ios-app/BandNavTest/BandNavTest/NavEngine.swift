// NavEngine.swift — MapKit computes the route, tracks the position, sends instructions to the band (JSON v1, docs/nav-protocol.md).
// The real position and the SIMULATED position both go through handleFix(_:), so testing with the simulation tests the real pipeline.
import Foundation
import UIKit
import CoreLocation
import MapKit

enum TravelMode: String, CaseIterable, Identifiable {
    case walking, driving          // a motorbike uses "Drive" mode (.automobile)
    var id: String { rawValue }
    var title: String { self == .walking ? String(localized: "Walk") : String(localized: "Drive") }
    var transport: MKDirectionsTransportType { self == .walking ? .walking : .automobile }
    var activity: CLActivityType { self == .walking ? .fitness : .automotiveNavigation }
    var nearMeters: Double { self == .walking ? 30 : 150 }      // d below this -> vib=2
    var arriveMeters: Double { self == .walking ? 25 : 40 }     // rem below this -> arrived
}

struct Guidance: Equatable {
    var step: Int
    var m: String
    var d: Int
    var txt: String
    var road: String
    var nm: String
    var rem: Int
    var eta: Int           // epoch seconds
    var ex: Int? = nil     // roundabout exit number (only when m == "roundabout")
}

struct PlaceResult: Identifiable {
    let id = UUID()
    let name: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D
    let distance: Double?  // m from the current position
}

@MainActor
final class NavEngine: NSObject, ObservableObject, CLLocationManagerDelegate {
    enum Phase { case idle, routing, navigating, arrived }
    private enum LastMessage { case none, nav, state(String), end }

    @Published var phase: Phase = .idle
    @Published var status = String(localized: "Not navigating.")
    @Published var query = ""
    @Published var results: [PlaceResult] = []
    @Published var searching = false
    @Published var mode: TravelMode = .walking
    @Published var destination: PlaceResult?
    @Published var steps: [NavStep] = []
    @Published var guidance: Guidance?
    @Published var simulate = false
    @Published var simSpeed = 12.0                     // m/s, 5...40
    @Published var authStatus: CLAuthorizationStatus = .notDetermined
    @Published var demoRunning = false
    @Published var lateralNow: Double?                 // latest off-route distance (m) to look at on the UI
    @Published var clipboardHint = false                // the clipboard has a link/text (only hasURLs/hasStrings are checked, not read, so no "Allow Paste" box)
    @Published var linkBusy = false                    // reading the destination link (redirect / MKLocalSearch)
    @Published var linkMessage = ""                    // result / error of the latest link entry
    @Published var linkOK = true

    private let ble: BLEClient
    let mapStreamer: MapStreamer                          // map mode on the band (MapFrameStreamer.swift)
    private var routeSerial = 0                           // incremented on every new route (reroute) -> a new map frame
    private var turnAlong: Double?                        // distance along the route of the next turn (nil for the last step)
    private var lastMapHeading: Double?
    private let manager = CLLocationManager()
    private var lastLocation: CLLocation?
    private var route: NavRoute?
    private var tickTask: Task<Void, Never>?
    private var demoTask: Task<Void, Never>?

    // progress tracking
    private var segHint = 0
    private var offCount = 0
    private var lastReroute = Date.distantPast
    private var rerouting = false
    private var lastGoodFixAt = Date()
    private var gpsLost = false
    private var arrivedAt: Date?
    // sending messages
    private var lastGStep = -1
    private var nearFlagged = Set<Int>()
    private var pendingVib = 0
    private var dirty = false
    private var lastSentKey = ""
    private var lastSendAt = Date.distantPast
    private var lastMsg: LastMessage = .none
    private var navI = Int(Date().timeIntervalSince1970) - 1_760_000_000   // monotonically increasing even when the app is reopened
    // simulation
    private var simAlong = 0.0
    private var simLateral = 0.0

    var isActive: Bool { phase == .routing || phase == .navigating }

    /// For the map image LAB: the current position (nil if no fix yet) and the points of the route in use (empty if there is no route).
    var hereCoordinate: CLLocationCoordinate2D? { lastLocation?.coordinate }
    var routeCoordinates: [CLLocationCoordinate2D] { route?.line.pts ?? [] }

    init(ble: BLEClient) {
        self.ble = ble
        self.mapStreamer = MapStreamer(ble: ble)
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone        // every fix (~1 s): the map's pos message needs a new position ~every second (it used to be 5 m)
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true          // needs UIBackgroundModes=location in Info.plist
        manager.showsBackgroundLocationIndicator = true
        authStatus = manager.authorizationStatus
        ble.onBandMessage = { [weak self] text in self?.handleBandMessage(text) }
        ble.onBandAppOpened = { [weak self] in
            self?.ble.log("NAV: the quick app just opened (20/6) -> resending the last message.")
            self?.resendLast()
        }
        ble.shouldAutoReconnect = { [weak self] in self?.isActive ?? false }
        mapStreamer.turnDistance = { [weak self] in self?.guidance?.d }       // the safety net only resets the connection when the next turn is > 200 m away
    }

    private func log(_ s: String) { ble.log(s) }

    // MARK: permission + location
    func prepare() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        manager.requestLocation()
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        authStatus = m.authorizationStatus
        if authStatus == .authorizedWhenInUse || authStatus == .authorizedAlways { m.requestLocation() }
    }
    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        log("NAV: location error: \(error.localizedDescription)")
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let l = locs.last else { return }
        lastLocation = l
        if phase == .navigating && !simulate { handleFix(l); trySend() }   // when simulating, ignore the real position
    }

    // MARK: finding the destination
    func search() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = q
        let here = lastLocation
        if let c = here?.coordinate { req.region = MKCoordinateRegion(center: c, latitudinalMeters: 20_000, longitudinalMeters: 20_000) }
        Task {
            do {
                let resp = try await MKLocalSearch(request: req).start()
                results = resp.mapItems.prefix(10).map { item in
                    let c = item.placemark.coordinate
                    return PlaceResult(name: item.name ?? String(localized: "(unnamed)"), subtitle: item.placemark.title ?? "", coordinate: c,
                                       distance: here.map { $0.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude)) })
                }
                status = results.isEmpty ? String(localized: "No results for \"\(q)\".") : String(localized: "Choose a result.")
            } catch {
                status = String(localized: "Search failed: \(error.localizedDescription)")
            }
            searching = false
        }
    }

    func choose(_ p: PlaceResult) {
        destination = p; results = []; query = p.name
        status = String(localized: "Destination: \(p.name)")
    }

    // MARK: destination from an Apple Maps / Google Maps link (DestinationLink.swift, docs/destination-links.md)
    /// `text`: a link or shared text. Only sets the destination (does NOT start navigation by itself); refused while navigating.
    func importLink(_ text: String, via: String) {
        guard !isActive else {
            linkOK = false; linkMessage = String(localized: "Navigating: stop first, then change the destination.")
            log("LINK (\(via)): ignored because navigation is running."); return
        }
        guard !linkBusy else { return }
        linkBusy = true; linkOK = true; linkMessage = String(localized: "Reading link…")
        log("LINK (\(via)): \(text.count) characters, host=\(DestinationLink.hostForDisplay(text) ?? "?")")
        let here = lastLocation
        Task {
            let d = await DestinationLink.resolve(text, near: here) { [weak self] s in
                Task { @MainActor in self?.log("LINK: " + s) }
            }
            linkBusy = false
            guard let d = d else {
                let host = DestinationLink.hostForDisplay(text)
                linkOK = false
                linkMessage = String(localized: "Can't read this link") + (host.map { " (\($0))" } ?? "")
                log("LINK: unreadable (\(host ?? "no URL")).")
                return
            }
            let dist = here.map { $0.distance(from: CLLocation(latitude: d.coordinate.latitude, longitude: d.coordinate.longitude)) }
            choose(PlaceResult(name: d.name, subtitle: d.source, coordinate: d.coordinate, distance: dist))
            linkOK = true
            linkMessage = String(localized: "Received the destination from \(d.source). Tap Start navigation.")
            log("LINK: \(d.name) @ \(String(format: "%.5f,%.5f", d.coordinate.latitude, d.coordinate.longitude)) [\(d.source)]")
        }
    }

    /// Opened with `bandnav://go?url=<encoded link>`. Returns true if it was an app URL (to switch to the Navigate tab).
    @discardableResult
    func handleOpenURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "bandnav" else { return false }
        // bandnav://share: the extension already wrote the App Group, only bring the app forward (scenePhase will call consumePendingShare).
        if (url.host ?? "").lowercased() == "share" { consumePendingShare(); return true }
        if let text = DestinationLink.linkFromAppURL(url) {
            let fromShare = DestinationLink.queryItems(url).contains { $0.0.lowercased() == "src" && $0.1 == "share" }
            if fromShare { log("SHARE: received via url") }
            importLink(text, via: fromShare ? "share" : "bandnav://")
        } else {
            linkOK = false; linkMessage = String(localized: "The bandnav:// link has the wrong form (expected bandnav://go?url=...).")
            log("LINK: bandnav:// is missing the url parameter.")
        }
        return true
    }

    /// Called when the app enters the foreground: receives the destination the Share Extension left in the App Group (valid for 10 minutes).
    /// Returns true if something was received (to switch to the Navigate tab). While navigating it does NOT touch it (kept for next time).
    /// Called when the app enters the foreground. Does NOT read the clipboard content (reading it is what shows the "Allow Paste" box).
    func refreshClipboardHint() {
        #if canImport(UIKit)
        let pb = UIPasteboard.general
        clipboardHint = pb.hasURLs || pb.hasStrings
        #endif
    }

    @discardableResult
    func consumePendingShare() -> Bool {
        guard !isActive else { return false }
        guard let text = ShareHandoff.take() else { return false }
        log("SHARE: received via appgroup")
        importLink(text, via: "share")
        return true
    }

    // MARK: start / stop
    func startNavigation() {
        guard phase == .idle || phase == .arrived, let dest = destination else { return }
        guard let origin = lastLocation?.coordinate else {
            status = String(localized: "No current location yet. Grant location permission and try again.")
            prepare(); return
        }
        resetTracking()
        phase = .routing
        status = String(localized: "Finding a route...")
        manager.activityType = mode.activity
        manager.startUpdatingLocation()
        log("NAV start: \(mode == .walking ? "walking" : "driving") -> \(dest.name)\(simulate ? " [SIMULATED \(Int(simSpeed)) m/s]" : "")")
        sendState("routing")
        Task {
            do {
                let r = try await computeRoute(from: origin, to: dest.coordinate)
                guard phase == .routing else { return }          // stopped while searching
                applyRoute(r)
                phase = .navigating
                lastGoodFixAt = Date()
                status = String(localized: "Navigating.")
                startTicking()
                if let l = lastLocation, !simulate { handleFix(l) } else if simulate { stepSimulation(initial: true) }
                mapStreamer.sendConfig()                       // default mode for the band (the band ignores it if the user already chose on the band)
                trySend(force: true)
            } catch {
                log("NAV could not find a route: \(error.localizedDescription)")
                status = String(localized: "Could not find a route: \(error.localizedDescription)")
                stopNavigation(sendEnd: true)
            }
        }
    }

    func stopNavigation(sendEnd send: Bool) {
        tickTask?.cancel(); tickTask = nil
        manager.stopUpdatingLocation()
        let was = phase
        phase = .idle
        route = nil; steps = []; guidance = nil; lateralNow = nil
        mapStreamer.reset(); turnAlong = nil
        if was != .idle { status = String(localized: "Navigation stopped.") }
        if send { sendEnd() }
        log("NAV navigation stopped.")
    }

    private func resetTracking() {
        segHint = 0; offCount = 0; lastReroute = .distantPast; rerouting = false
        gpsLost = false; arrivedAt = nil
        lastGStep = -1; nearFlagged = []; pendingVib = 0; dirty = false; lastSentKey = ""
        simAlong = 0; simLateral = 0
        guidance = nil; lateralNow = nil
    }

    private func applyRoute(_ r: NavRoute) {
        route = r
        steps = r.steps
        routeSerial += 1
        segHint = 0; offCount = 0
        lastGStep = -1; nearFlagged = []; pendingVib = 0; dirty = true; lastSentKey = ""
        simAlong = 0; simLateral = 0
        r.notes.forEach { log($0) }
        log("NAV route: \(Int(r.line.total))m, \(r.steps.count) steps, ~\(Int(r.expectedTime / 60)) min.")
    }

    // MARK: MKDirections -> NavRoute
    private func computeRoute(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) async throws -> NavRoute {
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
        req.transportType = mode.transport
        req.requestsAlternateRoutes = false
        let resp = try await MKDirections(request: req).calculate()
        guard let r = resp.routes.first, let built = NavEngine.buildRoute(r) else {
            throw NSError(domain: "NavEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Empty route")])
        }
        return built
    }

    /// MKRoute -> the pure input of RouteBuilder (instructions + polyline coordinates + distance of each step). The core (merging polylines, detecting the text-at-start/
    /// text-at-end convention, inferring the maneuver) lives in NavGeo.swift (`RouteBuilder`) so SelfTest can check it.
    static func buildRoute(_ r: MKRoute) -> NavRoute? {
        let inputs: [RouteStepInput] = r.steps.map { s in
            let poly = s.polyline
            var cs = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: poly.pointCount)
            if poly.pointCount > 0 { poly.getCoordinates(&cs, range: NSRange(location: 0, length: poly.pointCount)) }
            return RouteStepInput(instructions: s.instructions, coords: cs, distance: s.distance)
        }
        return RouteBuilder.build(inputs, expectedTime: r.expectedTravelTime)
    }

    // MARK: position-processing pipeline (real + simulated)
    func handleFix(_ loc: CLLocation) {
        guard phase == .navigating, let route = route else { return }
        let acc = loc.horizontalAccuracy
        guard acc >= 0 && acc < 100 else { return }                       // bad fix: treated as none
        lastGoodFixAt = Date()
        if gpsLost { gpsLost = false; dirty = true; log("NAV GPS is back.") }

        // project onto the route: back at most 5 segments, forward up to ~300 m to avoid jumping backward/far ahead
        let line = route.line
        var hi = segHint
        while hi < line.pts.count - 2 && line.cum[hi + 1] - line.cum[segHint] <= 300 { hi += 1 }
        guard let pr = line.project(loc.coordinate, segments: segHint - 5, hi) else { return }
        segHint = pr.seg
        lateralNow = pr.lateral

        // off-route: > max(40 m, 1.5×accuracy), 3 consecutive fixes (accuracy < 50 m)
        if pr.lateral > max(40, 1.5 * acc) && acc < 50 { offCount += 1 } else { offCount = 0 }
        if offCount >= 3 && !rerouting && Date().timeIntervalSince(lastReroute) >= 15 {
            reroute(from: loc.coordinate, lateral: pr.lateral)
            return
        }
        updateGuidance(along: pr.along)
        offerMapFrame(loc, along: pr.along, route: route)
    }

    /// Map mode: feeds the REAL position/heading/speed/remaining route to MapStreamer. It sends pos ~once per second and decides itself whether a new background image is needed
    /// (MapAnchorPolicy), only when the band is in view=map. There is no "draw ahead of the position" (lead) any more: the position between two images is handled by pos, the band moves the arrow.
    private func offerMapFrame(_ loc: CLLocation, along: Double, route: NavRoute) {
        guard phase == .navigating else { return }
        let line = route.line
        let speed = max(0, loc.speed)                       // simulation: loc.speed = the simulated speed
        let routeH = line.headingAfter(along) ?? line.headingBefore(along)
        let h = MapCameraMath.chooseHeading(course: loc.course >= 0 ? loc.course : nil, speed: loc.speed >= 0 ? loc.speed : nil,
                                            routeHeading: routeH, last: lastMapHeading)
        lastMapHeading = h
        var turn: CLLocationCoordinate2D?, turnB: Double?
        if let ta = turnAlong, ta > along {
            turn = line.coordinate(at: ta); turnB = line.headingAfter(ta)
        }
        let span = MapSettings.zoom.spanMeters
        mapStreamer.offer(MapFrameInput(coord: loc.coordinate, heading: h, speed: speed, route: routeSerial,
                                        remaining: line.slice(from: along, to: along + span * 2), turn: turn, turnBearing: turnB))
    }

    private func reroute(from c: CLLocationCoordinate2D, lateral: Double) {
        guard let dest = destination else { return }
        rerouting = true; lastReroute = Date(); offCount = 0
        log("NAV off route \(Int(lateral)) m -> finding a new route")
        status = String(localized: "Off route, finding a new route...")
        sendState("reroute")
        Task {
            do {
                let r = try await computeRoute(from: c, to: dest.coordinate)
                if phase == .navigating {
                    applyRoute(r); status = String(localized: "Navigating.")
                    lastGoodFixAt = Date()
                    trySend(force: true)
                }
            } catch {
                log("NAV reroute failed: \(error.localizedDescription)")
            }
            rerouting = false
        }
    }

    /// d is rounded to steps so it is only sent when the step changes.
    private func quantize(_ d: Double) -> Int {
        let q: Double = d >= 1000 ? 100 : d >= 200 ? 50 : d >= 50 ? 10 : 5
        return Int((d / q).rounded() * q)
    }

    private func updateGuidance(along: Double) {
        guard let route = route, phase == .navigating else { return }
        let st = route.steps, total = route.line.total
        let rem = max(0, total - along)
        // the next step whose start point is still ahead
        let g = st.firstIndex { $0.start > along + 1 } ?? (st.count - 1)
        // just started: show step 0's "go straight" (the sentence "Head ... on X") until more than 30 m has been travelled
        let disp = (g == 1 && along < 30 && st.count > 2 && st[1].start > 80) ? 0 : g
        let cur = st[disp]
        let target = disp == 0 ? st[1] : st[g]
        let d = max(0, target.start - along)
        turnAlong = target.m == "arrive" ? nil : target.start
        let nmIdx = disp == 0 ? 1 : g + 1
        let nm = nmIdx < st.count && cur.m != "arrive" ? st[nmIdx].m : ""
        let etaSec = total > 0 ? route.expectedTime * rem / total : 0
        var m = cur.m, txt = cur.txt, road = cur.road, nmOut = nm
        if m == "arrive" && rem >= mode.arriveMeters {
            // last leg: m="arrive" makes the band show "Arrived", so only use it when really arrived; while still far, go straight, nm=arrive
            let name = destination?.name ?? ""
            m = "straight"; txt = NavGeo.truncate(name.isEmpty ? String(localized: "Go straight to the destination") : String(localized: "Continue to \(name)"), 60)
            road = NavGeo.truncate(name, 40); nmOut = "arrive"
        }
        let gd = Guidance(step: disp, m: m, d: quantize(d), txt: txt, road: road, nm: nmOut,
                          rem: Int(rem.rounded()), eta: Int(Date().timeIntervalSince1970 + etaSec),
                          ex: m == "roundabout" ? cur.ex : nil)
        guidance = gd

        if disp != lastGStep { lastGStep = disp; pendingVib = max(pendingVib, 1); dirty = true }
        if cur.m != "straight" && cur.m != "arrive" && d < mode.nearMeters && !nearFlagged.contains(disp) {
            nearFlagged.insert(disp); pendingVib = 2; dirty = true          // each vibration level only ONCE per step
        }
        let key = "\(disp)|\(gd.d)"
        if key != lastSentKey { dirty = true }

        if rem < mode.arriveMeters { arrive(); return }
        trySend()
    }

    // MARK: arrival
    private func arrive() {
        guard phase == .navigating else { return }
        phase = .arrived; arrivedAt = Date(); status = String(localized: "Arrived.")
        mapStreamer.reset()
        let name = NavGeo.truncate(destination?.name ?? "", 60)
        let g = Guidance(step: steps.count - 1, m: "arrive", d: 0, txt: name, road: "", nm: "", rem: 0,
                         eta: Int(Date().timeIntervalSince1970))
        guidance = g
        log("NAV arrived: \(name)")
        sendNav(g, vib: 2)
    }

    private func finishArrived() {
        stopNavigation(sendEnd: true)        // 30 s after arriving: send end and stop
        status = String(localized: "Arrived.")
    }

    // MARK: sending messages
    private func nextI() -> Int { navI += 1; return navI }

    private func json(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }

    /// Builds the nav message, keeping it < 400 bytes (shortens txt then road if needed).
    private func navJSON(i: Int, m: String, d: Int, txt: String, road: String, nm: String, rem: Int, eta: Int, vib: Int, ex: Int? = nil) -> String {
        var t = NavGeo.truncate(txt, 60), r = road
        func build() -> String {
            var o: [String: Any] = ["t": "nav", "v": 1, "i": i, "m": m, "d": d, "txt": t, "road": r, "nm": nm, "rem": rem, "eta": eta, "vib": vib]
            if m == "roundabout", let ex = ex, ex >= 1, ex <= 9 { o["ex"] = ex }   // only for m, not for nm
            return json(o)
        }
        var s = build()
        while s.utf8.count >= 400 && t.count > 12 { t = NavGeo.truncate(t, t.count - 10); s = build() }
        while s.utf8.count >= 400 && r.count > 8 { r = NavGeo.truncate(r, r.count - 10); s = build() }
        return s
    }

    /// vib: nil = take the pending level (and consume it); a number = force the value.
    @discardableResult
    private func sendNav(_ g: Guidance, vib: Int? = nil) -> Bool {
        let v = vib ?? pendingVib
        let s = navJSON(i: nextI(), m: g.m, d: g.d, txt: g.txt, road: g.road, nm: g.nm, rem: g.rem, eta: g.eta, vib: v, ex: g.ex)
        guard ble.sendToBand(s) else { return false }       // band not ready: keep dirty/vib to send later
        lastSendAt = Date(); lastMsg = .nav; dirty = false
        lastSentKey = "\(g.step)|\(g.d)"
        if vib == nil { pendingVib = 0 }
        return true
    }

    private func sendState(_ s: String) {
        let text: String
        switch s {
        case "routing": text = String(localized: "Finding a route...")
        case "reroute": text = String(localized: "Finding a new route...")
        default: text = String(localized: "iPhone lost GPS")
        }
        lastMsg = .state(s)
        if ble.sendToBand(json(["t": "state", "s": s, "txt": text])) { lastSendAt = Date() }
    }

    private func sendEnd() {
        lastMsg = .end
        if ble.sendToBand(json(["t": "end"])) { lastSendAt = Date() }
    }

    /// At most 1 message per second; sent when the step changes/the distance step changes or 10 s have passed with nothing sent (keep-alive).
    private func trySend(force: Bool = false) {
        guard phase == .navigating, let g = guidance else { return }
        let since = Date().timeIntervalSince(lastSendAt)
        if gpsLost { if since >= 10 { sendState("nogps") }; return }
        if dirty && (force || since >= 1.0) { sendNav(g) }
        else if since >= 10 { sendNav(g, vib: 0) }
    }

    /// hi / the quick app reopened: send the last message IMMEDIATELY (the newest nav with a new i, no vibration).
    func resendLast() {
        switch lastMsg {
        case .none: break
        case .end: sendEnd()
        case .state(let s): sendState(s)
        case .nav:
            if let g = guidance, phase == .navigating || phase == .arrived { sendNav(g, vib: 0) }
            if phase == .navigating { mapStreamer.sendConfig() }
        }
    }

    private func handleBandMessage(_ text: String) {
        guard let d = text.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let t = o["t"] as? String else { log("NAV: message from the band is not JSON v1: \(text.prefix(80))"); return }
        switch t {
        case "hi":
            log("NAV: the band sent hi -> resending the last message.")
            mapStreamer.sendLang()                         // language first, so the wait/nav screen is drawn in the right language
            resendLast()
            mapStreamer.bandReopened()                     // the page just opened/reappeared: the old background image may be gone, the first image is needed (if the band is in map mode)
        case "view":
            mapStreamer.bandViewChanged(o["m"] as? String ?? "")
        case "mapreq":
            mapStreamer.bandRequested(MapReq.parse(o) ?? "stale")
        case "stop":
            log("NAV: Stop tapped on the band -> navigation ends.")
            stopNavigation(sendEnd: true)
        default:
            log("NAV: message from the band t=\(t) (ignored).")
        }
    }

    // MARK: 1 s tick + simulation + GPS loss
    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                self?.tick()
            }
        }
    }

    private func tick() {
        if phase == .arrived {
            if let t = arrivedAt, Date().timeIntervalSince(t) >= 30 { finishArrived() }
            return
        }
        guard phase == .navigating else { return }
        if simulate { stepSimulation(initial: false) }
        mapStreamer.tick()
        if !gpsLost && Date().timeIntervalSince(lastGoodFixAt) > 15 {
            gpsLost = true
        log("NAV GPS lost for > 15 s")
            sendState("nogps")
        }
        trySend()
    }

    private func stepSimulation(initial: Bool) {
        guard let route = route else { return }
        if !initial { simAlong = min(route.line.total, simAlong + simSpeed) }
        let base = route.line.coordinate(at: simAlong)
        var c = base
        if simLateral != 0 {
            let hd = route.line.headingAfter(simAlong) ?? route.line.headingBefore(simAlong) ?? 0
            c = NavGeo.offset(base, bearing: hd + 90, meters: simLateral)
        }
        handleFix(CLLocation(coordinate: c, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                             course: -1, speed: simSpeed, timestamp: Date()))
    }

    /// "Simulate off-route": pushes the fake point 80 m sideways (until the new route is found).
    func injectOffRoute() {
        guard simulate, phase == .navigating else { return }
        simLateral = 80
        log("NAV simulation: pushing the position 80 m off the route")
    }

    // MARK: test the band UI (no route needed)
    static let demoManeuvers = ["straight", "slight-left", "left", "sharp-left", "slight-right", "right", "sharp-right",
                                "uturn", "roundabout", "arrive"]

    func runDemoTour() {
        demoTask?.cancel()
        demoRunning = true
        demoTask = Task { [weak self] in
            let ms = NavEngine.demoManeuvers
            for (k, m) in ms.enumerated() {
                guard let self = self, !Task.isCancelled else { break }
                let nm = k + 1 < ms.count ? ms[k + 1] : ""
                let txt = m == "arrive" ? String(localized: "Ben Thanh Restaurant") : String(localized: "\(NavGeo.defaultText(m)) onto Nguyen Hue")
                let s = self.navJSON(i: self.nextI(), m: m, d: m == "arrive" ? 0 : 600 - k * 55, txt: txt,
                                     road: m == "arrive" ? "" : "Nguyen Hue", nm: nm, rem: 2400 - k * 200,
                                     eta: Int(Date().timeIntervalSince1970) + 900, vib: m == "arrive" ? 2 : 1,
                                     ex: m == "roundabout" ? 2 : nil)
                self.ble.sendToBand(s)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            self?.demoRunning = false
        }
    }

    func stopDemoTour() {
        demoTask?.cancel(); demoTask = nil; demoRunning = false
    }

    func sendDemoState() { sendState("routing") }
    func sendDemoEnd() { sendEnd() }
}
