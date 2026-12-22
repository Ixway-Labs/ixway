defmodule Ixway.RedactLegacyOracle do
  # Frozen copy of the earlier detector implementation. Deliberately
  # independent of production detector definitions: optimization must
  # preserve bytes/counts.
  @moduledoc false

  @version "ixway.intel-redact.v2"

  @typedoc "Counts of replaced matches, keyed by detector class."
  @type counts :: %{optional(atom()) => pos_integer()}

  # Order is part of the contract: secrets before emails (a JWT can contain
  # `.`-separated segments an email pattern would tear apart), emails before
  # phones (an address can contain digit runs), addresses before bare digit
  # classes. Placeholders contain no digits and no `@`, so nothing matches
  # inside a replacement.
  @detectors [
    {:jwt, ~r/\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}/},
    {:api_key, ~r/\b(?:sk|pk|rk)-(?:[A-Za-z0-9_-]+-)*[A-Za-z0-9_-]{16,}/},
    {:api_key, ~r/\bgh[pousr]_[A-Za-z0-9]{20,}\b/},
    {:api_key, ~r/\bAKIA[0-9A-Z]{16}\b/},
    {:api_key, ~r/\bxox[baprs]-[A-Za-z0-9-]{10,}/},
    {:bearer, ~r/\bBearer\s+[A-Za-z0-9._~+\/=-]{16,}/i},
    {:email, ~r/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/},
    {:ipv6, ~r/\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b/},
    # RFC 5952 `::` compression is the form addresses are actually written
    # in (`fe80::1`, `2001:db8::8a2e`), and the uncompressed pattern above
    # cannot match it — its groups are all `colon-separated`, never
    # `colon-colon`. The lookbehind is what keeps this off Elixir's own
    # `x::8` bitstring syntax: a word character before the pair refuses the
    # match, and a bare `::` with no hex after it is not an address.
    {:ipv6, ~r/(?<![\w:])(?:[0-9A-Fa-f]{1,4}:){1,7}(?::[0-9A-Fa-f]{1,4}){1,7}(?![\w:])/},
    {:ipv6, ~r/(?<![\w:.])::(?:[0-9A-Fa-f]{1,4})(?::[0-9A-Fa-f]{1,4}){0,6}(?![\w:])/},
    {:ipv4, ~r/\b(?:\d{1,3}\.){3}\d{1,3}\b/},
    {:ssn, ~r/\b\d{3}-\d{2}-\d{4}\b/},
    {:card, ~r/\b(?:\d[ -]?){13,19}\b/},
    {:iban, ~r/\b[A-Z]{2}\d{2}[A-Z0-9]{11,30}\b/},
    # E.164 (`+14155550123`) carries no separators at all, so the separated
    # pattern below cannot see it — and a `+` followed by 10–15 digits is
    # unambiguous enough to take on sight.
    {:phone, ~r/(?<![\w+])\+\d{10,15}(?!\d)/},
    {:phone,
     ~r/(?<!\w)(?:\+?\d{1,3}[ .-]?)?(?:\(\d{1,4}\)[ .-]?)?\d{2,4}[ .-]\d{3,8}(?:[ .-]\d{2,4}){0,2}(?!\w)/},
    {:uuid, ~r/\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b/},
    {:hex_token, ~r/\b[0-9a-fA-F]{32,}\b/},
    {:base64_token, ~r/\b[A-Za-z0-9+\/]{40,}={0,2}(?![\w+\/])/},
    {:home_path, ~r{(?:/home|/Users)/[A-Za-z0-9._-]+}}
  ]

  @doc """
  Redacts every detected PII span, returning the scrubbed text and the count
  of replacements per class.

  Pure and deterministic: same input, same output. Idempotent: placeholders
  contain nothing any detector matches.
  """
  @spec redact(text :: String.t()) :: {String.t(), counts()}
  def redact(text) when is_binary(text) do
    Enum.reduce(@detectors, {text, %{}}, fn {class, pattern}, {acc, counts} ->
      case replace_counted(acc, pattern, class) do
        {replaced, 0} -> {replaced, counts}
        {replaced, n} -> {replaced, Map.update(counts, class, n, &(&1 + n))}
      end
    end)
  end

  @doc "The scrubbed text alone, when the counts don't matter."
  @spec scrub(text :: String.t()) :: String.t()
  def scrub(text) when is_binary(text) do
    text |> redact() |> elem(0)
  end

  @doc """
  The detector-set version. Part of the fingerprint pipeline version
  (`Ixway.Intel.Fingerprint`), which is part of every fingerprint's identity.
  """
  @spec version() :: String.t()
  def version, do: @version

  defp replace_counted(text, pattern, class) do
    counter = :counters.new(1, [])

    replaced =
      Regex.replace(pattern, text, fn match ->
        if verified?(class, match) do
          :counters.add(counter, 1, 1)
          placeholder(class)
        else
          match
        end
      end)

    {replaced, :counters.get(counter, 1)}
  end

  defp placeholder(class), do: "[PII:" <> Atom.to_string(class) <> "]"

  # Candidate verifiers for the patterns that would otherwise eat prose.
  # A rejected candidate passes through unchanged — under-matching here is
  # caught by the corpus test, over-matching would quietly hollow out the
  # embeddings.
  defp verified?(:phone, match) do
    digits = digit_count(match)
    digits >= 9 and digits <= 15
  end

  # The pattern is greedy, so a card adjacent to another number arrives here
  # as one over-long candidate that fails Luhn as a whole — and a declined
  # candidate is never re-scanned. Recall wins: if any 13–19 digit window
  # inside the candidate is Luhn-valid, the whole span goes.
  defp verified?(:card, match) do
    digits = for <<c <- match>>, c in ?0..?9, do: c - ?0
    count = length(digits)

    count >= 13 and count <= 21 and
      Enum.any?(13..min(count, 19), fn window ->
        digits
        |> Enum.chunk_every(window, 1, :discard)
        |> Enum.any?(&luhn_valid?/1)
      end)
  end

  defp verified?(:ipv4, match) do
    match
    |> String.split(".")
    |> Enum.all?(fn octet ->
      case Integer.parse(octet) do
        {value, ""} -> value <= 255
        _other -> false
      end
    end)
  end

  defp verified?(_class, _match), do: true

  defp digit_count(string) do
    for(<<c <- string>>, c in ?0..?9, reduce: 0) do
      acc -> acc + 1
    end
  end

  defp luhn_valid?(digits) do
    digits
    |> Enum.reverse()
    |> Enum.with_index()
    |> Enum.reduce(0, fn
      {digit, index}, sum when rem(index, 2) == 1 ->
        doubled = digit * 2
        sum + if doubled > 9, do: doubled - 9, else: doubled

      {digit, _index}, sum ->
        sum + digit
    end)
    |> rem(10) == 0
  end
end
