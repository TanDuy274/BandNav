// "Stress test" lab (debug page): remembers the last frame shown/written using @system.storage, so that AFTER THE BAND RESTARTS BY ITSELF
// the debug page still shows "Last run: type X stopped at frame N". Key "stress_last", the value is a JSON string {mode, n, t}.
// The docs page https://iot.mi.com/vela/quickapp/en/features/data/storage.html has NO "support details" for Band 10,
// so it is called in a try-and-record style (try/catch + fail): on error only the "memory" is lost, the test itself is not affected.
import storage from "@system.storage"

const KEY = "stress_last"
let info = "not called yet"

function describe(data, code) {
  let c = code
  if (c === undefined && data && typeof data === "object") c = data.code
  let d
  try {
    d = typeof data === "string" ? data : JSON.stringify(data)
  } catch (e) {
    d = String(data)
  }
  return c + " " + d
}

/** Writes {mode, n, t, files, bytes}. Called after each finished frame; files/bytes = number of files and total bytes in internal://files/ at the latest file.list (-1 if not measured yet). */
export function saveStress(mode, n, files, bytes) {
  try {
    storage.set({
      key: KEY,
      value: JSON.stringify({ mode: mode, n: n, t: Date.now(), files: typeof files === "number" ? files : -1, bytes: typeof bytes === "number" ? bytes : -1 }),
      success: () => {
        info = "stress_last: ghi " + mode + " #" + n + " OK"
      },
      fail: (data, code) => {
        info = "stress_last: write error " + describe(data, code)
      }
    })
  } catch (e) {
    info = "stress_last: write exception " + String(e)
  }
}

/** cb(null | {mode, n, t, files, bytes}) — files/bytes = -1 if not available */
export function loadStress(cb) {
  try {
    storage.get({
      key: KEY,
      default: "",
      success: (data) => {
        let v = null
        try {
          const o = typeof data === "string" && data ? JSON.parse(data) : null
          if (o && typeof o.mode === "string" && typeof o.n === "number") {
            v = o
            if (typeof v.files !== "number") v.files = -1
            if (typeof v.bytes !== "number") v.bytes = -1
          }
        } catch (e) {
          v = null
        }
        info = "stress_last: read " + (v ? v.mode + " #" + v.n : "(empty)") + " OK"
        cb(v)
      },
      fail: (data, code) => {
        info = "stress_last: read error " + describe(data, code)
        cb(null)
      }
    })
  } catch (e) {
    info = "stress_last: read exception " + String(e)
    cb(null)
  }
}

export function getStressInfo() {
  return info
}
