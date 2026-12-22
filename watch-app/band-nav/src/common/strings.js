/**
 * strings.js: UI strings of the navigation page in two languages (en = default, vi).
 *
 * Why not Vela i18n ($t + src/i18n/*.json): the official docs page (guide/framework/other/i18n.html) has no "support details"
 * for Band 10, shows $t only in text content (not in attribute bindings), and most strings here are computed in script
 * (ternaries, banners, state texts). A plain table is predictable on every runtime and also lets the iPhone choose the language.
 *
 * Language selection: LANG_DEFAULT, overridden by the iPhone with `lang` ("en" | "vi") in a `cfg` message
 * (docs/nav-protocol.md), which the iPhone derives from its own language.
 * The Vietnamese table is the only place where Vietnamese lives in the quick app (the export script skips the vi-begin..vi-end block).
 * Do NOT use font-weight: bold with these strings (the band's bold font lacks Vietnamese letters).
 */
export const LANG_DEFAULT = "en"

const EN = {
  connected: "● Connected",
  disconnected: "● Disconnected",
  then: "Then",
  waitMap: "Waiting for map…",
  arrived: "Arrived",
  stop: "Stop",
  stopArmed: "Tap again to stop",
  tapAgain: "Tap again",
  exit: "Exit",
  posLost: "position lost",
  signalLost: "iPhone signal lost",
  waitTitle: "Not navigating",
  waitHint: "Open Band Nav Test on the iPhone and choose a destination",
  routing: "Finding route...",
  reroute: "Rerouting...",
  nogps: "iPhone has no GPS",
  continueOn: "Continue on ",
  decimal: "."
}

// vi-begin
const VI = {
  connected: "● Đã kết nối",
  disconnected: "● Mất kết nối",
  then: "Sau đó",
  waitMap: "Đang chờ bản đồ…",
  arrived: "Đã tới nơi",
  stop: "Dừng",
  stopArmed: "Chạm lần nữa để dừng",
  tapAgain: "Chạm lại",
  exit: "Thoát",
  posLost: "mất vị trí",
  signalLost: "Mất tín hiệu iPhone",
  waitTitle: "Chưa dẫn đường",
  waitHint: "Mở Band Nav Test trên iPhone, chọn điểm đến",
  routing: "Đang tìm đường...",
  reroute: "Đang tìm lại đường...",
  nogps: "iPhone mất GPS",
  continueOn: "Đi tiếp ",
  decimal: ","
}
// vi-end

const TABLES = { en: EN, vi: VI }
let lang = LANG_DEFAULT

/** Sets the language ("en" | "vi"); returns true if it changed. Unknown values are ignored. */
export function setLang(l) {
  if (typeof l !== "string" || !TABLES[l] || l === lang) return false
  lang = l
  return true
}

export function getLang() {
  return lang
}

/** The string table of the current language (missing keys fall back to English). */
export function strings() {
  const t = TABLES[lang]
  const out = {}
  for (const k in EN) out[k] = t[k] !== undefined ? t[k] : EN[k]
  return out
}
