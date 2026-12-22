// NavView.swift — the "Navigate" tab: find the destination, start/stop, the instruction card, the step list, simulation, testing the band UI.
import SwiftUI
import UIKit

/// SF Symbol for each maneuver (only for display on the iPhone).
func navSymbol(_ m: String) -> String {
    switch m {
    case "straight": return "arrow.up"
    case "slight-left": return "arrow.up.left"
    case "left": return "arrow.turn.up.left"
    case "sharp-left": return "arrow.down.left"
    case "slight-right": return "arrow.up.right"
    case "right": return "arrow.turn.up.right"
    case "sharp-right": return "arrow.down.right"
    case "uturn": return "arrow.uturn.down"
    case "roundabout": return "arrow.triangle.turn.up.right.circle"
    case "arrive": return "flag.checkered"
    default: return "questionmark"
    }
}

func fmtMeters(_ m: Int) -> String {
    if m < 1000 { return "\(m) m" }
    let km = Double(m) / 1000
    return (km >= 100 ? String(Int(km.rounded())) : String(format: "%.1f", km)).replacingOccurrences(of: ".", with: ",") + " km"
}

/// Map-sending status line (MapStreamer is its own ObservableObject, so it needs its own view to update).
private struct MapStatusLine: View {
    @ObservedObject var streamer: MapStreamer
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(streamer.statusText).font(.caption).foregroundStyle(.secondary)
            Text(streamer.statsText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

struct NavView: View {
    @EnvironmentObject private var ble: BLEClient
    @EnvironmentObject private var nav: NavEngine
    @Binding var tab: Int
    @AppStorage("map.defaultView") private var mapDefaultView = "map"      // default mode sent to the band when navigation starts
    @AppStorage("map.zoom") private var mapZoom = MapZoom.mid.rawValue
    @AppStorage("map.style") private var mapStyle = MapStyle.dark.rawValue
    @AppStorage("map.autoReset") private var mapAutoReset = true           // reset the connection after 80 background images (safety net), only when the turn is > 200 m away
    @AppStorage("map.quality") private var mapQuality = 35                  // jpg quality (%), 30/35/40/50

    var body: some View {
        NavigationStack {
            Form {
                linkSection
                destinationSection
                runSection
                if !nav.steps.isEmpty { stepsSection }
                simulationSection
                demoSection
            }
            .navigationTitle("Navigate")
            .onAppear { nav.prepare() }
        }
    }

    // MARK: band status
    private var linkSection: some View {
        Section("Band") {
            HStack {
                Circle().fill(ble.linkReady ? Color.green : Color.red).frame(width: 10, height: 10)
                Text(ble.linkReady ? String(localized: "Connected") : (ble.running ? String(localized: "Connecting…") : String(localized: "Not connected")))
                Spacer()
                if !ble.linkReady && !ble.running {
                    Button("Go to the Connect tab") { tab = 1 }.font(.footnote)
                }
            }
            if nav.authStatus == .denied || nav.authStatus == .restricted {
                Text("Location permission is missing: iPhone Settings > Band Nav Test > Location.").font(.caption).foregroundStyle(.red)
            }
            Picker("Default mode", selection: $mapDefaultView) {
                Text("Map").tag("map"); Text("Text").tag("text")
            }.pickerStyle(.segmented)
            Picker("Map zoom", selection: $mapZoom) {
                ForEach(MapZoom.allCases) { Text("\($0.label) (\(Int($0.spanMeters)) m)").tag($0.rawValue) }
            }.pickerStyle(.segmented)
            Picker("Map style", selection: $mapStyle) {
                ForEach(MapStyle.allCases) { Text($0.label).tag($0.rawValue) }
            }.pickerStyle(.segmented)
            Picker("Image quality", selection: $mapQuality) {
                ForEach([30, 35, 40, 50], id: \.self) { Text((Double($0) / 100).formatted(.number.precision(.fractionLength(0...2)))).tag($0) }
            }.pickerStyle(.segmented)
            Toggle("Reset connection after 80 background images", isOn: $mapAutoReset)
            MapStatusLine(streamer: nav.mapStreamer)
            Text("Tap the map on the band to switch Map/Text (the band remembers the choice and it wins over this setting). Only sent while the band is in map mode: a SPARSE 212×720 background image (when the image ahead is running out, or the sideways offset is > 60 px, the heading deviates > 35° for over 2 s, the route changes or the band asks; at least 4 s apart) and a small position message ~once per second; the arrow stays in the middle of the screen and the band slides the image underneath. The toggle above is a safety net: after 80 background images in one BLE session it drops and reconnects the link (only when the next turn is > 200 m away). The Dark style saves battery.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: find the destination
    private var destinationSection: some View {
        Section("Destination") {
            HStack {
                TextField("Search for a place", text: $nav.query)
                    .submitLabel(.search)
                    .onSubmit { nav.search() }
                Button("Search") { nav.search() }.disabled(nav.searching)
            }
            if nav.searching { ProgressView() }
            if nav.clipboardHint && !nav.isActive {
                // The clipboard has content: a prominent button (only hasURLs/hasStrings are checked, not read yet).
                Button { pasteLink() } label: { Label("Paste link from Maps", systemImage: "link").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .disabled(nav.linkBusy)
                Text("The clipboard has content: if it is a link from Maps, tap the button above.").font(.caption).foregroundStyle(Color.accentColor)
            } else {
                Button { pasteLink() } label: { Label("Paste link from Maps", systemImage: "link") }
                    .disabled(nav.linkBusy || nav.isActive)
            }
            if nav.linkBusy { ProgressView() }
            if !nav.linkMessage.isEmpty {
                Text(nav.linkMessage).font(.caption).foregroundStyle(nav.linkOK ? Color.secondary : Color.red)
            }
            ForEach(nav.results) { p in
                Button { nav.choose(p) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name)
                        if !p.subtitle.isEmpty { Text(p.subtitle).font(.caption).foregroundStyle(.secondary) }
                        if let d = p.distance { Text(fmtMeters(Int(d))).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
            if let d = nav.destination {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Selected: \(d.name)")
                    if !d.subtitle.isEmpty { Text(d.subtitle).font(.caption).foregroundStyle(.secondary) }
                    if let m = d.distance { Text("\(fmtMeters(Int(m))) from you (straight line)").font(.caption2).foregroundStyle(.secondary) }
                }
            }
            Picker("Mode", selection: $nav.mode) {
                ForEach(TravelMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(nav.isActive)
        }
    }

    /// Reads the clipboard when tapped (iOS 16+ may show an "Allow Paste" box the first time).
    private func pasteLink() {
        let pb = UIPasteboard.general
        guard let text = pb.string ?? pb.url?.absoluteString, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            nav.linkOK = false; nav.linkMessage = String(localized: "The clipboard is empty: copy a link from Apple Maps / Google Maps first.")
            return
        }
        nav.importLink(text, via: "paste")
    }

    // MARK: run + instruction card
    private var runSection: some View {
        Section("Navigation") {
            if nav.phase == .idle || nav.phase == .arrived {
                Button("Start navigation") { nav.startNavigation() }.disabled(nav.destination == nil)
            } else {
                Button("Stop navigation", role: .destructive) { nav.stopNavigation(sendEnd: true) }
            }
            Text(nav.status).font(.caption).foregroundStyle(.secondary)
            if !ble.linkReady && nav.isActive {
                Text("Band not ready: the message was dropped, the app will reconnect by itself (up to 3 times).").font(.caption).foregroundStyle(.orange)
            }
            if let g = nav.guidance { guidanceCard(g) }
        }
    }

    private func guidanceCard(_ g: Guidance) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: navSymbol(g.m)).font(.system(size: 56)).frame(width: 72)
            VStack(alignment: .leading, spacing: 4) {
                Text(fmtMeters(g.d)).font(.largeTitle)
                Text(g.txt).font(.callout)
                if !g.road.isEmpty { Text(g.road).font(.caption).foregroundStyle(.secondary) }
                HStack(spacing: 6) {
                    Text("Then").font(.caption).foregroundStyle(.secondary)
                    if !g.nm.isEmpty { Image(systemName: navSymbol(g.nm)).font(.caption) }
                }
                Text("\(fmtMeters(g.rem)) left · ETA \(Self.clock(g.eta))").font(.caption).foregroundStyle(.secondary)
                if let l = nav.lateralNow { Text("Off route \(Int(l)) m").font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 4)
    }

    private static func clock(_ epoch: Int) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    // MARK: inferred steps
    private var stepsSection: some View {
        Section("Steps (inferred maneuvers)") {
            ForEach(nav.steps) { s in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: navSymbol(s.m)).frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(s.id). \(s.m) — at \(fmtMeters(Int(s.start)))").font(.caption.monospaced())
                        Text(s.txt).font(.caption)
                        Text("\(s.angle.map { String(localized: "angle \(String(format: "%+.0f", $0))°") } ?? String(localized: "angle —")) · source \(s.src.isEmpty ? "—" : s.src)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        if !s.road.isEmpty { Text("road: \(s.road)").font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                .opacity(nav.guidance?.step == s.id ? 1 : 0.65)
            }
        }
    }

    // MARK: simulation
    private var simulationSection: some View {
        Section("Simulation (no walking needed)") {
            Toggle("Simulate (no walking needed)", isOn: $nav.simulate).disabled(nav.isActive)
            HStack {
                Text("Speed \(Int(nav.simSpeed)) m/s")
                Slider(value: $nav.simSpeed, in: 5...40, step: 1)
            }
            Button("Simulate off-route (80 m)") { nav.injectOffRoute() }
                .disabled(!(nav.simulate && nav.phase == .navigating))
            Text("The fake position moves along the route every second through the same pipeline as a real position (projection, off-route, vibration, sending). Turn it on BEFORE starting.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: test the band UI
    private var demoSection: some View {
        Section("Test the band UI") {
            if nav.demoRunning {
                Button("Stop the 10-maneuver test", role: .destructive) { nav.stopDemoTour() }
            } else {
                Button("Send 10 maneuvers (every 3 s)") { nav.runDemoTour() }.disabled(!ble.linkReady)
            }
                Button("Send routing state") { nav.sendDemoState() }.disabled(!ble.linkReady)
                Button("Send end") { nav.sendDemoEnd() }.disabled(!ble.linkReady)
                Text("Sends sample messages to try the quick app without a route (street \"Nguyen Hue\", d decreasing).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
