/**
 * imgrecv.js: receives the test map image from the iPhone (LAB, not yet wired into the navigation page).
 * Protocol: docs/nav-protocol.md, section "img (experimental)".
 *
 *   iPhone -> band: {t:"img", v:1, id, n, i, fmt:"jpg"|"png", w, h, d:"<base64>"}
 *   band -> iPhone: {t:"imgack", id, i} after EVERY chunk (unless the message has p:1, see below); {t:"imgok", id, ms, bytes} when the file is written;
 *                   {t:"imgerr", id, step:"decode"|"write"|"show", code, msg}
 *
 * A message with p:1 (pipeline, navigation page): the iPhone sends every chunk back to back over reliable L1, does NOT wait for a per-chunk imgack, so we only reply imgok/imgerr
 * (old frame: one imgerr stale; a finished frame that the iPhone resends: resend imgok on the last chunk). Without p the old behaviour is kept (image lab).
 * A message with stress ("U"|"R"|"S"|"N"|"N0"|"N1"|"N2") + sn (frame number): the "Stress test" lab, only copied into info.stress / info.sn for the debug page. N0/N1/N2 specifically change what finish() does: N0 = drop the string, no base64 decode, no file write;
 * N1 = decode base64 to a Uint8Array then drop it, no file write; N2 = as normal but overwrite one fixed name (nameFor returns "stress"), no delete.
 * When a frame is done, info.finished = id (also for N0/N1 which have no uri). opts.okExtra(c) (if present) returns an object merged into the imgok message (the debug page adds files/fbytes).
 *
 * How it works: collect chunks by id (a new id arriving drops the old id's state), ack each chunk immediately (a duplicate chunk is also acked again),
 * when all chunks are in, decode base64 -> Uint8Array -> @system.file writeArrayBuffer into internal://files/map_<id>.<fmt>.
 * SHOWING the image is the page's job (it needs an <image> tag); this module only reports through onChange(info) and receives the show result through
 * shown(...) / showFailed(...).
 *
 * The map background image carries an ANCHOR in EVERY chunk (prompt 37): clat, clng, rx, ry, brg, mpp. We read it from the first chunk that has all six fields and put it into
 * info.anchor = { clat, clng, rx, ry, brg, mpp } (null if the image has none: lab image, older iPhone build). The nav page applies the anchor only once that image HAS BEEN SHOWN.
 *
 * Used by the navigation page (message use="map"): opts.nameFor(c) picks the file name (map: map_<id>, ONE NAME PER FRAME because Band 10 caches images by URI; null = busy, drop the frame: reply imgerr step write code -1 msg busy
 * so the iPhone waits for the next frame); opts.monotonic: an id smaller than the last received id is only acked, not accepted (old frame).
 *
 * APIs used: @system.file (feature "system.file"): writeArrayBuffer({uri, buffer: Uint8Array}), delete({uri}).
 * Docs page: https://iot.mi.com/vela/quickapp/en/features/data/file.html (the page has no "support details" section for Band 10,
 * so whether it works on Band 10 is exactly what this LAB tests).
 */
import file from "@system.file"
import { decodeInto, decodeLength } from "./base64.js"

const DIR_FILES = "internal://files/"
const DIR_CACHE = "internal://cache/"

function errText(data, code) {
  let d
  try {
    d = typeof data === "string" ? data : JSON.stringify(data)
  } catch (e) {
    d = String(data)
  }
  return "code " + code + ": " + d
}

export function createReceiver(opts) {
  const send = opts.send
  const onChange = opts.onChange || function () {}
  let lastStartedId = -1 // largest id that started receiving (for opts.monotonic)

  // state of the image being received / just received
  let cur = null // { id, n, fmt, w, h, parts: [], got, bytesB64, t0 }
  let lastDoneId = -1
  const info = {
    id: -1, fmt: "", w: 0, h: 0, n: 0, got: 0,
    decodeMs: -1, writeMs: -1, totalMs: -1, bytes: -1,
    uri: "", where: "", phase: "none yet", err: "", stress: "", sn: 0, finished: -1, anchor: null
  }
  let buffer = null // keeps the Uint8Array to write it again into cache if files cannot be shown
  const oldUris = [] // files of the previous image, deleted after the new image is shown

  function emit() {
    onChange(info)
  }

  function reply(obj) {
    send(obj, function (r) {
      if (!r.ok) console.log("imgrecv send " + obj.t + " error " + JSON.stringify(r))
    })
  }

  function fail(step, code, msg) {
    info.phase = "error " + step
    info.err = step + ": " + msg
    emit()
    reply({ t: "imgerr", id: info.id, step: step, code: code, msg: String(msg).slice(0, 80) })
  }

  function startImage(m) {
    lastStartedId = m.id
    cur = { id: m.id, n: m.n, fmt: m.fmt, w: m.w, h: m.h, parts: [], got: 0, bytesB64: 0, t0: Date.now(), p: m.p === 1, stress: typeof m.stress === "string" ? m.stress : "", sn: typeof m.sn === "number" ? m.sn : 0 }
    for (let k = 0; k < m.n; k++) cur.parts.push(null)
    info.id = m.id
    info.fmt = m.fmt
    info.w = m.w
    info.h = m.h
    info.n = m.n
    info.stress = cur.stress
    info.sn = cur.sn
    info.finished = -1
    info.got = 0
    info.decodeMs = -1
    info.writeMs = -1
    info.totalMs = -1
    info.bytes = -1
    info.uri = ""
    info.where = ""
    info.err = ""
    info.anchor = null
    info.phase = "receiving"
    buffer = null
  }

  // Reads the anchor from a chunk (taken only once per image). It is accepted only with all six valid numeric fields (mpp > 0).
  function readAnchor(m) {
    if (info.anchor) return
    if (typeof m.clat !== "number" || typeof m.clng !== "number" || typeof m.rx !== "number" || typeof m.ry !== "number" || typeof m.brg !== "number" || typeof m.mpp !== "number") return
    if (!(m.mpp > 0)) return
    info.anchor = { clat: m.clat, clng: m.clng, rx: m.rx, ry: m.ry, brg: m.brg, mpp: m.mpp }
  }

  // imgok, may carry fields added by the page (opts.okExtra) — Stress test lab
  function replyOk(c, total) {
    const ok = { t: "imgok", id: c.id, ms: info.totalMs, bytes: total }
    const ex = opts.okExtra ? opts.okExtra(c) : null
    if (ex) for (const k in ex) ok[k] = ex[k]
    reply(ok)
  }

  // N0: all chunks are in but NO base64 decode, NO file write: only compute the byte length (arithmetic on the string length) then drop the string.
  function finishNoDecode(c) {
    let total = 0
    for (let k = 0; k < c.n; k++) {
      const len = decodeLength(c.parts[k])
      if (len > 0) total += len
    }
    c.parts = null
    buffer = null
    info.bytes = total
    info.decodeMs = 0
    info.writeMs = 0
    info.totalMs = Date.now() - c.t0
    info.where = "none"
    info.phase = "all chunks in, string dropped (N0)"
    lastDoneId = c.id
    info.finished = c.id
    emit()
    replyOk(c, total)
  }

  function finish() {
    const c = cur
    const base = opts.nameFor ? opts.nameFor(c) : "map_" + c.id
    if (!base) return fail("write", -1, "busy") // the page has not finished with the image slot: drop this frame
    if (c.stress === "N0") return finishNoDecode(c)
    // 1) decode base64
    const t1 = Date.now()
    let total = 0
    for (let k = 0; k < c.n; k++) {
      const len = decodeLength(c.parts[k])
      if (len < 0) return fail("decode", 1, "chunk " + k + " has an invalid base64 length")
      total += len
    }
    let out
    try {
      out = new Uint8Array(total)
      let off = 0
      for (let k = 0; k < c.n; k++) off = decodeInto(c.parts[k], out, off)
    } catch (e) {
      return fail("decode", 2, e && e.message ? e.message : e)
    }
    info.decodeMs = Date.now() - t1
    info.bytes = total
    c.parts = null // release the base64 string memory
    if (c.stress === "N1") {
      // decoded and dropped: keep no buffer, write no file
      out = null
      buffer = null
      info.writeMs = 0
      info.totalMs = Date.now() - c.t0
      info.where = "none"
      info.phase = "base64 decoded, dropped (N1)"
      lastDoneId = c.id
      info.finished = c.id
      emit()
      replyOk(c, total)
      return
    }
    buffer = out
    // 2) ghi file
    info.phase = "writing file"
    emit()
    const uri = DIR_FILES + base + "." + c.fmt
    const t2 = Date.now()
    file.writeArrayBuffer({
      uri: uri,
      buffer: out,
      success: function () {
        info.writeMs = Date.now() - t2
        info.totalMs = Date.now() - c.t0
        info.uri = uri
        info.where = "files"
        info.phase = "written, showing"
        lastDoneId = c.id
        info.finished = c.id
        emit()
        replyOk(c, total)
      },
      fail: function (data, code) {
        fail("write", code === undefined && data && typeof data === "object" ? data.code : code, errText(data, code))
      }
    })
  }

  /** Returns true if m is an image message (handled), false otherwise. */
  function handle(m) {
    if (!m || m.t !== "img") return false
    if (typeof m.id !== "number" || typeof m.n !== "number" || typeof m.i !== "number" || typeof m.d !== "string" || m.n < 1 || m.i < 0 || m.i >= m.n) {
      console.log("imgrecv: malformed img message")
      return true
    }
    const pipe = m.p === 1
    if (opts.monotonic && m.id < lastStartedId) {
      // frame older than the one already received: not accepted. Old behaviour: ack so the iPhone does not wait; pipeline: report one imgerr stale (on chunk 0)
      if (!pipe) reply({ t: "imgack", id: m.id, i: m.i })
      else if (m.i === 0) reply({ t: "imgerr", id: m.id, step: "write", code: -2, msg: "stale" })
      return true
    }
    if (m.id === lastDoneId && (!cur || cur.id !== m.id || !cur.parts)) {
      // the iPhone resends a chunk after we are done. Old behaviour: only ack; pipeline: resend imgok (on the last chunk) because the iPhone only waits for imgok
      if (!pipe) reply({ t: "imgack", id: m.id, i: m.i })
      else if (m.i === m.n - 1) reply({ t: "imgok", id: m.id, ms: info.totalMs, bytes: info.bytes })
      return true
    }
    if (!cur || cur.id !== m.id) startImage(m)
    readAnchor(m)
    if (cur.parts && cur.parts[m.i] === null) {
      cur.parts[m.i] = m.d
      cur.got += 1
      cur.bytesB64 += m.d.length
      info.got = cur.got
      emit()
    }
    if (!pipe) reply({ t: "imgack", id: m.id, i: m.i }) // ack BEFORE decoding/writing so the iPhone sends the next chunk early
    if (cur.parts && cur.got === cur.n && info.phase === "receiving") {
      info.phase = "all chunks in"
      finish()
    }
    return true
  }

  function removeOld() {
    while (oldUris.length) {
      const u = oldUris.shift()
      file.delete({ uri: u, fail: function (data, code) { console.log("imgrecv delete " + u + " error " + errText(data, code)) } })
    }
  }

  function nameOf(u) {
    return String(u).substring(String(u).lastIndexOf("/") + 1)
  }

  return {
    handle: handle,
    info: info,

    /** Deletes a file (errors ignored, only logged to the console). */
    remove: function (uri) {
      if (!uri) return
      file.delete({ uri: uri, fail: function (data, code) { console.log("imgrecv delete " + uri + " error " + errText(data, code)) } })
    },

    /**
     * Cleans up every leftover map_*.jpg|png in internal://files/ (file.list then delete), except the uris in `keep` (compared by file name).
     * list/delete errors are only logged to the console. API: file.list -> success({fileList:[{uri, lastModifiedTime, length}]}).
     */
    sweep: function (keep) {
      const keepNames = {}
      for (let k = 0; k < keep.length; k++) if (keep[k]) keepNames[nameOf(keep[k])] = true
      file.list({
        uri: DIR_FILES,
        success: function (data) {
          const list = data && data.fileList ? data.fileList : []
          let n = 0
          for (let k = 0; k < list.length; k++) {
            const u = list[k] && list[k].uri ? String(list[k].uri) : ""
            const name = nameOf(u)
            if (name.indexOf("map_") !== 0 || keepNames[name]) continue
            file.delete({ uri: u.indexOf("://") >= 0 ? u : DIR_FILES + u, fail: function (d, c) { console.log("imgrecv cleanup " + name + " error " + errText(d, c)) } })
            n++
          }
          if (n > 0) console.log("imgrecv cleanup " + n + " map_* files")
        },
        fail: function (data, code) {
          console.log("imgrecv list error " + errText(data, code))
        }
      })
    },

    /** The page reports that the image is shown (the complete event or, if the runtime has none, src was assigned). */
    shown: function (note) {
      info.phase = "shown (" + info.where + ")" + (note ? " " + note : "")
      emit()
      // delete the files of earlier ids (keep only the id being shown)
      removeOld()
    },

    /** Remembers a file to delete after the next image is shown (debug page). */
    rememberForDelete: function (uri) {
      oldUris.push(uri)
    },

    /**
     * The page reports an <image> error. First time (where=files): try internal://cache/ with the same data, calls cb(newUri).
     * Second time (where=cache): reports imgerr step show, cb(null).
     */
    showFailed: function (cb) {
      if (info.where === "files" && buffer) {
        const prev = info.uri
        const uri = DIR_CACHE + "map_" + info.id + "." + info.fmt
        info.phase = "files failed, trying cache"
        emit()
        file.writeArrayBuffer({
          uri: uri,
          buffer: buffer,
          success: function () {
            oldUris.push(prev)
            info.uri = uri
            info.where = "cache"
            info.phase = "written to cache, showing"
            emit()
            cb(uri)
          },
          fail: function (data, code) {
            fail("write", code, "cache " + errText(data, code))
            cb(null)
          }
        })
      } else {
        fail("show", 0, "<image> reported error (" + info.where + " " + info.fmt + ")")
        cb(null)
      }
    }
  }
}
