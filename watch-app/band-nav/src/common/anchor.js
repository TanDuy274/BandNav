/**
 * anchor.js: formulas for "sparse background image + arrow moved in place" (docs/nav-protocol.md, section "Map: anchor + pos").
 * PURE (only Math, no Vela API) so tools/anchor_test.js can run it with node. The iPhone side uses the same formulas: `MapAnchorMath` in MapFrameCore.swift.
 * Change one side and you change the other, and re-run both test suites (node tools/anchor_test.js, the iOS SelfTest).
 *
 * Anchor A = { clat, clng, rx, ry, brg, mpp }: the point (clat, clng) sits at pixel (rx, ry) of the 212x720 background image; the image is rotated to the travel direction
 * (heading-up) so the bearing `brg` (degrees, 0 = North, clockwise) points straight UP in the image; mpp = metres per pixel.
 *
 * Prompt 38: the ARROW STAYS STILL at y = ARROW_Y (270) in the 212x400 viewport, the BACKGROUND IMAGE slides vertically below it (top = ARROW_Y - y, clamped to [-320, 0]).
 * At capture time the user is at (106, 590) so top = -320; moving forward decreases y and top climbs back towards 0.
 */

export const M_PER_DEG = 111320 // metres per degree of latitude (and of longitude at the equator)
// Constants shared with the iPhone (MapAnchorMath in MapFrameCore.swift)
export const IMG_W = 212 // background image
export const IMG_H = 720
export const VIEW_H = 400 // viewport (overflow: hidden)
export const RX0 = 106 // user position at capture time
export const RY0 = 590
export const ARROW_Y = 270 // the arrow stays still at this y in the viewport
export const ARROW_X_MIN = 30 // arrow x is clamped to [30, 182]
export const ARROW_X_MAX = 182
export const NEW_Y_MARGIN = 20 // y < ARROW_Y + 20: top is about to turn positive and expose empty space above -> a new image is needed
export const X_LIMIT = 60 // |x - 106| > 60 -> a new image is needed
export const TURN_LIMIT = 35 // heading deviates by more than this (degrees) -> a new image is needed

const RAD = Math.PI / 180

/** Normalises an angle to [0, 360). */
export function normAngle(deg) {
  const r = deg % 360
  return r < 0 ? r + 360 : r
}

/** Normalises to (-180, 180]. */
export function signedAngle(deg) {
  const r = normAngle(deg)
  return r > 180 ? r - 360 : r
}

/** Arrow angle in the image = current heading minus image heading, in [0, 360). 0 = arrow pointing up. */
export function arrowAngle(anchorBrg, brg) {
  return normAngle(brg - anchorBrg)
}

/** Projects the position (lat, lng) onto the image of anchor a. Returns { x, y } in pixels (floats, may lie outside the image). */
export function project(a, lat, lng) {
  const dN = (lat - a.clat) * M_PER_DEG
  const dE = (lng - a.clng) * M_PER_DEG * Math.cos(a.clat * RAD)
  const b = a.brg * RAD
  const fwd = dE * Math.sin(b) + dN * Math.cos(b) // metres towards the top of the image
  const right = dE * Math.cos(b) - dN * Math.sin(b) // metres towards the right of the image
  return { x: a.rx + right / a.mpp, y: a.ry - fwd / a.mpp }
}

/** Inverse of project: image pixel (x, y) -> coordinates. */
export function unproject(a, x, y) {
  const right = (x - a.rx) * a.mpp
  const fwd = (a.ry - y) * a.mpp
  const b = a.brg * RAD
  const dE = right * Math.cos(b) + fwd * Math.sin(b)
  const dN = fwd * Math.cos(b) - right * Math.sin(b)
  return { lat: a.clat + dN / M_PER_DEG, lng: a.clng + dE / (M_PER_DEG * Math.cos(a.clat * RAD)) }
}

/** `top` of the background image in the viewport for the arrow y in the image: ARROW_Y - y, clamped to [VIEW_H - IMG_H, 0] = [-320, 0]. y > 270 -> negative top. */
export function panTopY(y) {
  return Math.min(Math.max(ARROW_Y - y, VIEW_H - IMG_H), 0)
}

/** `top` of the background image for the position pos = { lat, lng } relative to anchor a. If no new image has arrived yet and top > 0, top is clamped to 0 (and the arrow moves up: see arrowBox). */
export function panTop(a, pos) {
  return panTopY(project(a, pos.lat, pos.lng).y)
}

/**
 * Is a new background image needed (POSITION condition)? Returns "" (no), "stale" (out of image: y < 270 i.e. top > 0, y > 720, x outside 0..212),
 * "edge" (about to run out of image: y < 290, or sideways offset |x - 106| > 60).
 */
export function positionReason(x, y) {
  if (x < 0 || x > IMG_W || y < ARROW_Y || y > IMG_H) return "stale"
  if (y < ARROW_Y + NEW_Y_MARGIN || Math.abs(x - RX0) > X_LIMIT) return "edge"
  return ""
}

/** Is a new background image needed? "" | "stale" | "edge" (by position, checked first) | "turn" (|arrow angle| > 35°). */
export function needNew(x, y, angle) {
  const r = positionReason(x, y)
  if (r) return r
  if (Math.abs(signedAngle(angle)) > TURN_LIMIT) return "turn"
  return ""
}

/**
 * Position of the arrow image card (size `size` px) in the viewport, for a background image at `top`: centre = (x clamped to [30, 182], y + top).
 * Normally y + top = ARROW_Y (270): the arrow stays still. When top is clamped (no new image yet) the arrow leaves ARROW_Y,
 * and is always clamped inside the 212x400 frame (never beyond the content area). Returns { left, top }.
 */
export function arrowBox(x, y, top, size) {
  const h = size / 2
  const cx = Math.min(Math.max(x, ARROW_X_MIN), ARROW_X_MAX)
  const cy = Math.min(Math.max(y + top, h), VIEW_H - h)
  return { left: Math.round(cx - h), top: Math.round(cy - h) }
}

/** Rounds an angle to the nearest multiple of 15°, in 0..345 (selects the PNG me_000..me_345). */
export function snap15(angle) {
  return (Math.round(normAngle(angle) / 15) % 24) * 15
}

/** File name of the position arrow for an angle (rounded to 15°): "/common/arrows/me_045.png". */
export function arrowFile(angle) {
  const s = "" + snap15(angle)
  return "/common/arrows/me_" + ("000" + s).slice(-3) + ".png"
}

/** Advances spd (m/s) along bearing brg for dt seconds from (lat, lng) (dead-reckoning). */
export function advance(lat, lng, brg, spd, dt) {
  const d = Math.max(0, spd) * Math.max(0, dt)
  const b = brg * RAD
  return {
    lat: lat + (d * Math.cos(b)) / M_PER_DEG,
    lng: lng + (d * Math.sin(b)) / (M_PER_DEG * Math.cos(lat * RAD))
  }
}
