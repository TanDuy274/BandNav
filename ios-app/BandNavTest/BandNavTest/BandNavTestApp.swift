import SwiftUI

@main
@MainActor
struct BandNavTestApp: App {
    // BLEClient and NavEngine are created ONCE here and passed to every tab through environmentObject.
    @StateObject private var ble: BLEClient
    @StateObject private var nav: NavEngine
    @StateObject private var rpk = RpkInstallModel()
    @StateObject private var lab: MapImageLab
    @State private var tab = 0
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let b = BLEClient()
        _ble = StateObject(wrappedValue: b)
        let n = NavEngine(ble: b)
        _nav = StateObject(wrappedValue: n)
        let l = MapImageLab()
        _lab = StateObject(wrappedValue: l)
        b.onImageReply = { [weak l, weak n] text in l?.handleReply(text); n?.mapStreamer.handleReply(text) }    // imgack/imgok/imgerr: the image LAB and the map frames while navigating (each side filters by id)
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                NavView(tab: $tab)
                    .tabItem { Label("Navigate", systemImage: "location.north.line") }
                    .tag(0)
                ContentView()
                    .tabItem { Label("Connect", systemImage: "antenna.radiowaves.left.and.right") }
                    .tag(1)
            }
            .environmentObject(ble)
            .environmentObject(nav)
            .environmentObject(rpk)
            .environmentObject(lab)
            .onOpenURL { url in
                if url.isFileURL {                          // .rpk opened from the Share sheet/AirDrop/Files -> Connect tab, "Install app on band" section
                    rpk.open(url: url); tab = 1
                } else if nav.handleOpenURL(url) { tab = 0 }   // bandnav://go?url=... -> switch to the Navigate tab
            }
            .onChange(of: scenePhase) { phase in
                // Share Extension (App Group): receive the destination, switch to the Navigate tab, WAIT for the user to tap Start.
                guard phase == .active else { return }
                nav.refreshClipboardHint()
                if nav.consumePendingShare() { tab = 0 }
            }
        }
    }
}
