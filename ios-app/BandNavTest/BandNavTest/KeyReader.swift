// KeyReader.swift — reads encryptKey/peripheralID from the Mi Fitness folder (chosen through the Files app).
// MHWCahe/<acct>/VirtualDevice_registerList/manifest.sqlite -> key 'registerList' -> NSKeyedArchiver plist.
import Foundation
import SQLite3

struct BandRecord {
    var name = "", model = "", did = "", peripheralID = "", encryptKey = ""
    var mac = "", randomMac = ""; var isCurrent = false; var updateTime: Int = 0
    var keyValid: Bool {
        let k = encryptKey.lowercased()
        return k.count == 32 && k.allSatisfy { "0123456789abcdef".contains($0) }
    }
}

enum KeyReader {
    // Finds every registerList manifest.sqlite in the chosen folder and reads out the device records.
    static func readDevices(folder: URL) throws -> [BandRecord] {
        let fm = FileManager.default
        var dbs: [URL] = []
        if let en = fm.enumerator(at: folder, includingPropertiesForKeys: nil) {
            for case let u as URL in en where u.lastPathComponent == "manifest.sqlite"
                && u.deletingLastPathComponent().lastPathComponent.hasPrefix("VirtualDevice_registerList") {
                dbs.append(u)
            }
        }
        var out: [BandRecord] = []
        for db in dbs { out.append(contentsOf: try readOne(db)) }
        return out
    }

    static func pick(_ devices: [BandRecord]) -> BandRecord? {
        let valid = devices.filter { $0.keyValid }
        return valid.sorted {
            ($0.isCurrent ? 1 : 0, $0.updateTime) > ($1.isCurrent ? 1 : 0, $1.updateTime)
        }.first
    }

    private static func readOne(_ db: URL) throws -> [BandRecord] {
        // copy db + wal + shm to tmp so it can be opened even while Mi Fitness holds it.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let local = tmp.appendingPathComponent("manifest.sqlite")
        for suffix in ["", "-wal", "-shm"] {
            let src = db.deletingPathExtension().appendingPathExtension("sqlite" + suffix)
            let s = URL(fileURLWithPath: db.path + suffix)
            let from = suffix.isEmpty ? db : s
            _ = src
            if FileManager.default.fileExists(atPath: from.path) {
                try? FileManager.default.copyItem(at: from, to: URL(fileURLWithPath: local.path + suffix))
            }
        }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(local.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(handle); return []
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT key, inline_data, filename FROM manifest", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [BandRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let key = String(cString: sqlite3_column_text(stmt, 0))
            guard key.hasPrefix("registerList") else { continue }
            var blob: Data?
            if sqlite3_column_type(stmt, 1) == SQLITE_BLOB, let p = sqlite3_column_blob(stmt, 1) {
                blob = Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 1)))
            } else if sqlite3_column_type(stmt, 2) == SQLITE_TEXT {
                let fn = String(cString: sqlite3_column_text(stmt, 2))
                let f = db.deletingLastPathComponent().appendingPathComponent("data").appendingPathComponent(fn)
                blob = try? Data(contentsOf: f)
            }
            guard let data = blob, let root = KeyedArchive.decode(data) else { continue }
            out.append(contentsOf: extract(root))
        }
        return out
    }

    private static func extract(_ root: Any) -> [BandRecord] {
        var list: [[String: Any]] = []
        if let d = root as? [String: Any], let l = d["list"] as? [Any] {
            list = l.compactMap { $0 as? [String: Any] }
        } else if let arr = root as? [Any] {
            list = arr.compactMap { $0 as? [String: Any] }
        }
        return list.map { dev in
            var r = BandRecord()
            r.name = (dev["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            r.model = dev["model"] as? String ?? ""
            r.did = dev["did"] as? String ?? ""
            r.peripheralID = dev["peripheralID"] as? String ?? (dev["huamiBleUUID"] as? String ?? "")
            r.encryptKey = dev["encryptKey"] as? String ?? ""
            r.mac = dev["mac"] as? String ?? ""
            r.randomMac = dev["randomMac"] as? String ?? ""
            r.isCurrent = (dev["isCurrent"] as? Bool) ?? false
            if let u = dev["updateTime"] as? Int { r.updateTime = u }
            else if let u = dev["updateTime"] as? NSNumber { r.updateTime = u.intValue }
            return r
        }
    }
}

// MARK: - Decode NSKeyedArchiver (binary plist) into plain dict/array/values.
enum KeyedArchive {
    static func decode(_ data: Data) -> Any? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let objects = plist["$objects"] as? [Any],
              let top = plist["$top"] as? [String: Any],
              let rootUID = uid(top["root"]) else { return nil }
        var cache: [Int: Any] = [:]
        return resolve(rootUID, objects, &cache, 0)
    }

    // PropertyListSerialization returns CF$UID as a special object; read the number through description.
    // Only recognises CF$UID (references), NOT inline Int/Bool.
    private static func uid(_ v: Any?) -> Int? {
        guard let v = v else { return nil }
        let cls = String(describing: type(of: v))
        let s = String(describing: v)
        guard cls.contains("UID") || s.contains("CFKeyedArchiverUID") || s.contains("{value = ") else { return nil }
        if let r = s.range(of: "value = ") {
            return Int(s[r.upperBound...].prefix { $0.isNumber })
        }
        return Int(s.filter { $0.isNumber })
    }

    private static func resolve(_ idx: Int, _ objects: [Any], _ cache: inout [Int: Any], _ depth: Int) -> Any? {
        if depth > 32 { return nil }
        if let c = cache[idx] { return c }
        guard idx >= 0 && idx < objects.count else { return nil }
        let obj = objects[idx]
        if let s = obj as? String { return s == "$null" ? nil : s }
        if let n = obj as? NSNumber { return n }
        if let d = obj as? Data { return d }
        if let dict = obj as? [String: Any] {
            if let keysU = dict["NS.keys"] as? [Any], let objsU = dict["NS.objects"] as? [Any] {
                var out: [String: Any] = [:]
                for (ku, vu) in zip(keysU, objsU) {
                    guard let ki = uid(ku), let vi = uid(vu),
                          let k = resolve(ki, objects, &cache, depth+1) as? String else { continue }
                    if let val = resolve(vi, objects, &cache, depth+1) { out[k] = val }
                }
                cache[idx] = out; return out
            }
            if let objsU = dict["NS.objects"] as? [Any] {
                let arr = objsU.compactMap { uid($0).flatMap { resolve($0, objects, &cache, depth+1) } }
                cache[idx] = arr; return arr
            }
            if let s = dict["NS.string"] as? String { return s }
            // plain dict (drop $class)
            var out: [String: Any] = [:]
            for (k, v) in dict where k != "$class" {
                if let vi = uid(v), let val = resolve(vi, objects, &cache, depth+1) { out[k] = val }
                else { out[k] = v }
            }
            cache[idx] = out; return out
        }
        return obj
    }
}
