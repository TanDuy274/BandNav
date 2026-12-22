# Development notes (Mi Band 10 Navigation)

> Internal project notes: roadmap, quick commands, status of each step. For the general introduction see [README.md](../README.md).

Shows turn directions and a map on the Xiaomi Smart Band 10, with a companion app on the iPhone (the main phone).

## Layout

| Folder | Contents |
|---|---|
| `watch-app/` | Xiaomi Vela quick app that runs on the band (created with AIoT-IDE) |
| `ios-app/` | iPhone app: reads the key from Mi Fitness, connects over BLE, navigates, sends to the band |
| `tools/` | Mac tools. `read_band_key.py`: reads the pairing key from the Mi Fitness folder |
| `docs/findings.md` | Research results, protocol and where the key lives |

## Roadmap

1. ✅ **Hello on the band** (`watch-app/band-nav`, package `com.tanduy.bandnav`): built with AIoT-IDE, installed on
   the Mi Band 10 with AstroBox on a Mac. The app still shows and runs after the band reconnects to the iPhone (2026-12-16).
2. **Read the key on the iPhone** (`ios-app/`): pick the Mi Fitness folder through the Files app and read
   `encryptKey`, `peripheralID`, `did`, `model`. The Python version already works: `tools/read_band_key.py`.
3. **BLE connection and authentication**: CoreBluetooth, service `FE95`, vela-v5 handshake with `encryptKey`.
   The hardest part; refer to BandBox.
4. ✅ **Send messages to the quick app**: RAN FOR REAL on the iPhone (2026-12-17). The iPhone shares the Mi Fitness
   BLE connection (no re-pairing, no key change), authenticates with vela-v5, completes the interconnect handshake
   (the band sends 20/6, the iPhone answers 20/7) and sends 20/8 to the quick app. Test app: ios-app/BandNavTest.
   - 🟡 The band side has a connection-check page (`@system.interconnect`, 2026-12-16): status, last message + time received
     + message count, a "Send ping" button, a short vibration when a message arrives. Shared code in `watch-app/band-nav/src/common/bridge.js`.
     It builds, **but has not been run on the emulator/real band**. See the "Unverified risks" section below.
5. **Navigation on the iPhone**: MapKit (`MKDirections`, `MKMapSnapshotter`), destinations received through the Share button.

Steps 1 and 3 are the two biggest risks. Once those two work, the rest is just effort.

## Quick commands

```
pip3 install bleak cryptography
python3 tools/band_hello.py --selftest        # crypto check, no band needed
export MIBAND_AUTH_KEY=<32 hex>               # do not save it to a file
python3 tools/band_hello.py                   # BLE: authenticate + send a message to the quick app
```

```
python3 tools/read_band_key.py <Mi-Fitness-folder>           # print info, key masked
python3 tools/read_band_key.py <Mi-Fitness-folder> --reveal  # print the full key: only on your own machine, NEVER paste it anywhere
```

## Quick app: navigation page + check page (`watch-app/band-nav`)

- `src/manifest.json`: features `system.router`, `system.interconnect`, `system.vibrator`, `system.brightness`, `system.app` (must be declared if you `import app from "@system.app"`, otherwise the build reports "missing feature"); router entry `pages/nav`, plus `pages/debug`.
- `src/pages/nav/nav.ux` (**main page, written 2026-12-17; on 2026-12-18 it ran for real on the band + iPhone: UI, simulation, vibration and the Stop button all work**): 212×520 navigation screen on a black background.
  JSON protocol v1 is in `docs/nav-protocol.md`. Screens: idle ("Not navigating"), nav (150×150 arrow, distance at 64px, street name up to 2 lines,
  "Then" + small arrow, last line "2.4 km · 14:32" at 24px, dropping to 22px when the string is ≥ 15 characters; for a roundabout with an `ex` field the exit number is shown in the middle of the icon), arrive ("Arrived"), a yellow banner for the routing/reroute/nogps states, a red banner "iPhone signal lost"
  when no message arrives for > 25 s while navigating. The "Stop" button guards against accidental taps: the first tap turns it into "Tap again to stop" (red, 3 s), only a second tap within 3 s sends `{"t":"stop"}`; the band sends `{"t":"hi"}` when the page shows / the bridge is CONNECTED.
  Tap the small status line at the very top ("● Connected") to open the debug page; swipe/system back to return.
- `src/pages/debug/debug.ux`: the old check page (status, last message + time received, a "Send ping" button; errors show the real code; one result line keeps the screen on: "keep-on: on OK" / "keep-on: on error <code> <data>" / "keep-on: not called"; one line "onBackPress: nav N, debug M times" (swipe-right diagnostics, module variable `common/diag.js`)).
- **Demo mode**: set `const DEMO = true` in `nav.ux` → it does not touch interconnect and loads a sample message set every 3 s (10 maneuvers, state, arrive, end) to take screenshots
  in the AIoT-IDE emulator. **Remember to set it back to `false` before packaging** (**the current version is `false`** so it installs straight onto a real band; the demo has one roundabout `ex:2` and a nav → state reroute → nav sequence to check that the dimmed block recovers).
- `src/common/arrows/<m>.png` (150×150) and `arrows/small/<m>.png` (48×48): generated with `python3 tools/make_arrows.py [--preview image.png]` (Pillow, drawn at 8×, strokes are chains of round dots so curves are smooth; roundabout: a thin grey #8A8A8A ring centred at (75,88) with diameter 68, one continuous white stroke entering from the bottom, running along the right half of the ring counter-clockwise and then leaving straight up; the 48px version is drawn separately with a thicker grey ring; the exit number `ex` sits at `top: 68px` in nav.ux), the PNGs are committed, not generated at build time. Contact sheet of 10 icons for review: `watch-app/band-nav/preview/arrows_preview.png` (the `preview/` folder is in .gitignore/.npmignore and does not go into the rpk).
- **Map on the band (prompt 38, Google Maps style, not run for real yet):** the arrow stays still at y=270, a 212×720 background image slides underneath inside a 212×400 `overflow: hidden` frame (`anchor.js`: `panTop`, `needNew`, `arrowBox`); the debug page has a "Slide" lab to check clipping/smoothness first (docs/findings.md). Built on prompt 37:
- **Map on the band (prompt 37, not run for real yet):** sparse background images + a position arrow that moves in place. `src/common/anchor.js` (pure anchor + pos formulas, shared with the iPhone `MapAnchorMath`; cross-checked by `node tools/anchor_test.js`), `src/common/arrows/me_000.png … me_345.png` (24 position arrows of 28×28 pre-rotated every 15°, generated by `python3 tools/make_me_arrows.py`, which also generates `src/common/lab_map.png` for the lab), `nav.ux` (arrow + 200 ms dead-reckoning + `mapreq` + "position lost"), `imgrecv.js` (reads the anchor in the `img` message), the debug page's "Arrow" button = the arrow lab. Spec: `docs/nav-protocol.md` section "MAP mode (v1.2)".
- `src/common/bridge.js`: wraps `interconnect.instance()`. `onopen/onmessage/onclose/onerror` are just a single assignable function property,
  so the bridge keeps a list of listeners: `bridge.subscribe({onState,onMessage,onError})`, `bridge.send(obj, cb)`, `bridge.refresh()`.
- Vibration: use `vibrator.vibrate({mode:"short"})`. According to "support details", only `vibrate` is supported on Band 10;
  `start`, `stop`, `getSystemDefaultMode` are **not** (Xiaomi Watch S5 only).
- Build: `cd watch-app/band-nav && npm run build` (produces `build/` and `dist/*.rpk`). `npm run lint` is unusable (eslint is not configured for `.ux`, and it fails even on the old files).
- **APIs checked against the documentation (https://iot.mi.com/vela/quickapp/en/)**: `image` supports png/jpg (no support-details table); `text` has `lines`, `text-overflow`;
  `router.push({uri})` (the docs show `/about` or a page name) → use `/pages/debug`; `opacity` and `position:absolute` are in the style pages.
  Apart from `vibrate`, NO page has a "support details" table, so Band 10 support cannot be confirmed.
- **Vela: a dynamic class must always have a counterpart class that resets the property.** Found on 2026-12-18 on a real band: `{{ dim ? 'dim' : '' }}` (`.dim {opacity:0.3}`)
  left the block dimmed forever even after `dim` went back to false, because removing the class does not return the property to its default. Now every dynamic class has two explicit sides:
  `dim`/`bright` (opacity 0.3/1), `near`/`far` (colour), `foot-s`/`foot-l` (font size), `stop-armed`/`stop-idle` (button size),
  `stop-text-armed`/`stop-text-idle`, `bt-bad`/`bt-info`.
- **Keep the screen on** (`src/common/keepon.js`, `@system.brightness.setKeepScreenOn`; the documentation page has NO support details for Band 10, so it is done by try-and-record:
  try/catch + success/fail, the result shows on the debug page). Keep on only when `screen === "nav"` (including while the reroute/nogps/signal-lost banner shows); turn it off on the idle screen,
  arrive, after end, on Stop, `onHide`, `onDestroy`. `setKeepOn(on)` remembers its state and only really calls when it changes. **If it fails**: the app still runs normally; the fallback is for
  the user to raise the screen timeout in the band settings. Real result on Band 10: unknown, see the debug-page line after the next real run.
- **Do not let an element be wider than the content area** (fixed 2026-12-18, suspected cause of not being able to swipe right to exit on a real band). Vela layout is border-box (width includes padding;
  `guide/framework/style/page-style-and-layout.html`), the 212px `.page` with 10px padding leaves a content area of only **192px**: every child must be ≤ 192px (`.topbar` used to be 212px, overflowing by 20px).
  The only exception is `position:absolute` placed exactly within the page frame. Also keep the total height of the blocks + padding ≤ 520px (content area is 432px tall), and do not use `list`/`scroll`/`swiper`/overflow on the nav page.
  Adjusted: topbar 212→192; arrow 150→140 (exit number `ex`: top 62, width 140); Stop button when "armed" 46→40 tall; banner 212→192 (left 10, text up to 2 lines);
  the debug page dropped its title, status 34→28px, the last-message box/buttons/result shrank (total at most ~400px instead of ~550px).
  Nav screen height (px): topbar 28 + arrow 142 + distance 70 + street name 64 + "Then" 40 + last line 28 + Stop button 34 (50 → 44 when armed) = 406 (416 when armed) ≤ 432.
- **Exit**: swipe right lets the system exit by default. `onBackPress()` in nav.ux and debug.ux only COUNTS (`diag.navBack/debugBack`, shown on the debug page) and does not `return true`
  (docs `guide/framework/script/lifecycle.html`: fired on swipe right or the back button; `return true` is what blocks). A small **Exit** button on the idle and arrive screens (not on the nav screen)
  calls `setKeepOn(false)` and then `app.terminate()` immediately, without animation (`@system.app`, page `features/basic/app.html`: "Exit the current application"; the page has no support-details table for Band 10, so errors
  are written to `diag.exitInfo`, shown on the debug page). (Blocking `onBackPress` to run a shrink-away effect, with a `router.back()` safety layer, was tried and removed; see "App open/close effect: tried and dropped".)
- **How to check swipe right and the background**: install the new build → open the app: there is no longer a WHITE screen on launch (the manifest has `display.backgroundColor: "#000000"`, the documented default is `#ffffff`; `guide/framework/manifest.html`, display section)
  → on the idle screen swipe right → back to the watch face; open it again, enter the nav screen, swipe right again. If stuck: tap "● Connected" to enter the debug page and look at "onBackPress: nav N": N rises but the app does not exit → the system receives the gesture but the page does not leave;
  N = 0 → the gesture does not reach the app (suspect layout/scroll region); use the Exit button on the idle screen.
- **App open/close effect: TRIED AND DROPPED (2026-12-18). Do not try again.** The user's decision: the system always shows a moment of black screen before the page draws, so zooming out is not as smooth as a system app; keep the app lean and safe.
  The Vela documentation has no configuration for an app open/close effect (the manifest only has `display.backgroundColor`, `router.push` has no animation option); only effects INSIDE a page are possible.
  Tried (zoom-open/zoom-close, enter-a/enter-b, pre/shown, cover overlay, blocking `onBackPress` + `exitApp` + a `router.back()` fallback) and removed everything. Lessons from the real-band attempts, summarising the lab results:
  - an animation runs ONLY when the class containing it is ATTACHED/CHANGED after the page is shown (a class present from the first render, even with `infinite`, stays still);
  - `transform-origin` accepts px only (the element's own centre); `50% 50%` is wrong (shifted down-right); the default is `0 0`;
  - translate inside `@keyframes` is IGNORED (so the origin cannot be compensated); animating `width`/`height` grows from the top-left corner;
  - `opacity` can be animated; `transition-property: transform` runs but with a strange origin;
  - REMOVING a class does not return the property to its default: a hiding class `pre { opacity: 0 }` that is then removed → opacity stuck at 0, the animation runs but nothing is seen (black screen for ~0.8 s and then the content appears abruptly thanks to a safety timer);
  - with a class present at the first render the first frame shows the full content and only then zooms (a flash), while attaching after render leaves a system black gap before it: there is no smooth way.
- **Animation on Band 10** (lab results on a real band, video 2026-12-18; the `pages/lab` page was deleted). Two lab rounds: v1 (static class, `infinite`) every cell stayed still; v2 (class attached/changed AFTER the page showed, alternating a/b, 900ms linear, no `infinite`) every cell ran.
  | Cell | Method | Result on Band 10 |
  |---|---|---|
  | A | `transform-origin: 50% 50%` | **WRONG**: the small shape is shifted down-right of the red dot |
  | B | `transform-origin: 25px 25px` (px, the element's OWN centre) | **CORRECT**: zooms around the red dot |
  | C, D | origin `0 0` + translate before/after scale in keyframes | off to the top-left → translate in keyframes is **IGNORED** |
  | E | no origin | off to the top-left → the default is `0 0` |
  | F | animate `width`/`height` | grows from the top-left corner (does not centre itself) |
  | G | `opacity` 0→1 | **RUNS**, fades in fine |
  | H | `transition-property: transform` | runs but with a strange origin, do not use |
  Rules if an in-page effect is needed later (docs `components/general/animation-style.html`: only `animation-name/duration/timing-function`, `@keyframes` must have both `from` and `to`, NO `animation-fill-mode`; an animation name must not collide with a colour name: `fade` gets compiled into `#ffaaddee`):
  - **(a)** Attach the animation class AFTER the page is shown (`setTimeout` ~50ms), alternating a/b (two `@keyframes` with the same content but different names) to replay it.
  - **(b)** `transform-origin` in px only = the element's own centre; no %; no translate in keyframes; do not rely on width/height to zoom from the centre.
  - **(c)** `opacity` can be animated.
  - **(d)** Do not hide with a class and then remove it; if something must be covered use an overlay element destroyed with `if`; the target class always sets opacity/transform itself; add a safety timer that switches to a shown class without animation.
- **Effect remaining in the code**: only the arrow on a maneuver change: `arrowAnim` starts as `""`, every time the maneuver changes it flips `pop-a` ↔ `pop-b` (attached/changed after render), `scale(0.9)` → `scale(1)`, 200ms ease-out, `transform-origin: 70px 70px` (centre of the 140×140 `.arrow-box`, the exit number zooms with it),
  the target class sets `transform: scale(1)` itself, no hiding class. **Not yet seen running on the band.** The `screen-in` screen-switch effect (idle/nav/arrive) was DROPPED because it needs a hiding class (`scr-pre`, opacity 0) at the start, otherwise the full content flashes before fading in.
  The debug page has no effects. `.content` (192×432) is only a wrapper, shown immediately in the normal state.
- **Do not use**: `setInterval` (the docs do not mention it; use a chain of `setTimeout`s. `setTimeout` only appears
  in the lifecycle example, with no page of its own).

**Unverified risks** (the interconnect documentation page has no "support details" table for Band 10):
1. It is not known whether Band 10 supports `system.interconnect`.
2. The documentation describes interconnect for a **third-party Android app**: the quick app's `package` must match the Android app's package
   and be signed with that app's signature. For an iPhone this route may not apply. If ping fails
   (code 1001 = phone app not installed, 1006 = disconnected), go back to talking BLE `FE95` directly (step 3).
3. The message size limit is not stated in the documentation.

## Map-image LAB on the band (2026-12-18, newly written, not run for real yet)
A feasibility check for step 4 (image map), **not yet wired into the navigation page**. Images must be **jpg or png** (Vela's `<image>` has no WebP; the old WebP notes have been corrected).
- The `img`/`imgack`/`imgok`/`imgerr` protocol + how to read the result: `docs/nav-protocol.md`, section "img (experimental)".
- Band: `src/common/base64.js` (self-written base64 decoder, checked with `node tools/b64test.js`), `src/common/imgrecv.js` (collects chunks, acks, writes `internal://files/` with `@system.file`), the debug page has an "Image" button (chunk count, decode/write ms, uri, `complete`/`error`) and an image viewer screen. The manifest gains the `system.file` feature. The `@system.file` documentation (`features/data/file.html`) and `<image>` have no "support details" for Band 10, so whether it really runs is what the LAB has to answer.
- iPhone (Connect tab → "Map image test", `MapImageLab.swift` + the pure part `MapImageProtocol.swift`): MKMapSnapshotter at scale 1, dark background + position dot + route, choose image size / encoding / chunk size, send stop-and-wait on imgack. See `ios-app/README.md`.
- How to try: `cd watch-app/band-nav && npm run build` → Run in Xcode → Install bundled version → open the debug page on the band → "Image" → "Send test image" on the iPhone.

## Public release (prompt 41)

- `tools/export_public.sh <target-dir>` copies the project into a clean folder (following `.gitignore` + `PUBLIC_EXCLUDE.txt`) and scans for keys, long hex strings, machine paths and Team IDs. Any finding exits with code 1. Add `--list` to print the file list.
- The Team ID and bundle prefix live in `ios-app/BandNavTest/Config/Local.xcconfig` (gitignored); `Base.xcconfig` holds the committed defaults. `project.pbxproj` and `Info.plist` only use `$(BUNDLE_PREFIX)`.
- Default location when there is no GPS: `DemoLocation.fallback` (Notre-Dame Cathedral, Saigon) in `NavGeo.swift`. The remaining coordinates 10.8221, 106.6869 in the `MapFrameCore.swift` SelfTest and `tools/anchor_test.js` are "golden" fixtures shared by both sides; do not change one side alone.
- Notes on how third-party navigation apps work: `docs/private/` (not public).

## Language: English default + Vietnamese (prompt 43)

- The whole public repo is English. Vietnamese exists only in: the `vi` entries of the String Catalogs (`Localizable.xcstrings`, `InfoPlist.xcstrings`), the `VI` table of `watch-app/band-nav/src/common/strings.js`
  (between `// vi-begin` and `// vi-end`), the Vietnamese MapKit parse keywords marked `vi-keyword`, and the author line of `LICENSE`.
- iOS: String Catalogs (see `ios-app/README.md`, section "Localization").
- Quick app: Vela's `$t()` i18n (`src/i18n/*.json`) was NOT used. The official page (guide/framework/other/i18n.html) has no "support details" for Band 10, documents `$t` only in text content
  (not in attribute bindings), and most strings here are built in script (ternaries, banners, state texts). Instead `strings.js` holds an `en` and a `vi` table plus `LANG_DEFAULT = "en"`;
  the iPhone selects the language with `cfg.lang` (`docs/nav-protocol.md`). The nav page reads `this.L.<key>` in the template; the debug page is a developer page and stays English only.
  (The template files `src/i18n/defaults.json|en.json|zh-CN.json` created by AIoT-IDE are unused.)
- Never use `font-weight: bold` for the Vietnamese strings (the band's bold font has no accented letters).
- `tools/export_public.sh` now also reports `file:line  [Vietnamese diacritics]` for any other file, skipping: `Localizable.xcstrings`, `InfoPlist.xcstrings`, `vi.lproj/`, `src/i18n/vi.json`,
  lines containing `vi-keyword`, blocks between `vi-begin` and `vi-end` comments, and the `Copyright (C) <year> Phan T…` line of `LICENSE`.
- Original Vietnamese sources before the conversion, and the label glossary, are kept in `docs/private/` (not public).
