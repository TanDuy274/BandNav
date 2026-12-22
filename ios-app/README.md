# ios-app — iPhone test app (BandNavTest)

A small SwiftUI app to check the whole chain: read the key from the Mi Fitness folder → connect over BLE to the Mi Band 10
→ vela-v5 authentication → send "Hello from iPhone" to the Band Nav quick app. Every log line is shown on screen.

## Open and run
1. Open `ios-app/BandNavTest/BandNavTest.xcodeproj` in Xcode.
2. Create your own machine-specific config: `cp ios-app/BandNavTest/Config/Local.xcconfig.example ios-app/BandNavTest/Config/Local.xcconfig`,
   then fill in `DEVELOPMENT_TEAM` (your Team ID; a free Apple ID works) and `BUNDLE_PREFIX` (your own bundle id prefix, e.g. `com.yourname`;
   the bundle ids become `<BUNDLE_PREFIX>.BandNavTest` and `<BUNDLE_PREFIX>.BandNavTest.share`). `Local.xcconfig` is gitignored: do not commit it.
   `Config/Base.xcconfig` (committed) holds the empty / `com.example` defaults.
3. Plug in the iPhone, select it as the run destination, press **Run**. First time: on the iPhone go to Settings →
   General → VPN & Device Management → trust the developer certificate.
4. When the app opens, the "Crypto self-test" section must be all **OK** (confirms the crypto port is correct).

## Usage
The full first-run walkthrough (build order, install, navigate, troubleshooting) is in the root [README.md](../README.md#first-run). The short version of the Connect tab:
1. Tap **Choose Mi Fitness folder…** → in the Files app go to "On My iPhone" → **Mi Fitness** → Choose.
   The app reads the key + peripheralID of the most recent band by itself (the key is never shown, and it is kept in memory only: choose the folder again after each app launch).
2. Open the **Band Nav** app on the band (if it is not installed yet, connect first and use **Install bundled version**).
3. Tap **Connect band** (it becomes **Run again** later). Watch the log.
   - Success: the Navigate tab shows **Connected**, and the log has "AUTH DONE" and "LINK READY".
   - If Step 3 is rejected: change the region field to `VN` or `GL`, or the model to `PLZ110`, and run again.

## Notes
- Keep the iPhone's Bluetooth ON. The iPhone is the band's known phone and the test app takes over the existing Mi Fitness connection first,
  so (as expected) you do NOT need "Connect new phone" as on a Mac.
- This is a port that had never run for real at the start; if Xcode reports compile errors, copy the error verbatim to fix it.
  Known risk: the @MainActor constraint on CoreBluetooth delegates may need a small adjustment.
- Fingerprint: the app starts with the aiot-toolkit debug fingerprint (`DEBUG_FP` in ContentView.swift), then learns the real fingerprint
  of the installed rpk from 20/0 (app list) or 20/6 (open quick app). The log shows "Initial fingerprint",
  "Real fingerprint from 20/0|20/6: <hex> — match/DIFFERENT", the fp used on every 20/7 / 20/8 send,
  and a "fingerprint SUMMARY" line at the end. If nothing is learned within 8 s it warns and temporarily sends with the debug fp.
  (Fix 2026-12-17: reading 20/0 was missing the AppItem.List layer; Step 3 can swallow 20/6; no log when the real fp equals the debug fp.)
- Finding 2026-12-17 (run at 13:32): authentication OK, the real fingerprint (20/6) matches the one in use so it is NOT the cause.
  After authentication the band sends a burst of 6 DATA frames seq=2..7 (15, 14, 14, 31, 34, 53 B) and REPEATS exactly this burst
  every 6 seconds => the band resends because it never receives an Ack for its own frames; 20/0 never gets a reply. Suspected: bursts of
  .withoutResponse writes without checking canSendWriteWithoutResponse made CoreBluetooth drop packets.
- Fix (untested at the time): `BLEClient` writes through ONE sequential queue (`enqueue`/`pumpWrites`). .withoutResponse writes only when
  canSendWriteWithoutResponse == true, otherwise it waits for `peripheralIsReady`; .withResponse waits for `didWriteValueFor`. An Ack goes to the
  front of the queue (never between the fragments of a frame being written). New log lines:
  - `-> ACK|DATA|SESSION seq=N len LB (k fragments, ...) canSendWriteWithoutResponse=...` for each frame written;
    `(write: canSendWriteWithoutResponse=false -> waiting for peripheralIsReady...)` when it has to wait;
  - `<- command type=T sub=S err=E` for every command after authentication (a type other than 20/1 also carries up to 24 B of decoded payload hex);
  - `<- ACK seq=N from band`;
  - `BAND RESEND seq=X -> Ack not delivered` when the same seq + content is received again within 10 s (it still re-Acks and does not process the duplicate command);
  - the final SUMMARY line also reports the number of resent frames and the number of waits for peripheralIsReady.
- Finding 2026-12-17 (13:48): after authentication the band does not Ack the frames the iPhone writes (the write queue was already correct). Experiments added:
  notify on both 005E+005F (log `<- [005E|005F] ...`), a "Write to" Picker 005F/005E, a Toggle "Write to the other characteristic after authentication"
  (log `WRITE CHAR CHANGED -> ...`), and a "characteristic SUMMARY" line (write characteristic during/after authentication, ACK/DATA received per characteristic). Configurations:
  A) 005F throughout, B) 005E throughout, C) authenticate on 005F then switch to 005E.
- Result 2026-12-17 (14:00-14:09): write=005F is correct (on 005E the band does not answer Step 1); switching characteristic after authentication makes the band restart,
  so the Toggle was hidden. Section 2 now has an "After authentication" Picker (Normal / Ack only 20 s) and the log has the raw 8-byte header + rawType
  of every frame received/written, and the hex of the band's SESSION frame.
- 2026-12-17: turning Mi Fitness off did not change the result. Added a "Step 3 style" Picker ("AstroBox (iOS)" default / "Old (Android)") and decoding of the
  Step 3 response (`Step 3: confirm_result=... cap=... cap2=...`, list of fields per layer, hex of the account payload). If confirm_result=false the app stops.
- 2026-12-17 (14:41+): works in both directions when Step 3 declares iOS (device_type=1, name=BandNav, capability=0xFFFFFFFF, no region/system_version); the Android style made the band ignore
  every frame. The UI is now compact: section 2 only has the "Verbose log" Toggle. The "Connect & send hello" button becomes "Run again" after the first run, and there is a "Stop" button.
  The app resets the session itself with L1StartReq/L1StopReq (see docs/ble-auth-spec.md Section 8), so you do NOT need to toggle Bluetooth between runs (not yet tried).
  Consecutive runs share one log, each ending with a "SUMMARY of run #N" line.

## "Navigate" tab (2026-12-17, newly written — not yet run)
The app now has two tabs: **Navigate** (NavView) and **Connect** (the old ContentView, with the "Connect band" / "Run again" button). BLEClient and NavEngine are created once in `BandNavTestApp`.
- **Long-lived connection** (`keepAlive`): after authentication + fingerprint learning the app keeps the connection until Stop is pressed or the link drops (no more hello, no more 120 s timeout).
  `linkReady` = authentication done + fingerprint known. If the link drops while navigating: it auto-"Runs again" up to 3 times, 5 s apart (`AUTO RECONNECT #n`).
  The on-screen log keeps the latest ~2000 lines (the file `last_run_log.txt` still has everything). Instruction messages are logged compactly: `NAV -> band #i m=left d=120 vib=1 (213B)`.
- **Use**: (1) Connect tab: choose the Mi Fitness folder, open Band Nav on the band, tap "Connect band". (2) Navigate tab: grant location permission (While Using),
  type a place → Search → pick a result; choose Walk / Drive (motorbike uses "Drive"); tap "Start navigation". The instruction card + step list (inferred maneuvers, to check
  the inference) update with the position. Protocol sent to the band: `docs/nav-protocol.md`.
- **Simulation**: turn on the Toggle "Simulate (no walking needed)" BEFORE tapping Start; a 5–40 m/s Slider sets the speed. Every second one fake position along the route goes through exactly
  the same pipeline as a real position (projection onto the route, off-route, vibration, sending). The "Simulate off-route" button pushes the fake point 80 m sideways → after 3 fixes the app sends a reroute state and recomputes the route.
  A real location is still needed as the starting point (and network for MapKit).
- **Test the band UI**: no route needed. "Send 10 maneuvers" sends 10 sample nav messages one every 3 s (d decreasing, street "Nguyen Hue"); "Send routing state"; "Send end".
- **Permissions / Info.plist** (`BandNavTest/Info.plist`): added `NSLocationWhenInUseUsageDescription` and `UIBackgroundModes = [location, bluetooth-central]`
  (to navigate with the screen locked; shows the blue location bar). There is no matching `INFOPLIST_KEY_` in project.pbxproj, so no clash.
  Three new files (`NavGeo.swift`, `NavEngine.swift`, `NavView.swift`) were added by hand to `project.pbxproj` (the project uses explicit file references).
- SelfTest gained turn-type inference cases (North→East = right, North→West = left, North→NE 30° = slight-right, North→South = uturn, ...), keywords, road/txt, projection onto the route.
- Receiving a destination from the Apple Maps / Google Maps Share button: stage A (paste link + URL scheme) has run for real; stage B (Share Extension "Band Nav") was written on 2026-12-18 and has not run for real (last section).

## Receiving a destination from Apple Maps / Google Maps (stage A, 2026-12-18 — not yet run for real)
Link samples in detail: `docs/destination-links.md`. New file `DestinationLink.swift` (added by hand to `project.pbxproj`).
- **Paste link**: in Apple/Google Maps tap Share -> Copy. Navigate tab -> Destination section -> **Paste link from Maps**. The app reads the clipboard when tapped
  (iOS 16+ may show a "Allow Paste" box the first time), shows name + source + straight-line distance, then you tap **Start navigation** as with a searched place.
  Short links (`maps.app.goo.gl`, `maps.apple/p/...`) are followed through redirects (needs network). Errors show "Can't read this link (host)"; the full URL is only in the log (line `LINK: ...`).
  While navigating the button is disabled.
- **URL scheme** `bandnav://go?url=<encoded link>`: declared in `Info.plist` (`CFBundleURLTypes`, no Xcode step needed). Opens the app -> switches to the Navigate tab -> same paste flow, still waits for Start.
  Quick test: in Safari on the iPhone type `bandnav://go?url=10.7721%2C106.6989` (bare coordinates also work), or create a Shortcut "Open URL".
- **SelfTest** (Connect tab, "Crypto self-test" section) gained 24 link cases: long Google/`@`/`!3d!4d`/`q=`/`query=`/`destination=`/`dir`, Apple `ll`/`coordinate`/`address`/`daddr`/short,
  geo:, unknown host, shared text with extra words, consent.google.com, `bandnav://`. No network needed. The whole suite ran on the Mac: 45/45 OK.
- Not verified: the real redirect behaviour of Google/Apple (see the `LINK: hop ...` log if "Can't read this link").

## Share Extension "Band Nav" (stage B, 2026-12-18 — not yet run for real)
Share a place from Google Maps / Apple Maps -> Share sheet -> **Band Nav** -> the main app receives the destination, switches to the Navigate tab and **waits for Start** (it does not start by itself).

**Done automatically (no File > New > Target needed):** the target `BandNavShare` (bundle `<BUNDLE_PREFIX>.BandNavTest.share`, same Team as the main app (`DEVELOPMENT_TEAM` in `Config/Local.xcconfig`), iOS 16.0) was added straight to
`project.pbxproj` in the standard Xcode way (PBXNativeTarget `app-extension`, an "Embed Foundation Extensions" phase in the main app, a dependency, its own Info.plist).
Checked: `xcodebuild -list` shows 2 targets + 2 schemes; `xcodebuild -target BandNavShare` and `-target BandNavTest` (simulator, unsigned) both BUILD SUCCEEDED,
`BandNavTest.app/PlugIns/BandNavShare.appex` is present, and the merged Info.plist has the full `NSExtensionActivationRule` (WebURL ≤ 1 + Text). Not yet opened in the Xcode UI, not signed, not run on a real device.

Files: `BandNavShare/ShareViewController.swift` + `BandNavShare/Info.plist` (extension), `BandNavTest/ShareHandoff.swift` (shared by both targets), wired into `NavEngine.consumePendingShare()` / `handleOpenURL`, `BandNavTestApp` (`scenePhase`).

**How it hands over to the main app (tried in this order); the extension shows which one was used on the last line of its screen:**
1. **App Group** `group.<BUNDLE_PREFIX>.BandNavTest`: the extension writes `{text, savedAt}`; the app reads it when `scenePhase == .active`; if still valid (10 minutes) it deletes it and processes it. At runtime it checks
   `containerURL(forSecurityApplicationGroupIdentifier:)` and `UserDefaults(suiteName:)`; nil means unusable. Log: `SHARE: received via appgroup`.
2. **Open the app with `bandnav://go?url=<encoded>&src=share`**: the extension walks up the responder chain to find `openURL:options:completionHandler:` (an UNOFFICIAL approach, only suitable for self-installed apps,
   may break in a later iOS). If the App Group write already worked it only opens `bandnav://share` to bring the app forward. No response within 2 seconds counts as failure. Log: `SHARE: received via url`.
3. **Clipboard**: copy the link and show "Copied. Open Band Nav and tap Paste link from Maps". When pasted manually the log has `LINK (paste)` (indistinguishable from a manual paste, so there is no separate `SHARE:` line).

**Xcode steps you have to do:**
1. Open `BandNavTest.xcodeproj`, select the BandNavTest project -> **Signing & Capabilities**. Select the **BandNavTest** target, Team = your Personal Team. Repeat the same for the **BandNavShare** target
   (the Team comes from `DEVELOPMENT_TEAM` in `Config/Local.xcconfig`; if Xcode reports a mismatch, pick it again). Keep "Automatically manage signing".
2. (Optional) **+ Capability -> App Groups** for BOTH targets, add the group `group.<BUNDLE_PREFIX>.BandNavTest`. **A Personal Team (free Apple ID) usually does NOT get App Groups**:
   if Xcode reports an App Group / provisioning error then **remove the capability** from both targets (delete the `.entitlements` file Xcode just created, if any). The app falls back to method 2/3 with no code change.
3. Select the **BandNavTest** scheme and an iPhone, Run (the extension installs with the app). The first time the iPhone may ask to trust the developer; that is normal.
4. If "Band Nav" does not show in the Share sheet: scroll the app row to the right -> **More/Edit** -> enable Band Nav.

**How to test:** Google Maps -> pick a place -> **Share** -> (More) -> **Band Nav** -> tap "Open in Band Nav". Check the Connect tab > log: a `SHARE: ...` line then `LINK: ...`. Do the same with Apple Maps.
Try bad cases: start navigating and then share (the app keeps the current destination, the App Group slot stays valid for 10 minutes); share when the app was fully quit.

**Debug labels on the extension screen (added 2026-12-18 after the first try: tapping the button did nothing).** The bottom of the screen has small text, one line per step; send a screenshot back. The "Open in Band Nav" button now updates the UI first and only then calls open on the next runloop turn.
| Line | Meaning |
|---|---|
| `ready: button on/off, N chars` | the extension finished reading the shared content; "off" = no content |
| `button tapped` | the button received the tap. **No such line after tapping = the button did not receive the tap** (a UI bug, not an app-open bug) |
| `iOS <version>` | the iOS version running |
| `appgroup: write OK` / `no container` | whether `containerURL(forSecurityApplicationGroupIdentifier:)` returned a container. "no container" is normal with a Personal Team |
| `url: bandnav://share` or `bandnav://go?url=… (N chars)` | the URL used to open the app (share = App Group already written) |
| `chain: A>B>…` | the responder chain from the view controller upwards (check whether `UIApplication` is at the end) |
| `responder: found UIApplication` / `(openURL: only)` / `not found` | the open method chosen: `UIApplication.open` -> `perform(openURL:)` -> none |
| `open: call returned (...)` | the open call returned (did not hang). **`button tapped` present but this line missing = the open call hung** |
| `open: completion=true` | iOS reports the app opened successfully; the sheet closes itself after 0.3 s |
| `open: completion=false` / `not called after 2s` | open failed -> the link is copied to the clipboard and the button becomes **Done** (tap to close); the sheet does NOT close itself so you can read the debug text |
| `clipboard: copied` | the link is on the clipboard: open Band Nav Test and tap "Paste link from Maps" |

In the main app: when it comes to the foreground and the clipboard has a link/text (only `hasURLs`/`hasStrings` are checked, NOT read, so no "Allow Paste" box) the "Paste link from Maps" button becomes prominent with a hint line.
`ShareHandoff.save` only returns true when `containerURL` is non-nil.
- SelfTest gained 4 cases (`bandnav://go?...&src=share` round-trip, `bandnav://share`, the 10-minute expiry, groupID): 49/49 OK on the Mac.
- Unknown in advance: whether a Personal Team allows App Groups (probably not); whether `openURL` through the responder chain works on your iOS (iOS 18+ only has this way).

## Turn direction: text decides, geometry supplements (2026-12-18 — real route not yet re-run)
Bug seen on a real road (Drive mode): the arrow said TURN RIGHT but the text said "Turn left onto Nguyen Van Bao"; the first step "Turn left onto Alley 69…" showed straight (k == 0 was forced to straight).
Cause: the direction inferred from the polyline angle (20 m before/after the start of the step) is wrong when the previous step is too short, the polyline kinks at the alley entrance, or the step start is off by a few metres.
- `NavGeo.textManeuver(sentence)`: only looks at the part of the sentence BEFORE `vào/lên/trên/onto/on/toward(s)` (so a street name like "Đường Bên Phải" has no effect), strips diacritics, compares whole WORDS. <!-- vi-keyword -->
  Order: roundabout / u-turn -> left|right (first word that appears) + degree (sharp -> sharp-*; bear/keep/merge/slight* -> slight-*) -> straight/continue/head -> nil. <!-- vi-keyword -->
  A sentence that starts with a preposition ("Enter the roundabout, …") is only considered whole for roundabout/u-turn, not for left/right.
- **Prompt 39:** `NavEngine.buildRoute(MKRoute)` now only converts steps to `RouteStepInput`; the core `RouteBuilder.build` (NavGeo.swift) detects each route's text-at-start / text-at-end convention itself (MapKit VN: the text of step k belongs to the END of polyline k; see docs/findings.md). The `buildRoute` description right below is the old way (start convention, still used when "start" is detected).
- `buildRoute` (old): EVERY step (including k == 0): `m = textManeuver(text) ?? (k > 0 ? maneuver(forAngle: angle) : "straight")`. If the text says left/right but the angle has the opposite sign and |angle| >= 20: still follow the text,
  the log says `NAV: step k text=<m> angle=<±x°> -> following text`. `NavStep` also has `angle` (degrees, positive = right; nil for the first step) and `src` (`text` | `angle` | `default`).
- The "Steps (inferred maneuvers)" list has an extra small line `angle +72° · source text|angle` to make checking by screenshot easy.
- Geometry re-checked: `bearing`/`turnAngle` are correct (North->East = +90 = turn right, North->West = -90 = turn left, correct across the 360 wrap; `Polyline.turnAngle` is also correct). So the bug is NOT in the formulas,
  it is in the polyline data at the start of the step as described; `turnAngle` needs no change.
- Arrows: `tools/make_arrows.py` draws `left` and then `right` = horizontal flip (ImageOps.mirror); `left.png`/`right.png` were opened (black background): left has the arrow head pointing left, right points right. The nav page on the band uses
  `/common/arrows/<m>.png` with the exact name (no swap); NavView uses `arrow.turn.up.left` for left, `arrow.turn.up.right` for right. Not flipped, watch-app unchanged.
- SelfTest +11 cases (bearing, turnAngle ±90, Polyline.turnAngle, 25 textManeuver sentences including the reported ones + "Rẽ trái vào Đường Bên Phải" -> left): 56/56 OK on the Mac. <!-- vi-keyword -->
- Next: re-run the same route, screenshot the step list (see the `source` column) and send it if any step is still wrong; the `NAV: step k text=… angle=… -> following text` lines show where text and geometry disagree.

## Installing an app (.rpk) on the band from the iPhone (2026-12-18 — not yet run for real)
No Mac/AstroBox needed. Protocol and references: `docs/rpk-install-spec.md`. **Connect** tab -> **Install app on band** section:
1. Connect the band as usual and wait for `LINK READY` (the Install button is only enabled then).
2. **Choose .rpk file** (the file picker accepts any `.rpk` file; fallback `.data`). Or open the file from the Files app/AirDrop/Share sheet -> **Band Nav Test** (the app declares `CFBundleDocumentTypes` + `UTImportedTypeDeclarations` for the `.rpk` extension);
   the app copies it to a temp folder, reads it, deletes the copy, and jumps to the Connect tab.
3. The app reads `manifest.json` inside the rpk (a zip, own parser) and shows file name, size, `package`, `versionName`, `versionCode`. It reports a clear error if it is not a zip / the manifest is missing / the CRC is bad.
4. The **version_code to send** field defaults to **114514** (like AstroBox; the band already has a build installed from AstroBox so a smaller number may be rejected as a DOWNGRADE). If the band reports DOWNGRADE/DUPLICATED the app suggests raising the number.
5. **Install on band**: status line "Asking band… / Band busy / Sending 37% · 12.3 KB/s / Waiting for band to install… / Installed / Error: …", a per-fragment progress bar, a **Cancel** button (it only stops sending fragments).
   While installing the app pauses sending instructions to the band (`sendToBand` returns false, log "installing app"). After it finishes it sends 20/0 again and the log prints each app with `v=<version_code>`.
- Log: `INSTALL: …` lines (file content and keys are never logged). Individual MASS fragments are not logged separately; turn on "Verbose log" to see them.
- Code: `RpkInstaller.swift` (zip, CRC-32, MD5, MASS packaging + fragmenting, `TxWindow`, reading PB replies), `RpkInstallModel.swift` (UI state), `BLEClient.installRpk` (flow 20/1 -> 22/0 -> MASS -> 20/2).
  The two new files were added by hand to `project.pbxproj` (BandNavTest target only).
- SelfTest +25 cases (crc32 "123456789" = 0xCBF43926, md5 "" and "abc", zip Deflate/Stored + corrupt/truncated zip, MASS packaging and fragmenting slice 16, resolveSlice, Cmd.prepareInstall/massPrepare, reading 20/1 22/0 20/2,
  cumulative-ACK window across the seq 255->0 wrap, NAK, expiry): 74/74 OK on the Mac. `RpkReader.inspect` was tried on `watch-app/band-nav/dist/com.tanduy.bandnav.debug.1.0.0.rpk` (package com.tanduy.bandnav, 1.0.0, versionCode 1).
- Unknown in advance: whether the band compares DOWNGRADE against the `version_code` sent or against the manifest; the real speed; whether the band uses cumulative ACKs or per-frame ACKs; whether a debug rpk (signed with the debug certificate) is accepted by the band (VERIFY_FAILED?).

## Bundled rpk: "Install bundled version" (2026-12-18 — not yet run for real)
On every Run from Xcode the app carries the newest quick-app `.rpk` (`band-nav.rpk` inside the .app bundle) and has an **Install bundled version** button (Connect tab -> Install app on band). The "Choose another .rpk…" button is still there, smaller, below it.
**Sequence each time you change the quick app:** edit `watch-app/band-nav/src` -> `npm run build` (in `watch-app/band-nav`, produces `dist/*.rpk`) -> **Run from Xcode** -> tap **Install bundled version**.
- The BandNavTest target's Run Script build phase **"Bundle band-nav rpk"** (after Resources, before Embed Extensions): picks the newest `*.rpk` (by modification time) in `$SRCROOT/../../watch-app/band-nav/dist/`
  (SRCROOT = `ios-app/BandNavTest`), and `cp -p` it to `$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/band-nav.rpk` (keeping the file's modification time to show "built at").
  If there is no file: it prints a `warning:` (does not break the build), deletes any stale copy left in the .app, and the app shows "No bundled version…". It does NOT run npm in the build phase (Xcode's PATH has no node), it only copies.
- The "Based on dependency analysis" tick is off (`alwaysOutOfDate = 1`) so it copies every time; Xcode prints a `note:` about it, which is normal.
- **Script sandbox:** Xcode 15+ has `ENABLE_USER_SCRIPT_SANDBOXING` (a script may only read/write files declared in Input/Output Files). This script reads outside the project folder (`watch-app/`), so `ENABLE_USER_SCRIPT_SANDBOXING = NO` is set for the
  BandNavTest target ONLY (Debug + Release), not at project level and not for the BandNavShare target. This is the least intrusive way (declaring an input for "newest file by glob" is not practical).
- The app shows: `Bundled: <versionName> (versionCode <n>), built <file modification time>, <size>` (read with `RpkReader.inspect`), re-read every time the Connect tab opens. The version_code field is shared by the bundled and manually chosen files.
- Note: `npm run build` (aiot build) produces a **debug** build (`*.debug.*.rpk`, signed with the debug certificate, fingerprint `383e40c4…` equal to the app's `DEBUG_FP`). If dist also has a release build, whichever is newer is copied.
- Checked: 2-target simulator build OK; `band-nav.rpk` is in `BandNavTest.app` (102028 B, identical to `dist/com.tanduy.bandnav.debug.1.0.0.rpk`, modification time 18:48 preserved); running the script alone with a missing dist folder: prints a warning, exits 0, deletes the stale copy. SelfTest 74/74 OK.

## Install rpk: fixes after the first real run (2026-12-18 — not yet retried)
The first time the band only answered NAK to the Mass frames, failing when several 4 KB frames went back to back, and then the session got stuck (a second install got no reply). Log details: `docs/rpk-install-spec.md` section 11.
- The "Install app on band" section has two Pickers (stored with AppStorage): **Install window** 1/2/3 (default **1** = send one frame and wait for the band to confirm) and **BLE fragment during install** 512/244/182 (default **244**, Mass frames only, never above `maximumWriteValueLength`).
  Try in this order: 1 + 244; if it still drops then 1 + 182; only raise the window once it runs stably.
- ACK deadline = max(3 s, send_timeout/4) = 4 s, counted from when the frame was **fully written**; after the deadline it resends up to 3 times. NAK(n) acknowledges frames < n and resends n only if n was fully written and ≥ send_timeout/4 has passed since the last attempt.
- After a failed install / Cancel the app **resyncs the session** itself (L1StopReq -> StartReq -> reset seq -> 20/7 + 20/0). If the band does not answer it reports "Tap Stop, then Connect again".
- Install log: `MASS -> seq=… fragment i/N …B written +…ms`, `MASS <- ACK/NAK …`, `MASS resend …`, `RESYNC: …`, and a final line with the number of waits for `peripheralIsReady`. On connect there is a line `BLE: maximumWriteValueLength withoutResponse=… withResponse=…`.
- SelfTest: the old window cases were replaced by 13 new ones (window 1, cumulative ACK across 255->0, NAK(>seq) acknowledges, NAK(n) resends only once written, holdoff, at most 3 attempts, ACK deadline from the end of the write): 82/82 OK on the Mac.


## Map image test (LAB, 2026-12-18 — not yet run for real)
**Connect** tab -> "Map image test" section. Not yet tied to navigation; it checks whether the band can receive, write and show an image.
1. **Capture**: `MKMapSnapshotter` (scale = 1 so 1 point = 1 band pixel, dark background) around the current position; without GPS it uses Notre-Dame Cathedral (10.7798, 106.6990, constant `DemoLocation.fallback`). About 300 m wide. It draws a blue dot in the middle and, if there is a route, a 4 px thick cyan polyline. Size choices: 192×192 / 212×260 / 212×400.
2. **Encoding**: jpg 0.5 / jpg 0.7 / png. **Base64 chunk size**: 1 / 2 / 4 / 8 KB (characters). The choices are remembered between launches.
3. **Send**: the "Send test image" button uses `sendToBand` (20/8). Stop-and-wait for `imgack`, 8 s deadline, at most 1 resend (L1 already resends frames, see the section below), and after the last chunk it waits 15 s for `imgok`/`imgerr`. The log has `IMG …` lines: file size, chunk count, ms per chunk to imgack, total ms, KB/s, average/slowest, number of resends, the imgok result (with a byte comparison) or imgerr. If BLE refuses a message that is too long, the error line states the message size (B) of that chunk.
4. A preview of the image as sent (after compression) is right below the button.
The `imgack/imgok/imgerr` messages go through `BLEClient.onImageReply`, not `NavEngine.handleBandMessage`; `NavEngine` also gained `hereCoordinate`/`routeCoordinates`, only for the LAB to read.
SelfTest: +8 cases (base64 RFC 4648, splitting/joining chunks of many lengths and sizes, img messages, `ImgReply`); on the Mac `MapImageProtocol.swift` was added to the SelfTest compile command (90/90 OK).


## Reliable L1 sending for every DATA frame (2026-12-18 — not yet tried on a real band)
Fixes the intermittent failures of the image lab: the band NAKed a 20/8 message but the Pb path did not resend the L1 frame, so every later message was dropped by the band. Now **every DATA frame** (Pb and Mass) goes through one shared L1 window; details: `docs/rpk-install-spec.md` section 12.
- `TxWindow` (pure, `RpkInstaller.swift`) becomes the shared queue: cumulative ACK, NAK + holdoff `send_timeout/4`, ACK deadline max(3 s, send_timeout/4) from the end of the write, at most 3 resends. Pb window 2, Mass follows the "Install window" Picker, always ≤ the band's tx_win (3). A frame waiting because the window is full is queued.
- After 3 resends: log `L1 ERROR`, `done(false)` is reported to the waiting frames (`sendToBand(_, done:)`), and `resyncSession()` runs by itself; while resyncing `sendToBand` returns false. `installRpk` shares the mechanism (no separate window any more) and keeps the `MASS …` log.
- Image lab: imgack deadline 8 s, 1 resend; defaults are jpg 0.5, 8 KB chunks (new storage keys `lab.enc.v2`/`lab.chunkKB.v2` so devices that ran the old build also get the new defaults).
- Log: `L1 -> seq=.. channel Pb ..B`, `L1 <- ACK/NAK seq=..`, `L1 resend seq=.. attempt k/3 (reason) [total resends N]`, `L1: session total: …`.
- SelfTest: replaced the 3 old ACK-deadline cases with 15 using the new `checkExpiry`/`submit`/`admit` API (90 → 102 cases; Pb window 2 and queue in the right order, capacity 3, Mass window 1 + Pb, ackedParts only counts Mass, NAK + holdoff on Pb, expiry resends the whole window, more than 3 → report session mismatch, reset returns every frame): 102/102 OK on the Mac. 2-target simulator build (BandNavTest, BandNavShare) OK.
- **How to test:** connect the band, open the "Image" debug page, choose jpg 0.5 + 8 KB chunks, tap "Send test image" 10 times in a row: count the failures (expected 0), then count the `L1 resend` lines and read the `L1: session total` line in the log.


## MAP mode for the navigation page (prompt 37: SPARSE background image + arrow moved in place — NOT YET RUN FOR REAL)
Next to the TEXT mode the band has a MAP mode (the map rotates with the heading, a thick blue route, a bottom card with the turn arrow + distance + street name + "2.4 km · 10:31"). Since prompt 37 the iPhone only sends a **sparse background image** (with an anchor) and a **`pos` message about once per second**; the band moves the position arrow over the background image by itself. Protocol, formulas and policy: `docs/nav-protocol.md` section "MAP mode (v1.2)".
- `MapFrameCore.swift` (PURE): `MapCameraMath` (camera/heading; image 212×720, position at (106, 590); mpp = span/400), `MapAnchor` + `MapAnchorMath` (shared formulas `project`/`unproject`/`arrowAngle`/`panTop`/`positionReason`/`needsNewAnchor`, matching `watch-app/band-nav/src/common/anchor.js`), `MapAnchorPolicy` (background image sending policy, replaces `MapSendPolicy`), `MapPosMessage` (pos message), `MapReq` (mapreq message), `LatestSlot`, `Polyline.slice`/`advance` (`advance` is kept but no longer used for the background image), SelfTest `mapFrame()`.
- `MapFrameStreamer.swift`: `MapFrameRenderer` (MKMapSnapshotter + MKMapCamera, draws the route + turn chevrons, does NOT draw the position marker, measures `rx/ry/mpp` with `snapshot.point(for:)`), `MapStreamer` (sends the background image + anchor, pos messages, handles `mapreq`/`view`/`hi`, a safety net that resets the connection after 80 images, statistics).
- `NavEngine`: every `handleFix` (real and simulated) feeds the REAL position + heading + speed to `offerMapFrame` (no more `lead`); `tick()` calls `mapStreamer.tick()`; it receives `view`/`hi`/`mapreq` from the band. `CLLocationManager.distanceFilter` changed from 5 m to no filter (a fix every second is needed for `pos`).
- Settings (Navigate tab, "Band" section, AppStorage `map.defaultView`/`map.zoom`/`map.style`/`map.quality`/`map.autoReset`): Default mode, Zoom (250/450/800 m), Style Dark/Light, Image quality, and the toggle "Reset connection after 80 background images" (default on). **"Frame interval" was removed** (`map.interval`): the minimum interval is now fixed at 4 s. Below that, two lines: status and statistics `Background images: N/min (total X) · pos sent: Y · BLE session: k/80 images`.
- Log: `MAP band switched to MAP mode`, `MAP background image #n x KB (reason) · gap since previous image y s · rx=.. ry=.. mpp=.. · sent in z s`, `MAP pos ×10, x=…, y=…`, `MAP band asked for a new image (mapreq …)`, `MAP resetting connection after 80 images`. `pos` messages are not logged individually.
- The route simulation runs through the same pipeline (the heading comes from the route because course = -1), so it can be tested indoors.
- SelfTest (154 cases; prompt 38 switched to the 212×720 image, ry 590, `panTop`, `positionReason`): added an "anchor" group (three required cases brg 0/90, angle across 360, 100 m round trip in every direction, the shared golden values used with `tools/anchor_test.js`, image slide, `positionReason`, `needsNewAnchor`), a new "policy" group (y < 290 / sideways offset > 60 / out of image, heading deviation ≥ 2 s and recount when interrupted, exactly 35° does not count, reroute, mapreq when stationary/moving, 4 s interval counted from the start of sending, no more 10 s refresh), pos/mapreq/img messages carry the anchor in every chunk. On the Mac: compile `Protocol.swift NavGeo.swift MapFrameCore.swift MapImageProtocol.swift RpkInstaller.swift DestinationLink.swift ShareHandoff.swift` together with a `main.swift` that calls `SelfTest.run()`.
- **Not verifiable here:** the whole real-band side; MKMapSnapshotter on a real iPhone (checked separately on macOS: heading-up camera is right, a point 100 m ahead is straight up, `mpp ≈ 1.15` before the camera-distance correction; remember macOS flips the y axis); the real speed of an 8 KB image.
- **How to test:** `cd watch-app/band-nav && npm run build` -> Run from Xcode -> connect the band -> "Install bundled version" (the new rpk has 24 `me_*` PNGs, `anchor.js`, the "Arrow lab") -> Navigate tab: pick a destination, turn on Simulation, Start -> open Band Nav on the band, tap to enter Map (prompt 37).

## Localization (English default, Vietnamese included)

- Development language is English; the app is localized to Vietnamese (`vi`). All user-visible text lives in String Catalogs:
  `BandNavTest/Localizable.xcstrings` (app), `BandNavTest/InfoPlist.xcstrings` (Bluetooth/location usage descriptions) and `BandNavShare/Localizable.xcstrings` (share extension).
  The source text in the Swift files is English: SwiftUI literals (`Text("…")`, `Button`, `Section`…) are localized automatically, everything else (status lines, errors, labels built in code)
  uses `String(localized: "…")`. Log lines are English only and are not localized.
- To add a string: write it in English in the code, build once with `SWIFT_EMIT_LOC_STRINGS = YES` (already set) so Xcode adds the key to the catalog, then add the `vi` translation
  (Xcode: open the catalog and pick Vietnamese; or edit the JSON). Positional specifiers (`%1$@`, `%2$lld`) keep the argument order stable when the Vietnamese word order differs.
- Quick test: Xcode scheme > Options > App Language > Vietnamese, or `-AppleLanguages (vi)` as a launch argument.
- The iPhone also tells the quick app which language to use (`cfg.lang` in `docs/nav-protocol.md`): `vi` when the iPhone language is Vietnamese, otherwise `en`.
- Not localized on purpose: the Vietnamese keywords in `NavGeo.swift` that parse MapKit instruction text (marked `vi-keyword`), and the test vectors in the SelfTest.
