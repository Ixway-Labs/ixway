defmodule Ixway.Observe.Redactor.Names do
  @moduledoc """
  Which object keys, schema names and query parameter names an export keeps.

  Parsers need field names, so a name that reads like one stays. The rule is
  about shape only: a name somebody chose, such as `alex_sample`, reads like a
  field name and is kept. A secret or an identifier used as a name does not:

    * a known credential prefix followed by at least 12 more characters;
    * a UUID, with hyphens or underscores;
    * an unbroken run of 12 or more letters and digits that has both, or of
      seven or more digits. Runs end at `_`, `-` and `$`, so
      `ephemeral_5m_input_tokens` is a field name;
    * 20 or more characters that mix lower case, upper case and at least
      three digits.
  """

  @doc "Whether an object key reads like a field name and isn't shaped like a secret."
  @spec field?(name :: String.t()) :: boolean()
  def field?(name),
    do: name == "" or (name =~ ~r/\A[A-Za-z_$][A-Za-z0-9_$-]{0,63}\z/ and not secret?(name))

  @doc "Whether a name is shaped like a credential, a UUID or another opaque identifier."
  @spec secret?(name :: String.t()) :: boolean()
  def secret?(name) do
    name =~
      ~r/(?:\A|[^A-Za-z0-9])(?:(?:sk|pk|rk|xox[a-z]|glpat)[-_]|gh[a-z]_|github_pat_|hf_|npm_|whsec_|ix[kt]_|AKIA|ASIA|AIza|ya29|eyJ)[A-Za-z0-9._-]{12,}/ or
      name =~ ~r/[0-9a-f]{8}([-_])[0-9a-f]{4}\1[0-9a-f]{4}\1[0-9a-f]{4}\1[0-9a-f]{12}/i or
      name =~ ~r/[0-9]{7,}/ or
      Enum.any?(Regex.scan(~r/[A-Za-z0-9]{12,}/, name), fn [run] -> mixed?(run) end) or
      (byte_size(name) >= 20 and name =~ ~r/[a-z]/ and name =~ ~r/[A-Z]/ and
         length(Regex.scan(~r/[0-9]/, name)) >= 3)
  end

  @doc """
  The names a schema's `$ref` points through, or `:error` if it isn't a local
  JSON pointer (`#`, or `#/` and names) made of letters, digits, `_`, `$`, `.`,
  `-` and the pointer escapes `~0` and `~1`.
  """
  @spec pointer(reference :: term()) :: {:ok, [String.t()]} | :error
  def pointer(reference) when is_binary(reference) do
    if reference =~ ~r/\A#(?:\/(?:[A-Za-z0-9_$.-]|~[01]){1,64})*\z/,
      do: {:ok, reference |> String.split("/") |> tl()},
      else: :error
  end

  def pointer(_other), do: :error

  defp mixed?(run), do: run =~ ~r/[0-9]/ and run =~ ~r/[A-Za-z]/
end
