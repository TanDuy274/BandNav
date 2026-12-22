/**
 * bridge.js: wrapper around @system.interconnect shared by all pages.
 *
 * Docs: https://iot.mi.com/vela/quickapp/en/features/network/interconnect.html
 *  - connect.onopen / onmessage / onclose / onerror are just ONE assignable function property each,
 *    so this module keeps a list of listeners (subscribe) so that several pages can use it.
 *  - connect.send({ data: Object }): data is an object, the docs state no maximum size.
 *  - connect.getReadyState: success.status 1 = connected, 2 = disconnected.
 *  - onmessage receives data as a String; here JSON.parse is tried, and if that fails the string is kept as-is.
 *
 * Usage in a page:
 *   import bridge from "../../common/bridge.js"
 *   onInit() { this.off = bridge.subscribe({ onState: s => ..., onMessage: m => ... }) }
 *   onDestroy() { this.off && this.off() }
 */
import interconnect from "@system.interconnect"

export const STATE = {
  UNKNOWN: 0,
  CONNECTED: 1, // matches the status of getReadyState
  DISCONNECTED: 2
}

let connect = null
let state = STATE.UNKNOWN
let lastError = null // { code, data }
let received = 0
const listeners = []

function getConnect() {
  if (!connect) {
    connect = interconnect.instance()
    connect.onopen = () => setState(STATE.CONNECTED)
    connect.onclose = (e) => {
      lastError = e ? { code: e.code, data: e.data } : null
      setState(STATE.DISCONNECTED)
    }
    connect.onerror = (e) => {
      lastError = e ? { code: e.code, data: e.data } : null
      // 1006 = disconnected; other codes (1000, 1001) do not necessarily mean the connection was lost
      if (e && e.code === 1006) setState(STATE.DISCONNECTED)
      emit("onError", lastError)
    }
    connect.onmessage = (res) => {
      received += 1
      // The docs say data is a String; guards against the runtime wrapping it in { data }
      const raw = res && typeof res === "object" && "data" in res ? res.data : res
      emit("onMessage", { raw, json: tryParse(raw), at: Date.now(), count: received })
    }
  }
  return connect
}

function tryParse(raw) {
  if (typeof raw !== "string") return raw
  try {
    return JSON.parse(raw)
  } catch (e) {
    return null
  }
}

function setState(next) {
  if (state === next) return
  state = next
  emit("onState", state)
}

function emit(name, arg) {
  listeners.slice().forEach((l) => {
    if (typeof l[name] === "function") {
      try {
        l[name](arg)
      } catch (e) {
        console.log("bridge listener " + name + " error: " + e)
      }
    }
  })
}

export default {
  STATE,

  /** Subscribes { onState, onMessage, onError }. Returns the unsubscribe function. */
  subscribe(listener) {
    getConnect()
    listeners.push(listener)
    this.refresh()
    return () => {
      const i = listeners.indexOf(listener)
      if (i >= 0) listeners.splice(i, 1)
    }
  },

  /** Asks again for the connection state (getReadyState). */
  refresh() {
    getConnect().getReadyState({
      success: (res) => setState(res && res.status === 1 ? STATE.CONNECTED : STATE.DISCONNECTED),
      fail: (data, code) => {
        lastError = { code, data }
        setState(STATE.DISCONNECTED)
      }
    })
  },

  /**
   * Sends an object to the phone.
   * cb({ ok: true }) or cb({ ok: false, code, data }).
   */
  send(obj, cb) {
    getConnect().send({
      data: obj,
      success: () => cb && cb({ ok: true }),
      fail: (data, code) => cb && cb({ ok: false, code, data })
    })
  },

  getState() {
    return state
  },

  getLastError() {
    return lastError
  },

  getReceivedCount() {
    return received
  }
}
