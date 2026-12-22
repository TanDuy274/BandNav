# Research findings (2026-12-16)

## Device
- Xiaomi Smart Band 10, model `miwear.watch.o66gl`, quick app screen **212 × 520**
  (Band 9: 192 × 490).
- Runs Xiaomi Vela; quick apps are `.rpk` files (JS, Vue-style `.ux` files).

## Pairing key on the iPhone (Mi Fitness iOS)
- Path: `Mi Fitness/MHWCahe/<account id>/VirtualDevice_registerList/manifest.sqlite`
- Table `manifest`, the row with `key = 'registerList_sg'`. The data is in the `inline_data` column or the file `data/<filename>`.
- Format: binary `NSKeyedArchiver` plist whose root is `{ list: [devices] }`.
- Fields needed: `encryptKey` (32 hex characters, the authentication key), `peripheralID` (CoreBluetooth UUID),
  `mac` / `randomMac`, `did`, `model`, `name`.
- `randomMac`: the address can change, so read it again on every connection and do not store it.
- Other places (`MIWDataLog`, `DataBase`, `deviceconfig`) do **not** contain the key.
  `DataBase/<account>` is health data that this project does not need.

## Direct connection approach
The idea of connecting directly is taken from how third-party navigation apps do it; details are not published.

## Protocol for sending to the band
The project's protocol for sending to the band: see `nav-protocol.md`.

## References
- Vela quick app: https://iot.mi.com/vela/quickapp/en/ (interconnect, AIoT-IDE, emulator)
- BandBox (iOS, BLE FE95, vela-v5 handshake): https://github.com/Lin-0226-github/BandBox
- pocket-ride-navi (Android, map notifications → Band 10 Pro): https://github.com/zjs215/pocket-ride-navi
- Gadgetbridge (Xiaomi protocol, interconnect): https://codeberg.org/Freeyourgadget/Gadgetbridge

## Installing the quick app on the band (done, 2026-12-16)
- Build: AIoT-IDE → Debug (built-in XIAOMI_BAND_10 emulator) → Package produces `band-nav/dist/*.rpk`.
- Install: AstroBox for Mac (aarch64.dmg). Turn off the iPhone's Bluetooth → on the band choose "Connect new phone"
  → in AstroBox pick the band, enter the AuthKey (`encryptKey`) → drag and drop the `.rpk`.
- Give the band back to the iPhone: quit AstroBox, turn Bluetooth on, put the band in "Connect new phone",
  then Mi Fitness → Devices → Connect. **Do not unpair and do not tap "+"** (the AuthKey would be lost).
- The quick app is still there and runs after the band returns to the iPhone.
- Currently signed with aiot-toolkit's default debug key.

## MILESTONE: iPhone ↔ Band 10 over BLE works (2026-12-17)
- The test app ios-app/BandNavTest connected successfully, running IN PARALLEL with Mi Fitness:
  `retrieveConnectedPeripherals([FE95])` picks up the connection Mi Fitness already holds: NO need for
  "Connect new phone", NO key change. This is a big advantage of the iPhone over the Mac.
- Band 10 (o66gl) characteristics: write = **005F** (write-without-response), receive = **005E** (notify),
  0050 = read. Writes must use .withoutResponse (both characteristics only have writeNR, no plain write).
- vela-v5 authentication works; Step 3 with model="iPhone" region="CN" is accepted (err=0).
- Interconnect: after 20/7 the band pushes 20/6 on its own (the quick app is open) and repeats it periodically; the iPhone answers 20/7.
  The band also pushes many background commands (type=2/17/10...), which can be ignored.
- Vietnamese fonts display correctly on the REAL BAND (the empty-box glitch only appears in the emulator).

## Vela / Band 10: `<image>` is cached by URI (ran on a real band 2026-12-18 22:09, map mode)
- **Images on the Band 10 are kept by URI: overwriting a file with the same name (`map_a.jpg`/`map_b.jpg`) and re-assigning `src` (even through `src=""`) does NOT change the image.** The band just flips between the first two images even though the new file was fully written (imgok complete, bytes match).
- Rule: **one new file name per frame** (`internal://files/map_<id>.jpg`), load it into the hidden `<image>` tag, switch the shown/hidden class pair once `complete`, then delete the old file (keep at most 2: the one on screen + the one just replaced). When the page opens and on Stop/end, clean up any leftover `map_*` with `file.list({uri:"internal://files/"})` → `success({fileList:[{uri,lastModifiedTime,length}]})` then `file.delete`.
- Neither `@system.file` (list/delete) nor `<image>` has a "support details" entry for Band 10 in the documentation; `file.delete` explicitly cannot delete app resource paths or tmp-style URIs.
- Same run: the transport was healthy (31 frames of 8-12 KB, 1.5-3 s per frame, the band returned a full imgok each time); L1 had NAKs but recovered by resending. The long last line of the map card ("5 km · Arrive 22:4…") was clipped at both ends by the rounded screen corners and sat on the bottom edge -> the lower card must stay inside the safe area (see docs/nav-protocol.md).

## Real map run 22:18-22:24 (2026-12-18): stutter and the band restarts by itself
- 131 map frames, 7-12 KB; sent every 1.3-2 s per frame (sometimes 5-6 s because L1 waits 4 s and then resends); `imgok.ms` 650-2100 ms; each 8 KB chunk has to wait for `imgack`, with L1 ACK delayed 0.65-1 s. Images were ~2 s late and updated every 2 s, so it felt choppy.
- **22:23:48** the band sent `imgok` for frame #131 and then went silent, no ACK for seq 216/217; **22:23:53** GATT timeout and the band **restarted by itself**. Suspicion: quick-app memory grows with the number of image URIs (one new file/URI per frame). **Not proven**; the "Stress test" lab (docs/nav-protocol.md) separates four kinds U/R/S/N to find out.
- Reducing the stutter (prompt 34, not yet measured on a real band): send all chunks back to back (`p:1`, drop the per-chunk imgack wait), lighter images (jpg 0.35 + `mutedStandard`, buildings off), pre-draw the position by `lead`.

## Stress test type N: the band restarts at frame #122 (2026-12-18 22:51)
- Type **N** (receive + decode base64 + write file + delete old file, do NOT show the image): the band restarted at frame **#122**, after receiving both chunks, while decoding/writing (22:51:29, after 4 minutes). Processing time on the band did **not grow** (850-1300 ms from start to end).
- The navigation page (prompt 33, with the image shown): died at frame #131.
- Provisional conclusion: **the image tag is not the culprit.** Both deaths happened around ~120-130 frames, i.e. about 1-1.1 MB of jpg (1.4 MB base64) had gone through. The whole band restarts (not just the quick app), so a system-side leak is suspected: the interconnect channel, `@system.file`, or `Uint8Array`/string memory.
- Next step (prompt 35): add types N0/N1/N2 (docs/nav-protocol.md, section "Stress test lab") to separate each layer; measure the file count and total bytes in `internal://files/` every 10 frames and save them to `stress_last` for comparison after the band restarts.

## Stress test N0 still dies: the fault is in continuously RECEIVING large interconnect messages (2026-12-18 22:59)
| Run | Type | Band died at | Heavy-run time | Pb over the session |
|---|---|---|---|---|
| 22:18 | nav page (image shown) | frame 131 | ~5 min | 1.68 MB |
| 22:47 | N (decode + write file, not shown) | frame 122 | ~4.3 min | 1.54 MB |
| 22:59 | **N0 (receive only, drop the string right away)** | frame 109 (951 KB jpg) | ~3 min | 1.34 MB |
- **N0 still dies**, so the fault is not in base64 decoding, writing files or the image tag, but in continuously receiving large interconnect messages (the Vela system or the band's BLE layer). The whole band restarts, GATT timeout.
- The numbers do not coincide (no fixed byte or message threshold); each later run died earlier than the one before, so it may be about **pace** (sustained load, heat) rather than the total amount.
- Next step (prompt 36): add three variables to the stress test to separate them: pause between frames 0/1/3 s, chunk size 2/4/8 KB, reset the connection every 30/60 frames (docs/nav-protocol.md, section "Stress test lab"). Prediction: if a 3 s pause survives much longer it is pace/heat; if resetting the connection lets the band live past the ~110-130 frame mark it is state accumulated in the BLE/L1 session (periodic reset can serve as a stop-gap); if small chunks die sooner in terms of message count it is the number of messages and not the number of bytes.

## MKRoute (VN, 2026-12): step k's instruction corresponds to the END of step k's polyline (prompt 39, 2026-12-19)
Symptom: the instruction text/arrow on the card was one beat off from the turn on the map image. Evidence from the log of a 3073 m route, 16 steps (22:08–22:18 on 2026-12-18); `angle` = the geometric angle at the START of step k's polyline (positive = right):
```
step 2  text=right angle=-95°     step 3  text=left  angle=+95°
step 5  text=right angle=-95°     step 6  text=left  angle=+82°
step 7  text=right angle=-95°
step 11 text=right angle=-84°     step 12 text=left  angle=+88°
step 14 text=right angle=-67°
```
Consistently, the angle at the start of step k+1 matches the text of step k (step 2 says right, the start of step 3 turns right +95°; step 6 says left, the start of step 7 turns left −95°; step 11 says right, the start of step 12 turns right +88°…). Conclusion: with MapKit data in Vietnam, step k's sentence is the turn at the **end** of step k's polyline (= the start of step k+1), not at the start as `buildRoute` used to assume. The reversed-arrow bug in prompt 27 was the same bug (prompt 27 only fixed the arrow direction).
Fix (`RouteBuilder` in `NavGeo.swift`; `NavEngine.buildRoute` now only converts MKRoute into `[RouteStepInput]`): **detect the convention per route**: for every step whose left/right direction comes from the text, compare it with the angle at the start (A) and at the end (B) of the polyline, counting only |angle| ≥ 30°; use whichever convention matches more, B on a tie. Log `NAV step convention: end (matches 8/8, start matches 0/8)`. Under B: step k's `start` and `angle` are taken at the end of polyline k; a first step like "Head…" = straight at point 0; the last step = "arrive" at the end of the route; `start` increases monotonically; a `straight` step that coincides (< 5 m) with the previous step is dropped. Under A: keep the old behaviour (including the virtual "arrive" step). **Not yet re-run on a real route** to see whether the offset lines disappear from the log.

## Architecture change for the map: sparse background images + an arrow that moves in place (prompt 37, 2026-12-18)
- **Stress test N0 result (summary, numbers in the table above):** N0 (the band only receives chunks, returns imgok and drops the string right away, no base64 decoding, no file writes, no image shown) still restarted the whole band at frame #109 (~951 KB jpg, ~3 min), with a GATT timeout like the two earlier runs (#131 nav page, #122 type N). Three deaths at 109-131 frames, each later one earlier than the previous.
- **Conclusion:** the culprit is not the `<image>` tag, `@system.file` or base64 decoding, but **continuously RECEIVING many large interconnect messages** (the number of 8-9 KB images that must be received). Optimising the show/write side cannot save it; the **number of images to receive has to drop**. Third-party navigation apps do something similar (sparse background images with small position packets in between; details are not published).
- **New architecture (docs/nav-protocol.md "MAP mode (v1.2)"):** sparse background images (target one image every 10-30 s, at least 4 s apart) with an anchor; between two images there is only the `pos` message of ~70 bytes/second, and the band moves the arrow itself (PNGs pre-rotated every 15° + a 200 ms dead-reckoning timer). Expectation: 5-10 times fewer images, no more restarts, no more stutter. Last safety net: reset the connection after 80 background images (only when the next turn is still > 200 m away).
- **Not yet run** on a real band. What to watch when running: (1) images per minute and `BLE session: k/80` in NavView, whether the band still restarts by itself; (2) whether the arrow matches the road on the image (formula error from 111320 m/degree is about 0.3-0.6%), whether it jumps when the image changes; (3) whether `mapreq` makes the image count rise abnormally (log `MAP band asked for a new image`); (4) whether the `pos` message is delayed behind the chunk being sent (L1 keeps order, so `pos` arrives after the last chunk).
- **Checked on a Mac (no band needed):** the anchor formula agrees on both sides (iOS SelfTest 151/151 and `node tools/anchor_test.js` 17/17 (prompt 38: 154/154 and 20/20), sharing the same golden values); the `nav.ux` logic (anchor only effective once the image is shown, dead-reckoning 1.5 s, mapreq 3 s/once, position lost after 10 s, timer stops when hidden) ran in a node harness with a fake clock; MKMapSnapshotter geometry on macOS (heading-up, a point 100 m ahead lands straight above the head).

### Slide lab (debug page → "Slide", prompt 38): WAITING FOR THE USER TO RUN IT
Purpose: confirm on the Band 10 before using it for real in the "fixed arrow, sliding image" map. A static image `common/lab_slide.png` 212×720 (GREY background, a line + "y=NNN" every 50 px, a red line at y=270, a green line at y=590, an orange border) inside a 212×400 `overflow: hidden` frame; a 200 ms timer moves `top` from −320 up to 0 (20 px/s, 16 s per loop); the arrow is fixed at y=270. The screen has 3 text lines (ticks/s, average/max tick gap, `top`, mask state). Tapping the image toggles a black mask (band 400..520) = the fallback.
Three questions to answer:
1. **Does it clip correctly?** Is the part of the image outside the 400 frame clipped (the image background is grey, the screen background is black: if you see grey in the y 400..520 band or over the text then `overflow: hidden` does NOT clip)?
2. **Is it smooth?** ticks/s close to 5, what is the max gap in ms, any stutter/flicker when the image moves?
3. **Does swiping right still exit** the debug/nav page while the large 212×720 image is sliding?
- **Fallback if `overflow: hidden` does not clip:** put a top bar and a **solid (opaque) black bottom card** on the top layer to cover the overflowing part of the image (the nav page already does this: the opaque black `.mapui` card sits over the image from y=400; the overflow above y<0 lies off-screen and is not visible). The lab can try the mask by tapping the image.
- Result: _(fill in after running: does overflow clip, ticks/s, max gap, smooth/choppy, does swipe right exit; which option was used)_.

### Arrow lab (debug page → "Arrow"): WAITING FOR THE USER TO RUN IT
Purpose: confirm on the Band 10 that **changing the `<image>`'s `left/top` dynamically (style `left: {{x}}px; top: {{y}}px`) is smooth and does not lag**, and that swapping the PNG by angle (24 files) does not flicker. How to run: install the new rpk, open Band Nav → tap "● Connected" to enter the debug page → tap "Arrow": a white arrow runs in a circle of radius 60 px (12 s per loop) over the static background `common/lab_map.png`, with a 200 ms timer. The screen shows ticks per second and the average/max tick gap (target ~200 ms, max < 400 ms). Tap the caption to stop.
- Result: _(fill in after running: smooth/choppy, ticks/s, max gap, any flicker when the PNG changes, can `left/top` change without the background image flickering)_.
