import Foundation

/// Hands a destination from the Share Extension (BandNavShare) over to the main app. This file is in BOTH targets,
/// and only uses Foundation (safe for the extension).
///
/// Three paths, tried in order:
///  (a) App Group: the extension writes `{text, savedAt}` to UserDefaults(suiteName: group.<app bundle>),
///      the main app reads it when it enters the foreground. Needs the App Groups capability (a Personal Team usually does NOT have it)
///      -> at runtime it checks `containerURL` and `UserDefaults(suiteName:)`; nil means unusable.
///  (b) Open the app with `bandnav://go?url=<encoded>&src=share` (the extension finds UIApplication through the responder chain itself).
///  (c) Copy to the clipboard; the user opens the app and taps "Paste link from Maps".
enum ShareHandoff {
    static let scheme = "bandnav"
    static let key = "pendingDestination"
    static let maxAge: TimeInterval = 600          // 10 minutes

    /// Bundle id of the main app (the extension has the `.share` suffix).
    static var appBundleID: String {
        let id = Bundle.main.bundleIdentifier ?? "com.example.BandNavTest"
        return id.hasSuffix(".share") ? String(id.dropLast(".share".count)) : id
    }

    static var groupID: String { "group." + appBundleID }

    /// nil if the App Group is unusable (capability not enabled / not granted to a Personal Team).
    static func sharedDefaults() -> UserDefaults? {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil else { return nil }
        return UserDefaults(suiteName: groupID)
    }

    /// True only when the App Group container really exists (UserDefaults(suiteName:) may still return an object without the entitlement).
    @discardableResult
    static func save(_ text: String, now: Date = Date()) -> Bool {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil,
              let d = UserDefaults(suiteName: groupID) else { return false }
        d.set(["text": text, "savedAt": now.timeIntervalSince1970] as [String: Any], forKey: key)
        return true
    }

    /// Reads then DELETES. Returns the text if still valid (< 10 minutes); if expired it only deletes.
    static func take(now: Date = Date()) -> String? {
        guard let d = sharedDefaults(), let dict = d.dictionary(forKey: key) else { return nil }
        d.removeObject(forKey: key)
        return parse(dict, now: now)
    }

    static func parse(_ dict: [String: Any], now: Date) -> String? {
        guard let text = dict["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let at = dict["savedAt"] as? Double, isFresh(savedAt: at, now: now) else { return nil }
        return text
    }

    static func isFresh(savedAt: TimeInterval, now: Date) -> Bool {
        let age = now.timeIntervalSince1970 - savedAt
        return age >= -5 && age < maxAge
    }

    /// Strict percent-encoding: keeps only digits, letters and - . _ ~
    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// Path (b): carries the full content.
    static func goURL(text: String) -> URL? {
        URL(string: "\(scheme)://go?url=\(encode(text))&src=share")
    }

    /// Only brings the app to the foreground (when the App Group was already written, to avoid handling it twice).
    static var focusURL: URL? { URL(string: "\(scheme)://share") }
}
