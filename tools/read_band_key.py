#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Read the Mi Band pairing info from a Mi Fitness folder (iOS version).

Location: MHWCahe/<account>/VirtualDevice_registerList/manifest.sqlite
        -> key 'registerList_sg' -> NSKeyedArchiver plist -> list[]

Sensitive values are masked by default. Use --reveal to print them in full (only on your own machine).
Usage: python3 tools/read_band_key.py <Mi-Fitness-folder> [--reveal]
"""
import glob, os, plistlib, sqlite3, sys

FIELDS = ["name", "model", "did", "peripheralID", "mac", "randomMac", "encryptKey", "isCurrent", "updateTime"]
SECRET = {"encryptKey", "mac", "randomMac"}


def unarchive(blob):
    d = plistlib.loads(blob)
    if "$objects" not in d:
        return d
    objs = d["$objects"]

    def res(x, depth=0):
        if depth > 12:
            return None
        if isinstance(x, plistlib.UID):
            return res(objs[x.data], depth + 1)
        if isinstance(x, dict):
            if "NS.keys" in x:
                return {res(k, depth + 1): res(v, depth + 1)
                        for k, v in zip(x["NS.keys"], x["NS.objects"])}
            if "NS.objects" in x:
                return [res(v, depth + 1) for v in x["NS.objects"]]
            if "NS.string" in x:
                return x["NS.string"]
            return {k: res(v, depth + 1) for k, v in x.items() if k != "$class"}
        return None if x == "$null" else x

    return res(d["$top"]["root"])


def read_devices(mi_fitness_dir):
    devices = []
    pattern = os.path.join(mi_fitness_dir, "MHWCahe", "*", "VirtualDevice_registerList", "manifest.sqlite")
    for db in glob.glob(pattern):
        folder = os.path.dirname(db)
        rows = sqlite3.connect(db).execute("select key, filename, inline_data from manifest").fetchall()
        for key, filename, inline in rows:
            if not key.startswith("registerList"):
                continue
            blob = inline
            if blob is None and filename:
                path = os.path.join(folder, "data", filename)
                if os.path.exists(path):
                    blob = open(path, "rb").read()
            if not blob:
                continue
            root = unarchive(blob)
            items = root.get("list", []) if isinstance(root, dict) else (root or [])
            for dev in items:
                if isinstance(dev, dict):
                    devices.append({f: dev.get(f) for f in FIELDS})
    return devices


def key_ok(dev):
    k = (dev.get("encryptKey") or "").strip()
    return len(k) == 32 and all(c in "0123456789abcdefABCDEF" for c in k)


def pick_device(devices):
    """Pick the band to connect to: valid key first, prefer isCurrent, then the latest updateTime."""
    valid = [d for d in devices if key_ok(d)]
    if not valid:
        return None
    return sorted(valid, key=lambda d: (bool(d.get("isCurrent")), d.get("updateTime") or 0), reverse=True)[0]


def mask(v):
    s = str(v)
    return s[:4] + "…(%d)" % len(s) if len(s) > 6 else "***"


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)
    reveal = "--reveal" in sys.argv
    devices = read_devices(sys.argv[1])
    if not devices:
        print("registerList not found. Check the Mi Fitness folder you chose.")
        sys.exit(2)
    for i, dev in enumerate(devices):
        print(f"[{i}]")
        for f in FIELDS:
            v = dev[f]
            if v is not None and f in SECRET and not reveal:
                v = mask(v)
            print(f"  {f:13} {v}")
        print(f"  {'valid key':13} {'yes (32 hex chars)' if key_ok(dev) else 'NO'}")
    best = pick_device(devices)
    if best is not None and len(devices) > 1:
        print(f"{len(devices)} records. Using [{devices.index(best)}] (latest / current).")


if __name__ == "__main__":
    main()
