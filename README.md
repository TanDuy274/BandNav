# Mi Band 10 Navigation

Shows **turn-by-turn directions and a map** on the **Xiaomi Smart Band 10**, driven by an iPhone app.
The iPhone talks to the band directly over Bluetooth LE: no Xiaomi account and no server besides Apple MapKit.

<!-- TODO: add screenshots/GIF under docs/images/ and embed them here, e.g. ![Demo](docs/images/demo.gif) -->

> **Status:** personal experiment. Turn directions have run on a real band; map mode has only had short tests, not long rides. See [Known limitations](#known-limitations).

## Contents

- [Features](#features) · [Tested devices](#tested-devices) · [How it works](#how-it-works)
- [Requirements](#requirements)
- [Building](#building)
- [First run](#first-run)
- [Getting the key](#getting-the-key)
- [Simulator / emulator](#simulator--emulator)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations) · [Credits and references](#credits-and-references) · [Disclaimer](#disclaimer) · [License](#license)

## Features

- Navigation screen on the band (Xiaomi Vela quick app, 212×520 display): turn arrow, distance to the next turn, street name, ETA, vibration before a turn.
- Routing with **MapKit** (walking / driving) on the iPhone; destinations arrive from Apple Maps / Google Maps via the **Share** sheet (Share Extension) or by pasting a link.
- **Map mode** on the band: the iPhone renders sparse background images with an anchor, and the band moves the position arrow itself between images.
- **English and Vietnamese** UI: the iPhone app uses String Catalogs and the band follows the iPhone language (`vi` or `en`).
- **Install the quick app (.rpk) onto the band from the iPhone**, no computer needed.
- Reads the pairing key from the Mi Fitness folder on the iPhone; the key is never shown on screen or in logs.

## Tested devices

| Device | Notes |
|---|---|
| Xiaomi Smart Band 10 (`miwear.watch.o66gl`) | Xiaomi Vela, quick app display 212×520 |
| iPhone | iOS 16.0 or later (deployment target). <!-- TODO: fill in the iPhone model and iOS version actually tested --> |
| Mac + Xcode | To build the iOS app; AIoT-IDE to build the quick app |

Other bands (Band 9, Redmi Watch, ...) have not been tried.

## How it works

```
┌───────────────────────┐      BLE service FE95        ┌─────────────────────────┐
│ iPhone: BandNav app   │  A5A5 frames + vela-v5 auth  │ Mi Band 10              │
│  • MapKit routing     │  + AES-128-CTR               │  • quick app "Band Nav" │
│  • reads Mi Fitness key│ ◄──────────────────────────► │  • @system.interconnect │
│  • renders map images │   JSON messages (turn, pos,  │  • shows arrow / map    │
└───────────────────────┘   image chunks)              └─────────────────────────┘
```

The iPhone reuses the BLE link already paired with Mi Fitness (no re-pairing, no key change), authenticates with
`vela-v5`, opens the interconnect channel to the quick app and sends JSON messages. Details:
[docs/ble-auth-spec.md](docs/ble-auth-spec.md), [docs/interconnect-spec.md](docs/interconnect-spec.md), [docs/nav-protocol.md](docs/nav-protocol.md).

## Requirements

- **Mac with Xcode 15 or later.** The app uses String Catalogs (Xcode 15); the iOS deployment target is 16.0.
- **Node.js 14 or later** (with npm) to build the quick app. `aiot-toolkit` 2.x depends on `@aiot-toolkit/jsc`, which requires Node ≥ 14
  (the `engines` field in `watch-app/band-nav/package.json` says `>=8.10`; that is only the template default).
- **iPhone on iOS 16.0 or later with Developer Mode turned on** (Settings → Privacy & Security → Developer Mode; the entry appears after the iPhone has been connected to Xcode once).
- **Xiaomi Smart Band 10 paired with Mi Fitness on that same iPhone.** The app reuses that pairing and reads its key (see [Getting the key](#getting-the-key)).
- **A free Apple ID is enough**, but an app installed that way expires after 7 days: connect the iPhone and Run from Xcode again. A free account cannot use App Groups; the Share extension then falls back to opening the app by URL / clipboard (see [ios-app/README.md](ios-app/README.md)).
- **AIoT-IDE is optional**: only needed to run the band emulator (see [Simulator / emulator](#simulator--emulator)).

## Building

**Order matters: build the quick app first, then the iPhone app.**

### 1. Quick app (Node.js)

```
cd watch-app/band-nav
npm install && npm run build        # produces dist/*.rpk
```

Why first: the iPhone target has a Run Script phase, **Bundle band-nav rpk**, that copies the newest `*.rpk` from `watch-app/band-nav/dist` into the app
(as `band-nav.rpk`) on every Run. If `dist` has no `.rpk`, the Xcode build still succeeds (the script only prints a warning), but the app is built without the quick app:
the Connect tab shows "No bundled version: run `npm run build` in watch-app/band-nav, then Run again from Xcode." and the **Install bundled version** button stays disabled
(**Choose another .rpk file…** still works). After you rebuild the quick app, Run from Xcode again so the app picks up the new `.rpk`.
AIoT-IDE's **Package** also writes a `.rpk` into `dist/`.

### 2. iPhone app (Xcode)

1. Copy `ios-app/BandNavTest/Config/Local.xcconfig.example` to `Local.xcconfig` in the same folder.
2. Fill in `DEVELOPMENT_TEAM` (your Team ID; a free Apple ID works) and `BUNDLE_PREFIX` (your own bundle id prefix, e.g. `com.yourname`).
   `Local.xcconfig` is gitignored: **do not commit it**.
3. Open `ios-app/BandNavTest/BandNavTest.xcodeproj`, pick a real iPhone and Run. The first time, trust the developer certificate on the iPhone
   (Settings → General → VPN & Device Management). The "Crypto self-test" section in the **Connect** tab must be all OK.

See also [ios-app/README.md](ios-app/README.md).

## First run

The app has two tabs: **Navigate** and **Connect**.

1. **Get the key.** Connect tab → section **1. Device key** → **Choose Mi Fitness folder…** → in the Files picker go to "On My iPhone" → **Mi Fitness** → Choose.
   The status line reads "Read N records, using the newest band." and the Key row shows "valid (hidden)". See [Getting the key](#getting-the-key).
2. **Connect.** Same tab → section **3. Run** → **Connect band** (it becomes **Run again** after the first run). Keep the band near the iPhone.
   Wait until the Navigate tab's **Band** section shows a green **Connected** (the log says `LINK READY`).
   Before the quick app is installed this may take about 8 s longer: the app waits for the band to report the quick app, then carries on (the log shows a `WARNING`; that is expected here).
3. **Install the quick app.** Connect tab → section **Install app on band** → **Install bundled version**. Wait for the progress to finish, then open the **Band Nav** app on the band.
   If the band reports DOWNGRADE or DUPLICATED, raise the **version_code to send** number and install again.
4. **Try it in simulation first.** Navigate tab → section **Test the band UI** → **Send 10 maneuvers (every 3 s)** needs no route and checks the band screen.
   For a full dry run, choose a destination (step 5), then turn on **Simulate (no walking needed)** (section **Simulation (no walking needed)**) **before** tapping **Start navigation**:
   a fake position moves along the route. It still needs the location permission (While Using) and network for MapKit.
5. **Navigate for real.** Navigate tab → section **Destination**, any of:
   - type a place in **Search for a place** and tap **Search**, then pick a result;
   - copy a link in Apple Maps / Google Maps and tap **Paste link from Maps**;
   - in Google Maps / Apple Maps tap **Share** → **Band Nav** → **Open in Band Nav**. The app switches to the Navigate tab and waits for you.
     (If **Band Nav** is not in the Share sheet: scroll the app row → **More** → enable it.)

   Pick **Walk** or **Drive** (**Mode**; use Drive for a motorbike), then tap **Start navigation**, with the Band Nav app open on the band.
6. **On the band.** Tap anywhere on the navigation screen to switch between **Text** mode and **Map** mode. The band remembers your choice; it overrides the **Default mode** picker on the iPhone.
   To stop, tap **Stop** on the band, then tap it again within 3 s ("Tap again to stop"). On the iPhone, **Stop navigation** does the same.

The band shows English or Vietnamese depending on the iPhone language.

## Getting the key

The pairing key (AuthKey) lives in Mi Fitness's data on the iPhone. In the app tap **Choose Mi Fitness folder…**,
go to "On My iPhone" → **Mi Fitness** → Choose, using the **Files** picker. The app reads the key of the most recent band.
The key is kept in memory only, so choose the folder again each time you launch the app.

> ⚠️ **The key is a secret.** Anyone holding it can control your band over Bluetooth when nearby. Never share it, paste it into an issue
> or commit it. It changes whenever you unpair and re-pair the band in Mi Fitness. See [SECURITY.md](SECURITY.md).

Python tools in `tools/`: `band_hello.py` reads the key from the `MIBAND_AUTH_KEY` environment variable (never stored in a file); `read_band_key.py` masks the key when printing by default.

## Simulator / emulator

AIoT-IDE (optional): open `watch-app/band-nav` and use **Debug** to run the XIAOMI_BAND_10 emulator. The emulator has no iPhone link, so set
`const DEMO = true` in `watch-app/band-nav/src/pages/nav/nav.ux`: the page then skips interconnect and replays a sample message set every 3 s
(10 maneuvers, a reroute state, arrive, end). **Set it back to `false` before packaging**, otherwise the band app will not talk to the iPhone.

## Troubleshooting

- **The band does not respond or seems stuck.** Connect tab → **Stop**, then **Connect band** / **Run again**. If that is not enough, close and reopen Band Nav on the band, or turn the iPhone's Bluetooth off and on.
- **You re-paired the band in Mi Fitness.** The key changes: choose the Mi Fitness folder again (**Choose Mi Fitness folder…**) and reconnect.
- **You cannot swipe out of the app, or the band screen turns off while you are navigating.** The band app asks the system to keep the screen on only while navigating; whether Band 10 honours that is not confirmed.
  If the screen still turns off, raise the screen timeout in the band's settings. To leave the app, swipe right; if that does not work, stop navigating and use the **Exit** button on the idle or arrived screen.
- **The band restarts after a long time in map mode.** This is a known limitation (see below); switch to Text mode by tapping the band screen.
- **The band shows the wrong language.** It follows the iPhone language (English or Vietnamese, anything else shows English); the language is sent when the band app connects.
- **"No bundled version" in the Connect tab.** The quick app was not built before the Xcode Run: see [Building](#building).

## Known limitations

- **The band restarts** when it continuously receives many large images over interconnect. That is why map mode uses sparse background images (tens of seconds apart) instead of streaming.
- **MapKit has no motorbike mode**; the app uses the "driving" mode, so routes may use roads closed to motorbikes.
- **Map mode has not been tested on real rides much**: only short runs so far, no long-distance battery/stability checks.
- iPhone only; no Android version.
- Xiaomi's protocol is unpublished and may change with firmware / Mi Fitness updates.

## Credits and references

This project **only learned the approach** from the sources below and **did not copy code** (everything is rewritten; sources are cited in `docs/`):

- [BandBox](https://github.com/Lin-0226-github/BandBox): A5A5 framing and the `vela-v5` handshake on iOS.
- [Gadgetbridge](https://codeberg.org/Freeyourgadget/Gadgetbridge): packet captures and interconnect behaviour of Xiaomi bands.
- [AstroBox-NG](https://github.com/AstralSightStudios): encryption, SAR window, `ThirdpartyApp` protobuf, rpk install.
- [Xiaomi Vela quick app documentation](https://iot.mi.com/vela/quickapp/en/).

## Disclaimer

- **Not affiliated with, endorsed or sponsored by Xiaomi.** "Xiaomi", "Mi Band", "Mi Fitness" and "Vela" belong to their respective owners.
- **Use at your own risk**: provided "as is" with no warranty. It may hang or reboot the band, and other failures are possible when the protocol changes.
- **Do not stare at the band while driving.** Directions may be wrong or late; always watch the road and obey traffic laws.

## License

[GPL-3.0](LICENSE). Development notes: [docs/dev-notes.md](docs/dev-notes.md).
