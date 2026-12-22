// RpkInstallModel.swift — state of the "Install app on band" screen: the chosen .rpk file, the version_code to send, progress.
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class RpkInstallModel: ObservableObject {
    /// Same as AstroBox. The band may hold a build installed from AstroBox with this version_code; a smaller number is rejected as a DOWNGRADE.
    static let defaultVersionCode = 114514
    static let maxFileBytes = 64 << 20
    /// Stored with @AppStorage in ContentView (same key, UserDefaults.standard).
    static var installWindow: Int { let v = UserDefaults.standard.integer(forKey: "install.window"); return [1, 2, 3].contains(v) ? v : 1 }
    static var installChunk: Int { let v = UserDefaults.standard.integer(forKey: "install.chunk"); return [512, 244, 182].contains(v) ? v : 244 }

    @Published var fileName = ""
    @Published var info: RpkInfo?
    @Published var versionText = String(RpkInstallModel.defaultVersionCode)
    @Published var loadError = ""
    @Published var progress = InstallProgress()
    @Published var hint = ""
    @Published var busy = false
    // the rpk bundled with the app (the Run Script "Bundle band-nav rpk" copies the newest dist/*.rpk to band-nav.rpk)
    @Published var bundledInfo: RpkInfo?
    @Published var bundledDate: Date?
    @Published var bundledError = ""
    private var data: Data?
    private var bundledData: Data?

    init() { loadBundled() }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "vi_VN"); f.dateFormat = "dd/MM/yyyy HH:mm:ss"; return f
    }()

    /// "Bundled: 1.0.0 (versionCode 1), built 2026-12-18 18:48:00, 99.6 KB"
    var bundledSummary: String {
        guard let i = bundledInfo else { return bundledError }
        let when = bundledDate.map { Self.dateFmt.string(from: $0) } ?? "?"
        let size = ByteCountFormatter.string(fromByteCount: Int64(i.size), countStyle: .file)
        return "Bundled: \(i.versionName) (versionCode \(i.versionCode)), built \(when), \(size)"
    }

    /// Reads `band-nav.rpk` in the bundle (if present). Called again when the install section opens.
    func loadBundled() {
        bundledInfo = nil; bundledData = nil; bundledDate = nil
        guard let url = Bundle.main.url(forResource: "band-nav", withExtension: "rpk") else {
            bundledError = "No bundled version: run `npm run build` in watch-app/band-nav, then Run again from Xcode."
            return
        }
        do {
            let d = try Data(contentsOf: url)
            bundledInfo = try RpkReader.inspect(d)
            bundledData = d
            bundledDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            bundledError = ""
        } catch {
            bundledError = "The bundled version is broken: \(error.localizedDescription)"
        }
    }

    /// File types for `.fileImporter`: the .rpk type declared in Info.plist, by extension, and `.data` as a fallback.
    static var contentTypes: [UTType] {
        [UTType(Bundle.main.bundleIdentifier.map { $0 + ".rpk" } ?? ""), UTType(filenameExtension: "rpk"), UTType.data].compactMap { $0 }
    }

    var versionValue: Int? { UInt32(versionText.trimmingCharacters(in: .whitespaces)).map(Int.init) }
    var canInstall: Bool { info != nil && versionValue != nil && !busy }
    var canInstallBundled: Bool { bundledInfo != nil && versionValue != nil && !busy }

    /// From `.fileImporter`.
    func handlePicked(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url): load(url: url, copyToTemp: false)
        case .failure(let e): fail("Could not choose the file: \(e.localizedDescription)")
        }
    }

    /// From the Share sheet / AirDrop / "Open in" (onOpenURL): copy to a temp folder then read.
    func open(url: URL) { load(url: url, copyToTemp: true) }

    private func fail(_ m: String) {
        loadError = m; info = nil; data = nil; fileName = ""
    }

    private func load(url: URL, copyToTemp: Bool) {
        guard !busy else { loadError = "An install is running; wait for it to finish, then choose another file."; return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var source = url
        var temp: URL?
        do {
            if copyToTemp {
                let t = FileManager.default.temporaryDirectory.appendingPathComponent("open-" + url.lastPathComponent)
                try? FileManager.default.removeItem(at: t)
                try FileManager.default.copyItem(at: url, to: t)
                temp = t; source = t
            }
            defer { if let t = temp { try? FileManager.default.removeItem(at: t) } }
            let size = (try source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= Self.maxFileBytes else { return fail("File too large (\(size / 1_048_576) MB).") }
            let d = try Data(contentsOf: source)
            let i = try RpkReader.inspect(d)
            data = d; info = i; fileName = url.lastPathComponent; loadError = ""
            progress = InstallProgress(); hint = ""
            // initial suggestion: not lower than the versionCode in the manifest
            if let cur = versionValue, cur < i.versionCode { versionText = String(max(i.versionCode, Self.defaultVersionCode)) }
        } catch {
            fail("Could not read the rpk: \(error.localizedDescription)")
        }
    }

    /// Installs the chosen file.
    func install(ble: BLEClient) {
        guard let d = data, let i = info else { return }
        run(d, i, ble: ble)
    }

    /// Installs the bundled version (band-nav.rpk in the app), sharing the flow/progress/Cancel.
    func installBundled(ble: BLEClient) {
        guard let d = bundledData, let i = bundledInfo else { return }
        run(d, i, ble: ble)
    }

    private func run(_ d: Data, _ i: RpkInfo, ble: BLEClient) {
        guard let v = versionValue, !busy else { return }
        busy = true; hint = ""
        progress = InstallProgress(phase: .asking)
        Task {
            let r = await ble.installRpk(data: d, packageName: i.package, versionCode: v, window: Self.installWindow, chunk: Self.installChunk) { [weak self] p in self?.progress = p }
            busy = false
            if case .failure(let f) = r {
                hint = f.hint ?? ""
                if ![.failed, .cancelled, .busy].contains(progress.phase) { progress = InstallProgress(phase: .failed, message: f.message) }
            }
        }
    }

    func cancel(ble: BLEClient) { ble.cancelInstall() }
}
