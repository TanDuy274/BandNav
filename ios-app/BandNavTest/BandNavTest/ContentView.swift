import SwiftUI
import UniformTypeIdentifiers

// SHA-1(DER) of the default aiot-toolkit debug certificate (checked against certificate.pem).
private let DEBUG_FP = Data(hex: "383e40c4a180876d76b830b9e358bda92322c487")!  // test-vector: DEBUG_FP, the public aiot-toolkit debug certificate
private let PACKAGE = "com.tanduy.bandnav"

struct ContentView: View {
    @EnvironmentObject private var ble: BLEClient
    @EnvironmentObject private var rpk: RpkInstallModel
    @EnvironmentObject private var lab: MapImageLab
    @EnvironmentObject private var nav: NavEngine
    @State private var picking = false
    @State private var pickMode = PickMode.folder
    @AppStorage("install.window") private var installWindow = 1       // Mass window during install: 1 = stop-and-wait
    @AppStorage("install.chunk") private var installChunk = 244       // BLE write fragment during install (Mass frames only)
    private enum PickMode { case folder, rpk }
    @State private var record: BandRecord?
    @State private var status = String(localized: "Mi Fitness folder not chosen yet.")
    @State private var verbose = false
    @State private var selfTestLines: [String] = []
    @State private var previousLog = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("1. Device key") {
                    Button("Choose Mi Fitness folder…") { pickMode = .folder; picking = true }
                    Text(status).font(.caption).foregroundStyle(record?.keyValid == true ? .green : .secondary)
                    if let r = record {
                        LabeledContent("Name", value: r.name)
                        LabeledContent("Model", value: r.model)
                        LabeledContent("peripheralID", value: r.peripheralID.isEmpty ? String(localized: "(none)") : r.peripheralID)
                        LabeledContent("Key", value: r.keyValid ? String(localized: "valid (hidden)") : String(localized: "NOT valid"))
                    }
                }
                Section("2. Options") {
                    Toggle("Verbose log (raw 8-byte header of every frame)", isOn: $verbose)
                    Text("Writes to 005F, notifies on both 005E+005F; Step 3 declares iOS (AstroBox style).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("3. Run") {
                    Button(ble.running ? String(localized: "Running…") : (ble.runCount == 0 ? String(localized: "Connect band") : String(localized: "Run again"))) { run() }
                        .disabled(ble.running || record?.keyValid != true)
                    if ble.running {
                        Button("Stop", role: .destructive) { ble.stop() }
                    }
                    Text("Open the Band Nav app on the band before tapping. The connection is KEPT until you tap Stop or the link drops. Running again does not need Bluetooth toggled: tap Stop, then Run again. Send instructions from the Navigate tab.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                installSection
                imageLabSection
                Section("Log") {
                    ForEach(Array(ble.logLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(.caption, design: .monospaced))
                    }
                }
                if !previousLog.isEmpty && ble.logLines.isEmpty {
                    Section("Log of the previous run") {
                        Text(previousLog).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
                if !selfTestLines.isEmpty {
                    Section("Crypto self-test") {
                        ForEach(selfTestLines, id: \.self) { Text($0).font(.system(.caption, design: .monospaced)) }
                    }
                }
            }
            .navigationTitle("Band Nav Test")
            // ONE shared fileImporter (two fileImporters on the same view often conflict): pickMode chooses the file type + the handler
            .fileImporter(isPresented: $picking, allowedContentTypes: pickMode == .folder ? [.folder] : RpkInstallModel.contentTypes) { result in
                if pickMode == .folder { handlePick(result) } else { rpk.handlePicked(result) }
            }
            .onAppear {
                if !rpk.busy { rpk.loadBundled() }
                selfTestLines = SelfTest.run()
                previousLog = (try? String(contentsOf: BLEClient.logFile, encoding: .utf8)) ?? ""
            }
        }
    }

    // MARK: Install app on band (.rpk)
    private var installSection: some View {
        Section("Install app on band") {
            // 1) The rpk bundled with the app (the newest at the time of the Xcode Run)
            if rpk.bundledInfo != nil {
                Text(rpk.bundledSummary).font(.callout)
                LabeledContent("package", value: rpk.bundledInfo?.package ?? "")
            } else {
                Text(rpk.bundledError).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Text("version_code to send")
                TextField("114514", text: $rpk.versionText)
                    .keyboardType(.numberPad).multilineTextAlignment(.trailing).disabled(rpk.busy)
            }
            Text("Defaults to 114514 like AstroBox (the band already has a build installed from AstroBox, so a smaller number may be rejected as a DOWNGRADE). If the band reports DOWNGRADE or DUPLICATED, raise this number and install again.")
                .font(.caption).foregroundStyle(.secondary)
            if rpk.versionValue == nil { Text("version_code must be an integer 0…4294967295.").font(.caption).foregroundStyle(.red) }
            Picker("Install window", selection: $installWindow) {
                ForEach([1, 2, 3], id: \.self) { Text("\($0)").tag($0) }
            }.pickerStyle(.segmented).disabled(rpk.busy)
            Picker("BLE fragment during install", selection: $installChunk) {
                ForEach([512, 244, 182], id: \.self) { Text("\($0)").tag($0) }
            }.pickerStyle(.segmented).disabled(rpk.busy)
            Text("Window 1 = send one frame and wait for the band to confirm (the Band 10 drops frames when several go back to back). The BLE fragment only applies to the app-install frames and never exceeds the iPhone's write limit.")
                .font(.caption).foregroundStyle(.secondary)
            Button { rpk.installBundled(ble: ble) } label: { Text("Install bundled version").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .disabled(!ble.linkReady || !rpk.canInstallBundled)
            if !ble.linkReady { Text("Connect the band first (section 3, wait for LINK READY in the log).").font(.caption).foregroundStyle(.secondary) }

            // 2) shared progress for both sources
            if rpk.progress.phase != .idle {
                if rpk.progress.phase == .sending { ProgressView(value: rpk.progress.fraction) }
                else if rpk.progress.active { ProgressView() }
                Text(rpk.progress.text).font(.callout)
                    .foregroundStyle(rpk.progress.phase == .done ? Color.green : (rpk.progress.phase == .failed || rpk.progress.phase == .busy ? Color.red : Color.primary))
                if rpk.progress.phase == .sending { Text("Fragment \(rpk.progress.part)/\(rpk.progress.total)").font(.caption).foregroundStyle(.secondary) }
            }
            if rpk.busy { Button("Cancel", role: .destructive) { rpk.cancel(ble: ble) } }
            if !rpk.hint.isEmpty { Text(rpk.hint).font(.caption).foregroundStyle(.orange) }

            // 3) another file (smaller)
            Button("Choose another .rpk file…") { pickMode = .rpk; picking = true }
                .font(.footnote).disabled(rpk.busy)
            if let i = rpk.info {
                LabeledContent("File", value: rpk.fileName).font(.footnote)
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(i.size), countStyle: .file)).font(.footnote)
                LabeledContent("package", value: i.package).font(.footnote)
                LabeledContent("versionName / versionCode", value: "\(i.versionName) / \(i.versionCode)").font(.footnote)
                Button("Install chosen file") { rpk.install(ble: ble) }
                    .font(.footnote).disabled(!ble.linkReady || !rpk.canInstall)
            }
            if !rpk.loadError.isEmpty { Text(rpk.loadError).font(.caption).foregroundStyle(.red) }
            Text("While installing, the app pauses sending instructions to the band. See the INSTALL: … lines in the log.").font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Map image test (LAB, not yet tied to navigation)
    private var imageLabSection: some View {
        Section("Map image test") {
            Picker("Image size", selection: $lab.size) {
                ForEach(LabSize.allCases) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).disabled(lab.busy)
            Picker("Encoding", selection: $lab.encodingIndex) {
                ForEach(Array(ImgEncoding.all.enumerated()), id: \.offset) { Text($0.element.label).tag($0.offset) }
            }.pickerStyle(.segmented).disabled(lab.busy)
            Picker("Base64 chunk size", selection: $lab.chunkKB) {
                ForEach(MapImageLab.kbChoices, id: \.self) { Text("\($0) KB").tag($0) }
            }.pickerStyle(.segmented).disabled(lab.busy)
            Text("Captures Apple Maps (dark background, 1 point = 1 band pixel), draws the position dot and the current route, sends chunk by chunk, waits for imgack (8 s deadline, at most 1 resend; the L1 layer resends frames when the band NAKs/does not ACK). Open the debug page on the band first.")
                .font(.caption).foregroundStyle(.secondary)
            Button { lab.start(ble: ble, nav: nav) } label: { Text(lab.busy ? String(localized: "Sending…") : String(localized: "Send test image")).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .disabled(!ble.linkReady || lab.busy)
            if !ble.linkReady { Text("Connect the band first (section 3).").font(.caption).foregroundStyle(.secondary) }
            if lab.busy {
                ProgressView(value: lab.progress)
                Button("Cancel", role: .destructive) { lab.cancel() }
            }
            if !lab.statusText.isEmpty {
                Text(lab.statusText).font(.callout)
                    .foregroundStyle(lab.ok == true ? Color.green : (lab.ok == false ? Color.red : Color.primary))
            }
            ForEach(Array(lab.resultLines.enumerated()), id: \.offset) { _, l in
                Text(l).font(.system(.caption, design: .monospaced))
            }
            stressBlock
            if let img = lab.preview {
                Image(uiImage: img).resizable().interpolation(.none)
                    .frame(width: img.size.width, height: img.size.height).border(Color.gray)
                Text("Image sent (after compression), \(Int(img.size.width))×\(Int(img.size.height)) px").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var stressBlock: some View {
        Divider()
        Text("Stress test (find why the band restarts by itself)").font(.subheadline)
        Picker("Type", selection: $lab.stressKind) {
            ForEach(StressKind.allCases) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).disabled(lab.stressRunning)
        Picker("jpg quality", selection: $lab.stressQ) {
            Text(0.3.formatted()).tag(30); Text(0.35.formatted()).tag(35); Text(0.5.formatted()).tag(50)
        }.pickerStyle(.segmented).disabled(lab.stressRunning)
        Picker("Rest between frames (s)", selection: $lab.stressRest) {
            Text("0").tag(0); Text("1").tag(1); Text("3").tag(3)
        }.pickerStyle(.segmented).disabled(lab.stressRunning)
        Picker("Chunk size (KB)", selection: $lab.stressChunk) {
            Text("2").tag(2); Text("4").tag(4); Text("8").tag(8)
        }.pickerStyle(.segmented).disabled(lab.stressRunning)
        Picker("Reset the connection every K frames", selection: $lab.stressReset) {
            Text("off").tag(0); Text("30").tag(30); Text("60").tag(60)
        }.pickerStyle(.segmented).disabled(lab.stressRunning)
        Text("Rest: seconds to wait from receiving imgok to sending the next frame · Chunk size: base64, smaller means more interconnect messages · Reset: like tapping Stop then Start (authenticates again) every K frames, the frame count continues.")
            .font(.caption).foregroundStyle(.secondary)
        Text("U: a new file name per frame + 2 cards A/B (like the nav page) · R: overwrite map_a/map_b, remove/recreate the card · S: new name + 1 card removed/recreated · N: receive+write+delete, not shown · N0: only receive chunks + return imgok, drop immediately · N1: N0 + decode base64 then drop · N2: like N but overwrites one name stress.jpg, no deletion. The jpg quality is chosen separately above (the Encoding section above is not used). Each frame has a big number (60pt) so you can see whether the image changes; the next frame goes as soon as the previous one gets imgok. Chunk size, rest and reset are chosen above; open the debug page on the band first.")
            .font(.caption).foregroundStyle(.secondary)
        if lab.stressRunning {
            Button("Stop stress test", role: .destructive) { lab.stopStress() }
            Text("Frame #\(lab.stressCount) · \(lab.stressText)").font(.caption.monospaced())
        } else {
            Button { lab.startStress(ble: ble, nav: nav) } label: { Text("Stress test").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
                .disabled(!ble.linkReady || lab.busy)
            if !lab.stressText.isEmpty { Text(lab.stressText).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func handlePick(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            guard url.startAccessingSecurityScopedResource() else { status = String(localized: "Cannot access the folder."); return }
            defer { url.stopAccessingSecurityScopedResource() }
            let devices = try KeyReader.readDevices(folder: url)
            guard let best = KeyReader.pick(devices) else {
                status = String(localized: "No valid key found in this folder (\(devices.count) records)."); return
            }
            record = best
            status = String(localized: "Read \(devices.count) records, using the newest band.")
        } catch { status = String(localized: "Read error: \(error.localizedDescription)") }
    }

    private func run() {
        guard let r = record, let key = Data(hex: r.encryptKey) else { return }
        var p = BandParams(authKey: key, fingerprint: DEBUG_FP, package: PACKAGE,
                           peripheralUUID: UUID(uuidString: r.peripheralID))
        p.verbose = verbose
        p.keepAlive = true
        ble.start(p)
    }
}
