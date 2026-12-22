#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""band_hello.py: try a direct BLE connection to the Mi Band 10 and send a message to the quick app.

Flow: BLE scan -> FE95 -> SessionConfig -> vela-v5 authentication (Step 1/3)
       -> 20/7 CONNECTED -> 20/8 send a JSON message to the quick app -> listen for 20/6, 20/9.
Specs: docs/ble-auth-spec.md, docs/interconnect-spec.md.

Setup (on a Mac):
    pip3 install bleak cryptography
    export MIBAND_AUTH_KEY=...   # 32 hex characters, NEVER paste it into a file or chat
    python3 tools/band_hello.py --selftest      # crypto self-test, no band needed
    python3 tools/band_hello.py                  # real run

Before a real run: turn off Bluetooth on the iPhone and open the Band Nav quick app on the band.
The key is never printed. Try --model / --region if the band rejects Step 3.
"""
import argparse
import asyncio
import hashlib
import hmac
import json
import os
import struct
import sys
import time

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESCCM

FE95 = "0000fe95-0000-1000-8000-00805f9b34fb"
CHAR_5E = "0000005e-0000-1000-8000-00805f9b34fb"
CHAR_5F = "0000005f-0000-1000-8000-00805f9b34fb"

PACKAGE = "com.tanduy.bandnav"
# SHA-1(DER) of the default aiot-toolkit debug certificate (verified against certificate.pem)
DEBUG_FINGERPRINT = bytes.fromhex("383e40c4a180876d76b830b9e358bda92322c487")  # test-vector: DEBUG_FP, the public aiot-toolkit debug certificate

SESSION_CONFIG_BODY = bytes.fromhex("0101030001000002020000fc03020020000402001027")  # test-vector: public framing constant

T_ACK, T_SESSION, T_DATA = 1, 2, 3
CH_PB = 1
OP_PLAIN, OP_ENC = 1, 2


# ---------------------------------------------------------------- helpers
def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def crc16_arc(data: bytes) -> int:
    crc = 0
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0xA001 if crc & 1 else crc >> 1
    return crc


def frame(ptype: int, seq: int, body: bytes = b"") -> bytes:
    return b"\xa5\xa5" + bytes([ptype & 0x0F, seq & 0xFF]) + struct.pack("<HH", len(body), crc16_arc(body) if body else 0) + body


class FrameParser:
    def __init__(self):
        self.buf = bytearray()

    def feed(self, chunk: bytes):
        self.buf += chunk
        out, i = [], 0
        while len(self.buf) - i >= 8:
            if self.buf[i] != 0xA5 or self.buf[i + 1] != 0xA5:
                i += 1
                continue
            ptype, seq = self.buf[i + 2] & 0x0F, self.buf[i + 3]
            ln, crc = struct.unpack_from("<HH", self.buf, i + 4)
            if i + 8 + ln > len(self.buf):
                break
            body = bytes(self.buf[i + 8:i + 8 + ln])
            if ln and crc16_arc(body) != crc:
                i += 1
                continue
            out.append((ptype, seq, body))
            i += 8 + ln
        del self.buf[:i]
        return out


# ---------------------------------------------------------------- minimal protobuf
def varint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | 0x80 if n else b)
        if not n:
            return bytes(out)


def f_varint(field: int, value: int) -> bytes:
    return varint(field << 3) + varint(value)


def f_bytes(field: int, value) -> bytes:
    if isinstance(value, str):
        value = value.encode("utf-8")
    return varint((field << 3) | 2) + varint(len(value)) + value


def f_fixed32(field: int, raw4: bytes) -> bytes:
    return varint((field << 3) | 5) + raw4


def pb_decode(data: bytes) -> dict:
    """Raw decode: {field: [values...]}; bytes are kept as-is for further decoding if needed."""
    out, i = {}, 0

    def rv(j):
        n = s = 0
        while True:
            b = data[j]
            n |= (b & 0x7F) << s
            j += 1
            if not b & 0x80:
                return n, j
            s += 7

    while i < len(data):
        key, i = rv(i)
        field, wt = key >> 3, key & 7
        if wt == 0:
            v, i = rv(i)
        elif wt == 2:
            ln, i = rv(i)
            v = data[i:i + ln]
            i += ln
        elif wt == 5:
            v = data[i:i + 4]
            i += 4
        elif wt == 1:
            v = data[i:i + 8]
            i += 8
        else:
            raise ValueError(f"wire type {wt} not supported")
        out.setdefault(field, []).append(v)
    return out


def first(d: dict, field: int, default=None):
    v = d.get(field)
    return v[0] if v else default


# ---------------------------------------------------------------- vela-v5 crypto
def H(key: bytes, msg: bytes) -> bytes:
    return hmac.new(key, msg, hashlib.sha256).digest()


def derive_keys(auth_key: bytes, phone_nonce: bytes, watch_nonce: bytes):
    prk = H(phone_nonce + watch_nonce, auth_key)  # key = both nonces, message = authKey
    info = b"miwear-auth"
    t1 = H(prk, info + b"\x01")
    t2 = H(prk, t1 + info + b"\x02")
    okm = t1 + t2
    return okm[0:16], okm[16:32], okm[32:36], okm[36:40]  # decKey, encKey, decNonce, encNonce


def aes_ctr(key: bytes, data: bytes) -> bytes:
    c = Cipher(algorithms.AES(key), modes.CTR(key)).encryptor()  # iv = the key itself
    return c.update(data) + c.finalize()


def device_info(model: str, region: str, capability: int = 25171686) -> bytes:
    return (f_varint(1, 0) + f_fixed32(2, struct.pack("<f", 36.0)) + f_bytes(3, model)
            + f_varint(4, capability) + f_bytes(5, region))


def cmd_auth_step1(phone_nonce: bytes) -> bytes:
    return f_varint(1, 1) + f_varint(2, 26) + f_bytes(3, f_bytes(30, f_bytes(1, phone_nonce)))


def cmd_auth_step3(enc_nonces: bytes, enc_info: bytes) -> bytes:
    return f_varint(1, 1) + f_varint(2, 27) + f_bytes(3, f_bytes(32, f_bytes(1, enc_nonces) + f_bytes(2, enc_info)))


# ---------------------------------------------------------------- type 20 commands
def basic_info(pkg: str, fp: bytes) -> bytes:
    return f_bytes(1, pkg) + f_bytes(2, fp)


def cmd_20(sub: int, thirdparty: bytes = b"") -> bytes:
    out = f_varint(1, 20) + f_varint(2, sub)
    if thirdparty:
        out += f_bytes(22, thirdparty)
    return out


def cmd_phone_status(pkg, fp, status=1):  # 20/7, 1=CONNECTED
    return cmd_20(7, f_bytes(8, f_bytes(1, basic_info(pkg, fp)) + f_varint(2, status)))


def cmd_phone_message(pkg, fp, text: str):  # 20/8
    return cmd_20(8, f_bytes(9, f_bytes(1, basic_info(pkg, fp)) + f_bytes(2, text)))


def cmd_launch(pkg, fp, uri):  # 20/4
    return cmd_20(4, f_bytes(6, f_bytes(1, basic_info(pkg, fp)) + f_bytes(2, uri)))


# ---------------------------------------------------------------- self-test
def selftest():
    ak = bytes.fromhex("000102030405060708090a0b0c0d0e0f")  # test-vector: BandBoxTests
    pn = bytes.fromhex("101112131415161718191a1b1c1d1e1f")  # test-vector: BandBoxTests
    wn = bytes.fromhex("202122232425262728292a2b2c2d2e2f")  # test-vector: BandBoxTests
    dec, enc, dn, en = derive_keys(ak, pn, wn)
    checks = [
        ("decKey", dec.hex() == "d738074e6570abb50d001db70f497a37"),  # test-vector: BandBoxTests
        ("encKey", enc.hex() == "923e295e02aecb7619a8e1b9f574c988"),  # test-vector: BandBoxTests
        ("nonces", dn.hex() == "8676d225" and en.hex() == "23869a15"),
        ("watchHmac", H(dec, wn + pn).hex() == "17aa8eecac21d9d71cba6ea653d126d77abc2f4d0357f1cce01d433d40e42235"),  # test-vector: BandBoxTests
        ("encNonces", H(enc, pn + wn).hex() == "7e6e4d786282c1af4441b2ed315da93c8ae2c820a72df584d62315d73913a9dc"),  # test-vector: BandBoxTests
        ("deviceInfo", device_info("PLZ110", "CN").hex() == "080015000010421a06504c5a31313020e6ad800c2a02434e"),  # test-vector: BandBoxTests
        ("ccm", AESCCM(enc, tag_length=4).encrypt(en + b"\x00" * 8, device_info("PLZ110", "CN"), None).hex()
         == "806dad1c239f04c0437a027abe1c94b6561390eac2b2e7338c933848"),  # test-vector: BandBoxTests
        ("sessionFrame", frame(T_SESSION, 0, SESSION_CONFIG_BODY).hex()
         == "a5a5020016001d4d0101030001000002020000fc03020020000402001027"),  # test-vector: BandBoxTests
        ("ackFrame", frame(T_ACK, 7).hex() == "a5a5010700000000"),
    ]
    p = FrameParser()
    got = p.feed(frame(T_DATA, 5, b"\x01\x01hello")[:5]) + p.feed(frame(T_DATA, 5, b"\x01\x01hello")[5:])
    checks.append(("parser", got == [(T_DATA, 5, b"\x01\x01hello")]))
    m = pb_decode(cmd_phone_message(PACKAGE, DEBUG_FINGERPRINT, "hi"))
    tp = pb_decode(first(m, 22))
    mc = pb_decode(first(tp, 9))
    checks.append(("cmd20/8", first(m, 1) == 20 and first(m, 2) == 8 and first(mc, 2) == b"hi"
                   and first(pb_decode(first(mc, 1)), 1) == PACKAGE.encode()))
    ok = all(c[1] for c in checks)
    for name, res in checks:
        print(("OK  " if res else "FAIL ") + name)
    print("ALL PASSED" if ok else "FAILURES")
    return ok


STAGE = ["scan"]

# ---------------------------------------------------------------- BLE session
class Session:
    def __init__(self, client, write_char, chunk):
        self.client, self.write_char, self.chunk = client, write_char, chunk
        self.parser = FrameParser()
        self.inbox: asyncio.Queue = asyncio.Queue()
        self.seq = 0
        self.dec = self.enc = None
        self.lock = asyncio.Lock()
        self.loop = asyncio.get_running_loop()

    async def raw_write(self, data: bytes):
        async with self.lock:
            for i in range(0, len(data), self.chunk):
                await self.client.write_gatt_char(self.write_char, data[i:i + self.chunk], response=True)

    def on_notify(self, _sender, data: bytearray):
        for ptype, seq, body in self.parser.feed(bytes(data)):
            if ptype == T_DATA:
                self.loop.create_task(self.raw_write(frame(T_ACK, seq)))
                ch, op, payload = body[0], body[1], body[2:]
                if op == OP_ENC and self.dec:
                    payload = aes_ctr(self.dec, payload)
                self.inbox.put_nowait((ch, op, payload))
            elif ptype == T_ACK:
                pass
            else:
                log(f"unknown frame type={ptype} seq={seq} len={len(body)}")

    async def send_pb(self, payload: bytes, encrypted: bool, seq: int = None):
        if seq is None:
            seq = self.seq
            self.seq = (self.seq + 1) & 0xFF
        op = OP_ENC if encrypted else OP_PLAIN
        if encrypted:
            payload = aes_ctr(self.enc, payload)
        await self.raw_write(frame(T_DATA, seq, bytes([CH_PB, op]) + payload))

    async def recv_cmd(self, timeout: float):
        ch, op, payload = await asyncio.wait_for(self.inbox.get(), timeout)
        return pb_decode(payload) if ch == CH_PB else {"_mass": [payload]}


async def find_band(name_part: str, address: str, scan_time: float):
    from bleak import BleakScanner
    if address:
        dev = await BleakScanner.find_device_by_address(address, timeout=scan_time)
        if dev:
            return dev
        raise SystemExit("No device with that address found.")
    log(f"BLE scan {scan_time:.0f}s, looking for a name containing '{name_part}' or service FE95...")
    found = await BleakScanner.discover(timeout=scan_time, return_adv=True)
    cands = []
    for dev, adv in found.values():
        nm = dev.name or adv.local_name or ""
        uuids = [u.lower() for u in (adv.service_uuids or [])] + [u.lower() for u in (adv.service_data or {})]
        has_fe95 = any("fe95" in u for u in uuids)
        by_name = bool(nm) and name_part.lower() in nm.lower()
        if by_name or has_fe95:
            cands.append((by_name, adv.rssi, dev, nm or "(no name)", has_fe95))
    for by_name, rssi, dev, nm, has_fe95 in sorted(cands, key=lambda c: c[1], reverse=True):
        log(f"  seen: {nm}  RSSI {rssi}  FE95={'yes' if has_fe95 else 'no'}  addr={dev.address}")
    if not cands:
        names = sorted({(d.name or a.local_name) for d, a in found.values() if (d.name or a.local_name)})
        raise SystemExit("Band not found. Devices with a name nearby: " + (", ".join(names[:20]) or "(none)")
                         + "\nA band that is connected to another device does not advertise: toggle the Mac's Bluetooth,"
                         + " make sure Bluetooth is off on the iPhone and Samsung, then leave the band on 'Connect new phone'.")
    # Prefer a name match, then the strongest signal. Other Xiaomi (FE95) devices may show up: check the 'seen' lines.
    cands.sort(key=lambda c: (c[0], c[1]), reverse=True)
    _, rssi, dev, nm, _ = cands[0]
    log(f"Chosen: {nm} (RSSI {rssi})")
    return dev


def pick_chars(client):
    svc = client.services.get_service(FE95)
    if not svc:
        raise SystemExit("The band has no FE95 service.")
    chars = {c.uuid.lower(): c for c in svc.characteristics}
    log("FE95 has: " + ", ".join(f"{u[4:8]}[{','.join(c.properties)}]" for u, c in chars.items()))
    w = chars.get(CHAR_5E)
    n = chars.get(CHAR_5F)
    # Some sources swap write/notify 5e/5f: pick by properties to be safe.
    if w is None or not ({"write", "write-without-response"} & set(w.properties)):
        w = next(c for c in svc.characteristics if {"write", "write-without-response"} & set(c.properties))
    if n is None or not ({"notify", "indicate"} & set(n.properties)):
        n = next(c for c in svc.characteristics if {"notify", "indicate"} & set(c.properties))
    log(f"Write: {w.uuid[4:8]}  Notify: {n.uuid[4:8]}")
    return w, n


async def run(args):
    from bleak import BleakClient
    if args.mi_fitness_dir:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        from read_band_key import read_devices, pick_device
        devs = read_devices(os.path.expanduser(args.mi_fitness_dir))
        best = pick_device(devs)
        if best is None:
            raise SystemExit("No valid key found in the Mi Fitness folder you specified.")
        log(f"Key read from Mi Fitness: {len(devs)} records, using '{(best.get('name') or '').strip()}' did={best.get('did')}.")
        hexkey = best["encryptKey"].strip().lower()
    else:
        hexkey = os.environ.get("MIBAND_AUTH_KEY", "").strip().lower().replace("0x", "").replace(" ", "")
    if len(hexkey) != 32 or any(c not in "0123456789abcdef" for c in hexkey):
        raise SystemExit(f"MIBAND_AUTH_KEY is invalid: {len(hexkey)} characters (need 32 hex). Use --mi-fitness-dir to be sure.")
    auth_key = bytes.fromhex(hexkey)
    fp = bytes.fromhex(args.fingerprint)

    dev = await find_band(args.name, args.address, args.scan)
    STAGE[0] = "GATT connect (the band does not accept a connection from this machine)"
    log("Connecting GATT (up to 20s)... if the band shows a tick, tap it.")
    async with BleakClient(dev, timeout=20) as client:
        log("GATT connected.")
        w, n = pick_chars(client)
        mtu = getattr(client, "mtu_size", 23) or 23
        chunk = max(20, min(mtu - 3, 512))
        s = Session(client, w, chunk)
        await client.start_notify(n, s.on_notify)
        log(f"Notifications enabled. Write chunk size {chunk}B.")

        # Step 0
        await s.raw_write(frame(T_SESSION, 0, SESSION_CONFIG_BODY))
        await asyncio.sleep(0.3)

        STAGE[0] = "Step 1 (the band did not return watchNonce)"
        # Step 1
        phone_nonce = os.urandom(16)
        await s.send_pb(cmd_auth_step1(phone_nonce), encrypted=False, seq=0)
        r = await s.recv_cmd(12)
        wnmsg = pb_decode(first(pb_decode(first(r, 3, b"")), 31, b""))
        watch_nonce, watch_hmac = first(wnmsg, 1), first(wnmsg, 2)
        if not watch_nonce or not watch_hmac:
            raise SystemExit(f"The band did not return watchNonce. Response: type={first(r,1)} sub={first(r,2)} err={first(r,100)}")
        log("Got watchNonce.")

        # Step 2
        dec, enc, _dn, en = derive_keys(auth_key, phone_nonce, watch_nonce)
        if not hmac.compare_digest(H(dec, watch_nonce + phone_nonce), watch_hmac):
            raise SystemExit("The band's HMAC does NOT match: wrong key, or the key changed (band unpaired?).")
        log("Band HMAC matches: key is correct.")
        s.dec, s.enc = dec, enc

        STAGE[0] = "Step 3 (the band did not confirm DeviceInfo, try --region VN or --model PLZ110)"
        # Step 3
        enc_nonces = H(enc, phone_nonce + watch_nonce)
        enc_info = AESCCM(enc, tag_length=4).encrypt(en + b"\x00" * 8, device_info(args.model, args.region), None)
        await s.send_pb(cmd_auth_step3(enc_nonces, enc_info), encrypted=False, seq=1)
        r = await s.recv_cmd(12)
        log(f"Step 3 response: type={first(r,1)} sub={first(r,2)} err={first(r,100)}")
        s.seq = 2
        log("AUTH DONE.")

        STAGE[0] = "interconnect"
        # Interconnect
        if args.launch:
            await s.send_pb(cmd_launch(PACKAGE, fp, args.launch), encrypted=True)
            log(f"Sending 20/4 to open the app ({args.launch}).")
        await s.send_pb(cmd_phone_status(PACKAGE, fp, 1), encrypted=True)
        log("Sending 20/7 CONNECTED.")

        async def listener():
            while True:
                try:
                    r = await s.recv_cmd(3600)
                except asyncio.TimeoutError:
                    continue
                t, sub = first(r, 1), first(r, 2)
                if t == 20 and sub == 6:
                    log("Got 20/6: the quick app just opened/initialised interconnect -> replying 20/7.")
                    await s.send_pb(cmd_phone_status(PACKAGE, fp, 1), encrypted=True)
                elif t == 20 and sub == 9:
                    mc = pb_decode(first(pb_decode(first(r, 22, b"")), 9, b""))
                    content = first(mc, 2, b"").decode("utf-8", "replace")
                    log(f"Received from the quick app (20/9): {content}")
                else:
                    log(f"Got command type={t} sub={sub} err={first(r,100)}")

        lt = asyncio.create_task(listener())
        await asyncio.sleep(1.0)
        for i in range(1, args.count + 1):
            msg = json.dumps({"type": "hello", "n": i, "text": args.text, "t": int(time.time() * 1000)},
                             ensure_ascii=False)
            await s.send_pb(cmd_phone_message(PACKAGE, fp, msg), encrypted=True)
            log(f"Sending 20/8 #{i}: {msg}")
            await asyncio.sleep(args.interval)
        log(f"Listening for {args.listen}s more (tap 'Send ping' on the band to test the reverse direction)...")
        await asyncio.sleep(args.listen)
        lt.cancel()
    log("Disconnecting. Remember to turn iPhone Bluetooth back on and reconnect Mi Fitness.")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--selftest", action="store_true", help="only check the crypto and framing, no band needed")
    ap.add_argument("--mi-fitness-dir", default="", help="Mi Fitness folder (a copy) to read the key from, instead of MIBAND_AUTH_KEY")
    ap.add_argument("--name", default="Band 10", help="part of the band's BLE name (default 'Band 10')")
    ap.add_argument("--address", default="", help="BLE address/UUID if already known")
    ap.add_argument("--scan", type=float, default=10.0)
    ap.add_argument("--model", default="iPhone", help="deviceModel sent in Step 3 (try 'PLZ110' if rejected)")
    ap.add_argument("--region", default="CN", help="region code sent in Step 3 (try 'VN' or 'GL' if rejected)")
    ap.add_argument("--fingerprint", default=DEBUG_FINGERPRINT.hex(), help="SHA-1 of the rpk signing certificate (hex)")
    ap.add_argument("--launch", default="", help="send 20/4 to open an app, e.g. com.tanduy.bandnav")
    ap.add_argument("--text", default="Hello from Mac")
    ap.add_argument("--count", type=int, default=3)
    ap.add_argument("--interval", type=float, default=3.0)
    ap.add_argument("--listen", type=float, default=30.0)
    args = ap.parse_args()
    if args.selftest:
        sys.exit(0 if selftest() else 1)
    try:
        asyncio.run(run(args))
    except (asyncio.TimeoutError, TimeoutError):
        raise SystemExit(f"Timed out at step: {STAGE[0]}.")
    except Exception as e:
        raise SystemExit(f"Error at step {STAGE[0]}: {type(e).__name__}: {e}")


if __name__ == "__main__":
    main()
