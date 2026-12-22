A byte size: a number and B, KiB, MiB or GiB, stored in bytes.

**In ixway:** `lib/ixway_web/components/controls.ex#size`. The same `join` as `DurationInput`, with binary units.

## Usage

- Opens on the largest unit that states the value exactly: 33554432 reads "32 MiB"; 1000 reads "1000 B".
- Posts the unit as `name_unit`; `submitted_value/3` stores whole bytes.
- A zero that means "off" gets a switch ("No floor"), never a bare 0.

## LiveView

```heex
<Controls.size id="value-gateway-max_body_bytes" name="setting[value]" value={@setting.value} />
```
