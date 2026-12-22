// Remembers the user's TEXT/MAP choice with @system.storage (get/set with Strings; an empty value = delete).
// The docs page https://iot.mi.com/vela/quickapp/en/features/data/storage.html has NO "support details" for Band 10,
// so it is called in a try-and-record style (try/catch + fail), the latest result is shown on the debug page; on error only the "memory" is lost, the app keeps working.
import storage from "@system.storage"

const KEY = "view"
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

/** cb("map" | "text" | "") — "" means no choice yet (or a read error). */
export function loadView(cb) {
  try {
    storage.get({
      key: KEY,
      default: "",
      success: (data) => {
        const v = data === "map" || data === "text" ? data : ""
        info = "saved choice: read '" + v + "' OK"
        cb(v)
      },
      fail: (data, code) => {
        info = "saved choice: read error " + describe(data, code)
        cb("")
      }
    })
  } catch (e) {
    info = "saved choice: read exception " + String(e)
    cb("")
  }
}

export function saveView(v) {
  try {
    storage.set({
      key: KEY,
      value: v,
      success: () => {
        info = "saved choice: wrote '" + v + "' OK"
      },
      fail: (data, code) => {
        info = "saved choice: write error " + describe(data, code)
      }
    })
  } catch (e) {
    info = "saved choice: write exception " + String(e)
  }
}

export function getViewPrefInfo() {
  return info
}
