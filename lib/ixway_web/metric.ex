defmodule IxwayWeb.Metric do
  @moduledoc """
  The shared number formatters: money, unit money, signed money deltas,
  per-million prices, whole counts, throughput and byte sizes, plus compact
  headline values with a separate, unrounded display value. Presentation
  only; never used for accounting.

  Money has one visible rounding rule on every surface: a stat tile and the
  table row under it used to disagree — the same $0.004 read "~$0.01" in the
  tile and "$<0.01" in the table — because the tile rounded upward and the
  table did not. The tile keeps what only it has, the exact amount on hover
  and focus.

  ## Which money function

    * `money/2` — an amount paid, with its dollar sign and sign: `$1,234.50`,
      `<$0.01`, `−$12.30`. `unit: true` is unit money (the cost of one request
      or turn, or a per-request average): `$0.0474`, `<$0.0001`.
    * `signed_money/2` — a delta: `+$1.20`, `−$1.20`.
    * `rate/2` — a price per million tokens: `$0.075 / 1M`.
    * `usd/1` — legacy: digits without the dollar sign, for callers that
      still prepend their own `$`. It cannot place the sign or the bound
      before the `$`, so it renders `$-12.30` and `$<0.01` in those callers.
      New code uses `money/2`; never write `"$" <> money(...)`.

  Every number here groups its integer digits with one implementation
  (`delimit/1` for whole numbers).
  """

  @unknown "—"
  @minus "−"

  @typedoc "A numeric input the formatters accept. A string must parse as a decimal."
  @type amount :: Decimal.t() | number() | String.t()

  @doc """
  A compact headline value (`:text`) and its exact, unrounded reading
  (`:exact`) for the hover.

  `:money` reads as `money/1`, `:unit_money` as `money(value, unit: true)`,
  `:count` scales to `k`, `M`, `B`, `T`.

      iex> IxwayWeb.Metric.display(Decimal.new("-12.34567"), :money)
      %{text: "−$12.35", exact: "−$12.34567"}

      iex> IxwayWeb.Metric.display(Decimal.new("0.047412"), :unit_money)
      %{text: "$0.0474", exact: "$0.047412"}

  """
  @spec display(value :: Decimal.t() | number() | nil, kind :: :count | :money | :unit_money) ::
          map()
  def display(nil, _kind), do: %{text: @unknown, exact: "Not reported"}

  def display(value, :money), do: money_display(value, [])
  def display(value, :unit_money), do: money_display(value, unit: true)

  def display(value, :count) do
    amount = decimal(value)

    {scaled, suffix} =
      scale(amount, [
        {1_000, "k"},
        {1_000_000, "M"},
        {1_000_000_000, "B"},
        {1_000_000_000_000, "T"}
      ])

    text = scaled |> Decimal.round(2) |> Decimal.normalize() |> Decimal.to_string(:normal)
    %{text: text <> suffix, exact: grouped(Decimal.to_string(amount, :normal))}
  end

  defp money_display(value, opts) do
    amount = decimal(value)

    exact =
      sign(amount) <> "$" <> grouped(Decimal.to_string(Decimal.abs(amount), :normal))

    %{text: money(amount, opts), exact: exact}
  end

  @doc """
  An amount of money as every surface renders it: the dollar sign, the
  integer digits grouped, and a true minus (U+2212) before the dollar sign.

  Paid money (`unit: false`, the default) reads to the cent: a session, a
  run and every aggregate. Unit money (`unit: true`) reads to four decimals:
  the cost of one request or one turn, and a per-request average, where
  cents would round most values to `$0.05` or to the bound.

  The rounding never turns a real cost into a free one: an amount that
  rounds to zero but is not zero renders as the bound, `<$0.01` (`<$0.0001`
  in unit mode), or `−<$0.01` for a negative one. Only a measured zero
  renders `$0.00` (`$0.0000`). `nil` — nothing priced or reported — is an em
  dash; an unpriced request is the caller's `UNPRICED`, never `$0.00`.
  A string that is not a number is returned unchanged, without a `$`.

  The result already carries its `$`: never prepend another.

      iex> IxwayWeb.Metric.money(Decimal.new("1234.5"))
      "$1,234.50"

      iex> IxwayWeb.Metric.money(Decimal.new("-12.3"))
      "−$12.30"

      iex> IxwayWeb.Metric.money(Decimal.new("0.004"))
      "<$0.01"

      iex> IxwayWeb.Metric.money(Decimal.new("-0.004"))
      "−<$0.01"

      iex> IxwayWeb.Metric.money(0)
      "$0.00"

      iex> IxwayWeb.Metric.money(nil)
      "—"

      iex> IxwayWeb.Metric.money(Decimal.new("0.047412"), unit: true)
      "$0.0474"

      iex> IxwayWeb.Metric.money(Decimal.new("0.00004"), unit: true)
      "<$0.0001"

      iex> IxwayWeb.Metric.money(0, unit: true)
      "$0.0000"

  """
  @spec money(amount :: amount() | nil, opts :: [unit: boolean()]) :: String.t()
  def money(amount, opts \\ [])
  def money(nil, _opts), do: @unknown

  def money(%Decimal{} = amount, opts) do
    places = places(opts)
    rounded = Decimal.round(amount, places)

    cond do
      Decimal.equal?(amount, 0) ->
        "$" <> fixed(Decimal.new(0), places)

      # Rounding it to zero would read as free.
      Decimal.equal?(rounded, 0) ->
        sign(amount) <> "<$" <> smallest(places)

      true ->
        sign(amount) <> "$" <> (rounded |> Decimal.abs() |> fixed(places))
    end
  end

  def money(amount, opts) when is_number(amount) or is_binary(amount),
    do: with_decimal(amount, &money(&1, opts))

  @doc """
  A money delta: `money/2` with an explicit `+` on a rise and the true minus
  on a fall, for a difference against a baseline, a draft or a previous
  period. A zero delta has no direction and reads `$0.00`. Takes the same
  `unit:` option as `money/2`.

      iex> IxwayWeb.Metric.signed_money(Decimal.new("1.2"))
      "+$1.20"

      iex> IxwayWeb.Metric.signed_money(Decimal.new("-1.2"))
      "−$1.20"

      iex> IxwayWeb.Metric.signed_money(Decimal.new("0.001"))
      "+<$0.01"

      iex> IxwayWeb.Metric.signed_money(0)
      "$0.00"

      iex> IxwayWeb.Metric.signed_money(Decimal.new("-0.0474"), unit: true)
      "−$0.0474"

  """
  @spec signed_money(amount :: amount() | nil, opts :: [unit: boolean()]) :: String.t()
  def signed_money(amount, opts \\ [])
  def signed_money(nil, _opts), do: @unknown

  def signed_money(%Decimal{} = amount, opts) do
    if Decimal.gt?(amount, 0), do: "+" <> money(amount, opts), else: money(amount, opts)
  end

  def signed_money(amount, opts) when is_number(amount) or is_binary(amount),
    do: with_decimal(amount, &signed_money(&1, opts))

  @doc """
  Legacy: a USD amount to the cent, digits grouped, **without** the dollar
  sign, for the callers that still prepend their own `$`.

  An amount under half a cent renders as `<0.01` (or `-<0.01`), only a
  measured zero renders `0.00`, and a negative amount keeps an ASCII
  hyphen. Prepending `$` therefore produces `$<0.01` and `$-12.30`, which
  the money rule replaces with `<$0.01` and `−$12.30`: new code uses
  `money/2`, which places both correctly.
  `IxwayWeb.DashboardMetrics.format_usd/1` is this function.

      iex> IxwayWeb.Metric.usd(Decimal.new("1234.5"))
      "1,234.50"

  """
  @spec usd(amount :: amount()) :: String.t()
  def usd(%Decimal{} = amount) do
    rounded = Decimal.round(amount, 2)

    cond do
      not Decimal.equal?(rounded, 0) -> rounded |> Decimal.to_string(:normal) |> grouped()
      Decimal.equal?(amount, 0) -> "0.00"
      # Sub-half-a-cent. Rounding it to 0.00 would read as free.
      Decimal.negative?(amount) -> "-<0.01"
      true -> "<0.01"
    end
  end

  def usd(amount) when is_integer(amount), do: usd(Decimal.new(amount))
  def usd(amount) when is_float(amount), do: usd(Decimal.from_float(amount))

  def usd(amount) when is_binary(amount) do
    case Decimal.parse(amount) do
      {decimal, ""} -> usd(decimal)
      _other -> amount
    end
  end

  def usd(amount), do: to_string(amount)

  @doc """
  A price per million tokens (or per million calls of a metered tool), with
  its dollar sign and unit: `$0.075 / 1M`.

  A unit price is never rounded to cents. `usd/1`'s rule is for amounts
  paid; applied to a rate it turns $0.075 into `$0.08`, a price nobody
  charges, and a $0.004 rate into nothing. Every digit the source carries is
  kept, trailing zeros are trimmed to no fewer than two decimals, and the
  integer part is grouped. No rate reads as an em dash, never as `$0.00`.

  `unit: false` drops the ` / 1M` for a cell whose column header already
  states it, such as an "In / out · 1M" pair. (This `unit:` is the price's
  unit; `money/2`'s `unit:` selects unit-money precision.)

      iex> IxwayWeb.Metric.rate(Decimal.new("0.075"))
      "$0.075 / 1M"

      iex> IxwayWeb.Metric.rate(Decimal.new("3"))
      "$3.00 / 1M"

      iex> IxwayWeb.Metric.rate(Decimal.new("15.000000"), unit: false)
      "$15.00"

      iex> IxwayWeb.Metric.rate(nil)
      "—"

  """
  @spec rate(rate :: Decimal.t() | number() | String.t() | nil, opts :: [unit: boolean()]) ::
          String.t()
  def rate(rate, opts \\ [])
  def rate(nil, _opts), do: @unknown

  def rate(%Decimal{} = rate, opts) do
    text = "$" <> (rate |> Decimal.normalize() |> Decimal.to_string(:normal) |> two_decimals())
    if Keyword.get(opts, :unit, true), do: text <> " / 1M", else: text
  end

  def rate(rate, opts) when is_integer(rate), do: rate(Decimal.new(rate), opts)
  def rate(rate, opts) when is_float(rate), do: rate(Decimal.from_float(rate), opts)

  def rate(rate, opts) when is_binary(rate) do
    case Decimal.parse(rate) do
      {decimal, ""} -> rate(decimal, opts)
      _other -> rate
    end
  end

  @doc """
  A whole number with its digits grouped: a token count, a request count.

  Tokens and counts are whole numbers, so a float or a `Decimal` is rounded
  to the nearest whole number (half away from zero) before grouping:
  `1234567.0` reads `1,234,567`, and an average of `1234.6` tokens reads
  `1,235`. A figure whose fraction matters is not a count; format it with
  the function for its measure. A negative count keeps an ASCII hyphen.
  `nil` is an em dash; a string is returned unchanged.

  `IxwayWeb.DashboardMetrics.delimit/1` is this function.

      iex> IxwayWeb.Metric.delimit(1_234_567)
      "1,234,567"

      iex> IxwayWeb.Metric.delimit(Decimal.new("1234567.0"))
      "1,234,567"

      iex> IxwayWeb.Metric.delimit(1234.6)
      "1,235"

      iex> IxwayWeb.Metric.delimit(-12_345)
      "-12,345"

      iex> IxwayWeb.Metric.delimit(nil)
      "—"

  """
  @spec delimit(count :: integer() | float() | Decimal.t() | String.t() | nil) :: String.t()
  def delimit(nil), do: @unknown
  def delimit(count) when is_integer(count), do: count |> Integer.to_string() |> group_integer()
  def delimit(count) when is_float(count), do: count |> round() |> delimit()

  def delimit(%Decimal{} = count),
    do: count |> Decimal.round(0, :half_up) |> Decimal.to_integer() |> delimit()

  def delimit(count) when is_binary(count), do: count

  @doc """
  Throughput in tokens per second, to one decimal: `12.3 tok/s`.

  `throughput/1` takes a rate already in tokens per second; `throughput/2`
  takes a token count and the milliseconds they took. `nil`, or a duration
  that is zero, negative or unknown, reads as an em dash (no unit on a
  missing value). A measured zero rate reads `0.0 tok/s`, and a real rate
  that would round to zero reads `<0.1 tok/s`, never a false zero. The
  integer part groups (`1,234.5 tok/s`). Whether a generation window is long
  enough to quote a rate is the caller's policy, decided before calling.
  A string that is not a number is returned unchanged.

  It lives here, not in `IxwayWeb.DurationText`, because it is a count per
  unit of time, not a duration, and shares this module's number handling.

      iex> IxwayWeb.Metric.throughput(12.34)
      "12.3 tok/s"

      iex> IxwayWeb.Metric.throughput(1_234, 2_000)
      "617.0 tok/s"

      iex> IxwayWeb.Metric.throughput(100, 0)
      "—"

      iex> IxwayWeb.Metric.throughput(nil)
      "—"

  """
  @spec throughput(tokens_per_second :: amount() | nil) :: String.t()
  def throughput(nil), do: @unknown

  def throughput(%Decimal{} = per_second) do
    rounded = Decimal.round(per_second, 1)

    text =
      cond do
        Decimal.equal?(per_second, 0) -> "0.0"
        Decimal.equal?(rounded, 0) -> sign(per_second) <> "<0.1"
        true -> sign(per_second) <> (rounded |> Decimal.abs() |> fixed(1))
      end

    text <> " tok/s"
  end

  def throughput(per_second) when is_number(per_second) or is_binary(per_second),
    do: with_decimal(per_second, &throughput/1)

  @doc """
  `tokens` produced over `ms` milliseconds, as `throughput/1` reads it. An
  em dash when either is `nil` or the duration is not positive.

      iex> IxwayWeb.Metric.throughput(Decimal.new("41"), 3_333)
      "12.3 tok/s"

  """
  @spec throughput(tokens :: amount() | nil, ms :: amount() | nil) :: String.t()
  def throughput(nil, _ms), do: @unknown
  def throughput(_tokens, nil), do: @unknown

  def throughput(tokens, ms) do
    with %Decimal{} = tokens <- maybe_decimal(tokens),
         %Decimal{} = ms <- maybe_decimal(ms),
         true <- Decimal.gt?(ms, 0) do
      tokens |> Decimal.mult(1_000) |> Decimal.div(ms) |> throughput()
    else
      _unmeasurable -> @unknown
    end
  end

  @doc """
  A byte size in binary units, the vocabulary `IxwayWeb.Controls.size/1`
  uses: whole bytes under a kibibyte (`512 B`), then one decimal in the
  largest unit that keeps the figure under 1024 (`1.2 KiB`, `3.4 MiB`,
  `2.0 GiB`, `1.0 TiB`). The unit is chosen after rounding, so 1,048,570
  bytes read `1.0 MiB`, never `1024.0 KiB`. `nil` is an em dash; a negative
  size (a delta) takes the true minus; a string that is not a number is
  returned unchanged.

      iex> IxwayWeb.Metric.bytes(512)
      "512 B"

      iex> IxwayWeb.Metric.bytes(1_234)
      "1.2 KiB"

      iex> IxwayWeb.Metric.bytes(3_565_158)
      "3.4 MiB"

      iex> IxwayWeb.Metric.bytes(nil)
      "—"

  """
  @spec bytes(size :: amount() | nil) :: String.t()
  def bytes(nil), do: @unknown

  def bytes(%Decimal{} = size) do
    magnitude = Decimal.abs(size)
    whole = magnitude |> Decimal.round(0, :half_up) |> Decimal.to_integer()

    text =
      if whole < 1024,
        do: delimit(whole) <> " B",
        else: binary_unit(magnitude, 1024, ~w(KiB MiB GiB TiB))

    sign(size) <> text
  end

  def bytes(size) when is_number(size) or is_binary(size), do: with_decimal(size, &bytes/1)

  defp binary_unit(magnitude, divisor, [unit | larger]) do
    rounded = magnitude |> Decimal.div(divisor) |> Decimal.round(1)

    if larger != [] and Decimal.compare(rounded, 1024) != :lt,
      do: binary_unit(magnitude, divisor * 1024, larger),
      else: fixed(rounded, 1) <> " " <> unit
  end

  # Pads, never truncates: "3" -> "3.00", "0.5" -> "0.50", "0.075" stays.
  defp two_decimals(value) do
    case String.split(value, ".", parts: 2) do
      [integer] -> grouped(integer) <> ".00"
      [integer, fraction] -> grouped(integer) <> "." <> String.pad_trailing(fraction, 2, "0")
    end
  end

  defp scale(amount, [{divisor, suffix} | rest]) do
    if Decimal.compare(Decimal.abs(amount), divisor) == :lt do
      {amount, ""}
    else
      scale_larger(amount, divisor, suffix, rest)
    end
  end

  defp scale_larger(amount, divisor, suffix, [{next, next_suffix} | rest]) do
    rounded = amount |> Decimal.div(divisor) |> Decimal.round(2) |> Decimal.abs()

    if Decimal.compare(rounded, 1_000) != :lt,
      do: scale_larger(amount, next, next_suffix, rest),
      else: {Decimal.div(amount, divisor), suffix}
  end

  defp scale_larger(amount, divisor, suffix, []), do: {Decimal.div(amount, divisor), suffix}

  defp places(opts), do: if(Keyword.get(opts, :unit, false), do: 4, else: 2)

  # The smallest amount a precision can show: "0.01", "0.0001".
  defp smallest(places), do: "0." <> String.duplicate("0", places - 1) <> "1"

  defp sign(%Decimal{} = value), do: if(Decimal.negative?(value), do: @minus, else: "")

  # A non-negative Decimal at exactly `places` decimals, integer part grouped.
  defp fixed(%Decimal{} = value, places) do
    value |> Decimal.round(places) |> Decimal.to_string(:normal) |> grouped()
  end

  defp with_decimal(value, fun) do
    case maybe_decimal(value) do
      %Decimal{} = decimal -> fun.(decimal)
      :error -> value
    end
  end

  defp maybe_decimal(%Decimal{} = value), do: value
  defp maybe_decimal(value) when is_integer(value), do: Decimal.new(value)
  defp maybe_decimal(value) when is_float(value), do: Decimal.from_float(value)

  defp maybe_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> decimal
      _other -> :error
    end
  end

  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_float(value), do: Decimal.from_float(value)
  defp decimal(value), do: Decimal.new(value)

  # Groups the integer part of a plain decimal string; the fraction never
  # groups. The one grouping implementation in the web layer.
  defp grouped(value) do
    [integer | fraction] = String.split(value, ".", parts: 2)
    Enum.join([group_integer(integer) | fraction], ".")
  end

  # A leading `-` survives: `\B` is never between the sign and a digit.
  defp group_integer(digits), do: String.replace(digits, ~r/\B(?=(\d{3})+(?!\d))/, ",")
end
