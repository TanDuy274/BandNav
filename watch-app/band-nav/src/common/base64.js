/**
 * base64.js: base64 -> Uint8Array decoder, WRITTEN FROM SCRATCH (the Vela docs do not mention atob/Buffer, so nothing relies on them).
 * Only loops + a 256-entry lookup table: no regex, no intermediate strings.
 *
 *  decodeLength(s)            number of bytes decoded from string s (trailing "=" ignored), or -1 if the length is invalid
 *  decodeInto(s, out, offset) decodes s straight into Uint8Array `out` starting at `offset`, returns the new offset;
 *                             throws an Error if there is a character outside the alphabet
 *  decode(s)                  convenience: returns a new Uint8Array
 *
 * Tested by tools/b64test.js (node) against this same file.
 */
const INVALID = 255
const TABLE = new Uint8Array(256)
for (let i = 0; i < 256; i++) TABLE[i] = INVALID
const ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
for (let i = 0; i < 64; i++) TABLE[ALPHABET.charCodeAt(i)] = i

function trimmedLength(s) {
  let n = s.length
  while (n > 0 && s.charCodeAt(n - 1) === 61) n-- // '='
  return n
}

export function decodeLength(s) {
  const n = trimmedLength(s)
  if (n % 4 === 1) return -1
  return Math.floor((n * 6) / 8)
}

export function decodeInto(s, out, offset) {
  const n = trimmedLength(s)
  if (n % 4 === 1) throw new Error("base64: invalid length")
  let acc = 0
  let bits = 0
  let o = offset
  for (let i = 0; i < n; i++) {
    const c = s.charCodeAt(i)
    const v = c < 256 ? TABLE[c] : INVALID
    if (v === INVALID) throw new Error("base64: invalid character at position " + i)
    acc = (acc << 6) | v
    bits += 6
    if (bits >= 8) {
      bits -= 8
      out[o++] = (acc >> bits) & 255
      acc &= (1 << bits) - 1
    }
  }
  return o
}

export function decode(s) {
  const len = decodeLength(s)
  if (len < 0) throw new Error("base64: invalid length")
  const out = new Uint8Array(len)
  decodeInto(s, out, 0)
  return out
}

export default { decode, decodeInto, decodeLength }
