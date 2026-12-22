# Receiving a destination from an Apple Maps / Google Maps link

Implementation: `ios-app/BandNavTest/BandNavTest/DestinationLink.swift` (pure parsing + `resolve`), wired into `NavEngine.importLink`,
`NavView` (the "Paste link from Maps" button) and `BandNavTestApp` (`onOpenURL`). Phase A (paste a link + URL scheme) was written on 2026-12-18;
**it has not run on a real device and has not been tried with real links over the network** (the parsing part passes 24 SelfTest cases on a Mac, no network needed).
Phase B (the "BandNavShare" Share Extension, written 2026-12-18, not run on a real device yet) is in the last section; the Xcode steps are in `ios-app/README.md`.

## `DestinationLink.resolve(text)` flow
1. If `text` is a bare "lat,lng" -> done.
2. Find the first URL in the shared text (split on whitespace so long URLs stay intact; NSDataDetector as a fallback for links without a scheme).
   Prefer URLs that belong to Apple/Google Maps. The text may look like `"Shop name\n12 Le Loi\nhttps://maps.app.goo.gl/..."`.
3. `parse(url)` (no network) yields coordinate/name/address. An unsupported host/scheme -> `nil` (no request is sent to unknown hosts).
4. No coordinate yet and (a short link, or neither name nor address yet) -> follow the redirects hop by hop (see below), then `parse` again.
5. Still no coordinate but there is a name/address -> `MKLocalSearch` around the current location (try "name, address" -> address -> name), take the first result.
   If the link has no name, use the line of text that precedes the link in the shared text.
6. The result is `Destination(name, coordinate, source)`; coordinates out of range or (0,0) are dropped.

## Supported link patterns
Convention: a `+` in the query and in the path is a space (converted BEFORE decoding %xx).

### Apple Maps (`maps.apple.com`, `maps.apple`, scheme `maps://`)
| Pattern | What is taken |
|---|---|
| `maps.apple.com/?ll=lat,lng&q=Name` | coordinate from `ll`, name from `q` |
| `maps.apple.com/place?coordinate=lat,lng&name=Name&address=...` | coordinate from `coordinate` (preferred over `ll`), name from `name`, address from `address` |
| `maps.apple.com/?daddr=lat,lng` or `?daddr=Text` | if `daddr` is a coordinate it is used; if it is text it becomes the address |
| `maps.apple.com/?q=lat,lng` | coordinate |
| `maps.apple.com/?address=...` (no coordinate) | address -> MKLocalSearch |
| `maps.apple/p/<id>`, `maps.apple.com/p/<id>` (short) | follow the redirect, then parse the target URL (`/place?coordinate=...`) |

Coordinate precedence: `coordinate` > `ll` > `daddr` > `q`. Name: `name` > `q` (text). Address: `address` > `daddr` (text).

### Google Maps (`maps.app.goo.gl`, `goo.gl/maps/...`, `google.<tld>/maps...`, `maps.google.*`, `comgooglemaps://`)
Coordinate precedence:
1. The destination of `/maps/dir/<from>/<to>` if the last segment is "lat,lng".
2. `!3d<lat>!4d<lng>` in `data=` (the exact point, first pair).
3. A `/place/<lat,lng>` or `/search/<lat,lng>` segment.
4. `@lat,lng` in the path: **only** when the link is `/maps/place/...` or the link has nothing but `@` (no name, no `q`), because `@` is the centre of the viewport, not necessarily the destination.
5. `destination=`, `daddr=`, `q=`, `query=` in `lat,lng` form (also `%2C`).
6. `ll=`, `center=`.

Name: `/place/<name>/`, `/search/<name>/`, the destination segment of `/dir/`, or `q`/`query`/`destination`/`daddr` in text form (URL-decoded, `+` becomes a space).
A `/dir/` link with only a name (no coordinate) -> MKLocalSearch by name, do NOT use `@`.
`maps.app.goo.gl/...` and `goo.gl/maps/...` are short links -> follow the redirect.
Google in the EU may redirect through `consent.google.com/...?continue=<real url>`: take `continue` as the next hop.

### Other
- `geo:lat,lng?q=...` (the coordinate comes from the path).
- Bare "lat,lng" text (pasting a coordinate directly).
- Other hosts (including `google.com/search` and `google.com.evil.io`) are rejected; the app shows "Can't read this link (host)".

## Following redirects: safety limits
- GET only to: `maps.apple.com`, `maps.apple`, `maps.app.goo.gl`, `goo.gl`, and Google hosts (`google.com`, `google.com.vn`, `consent.google.com`...).
  `google.<label>` must be a genuine Google domain (`google.com.evil.io` does not pass).
- Redirects are not followed automatically: each hop reads `Location`, checks the allow-list, and only then sends the next request; at most 6 hops, 10 s timeout per hop, ephemeral session (no cookies).
- Stop early as soon as the current URL already parses to a coordinate (saves one request).
- Every hop is written to the log (`LINK: hop n: 302 -> <url>`) to debug if Google/Apple change behaviour (not checked against real links: if the server returns an HTML 200 page instead of a 302 the app stops and reports it cannot read the link).

## `bandnav://` URL scheme
`bandnav://go?url=<encoded link>` (or `text=`), declared in `Info.plist` (`CFBundleURLTypes`). The app opens the Navigate tab, reads the link with the same `resolve`,
and **waits for "Start navigation" to be tapped** (it does not start by itself). While navigating it refuses and shows "stop first, then change the destination".
Meant for Shortcuts: "Receive URL/text from Share" -> "URL Encode" -> "Open URL `bandnav://go?url=<encoded>`".

## Share Extension (phase B)
The extension accepts `public.url` + `public.plain-text` (Google Maps usually sends name + address + link in the text), merges them into one string (the text, then the url if the text does not already contain it) and hands it to the main app;
the main app handles it with the same `importLink` / `DestinationLink.resolve` as a paste, so every link pattern above works. Three routes (App Group -> `bandnav://go?url=...&src=share` -> clipboard),
log `SHARE: received via appgroup|url`. `bandnav://share` (carrying no link) only brings the app forward when the content is already in the App Group. Content older than 10 minutes is dropped.
