// Only marked presentation values are localized. The datetime attribute stays
// canonical, and neither form values nor captured request text are rewritten.
const forms = {
  second: {year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit"},
  minute: {year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit"},
  short: {month: "short", day: "numeric", hour: "2-digit", minute: "2-digit"},
  clock: {hour: "2-digit", minute: "2-digit", second: "2-digit"},
  // Mirrors `IxwayWeb.TimeText`'s `:clock_minute`.
  clock_minute: {hour: "2-digit", minute: "2-digit"},
}
const formatters = new Map()

export function formatTimestamp(instant, form, {locale, timeZone} = {}) {
  if (!forms[form] || typeof instant !== "string" ||
      !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(instant)) return null

  const at = new Date(instant)
  if (!Number.isFinite(at.getTime())) return null

  try {
    const key = JSON.stringify([locale, timeZone, form])
    if (!formatters.has(key)) {
      if (formatters.size >= 32) formatters.clear()
      formatters.set(key, new Intl.DateTimeFormat(locale, {
        ...forms[form], hourCycle: "h23", timeZoneName: "short", ...(timeZone ? {timeZone} : {}),
      }))
    }
    return formatters.get(key).format(at)
  } catch (_) {
    return null
  }
}

export function localizeTime(element) {
  if (!element?.matches?.("time[data-local-time][datetime]")) return
  const instant = element.getAttribute("datetime")
  const label = formatTimestamp(instant, element.dataset.localTime)
  if (label === null) return
  element.textContent = label
  const full = formatTimestamp(instant, "second")
  element.title = `${full} · UTC: ${instant}`
}

export function localizeTimes(root) {
  localizeTime(root)
  root?.querySelectorAll?.("time[data-local-time][datetime]").forEach(localizeTime)
}

export function keepLocalTime(_from, to) {
  // Format the incoming element before LiveView patches its text and title.
  // A changed canonical instant is reformatted by the same path.
  localizeTime(to)
}

export function refreshLocalTimes(root) {
  formatters.clear()
  localizeTimes(root)
}
