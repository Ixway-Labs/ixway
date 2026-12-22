import assert from "node:assert/strict"
import {test} from "node:test"
import {readout, rescaled, stepped} from "./controls.js"

test("the stepper moves by its increment and stays inside the bounds", () => {
  assert.equal(stepped("10", {direction: 1, increment: "1", min: "1", max: "1440"}), "11")
  assert.equal(stepped("1", {direction: -1, increment: "1", min: "1", max: null}), "1")
  assert.equal(stepped("1440", {direction: 1, increment: "1", min: "1", max: "1440"}), "1440")
  assert.equal(stepped("", {direction: 1, increment: "8", min: "8", max: null}), "16")
  assert.equal(stepped("0.2", {direction: 1, increment: "0.1", min: "0", max: "1"}), "0.3")
  assert.equal(stepped("0.95", {direction: 1, increment: "0.01", min: "0", max: "1"}), "0.96")
})


test("a larger unit divides the base bounds and allows a fractional amount", () => {
  assert.deepEqual(rescaled({baseMin: "1", baseMax: "1440", factor: "60"}), {
    min: "0.0167",
    max: "24",
    step: "any",
  })
  assert.deepEqual(rescaled({baseMin: "1", baseMax: "1440", factor: "1"}), {
    min: "1",
    max: "1440",
    step: "1",
  })
  assert.deepEqual(rescaled({baseMin: "1", baseMax: undefined, factor: "1024"}), {
    min: "0.001",
    max: "",
    step: "any",
  })
})


test("a slider reads out its value as a decimal or a percentage", () => {
  assert.equal(readout("0.5", "decimal"), "0.50")
  assert.equal(readout("0.955", "percent"), "96%")
  assert.equal(readout("x", "decimal"), "")
})
