# Installing an .rpk (quick app) on the Band 10 straight from the iPhone

Rewritten in my own words after reading AstroBox-NG (AGPL; I only learned the approach, the iOS code is my own, nothing copied). Every field has been checked against the `.proto` files.
Implementation: `ios-app/BandNavTest/BandNavTest/RpkInstaller.swift` (the pure part, with SelfTest), `BLEClient.installRpk` (flow + ACK), `RpkInstallModel.swift` + `ContentView` (UI).
**Status: first run on a real band (2026-12-18), fragment sending failed; fixed per section 11 (stop-and-wait, ACK deadline counted from the end of the write, AstroBox-style NAK, session resync), NOT retried yet.**

## 0. Sources (paths relative to local checkouts of the reference repos)
| Topic | Source |
|---|---|
| Sequence 20/1 → MASS → result, version_code 114514 | `AstroBox-NG-Module-Core/src/device/xiaomi/components/install.rs` (waiting for the response and sending the file: lines ~150-330; `build_thirdparty_app_install_request(pkg, 114514, len)` line 207; `handle_install_result` 464; `refresh_post_install_state` 446) |
| MASS prepare, choosing the slice length, fragmenting, window | `.../components/mass.rs`: `build_mass_prepare_request` 338, `FALLBACK_SLICE_LENGTH` 362, `resolve_mass_slice_length` 367, `remained_data_length` 516, `mass_fragment_max_len` 587, `total_parts` 596, `flush_mass_batch` 767, `compute_batch_limit` 962, `wait_for_seq_ack` 1024 |
| Inner MASS packet + CRC | `.../packet/mass.rs`: `MassDataType` 12, `encode_with_crc32_from` 89 |
| L2 channel/opcode | `.../packet/v2/layer2.rs`: `L2Channel` 10 (Pb=1, Mass=2), `L2OpCode` 47 (Write=1, WriteEnc=2) |
| Cumulative ACK, NAK, resend | `.../sar/mod.rs`: `ack_through` 876, `handle_ack` 905, `handle_nak` 910, `MAX_PACKET_RETRIES=3` line 29; `.../packet/v2/layer1.rs`: `L1DataType::Nak = 0` line 6 |
| AstroBox default timeouts | `.../config.rs`: prepare 30 s, ack 30 s, **install result 120 s** |
| Proto | `AstroBox-NG-Module-Pb/protos/xiaomi/`: `wear.proto` (WearPacket: type=1, id=2, field 22 ThirdpartyApp, field 24 Mass), `wear_thirdparty_app.proto` (`AppInstaller` line 70), `wear_mass.proto`, `wear_common.proto` (`PrepareStatus` line 17) |

## 1. Overview
```
iPhone                                   Band 10
  20/1  PREPARE_INSTALL_APP  ───────────▶   (Pb, encrypted)
        ◀─────────── 20/1  install_response {prepare_status, expected_slice_length?}
  22/0  MASS PREPARE         ───────────▶   (Pb, encrypted)
        ◀─────────── 22/0  prepare_response {data_id, prepare_status, ..., remained?, expected_slice_length?}
  DATA frames on the Mass channel × N ──▶   (NOT encrypted, window tx_win, the band sends ACKs)
        ◀─────────── 20/2  REPORT_INSTALL_RESULT {code}
  20/0  (ask for the app list again) ───▶
```
Every Pb command is a `WearPacket` (field 1 = type, field 2 = id), encrypted with AES-128-CTR like the other 20/x commands (see `docs/interconnect-spec.md` section 2). Frames received must still be L1-Acked as today.

## 2. Step 1 — 20/1 PREPARE_INSTALL_APP
- Send: `WearPacket{type=20, id=1, field22 ThirdpartyApp{ field2 = AppInstaller.Request{ 1 package_name:string, 2 version_code:uint32, 3 package_size:uint32 } }}`. `package_size` = the number of bytes in the .rpk file.
- Receive: `type=20, id=1`, `ThirdpartyApp.field3 = AppInstaller.Response{ 1 prepare_status, 2 expected_slice_length (optional) }`.
- `PrepareStatus` (wear_common.proto): 0 READY, 1 BUSY, 2 DUPLICATED, 3 LOW_STORAGE, 4 LOW_BATTERY, 5 DOWNGRADE, 6 OP_NOT_SUPPORT, 7 EXCEED_QUANTITY_LIMIT,
  **8 NETWORK_ERROR, 255 FAILED** (the last two exist in the proto; the original brief missed them). Continue only on 0.
- If `prepare_status` is missing from the response: treat it as 0 (AstroBox's prost reads an absent required field as 0).
- Wait up to 30 s. If the response carries an `error_code` (WearPacket field 100) ≠ 0, report an error.

### version_code
AstroBox always sends **114514** (install.rs:207), regardless of the manifest. The band already has a build installed from AstroBox, so a smaller number is rejected as **DOWNGRADE**, and an equal one may be **DUPLICATED**.
The app has an editable field, default 114514, with the manifest's `versionCode` shown right beside it; when the band refuses with 2/5 it suggests "raise version_code". It is not clear whether the band compares against the manifest's versionCode or the request's: needs a real test.

## 3. Step 2 — MASS Prepare (22/0)
- Send: `WearPacket{type=22, id=0, field24 Mass{ field1 prepare_request = { 1 data_type=64, 2 data_id = the raw 16-byte MD5 of the WHOLE file, 3 data_length = file size in bytes } }}`. (`support_compress_mode` field 4 is not sent.)
  `data_type` 64 = `ThirdPartyApp` (16 watch face, 32 firmware, 48 wallpaper, 50 notification icon, 52 music, 53 font).
- Receive: `type=22, id=0`, `Mass.field2 prepare_response = { 1 data_id, 2 prepare_status, 3 select_compress_mode?, 4 remained_data_length?, 5 expected_slice_length? }`. Same PrepareStatus table; continue only on 0.
- **Slice length** = the MASS `expected_slice_length` if > 0, otherwise the one from 20/1, otherwise **4096** (mass.rs:362-375).
- **Resuming**: `remained_data_length` > 0 means the band already holds that many leading bytes from the previous attempt; AstroBox skips that many bytes and sends only the rest (mass.rs:516). The app does the same: the md5 is still of the whole file, the length field in the packet is the remainder.
- The `data_id` in the response is not compared by AstroBox; the app only logs a warning if it differs from the md5.
- Wait up to 30 s.

## 4. Step 3 — the MASS packet and fragmenting
Packet (one contiguous byte block): `0x00 | data_type (0x40) | md5 (16B) | length u32 LE | content | crc32 u32 LE`.
`crc32` = standard zlib / ISO-HDLC CRC-32 (poly 0xEDB88320, init and xorout 0xFFFFFFFF) over EVERY byte before it; written little-endian. Check: `crc32("123456789") = 0xCBF43926`.

Fragmenting: `fragmentMax = slice − 6` (6 = channel 1 + opcode 1 + total 2 + index 2; mass.rs:587). `total = ceil(len(packet) / fragmentMax)`.
Fragment i (i starts at **1**): L2 body = `[0x02 (Mass channel), 0x01 (Write, NOT encrypted)] + total u16 LE + i u16 LE + fragment`; wrapped in its own L1 DATA frame
(`Frame.make(DATA, seq, body)`), `seq` sharing the same counter as the Pb channel. Fragments are not encrypted, so Mass frames do not go through AES.

## 5. Window, ACK, NAK (fixed after the first real run, see section 11)
> Since 2026-12-18 (prompt 31) the mechanism below is a **shared L1 window for both Pb and Mass** (section 12); Mass still follows exactly these rules.
- The band's L1StartRsp reports `tx_win` (TLV 3) and `send_timeout` in ms (TLV 4); the Band 10 was logged with win=3, timeout=16000. The app stores both numbers. AstroBox uses the band's `tx_win` as its send window (sar/mod.rs `handle_start_rsp` ~line 812) but **uses its own timeout, the number reported by the band is only logged** (same place).
- **Window during install = min(UI choice, band tx_win, 16); default 1 = stop-and-wait.** Choose 1/2/3 in "Install window" (stored in `AppStorage install.window`). There are never more unconfirmed Mass frames than that.
- A frame counts as **confirmed** on **ACK(≥seq)** (cumulative modulo u8, like `ack_through` sar/mod.rs:876) or **NAK(>seq)** (NAK(n) = the band has received every frame < n; sar/mod.rs:910).
- **NAK(n)** (frame type 0, `L1DataType::Nak`): confirms every frame < n; **resend from n only if frame n has finished writing** (if it is still queued/being written it is about to go anyway) and **do not resend the same n within `send_timeout/4`** (holdoff; the band used to NAK later frames that arrived out of order).
  Before resending, remove the NOT-yet-written copies of that frame from the write queue. At most 3 resends per frame (AstroBox `MAX_PACKET_RETRIES = 3`), beyond that report an error.
- **ACK deadline = max(3 s, send_timeout/4)** (16 s → 4 s) **counted from the moment the last byte of the frame finished writing** (not from queueing: a 4 KB frame needs ~9-17 BLE writes). On expiry: resend that frame, at most 3 times before reporting an error.
  A frame that is queued but not yet fully written is only treated as stuck after 30 s.
- "Finished writing" = noResponse: the last fragment has been handed to CoreBluetooth (past the `canSendWriteWithoutResponse` gate); withResponse: `didWriteValueFor` arrived for the last fragment.
- **BLE write fragment during install** (Picker 512/244/182, default 244, `install.chunk`): applies ONLY to Mass-channel frames, never above `maximumWriteValueLength` (logged on connect). Authentication and Pb are unchanged. Reason to try it: AstroBox `SarLinkParams::ble` (sar/mod.rs:64-98) imitates
  the official iOS app: it takes 182 B when the write limit cannot be read or is ≥ 518, splits the window 4/8/12/16 according to the limit, timeout = `⌊tx_win·2/3·1.2 + 3⌋` seconds (182 → win 4, 6 s). The official iOS app does not write 512 B at a time.
  (Our app's L1StartReq declares tx_win 32 / timeout 10 s, unlike the official iOS app; it is unknown whether that matters.)
- The L1 Acks for frames the band sends still go to the front of the write queue as before (never between the BLE fragments of one frame).

## 6. Step 4 — the result
- The band sends `WearPacket{type=20, id=2}`, `ThirdpartyApp.field4 install_result = { 1 code, oneof 2 package_name | 3 app_item }`. `code` (field 1): 0 INSTALL_SUCCESS, 1 INSTALL_FAILED, 2 VERIFY_FAILED.
  `package_name` (field 2) and `app_item` (field 3, AppItem has `version_code` at field 3) are two choices of one oneof; the app reads both and logs them.
- Wait up to **60 s** after the last fragment as requested (AstroBox waits 120 s, config.rs: `result_timeout_secs`). After 60 s the app still sends 20/0 to see whether the app is already on the band, then reports "no result received".
  If the band really takes longer than 60 s to install, adjust the constant `seconds: 60` in `installRpk`.
- The 20/2 frame is also Acked like every DATA frame (existing receive code).
- After SUCCESS: send **20/0** again (app list); `handle()` logs each app with `v=<version_code>` and re-learns the fingerprint if our own app changed (AstroBox also refreshes the list after installing, install.rs:446).

## 7. Common errors
| Symptom | Usual cause |
|---|---|
| 20/1 returns BUSY | the band has another screen open, is syncing, or still has an unfinished install session: leave the screen and retry |
| DOWNGRADE / DUPLICATED | the version_code sent ≤ the installed build → raise it |
| LOW_STORAGE / EXCEED_QUANTITY_LIMIT | the band is full / too many quick apps → remove some |
| VERIFY_FAILED | the rpk is unsigned / signed wrongly: use the package from AIoT-IDE "Package" (the debug build `dist/*.debug*.rpk` is signed with the debug certificate, fingerprint `383e40c4…`) |
| No response to 20/1 | authentication not finished (LINK READY), or the band screen is locked |
| No ACK after 16 s | BLE distance, a blocked write queue (see the `canSendWriteWithoutResponse=false` lines in the log), L1 session out of step |
| Connection lost midway | reports "Connection lost…"; reconnect and install again (the band may report `remained_data_length` so sending can resume) |

## 8. Cancel
The Cancel button only **stops sending fragments** (it drops the fragments still queued). The proto has `MassControl { op PAUSE=1 / CANCEL=2 / ERROR=3 }` (22/1 CONTROL) but AstroBox uses it nowhere, so the app does not send it; the band may keep what it already received.

## 9. Log (`INSTALL: …`, file content is not logged, keys are not logged)
Start (package, version_code, size, md5, tx_win, send_timeout) → 20/1 and its response (status, slice) → 22/0 and its response (status, slice, remained) → the MASS packet (bytes, slice, fragment count, window)
→ every 10%: fragments ACKed + KB/s → summary (time, KB/s, ACK/NAK/resend counts) → 20/2 (code, package) → SUCCESS/FAILURE + 20/0. Each MASS fragment is not logged separately (unless "Verbose log" is on).

## 10. How to try it (not done yet)
1. Connect to the band (Connect tab), wait for `LINK READY`.
2. In the "Install app on band" section → **Choose .rpk file** (or open an .rpk from the Files app/AirDrop → choose Band Nav Test).
3. Check that package/versionName/versionCode show correctly and the version_code sent is 114514 → **Install on band**.
4. On DOWNGRADE/DUPLICATED: raise version_code (e.g. 114515) and install again.
5. If anything fails, send back the `INSTALL:` log lines (and `20/0 … v=`).

## 11. Seen on a real band (first run, 2026-12-18, log sent by the user)
- 20/1 -> READY, **no expected_slice_length**. 22/0 -> READY, slice=4096, remained=0. MASS packet 102052 B -> 25 fragments, window 3.
- Three 4 KB frames sent back to back (seq 6,7,8; each frame ~9 writes of 512 B noResponse): the band returned **NAK 6 immediately**, then went silent for 16 s. Resending all 3 on the NAK: still silent. After 16 s, resending seq 6 alone: the band returned NAK 7 (= it had received 6), then NAK 8, NAK 9 one after another.
  At fragment 4 (seq 10) it went completely silent: error after 16 s. **The band sends no ACK at all for Mass frames, only NAKs** (NAK(n) = received up to n-1).
- Assessment: a frame sent alone after a quiet period is received by the band; several 4 KB frames sent back to back get dropped. The cause is unclear (the 512 B write fragment too large? the speed? the order?), so there are two knobs to try: window 1 and BLE fragment 244/182.
- Second install attempt: 20/1 went out with seq=13 but the band answered nothing (no ACK, no NAK): the band was still stuck waiting for seq 10 from the previous attempt, the L1 session was out of step. In between the quick app reopened itself (20/6) twice, probably because the band cancelled the half-finished install.
- **What was done about it:** default window 1; ACK deadline 4 s counted from the end of the write; AstroBox-style NAK; drop unwritten copies before resending; millisecond logs (below).
- **Session resync (`needResync`)**: after a failed or cancelled install (any time something was sent to the band), the app does what it does on stop/start: L1StopReq -> wait for StopRsp (2 s) -> L1StartReq -> wait for StartRsp (3 s × 3 tries) -> reset seq -> resend 20/7 CONNECTED and 20/0 -> wait for the band to answer 20/0 (5 s).
  The flag stays set if it does not succeed; tapping Install while the flag is set resyncs first, and if that fails it reports "Could not resync the session with the band. Tap Stop, then Connect again." (it does not hang). **It does not re-authenticate**: if the band treats the new L1 session as unauthenticated it will not answer 20/0 and you must Stop and Connect again (it is not known how the band handles this).
- Compact log during install (no need for "Verbose log"): `MASS -> seq=6 fragment 1/25 4102B written +35ms` (from the start of writing the frame to the end of writing), `MASS <- ACK 6 (+12ms after write)`, `MASS <- NAK 7 (received up to 6)`, `MASS resend seq=6 attempt 1 (no ACK|NAK for 6 within 4s)`,
  `RESYNC: …`; the "(write: canSendWriteWithoutResponse=false …)" and "(peripheralIsReady …)" lines are only counted, with one total line printed: `MASS: summary ACK …, NAK …, resends …; writes waited for peripheralIsReady N times`.

## 12. Reliable sending at the L1 layer for EVERY DATA frame (Pb and Mass) — prompt 31, not tried on a real band yet
**Reason (image lab log 21:34:38):** the band returned `NAK seq=72` for a 20/8 message (image chunk 1) but the Pb sending path does not handle NAK (only the MASS part does). The image layer resent with a NEW message (new seq) while the band was still waiting for seq 72
and so threw everything away; all three attempts failed, and later attempts failed too until the session recovered by itself. Navigation 20/8 and every other Pb command carry the same risk. I learned how SAR works in AstroBox-NG
(`sar/mod.rs`: `tx_queue`, `handle_ack`, `handle_nak`, `try_run_next`, `MAX_PACKET_RETRIES`, `restart_session`) and rewrote it myself.

- **One shared window** (`TxWindow`, `RpkInstaller.swift`, the pure part, checked by SelfTest): every DATA frame after authentication stays in the window until confirmed. `BLEClient.sendPB` (Pb) and `installRpk` (Mass) both call `submitTx`.
  A frame waiting because the window is full sits in the `pending` queue, **in seq order, never skipped**; `sendToBand` only refuses when the backlog is ≥ 32 frames or a resync is in progress.
- **ACK(n)** confirms every frame ≤ n (cumulative, across 255→0). **NAK(n)** confirms every frame < n and resends from n (only if n has finished writing), holdoff `send_timeout/4` (4 s), dropping unwritten copies from the write queue before resending.
- **Window size:** Pb 2 (small frames), Mass = the "Install window" choice (default 1); always ≤ the band's `tx_win` (L1StartRsp, Band 10: 3). The size is computed from the channel of the frame waiting to enter the window.
- **ACK deadline** = max(3 s, send_timeout/4) = 4 s, counted from **the end of the last byte's write** (measured on a 250 ms `txTick`). On expiry: resend all frames in the window that have finished writing (like AstroBox), at most **3 times** per frame.
- **Over 3 times** (or NAK forever): treat the L1 session as out of step → `txFailed`: log `L1 ERROR …` + a summary, drop every waiting frame and call the `done(false)` of each `sendToBand(_, done:)` (the upper layer knows), then `resyncSession()`
  (L1StopReq → StartReq → reset seq → 20/7 + 20/0). While an rpk install is in progress it does not resync here: `installRpk` reports the error (`installFatal`) and its failure branch resyncs as before. During a resync `sendToBand` returns false.
- **Not in the window:** the ACK/NAK the iPhone sends to the band, SESSION/L1 command frames, and the 2 authentication frames (seq 0/1, which have their own wait/resend). `done(true)` means the band has RECEIVED the frame (L1 ACK), not that the quick app has processed it.
- **Log:** `L1 -> seq=72 channel Pb 180B (1 fragment)`, `L1 <- ACK seq=72 (+35ms after write)`, `L1 <- NAK seq=72 (received up to 71)`, `L1 resend seq=72 attempt 1/3 channel Pb (NAK 72|no ACK within 4s) [total resends N]`, `L1 ERROR: …`,
  and a total line `L1: session total: sent Pb …, Mass …; ACK …, NAK …; resends … (NAK …, timeout …); frames dropped …; resyncs … times; pending …` at the end of a session, after each install, and on errors.
  While a MASS packet is being sent the compact `MASS …` lines are used as before (no per-frame `L1 ->/<-` for Mass).
- **Image lab:** the L1 layer handles resending, so the image layer is only a safety net: imgack deadline 8 s, resend once; on receiving `done(false)` from L1 it reports the error at once instead of waiting for the deadline.
- **Risk to check in the log of the next real run:** the assumption is that the band ACKs every Pb-channel DATA frame (true for AstroBox, `ackRx` was counted in the old log). If some kind of Pb frame is never ACKed by the band, it will be resent 3 times and then trigger a resync:
  the `L1 resend … (no ACK within 4s)` lines and `L1: session total` will show it immediately.
