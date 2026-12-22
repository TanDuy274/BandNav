# iPhone ↔ quick app navigation protocol (v1)

**Single source of truth for both sides** (iPhone: `ios-app/BandNavTest/.../NavEngine.swift`; band: `watch-app/band-nav/src/pages/nav/nav.ux`).
UTF-8 JSON, one object per message, **< 400 bytes**. iPhone → band goes in command 20/8 (`content`), band → iPhone goes in 20/9. The `t` field is the message type;
the receiver ignores an unknown `t`.

## iPhone → band (20/8)
### `nav` — turn instruction
```json
{"t":"nav","v":1,"i":12,"m":"left","d":120,"txt":"Turn left onto Nguyen Hue","road":"Nguyen Hue","nm":"right","rem":2400,"eta":1765960000,"vib":1}
```
| Field | Type | Meaning |
|---|---|---|
| `v` | int | protocol version (1) |
| `i` | int | **increasing** sequence number (the iPhone starts it from epoch seconds − 1.76e9, so it keeps increasing even after the app is reopened). The band drops a message whose `i` ≤ the `i` already shown, except right after sending `hi` / receiving `end` / pressing Stop |
| `m` | string | maneuver: `straight`, `slight-left`, `left`, `sharp-left`, `slight-right`, `right`, `sharp-right`, `uturn`, `roundabout`, `arrive`. An unknown value → `straight` |
| `d` | int | metres to the turn (rounded to a step, see Send cadence) |
| `txt` | string | instruction sentence ≤ 60 characters; for `arrive` it is the destination name |
| `road` | string | name of the road being entered, or `""` (the band shows `txt` instead) |
| `nm` | string | the next maneuver after this one ("Then"), or `""` |
| `rem` | int | metres remaining on the whole route |
| `eta` | int | arrival time, epoch **SECONDS** |
| `ex` | int, optional | roundabout exit number 1..9; **sent only when `m="roundabout"`** (does not apply to `nm`). The iPhone infers it from the instruction sentence ("lối ra thứ 2/ba", "3rd exit", "second exit"); if it cannot be inferred the field is omitted. The band shows this number in the middle of the icon circle | <!-- vi-keyword -->
| `vib` | 0\|1\|2 | 0 no vibration; 1 short vibration (entering a new step); 2 two vibrations (about to turn / arrived). **Each level is sent only ONCE per step** |

- `m = "arrive"` is sent only on real arrival (rem < 25 m on foot / 40 m by vehicle): the band shows "Arrived" + `txt`. While the last leg is still far it sends `m="straight"`, `nm="arrive"`.
- Just after departure (moved less than 30 m, first step longer than 80 m): send step 0 `m="straight"` with `d` = metres to the first turn, `nm` = the maneuver of that turn.
- After arrival, the iPhone sends `end` by itself 30 seconds later.

### `state`
`{"t":"state","s":"routing"|"reroute"|"nogps","txt":"..."}` — finding a route / finding a route again / GPS lost (no fix with accuracy < 100 m for more than 15 s).
While an instruction is showing the band keeps the old instruction, dims it and overlays a yellow banner; with none yet it shows the text on the idle screen.

### `end`
`{"t":"end"}` — stop navigating, the band returns to the idle screen.

### `cfg` — default configuration
`{"t":"cfg","view":"map"|"text","lang":"en"|"vi"}` — the default display mode of the navigation page (`view`) and the UI language of the quick app (`lang`); both fields are optional, and a message with only `lang` is also valid. The iPhone sends it when navigation starts (and when answering `hi`). The band accepts it only if the user has **not yet changed it by tapping** on the band
(the user's own choice is stored with `@system.storage`, key `view`); once chosen the band wins and `view` is ignored. `lang` is always accepted (the user cannot choose a language on the band): the iPhone derives it from its own language (`vi` if the iPhone is set to Vietnamese, otherwise `en`) and sends it with `cfg` when navigation starts and, on its own, whenever it answers `hi`. The band default is `en` (`LANG_DEFAULT` in `src/common/strings.js`) and it falls back to `en` for any other value. For robustness the band also applies a `lang` field found on any other message.

### `pos` — position (only when the band is in map mode, prompt 37)
`{"t":"pos","lat":10.822100,"lng":106.686900,"brg":123.5,"spd":1.4}` (~70 bytes)
| Field | Meaning |
|---|---|
| `lat`, `lng` | the REAL position (6 decimal places), without adding "lead" |
| `brg` | heading (degrees, 0 = North, clockwise, 1 decimal, always in [0,360)): the GPS course if speed > 1 m/s, otherwise the route's heading |
| `spd` | speed in m/s, 1 decimal, ≥ 0 |
Sent about **once per second** while the band is in map mode (`view=map`); **not sent** in text mode. The band uses `pos` + the anchor of the image being shown to move the position arrow (section "Shared formula"). There is no `i`: an old message is not worth keeping, the band only uses the latest one that arrived. If a `pos` has not finished sending when the next one is due, the iPhone keeps only the newest. A `pos` message may be interleaved between image chunks (the L1 layer keeps order, so `pos` arrives after the last chunk of the image being sent).

## Band → iPhone (20/9)
- `{"t":"view","m":"map"|"text"}` — the mode in use on the band. Sent when the user taps to change it, when the page is opened/shown again, on reconnect, and when receiving a `cfg` that changes the mode. The iPhone sends background images and `pos` only when `m="map"`; on receiving `map` it sends a background image (the first image) IMMEDIATELY.
- `{"t":"hi"}` — the navigation page has just opened/been shown again (and when the bridge reports CONNECTED) → the iPhone resends the last message **IMMEDIATELY** (the newest nav with a new `i` and `vib=0`, or state, or end); if the band is in map mode it also resends the background image (the old image on the band may be gone).
- `{"t":"stop"}` — the user pressed Stop on the band → the iPhone stops navigating and sends `end`.
- `{"t":"mapreq","why":"edge|turn|stale|none"}` — the band asks for a new background image (prompt 37). The band sends it when the image is about to run out ahead or is off to the side (`edge`: y < 290 or |x−106| > 60), when the image has run out ahead or the position is outside the image (`stale`: y < 270, y > 720, x outside 0..212), or when the heading deviates > 35° (`turn`) and **3 s** have passed with no new background image, and when the map is selected but there has been no background image for more than 3 s (`none`). **At most once every 3 s.** The iPhone must still keep a minimum of 4 s between two images; when standing still (< 0.5 m/s, moved < 3 m, heading changed < 10° from the image) it ignores `edge/turn/stale` because the image is still right; `none` is always served. An unknown `why` is treated as `stale`.

## Send cadence (iPhone)
- Send when the **step changes** or the distance **band changes**: `d ≥ 1000` rounds to 100 m; `200..999` 50 m; `50..199` 10 m; `< 50` 5 m. The number sent is the rounded value.
- **10 s** without sending anything → resend to keep the beat (`vib=0`). The band shows "iPhone signal lost" if no message arrives for > 25 s while navigating.
- At most **1 message/second** (except answering `hi`, arrival, and state changes). This limit applies to `nav`; `pos` (~1 s each) and image chunks have their own counters.
- On receiving **20/6** for package `com.tanduy.bandnav` (the quick app has just opened interconnect) the last message is also resent.
- If the band is not ready (authentication not finished / no fingerprint yet) the message is dropped, and any pending vibration level is kept to be sent later.

## MAP mode of the navigation page (v1.2: sparse background images + an arrow that moves in place, prompt 37)
> **Prompt 38 (v1.3, Google Maps style):** the position arrow **stays still** in the middle of the screen (y=270) while the **background image slides** underneath. The background image is now **212×720** (instead of 212×400), with the user at (106, 590) at capture time; the display frame is 212×400 `overflow: hidden`. The protocol (`img` + anchor, `pos`, `mapreq`) and the projection formula stay UNCHANGED; only the image size, `rx/ry`, how the band uses the result (move the image instead of the arrow) and the conditions for needing a new image change (section "Shared formula"). The parts below have been updated to v1.3.

Two modes, tap to switch (the band remembers the choice): **TEXT** (the big arrow as above) and **MAP** (a map rotated to the heading + a lower card). The `nav`/`state`/`end` messages stay unchanged.

**Why the change (v1.1 → v1.2):** v1.1 sent an 8-9 KB image every 2 s; the N0 stress test (the band only receives and discards) still made the band restart after ~110-130 images (docs/findings.md). The cause is **the number of large images to receive**, not how they are shown. So v1.2 sends only **sparse background images** (in practice 10-30 s apart) with an **anchor**; between two images there is only the `pos` message of ~70 bytes per second, and the band moves the position arrow itself over the background image it holds. The model follows how third-party navigation apps work (sparse background images with an anchor, small position messages in between); the details are not published, and the code is my own.

### `img` with `use="map"` (background image) + anchor
`{"t":"img","v":1,"id":N,"n":..,"i":..,"fmt":"jpg","w":212,"h":720,"use":"map","p":1,"clat":10.822100,"clng":106.686900,"rx":106,"ry":590,"brg":123.5,"mpp":1.125,"d":"<8 KB base64 chunk of characters>"}` — the same shape, with the `imgok`/`imgerr` cadence as the LAB (section below). **The anchor fields are in EVERY chunk** (the band reading them from the first chunk it receives is enough):
| Field | Meaning |
|---|---|
| `clat`, `clng` | the coordinate (6 decimal places) of the point at pixel (`rx`,`ry`) = the user's position at capture time |
| `rx`, `ry` | the pixel of that point in the image (integers, in the 212×720 image coordinate system, origin at the top-left corner). Since prompt 38 the iPhone puts the user at **(106, 590)** (82% of the height; close to the bottom so more of the road ahead is visible) and then MEASURES it again with `snapshot.point(for:)` |
| `brg` | the camera heading at capture time (degrees, 0 = North, clockwise, 1 decimal). The image is heading-up, so heading `brg` points straight **up** on the image |
| `mpp` | metres per image pixel (3 decimals). Measured by the iPhone: take the user's point and the point 100 m away along `brg`, `mpp = 100 / pixel distance` (converted to the scale of the exported jpg; the image must be exactly 212×720 px; the width is exactly 212 so it only slides vertically) |
- The image **does not draw the position arrow**, only the background, the route line (white outline + blue core) and the chevron at the turn point. The position arrow is drawn on top by the band.
- The navigation page **does not switch pages**, it only updates the image. The jpg quality is selectable 0.3/0.35/0.4/0.5 (default **0.35**, setting `map.quality`), snapshot `mapType = .mutedStandard`, `showsBuildings = false`, POI off; 212×400, target 4-6 KB. `id` is monotonically increasing (deciseconds of epoch mod 1e8); the band **only acks** a frame whose `id` is smaller than the `id` already received.
- The band writes **EACH IMAGE TO A NEW FILE** `internal://files/map_<id>.jpg` (the Band 10 keeps images by URI: overwriting the same name does not change the image, see docs/findings.md), assigns `src` to the hidden image tag (two tags A/B stacked), and only after loading finishes (the `complete` event, or after 3.5 s) switches the `vis`/`hid` class pair (without removing a class). After the new image is shown, the older file is deleted (keep at most 2: the one being shown + the one just replaced). On opening the page and on Stop/end: clean up every leftover `map_*` (`file.list` then `file.delete`). If the hidden slot is still loading the previous image → the band returns `imgerr step=write code=-1 msg=busy` (the iPhone treats the image as dropped and waits for next time).
- **Anchor tied to the image:** an image's anchor is **only effective once that image has been shown** (`complete`, or after 3.5 s). Until then the arrow is still computed from the old anchor, so the arrow does not jump before the image changes.
- **`"p":1` (pipeline, since prompt 34)**: an `img` message with `p:1` → the iPhone sends **all chunks back to back** of the image over reliable L1 (Pb window 2), WITHOUT waiting for each chunk's `imgack`; on seeing `p:1` the band **does not send `imgack`**, only `imgok` (written) or `imgerr`; the iPhone waits for `imgok`/`imgerr` with an 8 s deadline, on expiry it resends the whole image (at most once) and then pauses images (until the band reports `view=map` again). An image whose `id` is older than one already received: the band returns one `imgerr step=write code=-2 msg=stale` (at chunk 0). If the iPhone resends an image already finished: the band resends `imgok` (at the last chunk). A message without `p` (the image lab) keeps the old stop-and-wait cadence.
- **No more "image > 15 s is stale" mark**: the background image stays until a new one arrives. With no background image yet → the band shows the TEXT screen with the line "Waiting for map…" (black background/text mode as before; after 3 s it asks `mapreq none`). With no `pos` for more than **10 s** → the arrow dims (opacity 0.3) and the small text "position lost" appears. `end` / the idle state clears the old image.

### Shared formula (the iPhone and the band use the IDENTICAL formula)
Given an anchor A (`clat, clng, rx, ry, brg, mpp`) and a position P (`lat, lng, brg`):
```
dN = (lat - clat) * 111320
dE = (lng - clng) * 111320 * cos(clat * π/180)
b  = A.brg * π/180
fwd   = dE*sin(b) + dN*cos(b)     // metres toward the top of the image
right = dE*cos(b) - dN*sin(b)     // metres toward the right of the image
x = rx + right / mpp
y = ry - fwd / mpp
arrow angle = normalize(P.brg - A.brg) into [0,360)     // 0 = pointing up
```
- **Shared constants (prompt 38):** `IMG_W=212, IMG_H=720, VIEW_H=400, RX0=106, RY0=590, ARROW_Y=270` (the arrow stays at y=270 in the 400 frame), arrow x clamped to `[30, 182]`.
- **Image slide:** `top = ARROW_Y − y`, clamped to `[VIEW_H − IMG_H, 0] = [−320, 0]`; `left = 0`. At capture y=590 so `top = −320`; moving forward y decreases and top increases toward 0. When top is already clamped at 0 (y < 270) and no new image has arrived, the arrow moves up off y=270 (without leaving the frame); y > 590 (moving backwards due to a GPS jump) clamps top at −320.
- **Needs a new image** (`positionReason` + angle, shared by both sides): `stale` if x ∉ [0,212] or y < 270 or y > 720; `edge` if y < 270 + 20 (=290) or |x − 106| > 60; then `turn` if `|arrow angle| > 35°` (compared in −180..180; the iPhone needs it continuously for ≥ 2 s). Position is considered before angle. The other conditions are as before (new route, `mapreq`, first image, ≥ 4 s since the previous image). **The old "safe zone" (40..172 × 70..380) has been removed**.
- Uses `111320` m/degree for both latitude and longitude (multiplying by cos of latitude): the error compared with the WGS84 ellipsoid is about 0.3-0.6% (up to ~1-2 px at the edge of the safe zone), acceptable because every new background image re-anchors at the real position.
- Code: iPhone `MapAnchorMath` (`MapFrameCore.swift`), band `watch-app/band-nav/src/common/anchor.js`. Cross-check: the iOS SelfTest and `node tools/anchor_test.js` have the same cases (brg 0 moving 15 m North, brg 90 moving 15 m East/South, angle across the 360 mark, 100 m round trip, `panTop`, `positionReason`, `needNew`, two golden values: anchor (10.8221, 106.6869, rx 106, ry 590, brg 37.5, mpp 1.125) with P (10.8226, 106.6875) → x=122.14539458, y=515.24863006 and P (10.8215, 106.6860) → x=72.74626517, y=690.35157572).

### Band layout (212×520)
The 212×400 image frame at top 0 (a `div` with **`overflow: hidden`**) holds two 212×720 background image tags A/B, `position: absolute`, with a dynamic `top`; the **position arrow** (`<image>` 28×28, `common/arrows/me_NNN.png`) sits on top, still at y=270 (tag top 256); the `HH:mm` time on a translucent black pill centred, top 10; a small Stop button (tap twice like in text mode, with the text "Tap again") at the left edge, top 56; the lower card at top 400, 120 tall, black background, **text only inside y 402..480 (≥ 40 px from the bottom, the safe area of the rounded screen)**: a row [small arrow `arrows/small/<m>.png` 32 px + big distance + unit] 150 px wide, the street name on **1 line** (cut with …) ≤ 168 px, the last line "2.4 km · 10:31" (remaining · arrival time; the word "Arrive" is dropped to fit) ≤ 150 px, all centred. Every child of the card ≤ 192 px. No bold. The `reroute`/`nogps` states and "iPhone signal lost" appear as a small strip (top 360) above the card; the card dims as in text mode. The "position lost" text: a small translucent black pill at y 374..398.

### Position arrow on the band (`pages/nav/nav.ux`, `common/anchor.js`)
- **24 PNGs pre-rotated every 15°** (`common/arrows/me_000.png` … `me_345.png`, 28×28, white arrow with a black outline; `python3 tools/make_me_arrows.py`). No dynamic `transform: rotate` (not verified on Band 10). The PNG is chosen by the arrow angle rounded to 15°.
- The arrow `image` tag sits inside the image frame, `position: absolute`, `left/top` assigned through a dynamic style (`left: {{meX}}px; top: {{meY}}px`, half the size already subtracted; `arrowBox`: x clamped to [30,182], y = ARROW_Y + the clamped part of top, clamped inside the 400 frame). Normally it **stays still** (left = x − 14, top 256); only x and the PNG (angle) change. **The image slides** (`topA`/`topB` of the visible slot = `panTopY(y)`); the slot that has just been shown (`mapShown`) gets its top set in the same beat as the slot switch to avoid flicker. With no `pos` yet the arrow is at (106, 270) and the image at top −320.
- When a `pos` arrives: compute (x, y, angle) with the formula above and the effective anchor and move **immediately** to it (no interpolation, whether the offset is small or large).
- **Dead-reckoning**: a 200 ms timer (a chain of `setTimeout`s) moves the IMAGE (not the arrow) according to the last `pos`'s `spd` and `brg`, for at most **1.5 s** after the last `pos`, then stands still. The timer runs only while the page is shown and in map mode; it stops in `onHide`/`onDestroy` and on switching to text mode.
- **mapreq**: when `needNew(x, y, angle)` is non-empty (y < 290, |x−106| > 60, out of image, or |angle| > 35°) and 3 s have passed with no new background image (counted from when the "need" began or from when the image was shown, whichever is later) it sends `mapreq` (`edge`/`stale`/`turn`); with no background image for more than 3 s it sends `none`; at most once every 3 s.
- **Position lost**: no `pos` for more than 10 s (measured from the last `pos` or from when the image was shown) → the arrow dims + "position lost".

### Background image on the iPhone (`MapFrameStreamer.swift`, pure part `MapFrameCore.swift`)
- `MKMapSnapshotter` + `MKMapCamera` (pitch 0, **heading = direction of travel**: the GPS course if speed > 1 m/s, otherwise the route's heading at the projected point), **212×720**, scale 1. The camera centre is offset **forward** so the user's position falls at **(106, 590)** (~320 px ahead up to the top edge of the image, ~1.5 screens). Zoom Near/Medium/Far = 250/450/800 m for the 400 px view (`mpp = span/400`; the 720 px image covers 450/810/1440 m). The camera distance is self-calibrated with `snapshot.point(for:)`. Dark (default) / Light style. After capturing, `rx`, `ry`, `mpp` are measured (see the anchor table); the point 100 m ahead must be straight above the head (`dx ≈ 0`), and an offset > 3 px logs a warning.
- Overlay: the REMAINING part of the route (8 px white outline + 5 px blue core), a small white chevron at the next turn point. **No position marker is drawn.**
- **Background image send policy** (`MapAnchorPolicy`, replacing `MapSendPolicy` ≥10 m/20°/2 s): only when the band is `view=map` and navigating. Send when ONE of these holds:
  1. the position (real, projected onto the anchor of the most recently sent image) gives a `positionReason` ≠ empty (y < 290, |x−106| > 60, or outside the image);
  2. the heading deviates > 35° **continuously for ≥ 2 s**;
  3. there is a new route (reroute), because the pre-drawn road in the image is now wrong;
  4. the band sent `mapreq`;
  5. the band has just switched to map mode or just reopened the page (a fresh `view=map`, or `hi`): the first image is needed.
  Two constraints: **≥ 4 s since the previous image** (counted from when sending the previous one STARTED) and **no resend when standing still** (see `mapreq`). **Removed**: the "refresh after 10 s standing still" and "step change" mechanisms. Log: `MAP background image #12 212x720 11.4 KB (running out of image ahead (y<290)) · gap since previous image 14.2 s · rx=106 ry=590 mpp=1.125 · sent in 2.6 s` (expected 10-15 KB per image).
- **The `pos` message**: ~1 s each while the band is in map mode (each GPS fix ≥ 0.8 s after the previous message; with no new fix, repeat after 2.5 s; CLLocationManager.distanceFilter was changed from 5 m to no filter so there is a fix every second). Real position, no lead added. Aggregated log every 10 messages: `MAP pos ×10, x=118, y=254 (total 120)`.
- **`lead` removed** for background images (the position between two images is handled by `pos`). `Polyline.advance` is kept (SelfTest, may be used elsewhere).
- **Always send the NEWEST image**: if a new image is due while one is mid-send, only one waiting image is kept. If the band sends no `imgok` after 8 s × 2 tries → the iPhone pauses images and pos until the band reports `view=map` again.
- **Safety net**: within ONE BLE session (`BLEClient.runCount`), after **80 background images** the connection is reset (`BLEClient.stop()`, wait 2 s, `restartLast()`, wait for `linkReady` and for the quick app to show up; like the prompt 36 stress lab), then the first image is sent. **It only resets when the next turn is still > 200 m away**, otherwise it waits. There is a switch in NavView ("Reset connection after 80 background images", AppStorage `map.autoReset`, on by default). Log `MAP resetting connection after 80 images`. If the reset fails, retry after 60 s.
- **Stats in NavView** (under the "Band" section): `Background images: N/min (total X) · pos sent: Y · BLE session: k/80 images` (N = the number of background images finished sending in the last 60 s).
- `nav` messages (the card text) are still sent as before, interleaved between image chunks (reliable L1 keeps seq order).
- AppStorage settings: `map.defaultView`, `map.zoom`, `map.style`, `map.quality`, `map.autoReset` (**`map.interval` removed**: the time-frame cadence is fixed at ≥ 4 s).

## Inferring the turn type (iPhone, `NavGeo.swift`)
`MKRoute.Step` has no turn type. The turn angle = the angle between the heading ~20 m before and ~20 m after the junction of two steps (positive = turn right):
`|a| < 20` straight; `20..45` slight; `45..135` left/right; `135..170` sharp; `> 170` uturn. Keywords in the instruction sentence override it
(case- and accent-insensitive): "vòng xuyến / vòng xoay / bùng binh / roundabout / rotary" → roundabout; "quay đầu / u-turn" → uturn. The last step → arrive. <!-- vi-keyword -->
`road` = the part after "vào / lên / onto / on" in the instruction sentence. <!-- vi-keyword -->

## `img` (experimental): map image for the LAB
**Only to check feasibility** (Connect tab → "Map image test" on the iPhone ↔ debug page → "Image" on the band), not yet wired into the navigation page.
The image is **jpg or png** (Vela's `<image>` tag only lists these two formats; **no WebP**). Vela has no canvas, so each map frame is an image file.

### iPhone → band
```json
{"t":"img","v":1,"id":123456,"n":12,"i":0,"fmt":"jpg","w":212,"h":260,"d":"<base64 of this chunk>"}
```
| Field | Meaning |
|---|---|
| `id` | integer identifying the image (iPhone: epoch seconds mod 1 000 000). When a new id arrives the band drops the unfinished image of the old id |
| `n`, `i` | total number of chunks, chunk index 0..n-1 |
| `fmt` | `"jpg"` or `"png"` (also the file extension on the band) |
| `w`, `h` | image size in pixels (the iPhone captures at scale = 1, so 1 point = 1 band pixel) |
| `d` | standard base64 (with `+`, `/`, `=`) of **one chunk**; every chunk is a multiple of 4 characters (except the last) so **each chunk can be decoded independently** and the bytes concatenated |

Optional fields: `"use":"map"` (the background image of the navigation page), `"p":1` (pipeline, see the map section), and with `use="map"` the anchor `clat, clng, rx, ry, brg, mpp` in every chunk. And for the **"Stress test"** lab: `"stress":"U"|"R"|"S"|"N"|"N0"|"N1"|"N2"` + `"sn":<frame number>` (see below).

The base64 chunk size is selectable 1/2/4/8 KB (1024·k characters); the JSON message is ~100 bytes longer (the header). The 400-byte limit of `nav` does NOT apply to `img`.

### band → iPhone
- `{"t":"imgack","id":..,"i":..}` right after receiving **each** chunk (a duplicate chunk is also acked again; the ack is sent BEFORE base64 decoding/writing the file).
- `{"t":"imgok","id":..,"ms":<total ms from the first chunk until the file is written>,"bytes":<file size in bytes>}` once all chunks are in, decoded and the file written.
- `{"t":"imgerr","id":..,"step":"decode"|"write"|"show","code":..,"msg":".."}`: `decode` = bad base64; `write` = `file.writeArrayBuffer` failed; `show` = `<image>` reported `error` (sent AFTER imgok, because imgok only says the file was written).

### Send cadence
Stop-and-wait: the iPhone sends chunk k+1 only after receiving `imgack` for chunk k; deadline **8 seconds**, on expiry it resends the same chunk, **at most 1 resend**; after that it gives up and logs. Resending a frame the band NAKed or did not ACK is handled by the iPhone's **L1 layer** (docs/rpk-install-spec.md section 12), the image layer is only a safety net; if L1 reports a dropped frame (session out of step) it stops at once. The default is jpg 0.5, 8 KB chunks. After the last chunk it waits up to 15 seconds for `imgok`/`imgerr`.
Image messages are NOT subject to the 1 message/second limit of `nav` (nav is still at most 1 message/second and can be interleaved between chunks because the two counters are separate).
If BLE rejects an overly long message, the iPhone log states the message size (`IMG … (n B)`) of the chunk that failed.

### Band side (`common/imgrecv.js`, `common/base64.js`, the debug page)
1. Gather chunks by `id`; when complete → `decodeInto` (a 256-entry lookup table, self-written, no `atob`/`Buffer`) → `Uint8Array` → `@system.file` `writeArrayBuffer` to `internal://files/map_<id>.<fmt>` (feature `system.file`).
2. The debug page switches to the image viewer screen by itself and assigns the `<image>`'s `src` (w×h size, centred, leaving 48 at the top / 40 at the bottom). It waits for the image's `complete {width,height}` or `error`.
3. Order of attempts: (a) `internal://files/map_<id>.jpg`; if `error` then (b) write the same data to `internal://cache/…` and show again; (c) png = choose "png" on the iPhone, taking the same path (a)→(b). With no `complete` after 4 seconds it writes "src assigned".
4. The previous image's file is deleted after the new image has finished showing.
5. The "Image" screen on the debug page shows: the number of chunks received, base64 decode ms, file write ms, total ms, bytes, the uri being shown, and the show/error result.

### "Stress test" lab (the `stress` field, prompt 34)
Purpose: find why the band **restarts by itself** after running the map for a long time (22:23:48 the band sent imgok for frame #131 and then went silent, 22:23:53 GATT timeout; the suspicion is that quick-app memory grows with the number of image URIs, not proven). The iPhone (Connect tab → Map image test → **Stress test**) sends 212×400 frames **continuously** (the next frame goes out as soon as the previous frame has `imgok`), each frame drawing a **big frame number (60pt, white background)** so you can see whether the band changes images. The `stress` field chooses the band-side type (the debug page switches to the "Stress test" screen by itself):
| Type | What the band does |
|---|---|
| `U` | a **new** file name per frame (`map_<id>`), two tags A/B stacked, switch the `vis`/`hid` class pair (like the nav page) |
| `R` | only two names `map_a.jpg`/`map_b.jpg` **overwritten**; the image tag is removed entirely with `if` (`imgOn=false`), wait ~30 ms, assign `src`, recreate |
| `S` | a new name per frame but **one** image tag removed/recreated with `if` every frame |
| `N` | receive + decode base64 + write file + delete the old file, **do not show** |
| `N0` | only receive chunks, return `imgack`/`imgok`, **drop the string right away** (no base64 decoding, no file write; `bytes` is computed arithmetically from the string length) |
| `N1` | receive + **decode base64** into a `Uint8Array` and then drop it; no file write |
| `N2` | like `N` but overwrite **one fixed name** `internal://files/stress.jpg`, with no delete (separating a fault from creating/deleting files from a fault from writing) |
Read the ladder N0 → N1 → N2 → N → S/U: if the lightest type still restarts the band, the fault is in the receive layer (interconnect/strings); if it only dies once base64 decoding is added → `Uint8Array`/string memory; if it dies only when file writes are added → `@system.file`; adding create/delete files → the file directory; adding the image tag → display.
**iPhone**: the Stress test's jpg quality is chosen separately 0.3/0.35/0.5 (default 0.35, `lab.stress.q`), not using the lab's "Encoding" section. Log: `STRESS type=N0 frame #n x KB (total y KB) sent … s band … ms`; when `imgok` carries `files`/`fbytes` it appends ` · band: F files, K KB`; `STRESS STOPPED at frame #n after t minutes, y KB sent in total (reason)`.
**Pace, message size, connection reset (prompt 36, applies to every type, stored in UserDefaults `lab.stress.rest|chunk|reset`)**:
- **Rest between frames** 0/1/3 s, counted from receiving `imgok` until sending the next frame.
- **Base64 chunk size** 2/4/8 KB (default 8): smaller chunks mean more interconnect messages with the same total bytes.
- **Reset the connection every K frames** (off/30/60): at the mark it does what pressing Stop does (20/7 status=2, `L1StopReq`, disconnect GATT; `BLEClient.stop()`), waits 2 s, then like pressing Start (`BLEClient.restartLast()`, authenticate again). It waits for `linkReady` **and** for the quick app to show up (20/6 of our package, or `hi`/`view` from the debug page; counted by `BLEClient.bandSignals`) before sending on. If not ready after 20 s → `STRESS STOPPED … (reconnect failed)`. The frame count continues, with no reset.
- First log line of a session: `STRESS config type=… q=… chunk=…KB rest=…s reset=…`; `STRESS STOPPED` adds the running minutes and the number of connection resets.
- The debug page on the band sends `{"t":"hi"}` every time interconnect (re)opens (`applyState` CONNECTED), so the iPhone knows the page is ready after a reset.
**Band (debug page)**: every **10 frames** it calls `file.list({uri:"internal://files/"})`, shows the file count + total `length` on line 3 of the stress screen, attaches them to `imgok` (fields **`files`**, **`fbytes`**; the name `bytes` is not used because `imgok.bytes` is already the image size) and saves them in `stress_last` = `{"mode","n","t","files","bytes"}` (the latest measurement, -1 if not measured yet; at most 10 frames stale). When the debug page is reopened after the band restarts: "Last run: type X stopped at frame N at … · F files K KB". After each frame is done (or written, for N) the band saves `@system.storage` key `stress_last` = `{"mode","n","t"}`; after the band restarts, opening the debug page shows the line **"Last run: type X stopped at frame N at hh:mm:ss"**. iPhone log: `STRESS type=U frame #n x KB sent y s band z ms` and, when GATT is lost, `STRESS STOPPED at frame #n after t minutes (reason)`. Reading the result: if N lives longer than U/S/R the fault is in the `<image>` tag/URI and not receiving+writing files; if every type stops at the same frame count look for a memory/storage limit; if R lives longer than U the number of URIs is the culprit. A frame that arrives while the band is still loading the previous image (U/R/S) gets `imgerr busy` from the band (the iPhone treats it as a dropped frame; 5 failed frames in a row stop the test).

### Unknowns (the LAB has to answer)
- Whether `<image>` can show `internal://files/...` / `internal://cache/...` on the Band 10 (the documentation only says "local or cloud").
- The documentation pages for `@system.file` and `<image>` both **have no "support details" section for Band 10**, so everything above is checked by experiment.
- The real speed (KB/s), the largest chunk that gets through `20/8`, the time to decode base64 and write the file on the band, and the image size that fits in 212×520.
