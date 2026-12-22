#!/usr/bin/env node
// (prompt 38: 212x720 image, user at (106, 590), arrow stays still at y=270, image slides: panTop/needNew/arrowBox.)
// anchor_test.js: checks the anchor + pos formulas ON THE BAND SIDE (watch-app/band-nav/src/common/anchor.js) with node, using the SAME cases as the iOS SelfTest
// (MapFrameCore.swift, extension SelfTest.mapFrame: group "anchor ..."), including the golden values shared by both sides.
// Run: node tools/anchor_test.js   (exits 0 if every case is OK, 1 if any case FAILs)
// anchor.js is an ES module for Vela (export ...), so the whole file is read, the `export` keyword is stripped and it runs inside new Function: tests the real code, not a copy.
"use strict"
const fs = require("fs")
const path = require("path")

const file = path.join(__dirname, "..", "watch-app", "band-nav", "src", "common", "anchor.js")
const src = fs.readFileSync(file, "utf8").replace(/^export /gm, "")
const A = new Function(
  src + "; return { M_PER_DEG, project, unproject, arrowAngle, signedAngle, panTopY, panTop, positionReason, needNew, arrowBox, snap15, arrowFile, advance }"
)()

let fail = 0
let total = 0
function chk(name, ok, detail) {
  total += 1
  if (!ok) fail += 1
  console.log((ok ? "OK   " : "FAIL ") + name + (!ok && detail ? "  -> " + detail : ""))
}
const near = (a, b, tol) => Math.abs(a - b) <= tol

// "NavGeo.offset" on the iOS side: the point `m` metres from p along bearing `brg` on a sphere of radius 6 371 000 m (differs by 0.1-0.6% from 111320 m/deg: cases that use it carry a tolerance)
const R = 6371000
function offset(lat, lng, brg, m) {
  const br = (brg * Math.PI) / 180
  const dr = m / R
  const la1 = (lat * Math.PI) / 180
  const lo1 = (lng * Math.PI) / 180
  const la2 = Math.asin(Math.sin(la1) * Math.cos(dr) + Math.cos(la1) * Math.sin(dr) * Math.cos(br))
  const lo2 = lo1 + Math.atan2(Math.sin(br) * Math.sin(dr) * Math.cos(la1), Math.cos(dr) - Math.sin(la1) * Math.sin(la2))
  return { lat: (la2 * 180) / Math.PI, lng: (lo2 * 180) / Math.PI }
}

const base = { clat: 10.8221, clng: 106.6869, rx: 106, ry: 590, mpp: 1.125 }
const at = (brg) => Object.assign({ brg: brg }, base)

// 1-3. the three required cases (prompt 37)
{
  const a = at(0)
  const p = offset(a.clat, a.clng, 0, 15)
  const r = A.project(a, p.lat, p.lng)
  chk("brg 0: moving 15 m North decreases y by 15/mpp, x unchanged", near(r.y, a.ry - 15 / a.mpp, 0.05) && near(r.x, a.rx, 0.05), JSON.stringify(r))
}
{
  const a = at(90)
  const p = offset(a.clat, a.clng, 90, 15)
  const r = A.project(a, p.lat, p.lng)
  chk("brg 90: moving 15 m East decreases y by 15/mpp, x unchanged", near(r.y, a.ry - 15 / a.mpp, 0.05) && near(r.x, a.rx, 0.05), JSON.stringify(r))
}
{
  const a = at(90)
  const p = offset(a.clat, a.clng, 180, 15)
  const r = A.project(a, p.lat, p.lng)
  chk("brg 90: moving 15 m South increases x by 15/mpp, y unchanged", near(r.x, a.rx + 15 / a.mpp, 0.05) && near(r.y, a.ry, 0.05), JSON.stringify(r))
}
// 4. arrow angle across the 360 wrap
chk(
  "arrowAngle across the 360 wrap: (37.5→350)=312.5, (350→10)=20, (10→350)=340, equal = 0",
  A.arrowAngle(37.5, 350) === 312.5 && A.arrowAngle(350, 10) === 20 && A.arrowAngle(10, 350) === 340 && A.arrowAngle(123, 123) === 0
)
chk("signedAngle: 340 -> -20, 20 -> 20, 180 -> 180, 181 -> -179", A.signedAngle(340) === -20 && A.signedAngle(20) === 20 && A.signedAngle(180) === 180 && A.signedAngle(181) === -179)
// 5. round trip: 100 m offset in any direction, image heading in any direction
{
  let worst = 0
  let worstRound = 0
  for (const camBrg of [0, 37.5, 90, 133, 200, 271, 359]) {
    for (const dirBrg of [0, 25, 90, 147, 180, 233, 270, 340]) {
      const a = at(camBrg)
      const p = offset(a.clat, a.clng, dirBrg, 100)
      const r = A.project(a, p.lat, p.lng)
      const rel = ((dirBrg - camBrg) * Math.PI) / 180 // bearing of the travel direction relative to "up in the image"
      const wantX = a.rx + (100 / a.mpp) * Math.sin(rel)
      const wantY = a.ry - (100 / a.mpp) * Math.cos(rel)
      worst = Math.max(worst, Math.hypot(r.x - wantX, r.y - wantY))
      const back = A.unproject(a, r.x, r.y)
      worstRound = Math.max(worstRound, Math.abs(back.lat - p.lat) * A.M_PER_DEG, Math.abs(back.lng - p.lng) * A.M_PER_DEG)
    }
  }
  chk("round trip: 100 m in every direction (7 image headings × 8 travel directions) lands on the right pixel (error < 0.6 px)", worst < 0.6, "worst=" + worst)
  chk("round trip: unproject(project(p)) = p (error < 1 cm)", worstRound < 0.01, "worst(m)=" + worstRound)
}
// 9. golden values shared with the iOS SelfTest (anchor brg 37.5, mpp 1.125, rx 106, ry 590 at 10.8221, 106.6869)
{
  const a = at(37.5)
  const r1 = A.project(a, 10.8226, 106.6875)
  const r2 = A.project(a, 10.8215, 106.686)
  const r0 = A.project(a, 10.8221, 106.6869)
  chk("golden 1: (10.8226, 106.6875) -> x=122.14539458, y=515.24863006", near(r1.x, 122.14539458, 1e-6) && near(r1.y, 515.24863006, 1e-6), JSON.stringify(r1))
  chk("golden 2: (10.8215, 106.6860) -> x=72.74626517, y=690.35157572", near(r2.x, 72.74626517, 1e-6) && near(r2.y, 690.35157572, 1e-6), JSON.stringify(r2))
  chk("golden 0: the anchor point itself -> (rx, ry) = (106, 590)", r0.x === 106 && r0.y === 590, JSON.stringify(r0))
}
// 7. image sliding (prompt 38): panTop, the condition for needing a new image
chk(
  "panTopY: y=590 -> -320 (at capture time); 450 -> -180; 270 -> 0; y<270 clamps to 0; y>590 clamps to -320",
  A.panTopY(590) === -320 && A.panTopY(450) === -180 && A.panTopY(270) === 0 && A.panTopY(100) === 0 && A.panTopY(700) === -320
)
{
  const a = at(0)
  const p0 = offset(a.clat, a.clng, 0, 0)
  const p100 = offset(a.clat, a.clng, 0, 135) // 135 m ahead = 120 px -> y=470, top=-200
  chk("panTop(anchor, pos): at the anchor -> -320; 135 m ahead (120 px) -> -200", Math.abs(A.panTop(a, p0) + 320) < 0.01 && Math.abs(A.panTop(a, p100) + 200) < 0.3, A.panTop(a, p0) + " / " + A.panTop(a, p100))
}
chk(
  "positionReason: (106,590)/(106,290)/(166,400)/(46,400) -> none; y<290 or |x-106|>60 -> edge; y<270, y>720, x outside 0..212 -> stale",
  A.positionReason(106, 590) === "" && A.positionReason(106, 290) === "" && A.positionReason(166, 400) === "" && A.positionReason(46, 400) === "" &&
    A.positionReason(106, 289.9) === "edge" && A.positionReason(106, 270) === "edge" && A.positionReason(166.1, 400) === "edge" && A.positionReason(45.9, 400) === "edge" &&
    A.positionReason(106, 269.9) === "stale" && A.positionReason(106, 720.1) === "stale" && A.positionReason(-1, 400) === "stale" && A.positionReason(212.1, 400) === "stale"
)
chk(
  "needNew: right position + angle 0 -> none; angle 36/324 -> turn; 35/325 -> none; a bad position wins over the angle",
  A.needNew(106, 590, 0) === "" && A.needNew(106, 590, 36) === "turn" && A.needNew(106, 590, 324) === "turn" && A.needNew(106, 590, 35) === "" && A.needNew(106, 590, 325) === "" &&
    A.needNew(106, 280, 90) === "edge" && A.needNew(106, 200, 0) === "stale"
)
// arrowBox (28 px arrow): normally stays still at y=270 (card top 256), x clamped to [30,182]; when top is clamped the arrow moves up
chk(
  "arrowBox 28 px: normal image slide -> top 256 (centre y=270), left = x-14; x clamped to [30,182]",
  JSON.stringify(A.arrowBox(106, 590, -320, 28)) === JSON.stringify({ left: 92, top: 256 }) &&
    JSON.stringify(A.arrowBox(106, 300, -30, 28)) === JSON.stringify({ left: 92, top: 256 }) &&
    JSON.stringify(A.arrowBox(5, 400, -130, 28)) === JSON.stringify({ left: 16, top: 256 }) &&
    JSON.stringify(A.arrowBox(300, 400, -130, 28)) === JSON.stringify({ left: 168, top: 256 })
)
chk(
  "arrowBox: top clamped to 0 (y=200 -> panTopY=0) so the arrow moves up: centre y=200 -> card top 186; outside the frame it clamps to [14, 386]",
  JSON.stringify(A.arrowBox(106, 200, A.panTopY(200), 28)) === JSON.stringify({ left: 92, top: 186 }) &&
    JSON.stringify(A.arrowBox(106, -50, A.panTopY(-50), 28)) === JSON.stringify({ left: 92, top: 0 }) &&
    JSON.stringify(A.arrowBox(106, 800, A.panTopY(800), 28)) === JSON.stringify({ left: 92, top: 372 })
)
// 8. pick the PNG by angle rounded to 15°
chk(
  "snap15: 0->0, 7.4->0, 7.5->15, 352.4->345, 352.5->0 (across the 360 wrap), -10->345",
  A.snap15(0) === 0 && A.snap15(7.4) === 0 && A.snap15(7.5) === 15 && A.snap15(352.4) === 345 && A.snap15(352.5) === 0 && A.snap15(-10) === 345
)
chk("arrowFile: me_000 / me_045 / me_345", A.arrowFile(2) === "/common/arrows/me_000.png" && A.arrowFile(44) === "/common/arrows/me_045.png" && A.arrowFile(350) === "/common/arrows/me_345.png")
// 9. dead-reckoning: 10 m/s heading East for 1.5 s = 15 m; negative spd is treated as 0
{
  const p = A.advance(10.8221, 106.6869, 90, 10, 1.5)
  const a = at(90)
  const r = A.project(a, p.lat, p.lng)
  chk("advance: 10 m/s heading East for 1.5 s -> y decreases by 15/mpp (image heading East)", near(r.y, a.ry - 15 / a.mpp, 0.01) && near(r.x, a.rx, 0.01), JSON.stringify(r))
  const q = A.advance(10.8221, 106.6869, 90, -5, 1)
  chk("advance: negative speed = standing still", q.lat === 10.8221 && q.lng === 106.6869)
}
console.log("\n" + (total - fail) + "/" + total + " cases OK" + (fail ? ", " + fail + " FAIL" : ""))
process.exit(fail ? 1 : 0)
