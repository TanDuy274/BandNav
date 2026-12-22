#!/usr/bin/env node
// Checks the quick app base64 decoder (watch-app/band-nav/src/common/base64.js) against node Buffer.
// Run: node tools/b64test.js   (exits with code 1 if any case fails)
const fs = require("fs")
const path = require("path")
const src = fs.readFileSync(path.join(__dirname, "../watch-app/band-nav/src/common/base64.js"), "utf8")
  .replace(/^export default .*$/m, "")
  .replace(/^export /gm, "")
const { decode, decodeInto, decodeLength } = new Function(src + "\nreturn { decode, decodeInto, decodeLength }")()

let bad = 0
function check(name, ok) {
  if (!ok) { bad++; console.log("FAIL " + name) }
}
function same(a, b) {
  if (a.length !== b.length) return false
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false
  return true
}

// RFC 4648 §10
const rfc = { "": "", f: "Zg==", fo: "Zm8=", foo: "Zm9v", foob: "Zm9vYg==", fooba: "Zm9vYmE=", foobar: "Zm9vYmFy" }
for (const k of Object.keys(rfc)) check("RFC " + JSON.stringify(k), Buffer.from(decode(rfc[k])).toString() === k)

// random data of many lengths; strings with and without padding; decoded in chunks then joined (as the quick app does)
let seed = 1
function rnd() { seed = (seed * 1664525 + 1013904223) >>> 0; return seed >>> 24 }
let cases = 0
for (const len of [0, 1, 2, 3, 4, 5, 6, 7, 100, 255, 256, 1023, 4096, 9001, 30000]) {
  const buf = Buffer.alloc(len)
  for (let i = 0; i < len; i++) buf[i] = rnd()
  const b64 = buf.toString("base64")
  check("decode len " + len, same(decode(b64), buf)); cases++
  check("decode without padding len " + len, same(decode(b64.replace(/=+$/, "")), buf)); cases++
  for (const size of [4, 1024, 2048, 4096, 8192]) {
    const parts = []
    for (let i = 0; i < b64.length; i += size) parts.push(b64.slice(i, i + size))
    let total = 0
    for (const p of parts) total += decodeLength(p)
    const out = new Uint8Array(total)
    let off = 0
    for (const p of parts) off = decodeInto(p, out, off)
    check("chunk " + size + " len " + len, off === len && same(out, buf)); cases++
  }
}

// errors
function throws(f) { try { f(); return false } catch (e) { return true } }
check("invalid character", throws(() => decode("Zm9@")))
check("character outside Latin-1", throws(() => decode("Zm9Ā")))
check("wrong length", throws(() => decode("Zm9vY")))
check("decodeLength wrong", decodeLength("Zm9vY") === -1)

console.log(bad === 0 ? "OK: " + cases + " base64 cases match Buffer" : bad + " cases FAIL")
process.exit(bad === 0 ? 0 : 1)
