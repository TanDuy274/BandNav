# Mi Band 10 Navigation: guide for Claude Code

## Background
- Goal: show turn-by-turn directions and a map on the Xiaomi Smart Band 10 (`miwear.watch.o66gl`, Xiaomi Vela,
  quick app screen 212×520). The main app runs on iPhone and talks to the band directly over BLE `FE95`.
- Read first: `docs/dev-notes.md` (roadmap; the root `README.md` is the public introduction), `docs/findings.md` (research results),
  `docs/ble-auth-spec.md` (A5A5 framing, vela-v5 authentication; the crypto part is verified against test vectors).

## Layout
- `watch-app/band-nav/`: Vela quick app (JS, Vue-style `.ux` files). Package `com.tanduy.bandnav`.
  Build and run with AIoT-IDE (Debug = run the XIAOMI_BAND_10 emulator, Package = produce `dist/*.rpk`).
  Do not edit `node_modules/`, `build/`, `dist/`, `.temp_*`.
- `ios-app/`: iPhone app.
- `tools/`: Python scripts that run on a Mac.
- `docs/`: specs and notes.

## Mandatory rules
- **DO NOT read, list or open** your private folder holding Mi Fitness data, or any copy of Mi Fitness data.
  Do not run `tools/read_band_key.py --reveal`. Never print, log or commit `encryptKey`/AuthKey.
  When a key is needed, read it from the `MIBAND_AUTH_KEY` environment variable or a file the user names.
  For contributors: read the key from the `MIBAND_AUTH_KEY` environment variable, never commit it.
- External references (BandBox, Gadgetbridge, AstroBox): learn the approach only, cite the source
  (file/line), write your own code. Never copy GPL/AGPL code verbatim into this project.
- Quick app: use only APIs in the official documentation https://iot.mi.com/vela/quickapp/en/
  and check the "support details" section to confirm the API supports Band 10.
- Quick app UI: **do not use `font-weight: bold`** for Vietnamese text (the band's bold font lacks
  accented letters such as ư, ế, ố, which render as empty boxes). To emphasise, increase the font size or change the colour. <!-- vi-keyword -->
  The Band 10 screen has rounded ends: leave ~48px at the top and ~40px at the bottom, keep text away from the edges.
- After every significant change, update `docs/dev-notes.md` or `docs/` to match (and `README.md` if features or the build process change).

## Going public
- Run `tools/export_public.sh <target-dir>` before EVERY public push; push only the contents of the target directory, never this folder directly.
  The script drops the paths listed in `PUBLIC_EXCLUDE.txt` and scans for keys, long hex strings, absolute machine paths and Team IDs; any finding exits with code 1.
- Never commit `ios-app/BandNavTest/Config/Local.xcconfig` (your own Team ID + bundle prefix). The Team ID and bundle id go through `Base.xcconfig` + `Local.xcconfig`; do not hard-code them in `project.pbxproj`.
- Public test vectors (BandBoxTests, DEBUG_FP) must carry a `test-vector` marker (`// test-vector: ...`, `# test-vector`, or a `<!-- test-vector -->` block in Markdown) so the script does not flag them. No other long hex strings may appear in the repo.
- Do not put absolute machine paths (your home directory) in the repo: use relative paths or GitHub links with a commit.
- Notes about third-party apps belong in `docs/private/` or in the files listed in `PUBLIC_EXCLUDE.txt`.
