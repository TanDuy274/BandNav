import UIKit
import UniformTypeIdentifiers

/// Share Extension "Band Nav": receives a link/text from Google Maps, Apple Maps, Safari... and hands it over to the main app.
/// The UI is plain UIKit (no storyboard, no SLComposeServiceViewController).
final class ShareViewController: UIViewController {
    private let nameLabel = UILabel()
    private let linkLabel = UILabel()
    private let statusLabel = UILabel()
    private let openButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let debugLabel = UILabel()
    private var debugLines: [String] = []

    private var sharedText = ""

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        buildUI()
        setBusy(true, String(localized: "Reading the shared content…"))
        collectInput { [weak self] text in
            guard let self = self else { return }
            self.sharedText = text
            self.setBusy(false, nil)
            self.showInput()
            self.dbg("ready: button \(self.openButton.isEnabled ? "on" : "off"), \(self.sharedText.count) chars")
        }
    }

    // MARK: UI

    private func buildUI() {
        let title = UILabel()
        title.text = "Band Nav"
        title.font = .preferredFont(forTextStyle: .headline)
        title.textAlignment = .center

        nameLabel.font = .preferredFont(forTextStyle: .title3)
        nameLabel.numberOfLines = 2
        nameLabel.textAlignment = .center
        linkLabel.font = .preferredFont(forTextStyle: .footnote)
        linkLabel.textColor = .secondaryLabel
        linkLabel.numberOfLines = 2
        linkLabel.lineBreakMode = .byTruncatingMiddle
        linkLabel.textAlignment = .center
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center

        var cfg = UIButton.Configuration.filled()
        cfg.title = String(localized: "Open in Band Nav")
        cfg.cornerStyle = .large
        openButton.configuration = cfg
        openButton.addTarget(self, action: #selector(openTapped), for: .touchUpInside)

        cancelButton.setTitle(String(localized: "Cancel"), for: .normal)
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        debugLabel.font = .preferredFont(forTextStyle: .caption2)
        debugLabel.textColor = .tertiaryLabel
        debugLabel.numberOfLines = 0
        debugLabel.text = "debug: (not tapped yet)"

        let stack = UIStackView(arrangedSubviews: [title, nameLabel, linkLabel, spinner, statusLabel, openButton, cancelButton, debugLabel])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -8),
        ])
    }

    private func setBusy(_ busy: Bool, _ message: String?) {
        busy ? spinner.startAnimating() : spinner.stopAnimating()
        openButton.isEnabled = !busy && !sharedText.isEmpty
        if let m = message { statusLabel.text = m }
    }

    private func showInput() {
        if sharedText.isEmpty {
            nameLabel.text = String(localized: "No link or text")
            linkLabel.text = nil
            statusLabel.text = String(localized: "Share a place from Google Maps or Apple Maps.")
            openButton.isEnabled = false
            return
        }
        nameLabel.text = Self.nameLine(in: sharedText) ?? String(localized: "Destination")
        linkLabel.text = Self.firstURL(in: sharedText)?.absoluteString ?? Self.firstLine(sharedText)
        statusLabel.text = String(localized: "Tap the button to switch to Band Nav (it will wait for you to tap Start).")
        openButton.isEnabled = true
    }

    // MARK: getting the data from the NSExtensionItem

    /// Gathers public.url + public.plain-text (+ attributedContentText) into ONE string: the text, then the url (if the text does not already contain the url).
    private func collectInput(_ done: @escaping (String) -> Void) {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        var urlStr: String?
        var textStr: String?
        let group = DispatchGroup()

        for item in items {
            for p in item.attachments ?? [] {
                if urlStr == nil, p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    group.enter()
                    p.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { obj, _ in
                        let s = (obj as? URL)?.absoluteString ?? (obj as? String)
                        DispatchQueue.main.async { if urlStr == nil { urlStr = s }; group.leave() }
                    }
                }
                if textStr == nil, p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    group.enter()
                    p.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { obj, _ in
                        let s = (obj as? String) ?? (obj as? URL)?.absoluteString
                        DispatchQueue.main.async { if textStr == nil { textStr = s }; group.leave() }
                    }
                }
            }
        }
        let fallback = items.compactMap { $0.attributedContentText?.string }.first

        group.notify(queue: .main) {
            var parts: [String] = []
            let text = (textStr ?? fallback)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let t = text, !t.isEmpty { parts.append(t) }
            if let u = urlStr, !u.isEmpty, !(text ?? "").contains(u) { parts.append(u) }
            done(parts.joined(separator: "\n"))
        }
    }

    // MARK: button tap

    @objc private func cancelTapped() {
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    @objc private func doneTapped() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    /// Adds a line to the small debug label at the bottom of the screen (the user takes a screenshot and sends it back).
    private func dbg(_ line: String) {
        debugLines.append(line)
        debugLabel.text = debugLines.joined(separator: "\n")
    }

    /// Order: (a) App Group -> (b) open the app with bandnav:// -> (c) clipboard.
    /// Updates the UI RIGHT AWAY; opening the app runs on the next runloop turn so the UI can draw (even if the open call hangs).
    @objc private func openTapped() {
        dbg("button tapped")
        guard !sharedText.isEmpty else { dbg("no content"); return }
        setBusy(true, String(localized: "Opening Band Nav…"))
        openButton.isEnabled = false
        cancelButton.isEnabled = false
        let text = sharedText
        DispatchQueue.main.async { [weak self] in self?.performHandoff(text) }
    }

    private func performHandoff(_ text: String) {
        dbg("iOS \(UIDevice.current.systemVersion)")

        let savedToGroup = ShareHandoff.save(text)                                                  // (a)
        dbg("appgroup: " + (savedToGroup ? "write OK" : "no container"))

        guard let url = savedToGroup ? ShareHandoff.focusURL : ShareHandoff.goURL(text: text) else {   // (b)
            dbg("open: could not create the URL")
            return fail(text)
        }
        dbg("url: " + (savedToGroup ? "bandnav://share" : "bandnav://go?url=… (\(url.absoluteString.count) chars)"))

        openHostApp(url) { [weak self] result in
            guard let self = self else { return }
            self.dbg("open: " + result.description)
            if result.ok {
                self.statusLabel.text = String(localized: "Switched to Band Nav.")
                self.spinner.stopAnimating()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
                }
            } else {
                self.fail(text)
            }
        }
    }

    /// Opening the app failed: copy the link to the clipboard (c), turn the button into "Done", do NOT close by itself so the debug text can be read.
    private func fail(_ text: String) {
        UIPasteboard.general.string = text
        dbg("clipboard: copied")
        spinner.stopAnimating()
        statusLabel.text = String(localized: "Link copied. Open Band Nav Test and tap Paste link from Maps.")
        var cfg = openButton.configuration ?? UIButton.Configuration.filled()
        cfg.title = String(localized: "Done")
        openButton.configuration = cfg
        openButton.removeTarget(self, action: #selector(openTapped), for: .touchUpInside)
        openButton.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)
        openButton.isEnabled = true
        cancelButton.isHidden = true
    }

    // MARK: opening the main app from the extension

    struct OpenResult {
        let ok: Bool
        let description: String
    }

    /// UNOFFICIAL: an extension has no UIApplication.shared. Walks up the responder chain from self:
    ///  - Option 1: if it meets a `UIApplication` object, call `open(_:options:completionHandler:)` (compiles in an extension).
    ///  - Option 2 (only when no UIApplication is found): any object that answers `openURL:` gets `perform(openURL:, with: url)`;
    ///    an old API, no longer effective on iOS 18, with no completion so it counts as "unknown" -> failure.
    /// No completion within 2 seconds also counts as failure. Only suitable for self-installed apps (does not meet App Store rules).
    private func openHostApp(_ url: URL, completion: @escaping (OpenResult) -> Void) {
        var finished = false
        let once: (OpenResult) -> Void = { r in
            guard !finished else { return }
            finished = true
            completion(r)
        }

        var responder: UIResponder? = self
        var app: UIApplication?
        var legacy: UIResponder?
        var chain: [String] = []
        while let r = responder {
            chain.append(String(describing: type(of: r)))
            if app == nil, let a = r as? UIApplication { app = a }
            if legacy == nil, r.responds(to: NSSelectorFromString("openURL:")) { legacy = r }
            responder = r.next
        }
        dbg("chain: " + chain.joined(separator: ">"))

        if let a = app {
            dbg("responder: found \(type(of: a))")
            a.open(url, options: [:]) { ok in
                DispatchQueue.main.async { once(OpenResult(ok: ok, description: "completion=\(ok)")) }
            }
            dbg("open: call returned (UIApplication.open)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { once(OpenResult(ok: false, description: "completion=not called after 2s")) }
        } else if let l = legacy {
            dbg("responder: found \(type(of: l)) (openURL: only)")
            _ = l.perform(NSSelectorFromString("openURL:"), with: url)
            dbg("open: call returned (perform openURL:, no completion)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { once(OpenResult(ok: false, description: "completion=not called after 2s (openURL: reports no result)")) }
        } else {
            dbg("responder: not found")
            once(OpenResult(ok: false, description: "no object that can open a URL"))
        }
    }

    // MARK: splitting text (a compact version, same idea as the main app's DestinationLink)

    private static func firstURL(in s: String) -> URL? {
        let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let r = NSRange(s.startIndex..., in: s)
        return det?.matches(in: s, range: r).compactMap { $0.url }.first(where: { $0.scheme?.hasPrefix("http") == true })
    }

    private static func firstLine(_ s: String) -> String? {
        s.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }

    /// The first line that is not a URL (Google Maps or a share of "Place name\naddress\nhttps://...").
    private static func nameLine(in s: String) -> String? {
        for l in s.split(whereSeparator: \.isNewline) {
            let t = String(l).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty, !t.lowercased().hasPrefix("http") { return t }
        }
        return nil
    }
}
