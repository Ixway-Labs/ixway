import assert from "node:assert/strict"
import {test} from "node:test"
import {formatTimestamp, keepLocalTime, localizeTime, localizeTimes} from "./local_time.js"

test("DST uses the offset at the instant, including the repeated autumn hour", () => {
  const options = {locale: "en-US", timeZone: "America/New_York"}
  assert.match(formatTimestamp("2026-11-01T05:30:00Z", "second", options), /01:30:00 EDT/)
  assert.match(formatTimestamp("2026-11-01T06:30:00Z", "second", options), /01:30:00 EST/)
})

test("local dates can differ from UTC dates and fractional offsets are preserved", () => {
  assert.match(formatTimestamp("2026-01-01T01:00:00Z", "second", {
    locale: "en-US", timeZone: "America/Denver",
  }), /12\/31\/2025, 18:00:00 MST/)
  assert.match(formatTimestamp("2026-01-01T00:00:00Z", "clock", {
    locale: "en-US", timeZone: "Asia/Kathmandu",
  }), /05:45:00/)
  const minute = formatTimestamp("2026-01-01T00:00:59Z", "clock_minute", {
    locale: "en-US", timeZone: "Asia/Kathmandu",
  })
  assert.match(minute, /05:45/)
  assert.doesNotMatch(minute, /05:45:/)
})

test("calendar dates, invalid instants and unavailable zones keep their fallback", () => {
  for (const value of ["2026-01-01", "not-a-date", "2026-13-40T25:00:00Z"]) {
    assert.equal(formatTimestamp(value, "second"), null)
  }
  assert.equal(formatTimestamp("2026-01-01T01:00:00Z", "date"), null)
  assert.equal(formatTimestamp("2026-01-01T01:00:00Z", "second", {timeZone: "Invalid/Zone"}), null)
})

function time(instant, form = "second") {
  return {
    dataset: {localTime: form}, textContent: "UTC fallback", title: "UTC fallback",
    matches: selector => selector === "time[data-local-time][datetime]",
    getAttribute: name => name === "datetime" ? instant : null,
  }
}

test("localization preserves canonical values and handles streamed descendants", () => {
  const element = time("2026-01-01T01:00:00Z")
  localizeTimes({querySelectorAll: () => [element]})
  assert.notEqual(element.textContent, "UTC fallback")
  assert.equal(element.getAttribute("datetime"), "2026-01-01T01:00:00Z")
  assert.match(element.title, /UTC: 2026-01-01T01:00:00Z/)
})

test("LiveView patches reformat a changed instant without restoring UTC text", () => {
  const current = time("2026-01-01T01:00:00Z")
  localizeTime(current)
  const updated = time("2026-01-01T02:00:00Z")
  keepLocalTime(current, updated)
  assert.notEqual(current.textContent, updated.textContent)
  assert.equal(updated.textContent, formatTimestamp(updated.getAttribute("datetime"), "second"))
})

test("unmarked content and malformed values are never rewritten", () => {
  const content = {matches: () => false, textContent: "2026-01-01T01:00:00Z"}
  localizeTime(content)
  assert.equal(content.textContent, "2026-01-01T01:00:00Z")
  const malformed = time("invalid")
  localizeTime(malformed)
  assert.equal(malformed.textContent, "UTC fallback")
  assert.equal(malformed.title, "UTC fallback")
})
