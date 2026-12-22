// DestinationLink.swift — reads the destination from the link/shared text of Apple Maps and Google Maps (docs/destination-links.md).
// The parse part is pure functions (no network) so SelfTest can check it; only resolve(_:) touches the network:
//   - follows the redirects of short links, ONLY to allow-listed Apple/Google hosts, at most 6 hops;
//   - MKLocalSearch when the link has only a name/address and no coordinates.
// Written from the observed URL format, without using outside source code.
import Foundation
import CoreLocation
import MapKit

struct Destination {
    var name: String
    var coordinate: CLLocationCoordinate2D
    var source: String            // e.g. "Google Maps", "Apple Maps (searched by name)"
}

/// Result of parsing ONE url (redirects not followed, no search yet).
struct ParsedLink {
    var vendor: DestinationLink.Vendor?     // nil = unsupported host/scheme
    var coordinate: CLLocationCoordinate2D?
    var name: String?
    var address: String?
    var isShort = false                     // short link: the redirect must be followed to get the information
    var displayName: String? { name ?? address }
}

enum DestinationLink {
    enum Vendor {
        case apple, google, geo
        var title: String {
            switch self {
            case .apple: return "Apple Maps"
            case .google: return "Google Maps"
            case .geo: return String(localized: "geo: link")
            }
        }
    }
    typealias Log = @Sendable (String) -> Void

    static let maxHops = 6

    // MARK: - resolve (uses the network)

    /// `text` is a link or shared text with extra words ("Place name\nhttps://..."), or "lat,lng".
    static func resolve(_ text: String, near: CLLocation? = nil, log: Log = { _ in }) async -> Destination? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let c = parseLatLng(trimmed), let v = valid(c) {
            return Destination(name: coordinateName(v), coordinate: v, source: String(localized: "Coordinates"))
        }
        guard var url = firstURL(in: trimmed) else { log("no URL found in the text"); return nil }
        var p = parse(url)
        guard p.vendor != nil else { log("unsupported host: \(url.host ?? url.scheme ?? "?")"); return nil }
        log("source \(p.vendor!.title), short=\(p.isShort), has coordinates=\(p.coordinate != nil)")

        // missing coordinates and (a short link, or no name and no address) -> follow the redirect
        if p.coordinate == nil && (p.isShort || p.displayName == nil) {
            url = await followRedirects(url, log: log)
            p = parse(url)
            log("after redirect: \(url.host ?? "?") coordinates=\(p.coordinate != nil) name=\(p.displayName != nil)")
            if p.vendor == nil { return nil }
        }
        let textName = p.displayName == nil ? nameLine(in: trimmed) : nil     // the line of text that came with the share
        let source = p.vendor?.title ?? String(localized: "Maps")
        if let c = p.coordinate {
            return Destination(name: p.displayName ?? textName ?? coordinateName(c), coordinate: c, source: source)
        }
        // no coordinates: search by name/address around the current position
        var qs: [String] = []
        let nm = p.name ?? textName
        if let n = nm, let a = p.address { qs.append(n + ", " + a) }
        if let a = p.address { qs.append(a) }
        if let n = nm { qs.append(n) }
        var seen = Set<String>()
        qs = qs.filter { seen.insert($0).inserted }
        guard !qs.isEmpty else { log("no coordinates, name or address"); return nil }
        guard let item = await search(qs, near: near, log: log) else { return nil }
        let c = item.placemark.coordinate
        guard let v = valid(c) else { return nil }
        return Destination(name: nm ?? item.name ?? p.address ?? coordinateName(v), coordinate: v, source: String(localized: "\(source) (searched by name)"))
    }

    /// Host to show in the error message (the whole long URL is not printed on the UI).
    static func hostForDisplay(_ text: String) -> String? {
        guard let u = firstURL(in: text) else { return nil }
        return u.host ?? u.scheme
    }

    /// `bandnav://go?url=<encoded link>` (or `text=`) -> the link/text string; nil if the form is wrong.
    static func linkFromAppURL(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "bandnav", (url.host ?? "").lowercased() == "go" else { return nil }
        for (k, v) in queryItems(url) where ["url", "text"].contains(k.lowercased()) && !v.trimmingCharacters(in: .whitespaces).isEmpty {
            return v
        }
        return nil
    }

    // MARK: - pure parse

    static func parse(_ url: URL) -> ParsedLink {
        var out = ParsedLink()
        guard let v = vendor(of: url) else { return out }
        out.vendor = v
        out.isShort = isShortLink(url)
        switch v {
        case .apple: parseApple(url, &out)
        case .google, .geo: parseGoogle(url, &out)
        }
        if let c = out.coordinate { out.coordinate = valid(c) }
        return out
    }

    static func vendor(of url: URL) -> Vendor? {
        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "maps": return .apple
        case "comgooglemaps", "comgooglemapsurl": return .google
        case "geo": return .geo
        case "http", "https": break
        default: return nil
        }
        let h = host(url), p = url.path.lowercased()
        if h == "maps.apple.com" || h == "maps.apple" { return .apple }
        if h == "maps.app.goo.gl" { return .google }
        if h == "goo.gl" && p.hasPrefix("/maps") { return .google }
        if isGoogleHost(h) && (h.hasPrefix("maps.") || p.hasPrefix("/maps")) { return .google }
        return nil
    }

    static func isShortLink(_ url: URL) -> Bool {
        let h = host(url), p = url.path
        if h == "maps.app.goo.gl" { return true }
        if h == "goo.gl" { return p.hasPrefix("/maps") }
        if h == "maps.apple" { return true }                       // maps.apple/p/...
        if h == "maps.apple.com" { return p.hasPrefix("/p/") }
        return false
    }

    private static func host(_ url: URL) -> String {
        var h = (url.host ?? "").lowercased()
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    /// google.com, google.com.vn, google.co.uk, google.fr, including prefixes (www., maps., consent.).
    static func isGoogleHost(_ h: String) -> Bool {
        let labels = h.split(separator: ".").map(String.init)
        guard let i = labels.firstIndex(of: "google") else { return false }
        let tail = labels.count - 1 - i
        return i <= 2 && tail >= 1 && tail <= 2
    }

    // Apple: ?ll=lat,lng&q=Name | ?address=… | ?daddr=… | /place?coordinate=lat,lng&name=… | /p/<id> (short)
    private static func parseApple(_ url: URL, _ out: inout ParsedLink) {
        let items = queryItems(url)
        let nameP = param(items, "name"), q = param(items, "q"), addr = param(items, "address"), daddr = param(items, "daddr")
        var coord = param(items, "coordinate").flatMap(parseLatLng) ?? param(items, "ll").flatMap(parseLatLng)
        if coord == nil, let d = daddr { coord = parseLatLng(d) }
        if coord == nil, let s = q { coord = parseLatLng(s) }
        out.coordinate = coord
        out.name = clean(nameP) ?? plainText(q)
        out.address = clean(addr) ?? plainText(daddr)
    }

    // Google: coordinate order !3d!4d (the exact point) > @lat,lng > q/query/destination/daddr = lat,lng > ll/center.
    // Name from /place/<name>/, /search/<name>/, /dir/<from>/<to>/ or the q/query/destination parameter.
    // `@` is the viewport centre so it is used ONLY for /place/ links or links with only `@` (no name, no q).
    private static func parseGoogle(_ url: URL, _ out: inout ParsedLink) {
        let items = queryItems(url)
        let decoded = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        let segs = pathSegments(url)

        if url.scheme?.lowercased() == "geo" {                      // geo:lat,lng?q=...
            out.coordinate = parseLatLng(url.path)
        }
        var coord: CLLocationCoordinate2D? = out.coordinate
        var name: String?

        func take(after key: String) -> String? {
            guard let i = segs.firstIndex(of: key), i + 1 < segs.count else { return nil }
            let s = segs[i + 1]
            return s.hasPrefix("@") || s.hasPrefix("data=") ? nil : s
        }
        let isPlace = segs.contains("place")
        var dirCoord: CLLocationCoordinate2D?
        var placeCoord: CLLocationCoordinate2D?
        if let i = segs.firstIndex(of: "dir") {
            let rest = segs[(i + 1)...].filter { !$0.hasPrefix("@") && !$0.hasPrefix("data=") && !$0.isEmpty }
            if let dest = rest.last { if let c = parseLatLng(dest) { dirCoord = c } else { name = clean(dest) } }
        }
        if let s = take(after: "place") { if let c = parseLatLng(s) { placeCoord = c } else { name = name ?? clean(s) } }
        if let s = take(after: "search") { if let c = parseLatLng(s) { placeCoord = placeCoord ?? c } else { name = name ?? clean(s) } }

        // query parameters
        var queryCoord: CLLocationCoordinate2D?
        var queryText: String?
        for key in ["destination", "daddr", "q", "query"] {
            guard let v = param(items, key) else { continue }
            if let c = parseLatLng(v) { queryCoord = queryCoord ?? c } else { queryText = queryText ?? clean(v) }
        }
        name = name ?? queryText

        if coord == nil { coord = dirCoord }
        if coord == nil, let m = match("!3d(-?\\d+(?:\\.\\d+)?)!4d(-?\\d+(?:\\.\\d+)?)", decoded),
           let la = Double(m[0]), let lo = Double(m[1]) { coord = CLLocationCoordinate2D(latitude: la, longitude: lo) }
        if coord == nil { coord = placeCoord }
        let allowAt = isPlace || (name == nil && queryCoord == nil)
        if coord == nil, allowAt, let m = match("@(-?\\d+(?:\\.\\d+)?),(-?\\d+(?:\\.\\d+)?)", url.path),
           let la = Double(m[0]), let lo = Double(m[1]) { coord = CLLocationCoordinate2D(latitude: la, longitude: lo) }
        if coord == nil { coord = queryCoord }
        if coord == nil { coord = (param(items, "ll") ?? param(items, "center")).flatMap(parseLatLng) }

        out.coordinate = coord
        out.name = name
    }

    // MARK: - utilities

    /// "lat,lng" (allows spaces, a ; instead of a comma). Does not check the value range (see valid).
    static func parseLatLng(_ s: String) -> CLLocationCoordinate2D? {
        guard let m = match("^\\s*(-?\\d{1,3}(?:\\.\\d+)?)\\s*[,;]\\s*(-?\\d{1,3}(?:\\.\\d+)?)\\s*$", s),
              let la = Double(m[0]), let lo = Double(m[1]) else { return nil }
        return CLLocationCoordinate2D(latitude: la, longitude: lo)
    }

    static func valid(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D? {
        guard abs(c.latitude) <= 90, abs(c.longitude) <= 180, !(abs(c.latitude) < 1e-9 && abs(c.longitude) < 1e-9) else { return nil }
        return c
    }

    static func coordinateName(_ c: CLLocationCoordinate2D) -> String {
        String(format: String(localized: "Location %.5f, %.5f"), c.latitude, c.longitude)
    }

    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// Text that is not coordinates (to use as a name/address).
    private static func plainText(_ s: String?) -> String? {
        guard let t = clean(s), parseLatLng(t) == nil else { return nil }
        return t
    }

    private static func match(_ pattern: String, _ s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (1..<m.numberOfRanges).map { ns.substring(with: m.range(at: $0)) }
    }

    /// "+" becomes a space BEFORE decoding %xx (right for form-style queries and Google paths).
    private static func decodePlus(_ s: String) -> String {
        s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s
    }

    static func queryItems(_ url: URL) -> [(String, String)] {
        guard let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery else { return [] }
        return q.split(separator: "&", omittingEmptySubsequences: true).map { part in
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (decodePlus(String(kv[0])), kv.count > 1 ? decodePlus(String(kv[1])) : "")
        }
    }

    private static func param(_ items: [(String, String)], _ key: String) -> String? {
        for (k, v) in items where k.lowercased() == key && !v.trimmingCharacters(in: .whitespaces).isEmpty { return v }
        return nil
    }

    private static func pathSegments(_ url: URL) -> [String] {
        let p = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        return p.split(separator: "/", omittingEmptySubsequences: true).map { decodePlus(String($0)) }
    }

    // MARK: - finding the URL in shared text

    private static let supportedSchemes: Set<String> = ["http", "https", "maps", "comgooglemaps", "comgooglemapsurl", "geo"]

    /// The FIRST URL in the text (prefers an Apple/Google Maps URL; otherwise the first URL).
    static func firstURL(in text: String) -> URL? {
        let all = urls(in: text)
        return all.first { vendor(of: $0) != nil } ?? all.first
    }

    static func urls(in text: String) -> [URL] {
        var found: [URL] = []
        // 1) split on whitespace: keeps a long URL with ! @ , ( ) characters intact
        for tok in text.split(whereSeparator: { $0.isWhitespace }) {
            let s = String(tok).trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'“”‘’.,;()[]"))
            let low = s.lowercased()
            guard ["http://", "https://", "maps://", "comgooglemaps://", "comgooglemapsurl://", "geo:"].contains(where: { low.hasPrefix($0) }),
                  let u = makeURL(s), supportedSchemes.contains(u.scheme?.lowercased() ?? "") else { continue }
            found.append(u)
        }
        // 2) NSDataDetector for links without a scheme ("maps.apple.com/?...")
        if found.isEmpty, let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let ns = text as NSString
            for m in det.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if let u = m.url, supportedSchemes.contains(u.scheme?.lowercased() ?? "") { found.append(u) }
            }
        }
        return found
    }

    /// URL(string:) on iOS 16 rejects non-ASCII characters -> percent-encode the rest (keeping any existing %).
    static func makeURL(_ s: String) -> URL? {
        if let u = URL(string: s) { return u }
        var allowed = CharacterSet.urlQueryAllowed.union(.urlPathAllowed).union(.urlHostAllowed).union(.urlFragmentAllowed)
        allowed.insert(charactersIn: "%#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed).flatMap { URL(string: $0) }
    }

    /// The first line of text that is not a URL/coordinates ("Place name" that comes before the link when sharing).
    static func nameLine(in text: String) -> String? {
        for line in text.split(whereSeparator: { $0.isNewline }) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.contains("://") || t.lowercased().hasPrefix("geo:") || parseLatLng(t) != nil { continue }
            return String(t.prefix(80))
        }
        return nil
    }

    // MARK: - redirect (Apple/Google hosts only)

    /// Hosts allowed to receive a request: exactly the map-link hosts + consent.google.com (Google's cookie-consent redirect).
    static func fetchAllowed(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let h = host(url)
        return h == "maps.apple.com" || h == "maps.apple" || h == "maps.app.goo.gl" || h == "goo.gl" || isGoogleHost(h)
    }

    /// consent.google.com/...?continue=<real url> -> the real url.
    static func unwrapConsent(_ url: URL) -> URL? {
        guard host(url).hasPrefix("consent."), isGoogleHost(host(url)) else { return nil }
        return param(queryItems(url), "continue").flatMap { makeURL($0) }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)          // do not follow automatically: we check every hop before sending
        }
    }

    /// Follows redirects hop by hop (GET, not automatic). Stops when the URL has coordinates, redirects run out, hops run out, or a hop leaves the allow-list.
    /// Returns the last URL reached (may be the first URL itself).
    static func followRedirects(_ start: URL, log: Log = { _ in }) async -> URL {
        var cur = start
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        for hop in 0..<maxHops {
            if parse(cur).coordinate != nil { return cur }
            guard fetchAllowed(cur) else { log("hop \(hop): stopped, host \(cur.host ?? "?") is not in the allow-list"); return cur }
            var comps = URLComponents(url: cur, resolvingAgainstBaseURL: false)
            comps?.scheme = "https"
            guard let target = comps?.url else { return cur }
            var req = URLRequest(url: target, timeoutInterval: 10)
            req.httpMethod = "GET"
            do {
                let (_, resp) = try await session.data(for: req, delegate: NoRedirect())
                guard let h = resp as? HTTPURLResponse else { return cur }
                guard (300...399).contains(h.statusCode), let loc = h.value(forHTTPHeaderField: "Location"),
                      var next = URL(string: loc, relativeTo: target)?.absoluteURL ?? makeURL(loc) else {
                    log("hop \(hop): \(target.host ?? "?") returned \(h.statusCode), no more redirects")
                    return cur
                }
                if let inner = unwrapConsent(next) { next = inner }
                log("hop \(hop): \(h.statusCode) -> \(next.absoluteString)")
                cur = next
            } catch {
                log("hop \(hop): network error \(error.localizedDescription)")
                return cur
            }
        }
        log("more than \(maxHops) hops")
        return cur
    }

    // MARK: - search by name

    private static func search(_ queries: [String], near: CLLocation?, log: Log) async -> MKMapItem? {
        for q in queries {
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = q
            if let c = near?.coordinate {
                req.region = MKCoordinateRegion(center: c, latitudinalMeters: 30_000, longitudinalMeters: 30_000)
            }
            if let r = try? await MKLocalSearch(request: req).start(), let it = r.mapItems.first {
                log("MKLocalSearch \"\(q)\" -> \(it.name ?? "?")")
                return it
            }
            log("MKLocalSearch \"\(q)\" -> no results")
        }
        return nil
    }
}
