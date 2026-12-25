defmodule Ixway.Observe.Redactor.Names do
  @moduledoc """
  Which object keys, schema names and query parameter names an export keeps.

  Parsers need field names, so a name that reads like one stays: it starts with
  a letter, `_` or `$`, has only letters, digits, `_`, `$` and `-`, and is at
  most 64 characters long. The rule is about shape only, so a name somebody
  chose, such as `alex_sample`, is kept. These shapes are masked:

    * a known credential prefix followed by at least 12 more characters;
    * a UUID, with hyphens or underscores;
    * seven or more digits in total, so `card_4111_1111_1111_1111` too;
    * an unbroken run of 12 or more letters and digits that has a digit and
      doesn't read as words. The same goes for a whole name of 20 or more
      characters with a digit, lower case and upper case.

  To judge the last one, the name is split into digits and camelCase words. A
  piece counts as a word if it has three letters or more, a vowel, and no five
  consonants in a row. The name is masked when words make up less than

    * half of it;
    * 60 % of it, and its pieces average under three characters;
    * 70 % of it, and it has two or more groups of digits.

  So `addressLine1`, `sha256Checksum` and `md5HashOfFile` stay.

  **What this misses.** About one in twelve random identifiers of 16 letters and
  digits stays, and one in seven of 12 lower-case letters and digits. Upper-case
  letters and digits do about the same (8 % kept at 16 characters, 14 % at 12).
  Base32 does worse, because it has fewer digits: 19 % of 16-character ones
  stay, and authenticator secrets look like that. Any identifier without a digit
  stays, and so does one shorter than 12 characters. In the other direction,
  some real names are masked: those made of very short words, such as
  `isUpToDateV2`, or with several numbers, such as `q1Revenue2024`.
  """

  @doc "Whether an object key reads like a field name and isn't shaped like a secret."
  @spec field?(name :: String.t()) :: boolean()
  def field?(name),
    do: name == "" or (name =~ ~r/\A[A-Za-z_$][A-Za-z0-9_$-]{0,63}\z/ and not secret?(name))

  @doc """
  Whether a schema keeps a name. Array positions such as the `0` in
  `#/anyOf/0` are names in a `$ref`, so they stay as well.
  """
  @spec schema?(name :: String.t()) :: boolean()
  def schema?(name), do: field?(name) or name =~ ~r/\A[0-9]{1,3}\z/

  @doc "Whether a name is shaped like a credential, a UUID or another opaque identifier."
  @spec secret?(name :: String.t()) :: boolean()
  def secret?(name) do
    # Most names are short and have no digit, and this runs on every key.
    (byte_size(name) > 12 and credential?(name)) or
      (name =~ ~r/[0-9]/ and opaque?(name))
  end

  @doc """
  The decoded names a schema's `$ref` goes through, or `:error` if it isn't a
  local JSON pointer (`#`, or `#/` and names separated by `/`).
  """
  @spec pointer(reference :: term()) :: {:ok, [String.t()]} | :error
  def pointer(reference) when is_binary(reference) do
    if reference =~ ~r/\A#(?:\/(?:[^~\/]|~[01])*)*\z/,
      do: {:ok, reference |> String.split("/") |> tl() |> Enum.map(&decode/1)},
      else: :error
  end

  def pointer(_other), do: :error

  defp decode(token) do
    unescaped =
      try do
        URI.decode(token)
      rescue
        ArgumentError -> token
      end

    unescaped |> String.replace("~1", "/") |> String.replace("~0", "~")
  end

  defp credential?(name) do
    name =~ ~r/
      (?:\A|[^A-Za-z0-9])
      (?:(?:sk|pk|rk|xox[a-z]|glpat)[-_]|gh[a-z]_|github_pat_|hf_|npm_|whsec_|ix[kt]_|SG[-_.]
        |AKIA|ASIA|AROA|AIDA|AIza|ya29|eyJ)
      [A-Za-z0-9._-]{12,}
    /x
  end

  defp opaque?(name) do
    digits(name) >= 7 or
      name =~ ~r/[0-9a-f]{8}([-_])[0-9a-f]{4}\1[0-9a-f]{4}\1[0-9a-f]{4}\1[0-9a-f]{12}/i or
      ~r/[A-Za-z0-9]{12,}/
      |> Regex.scan(name)
      |> Enum.any?(fn [run] -> digits(run) in 1..(byte_size(run) - 1) and not words?(run) end) or
      (byte_size(name) >= 20 and name =~ ~r/[a-z]/ and name =~ ~r/[A-Z]/ and not words?(name))
  end

  defp digits(name), do: for(<<char <- name>>, char in ?0..?9, reduce: 0, do: (n -> n + 1))

  defp words?(name) do
    pieces = Regex.scan(~r/[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+/, name)
    total = Enum.sum_by(pieces, fn [piece] -> byte_size(piece) end)

    words =
      Enum.sum_by(pieces, fn [piece] -> if word?(piece), do: byte_size(piece), else: 0 end)

    numbers = Enum.count(pieces, fn [piece] -> piece =~ ~r/[0-9]/ end)

    least =
      cond do
        numbers > 1 -> 70
        total < 3 * length(pieces) -> 60
        true -> 50
      end

    100 * words >= least * total
  end

  defp word?(piece) do
    byte_size(piece) >= 3 and piece =~ ~r/[aeiouy]/i and
      not (piece =~ ~r/[bcdfghjklmnpqrstvwxz]{5}/i)
  end
end
