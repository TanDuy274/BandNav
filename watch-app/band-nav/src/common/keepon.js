// Keep the screen on (@system.brightness.setKeepScreenOn). The official docs have no "support details" for Band 10,
// so it is called in a try-and-record style: try/catch + success/fail, the latest result is shown on the debug page.
// Called only when the state CHANGES; on fail the app keeps working normally (fallback: raise the screen timeout in the band settings).
import brightness from "@system.brightness"

let current = false // latest requested keep-on state (default: not kept on)
let info = "not called yet"

function describe(data, code) {
  // The runtime may call fail with a single object -> the code is in data.code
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

export function setKeepOn(on) {
  on = !!on
  if (on === current) return
  current = on
  const word = on ? "on" : "off"
  try {
    brightness.setKeepScreenOn({
      keepScreenOn: on,
      success: () => {
        info = "keep-on: " + word + " OK"
      },
      fail: (data, code) => {
        info = "keep-on: " + word + " error " + describe(data, code)
      }
    })
  } catch (e) {
    info = "keep-on: " + word + " exception " + String(e)
  }
}

export function getKeepOnInfo() {
  return info
}
