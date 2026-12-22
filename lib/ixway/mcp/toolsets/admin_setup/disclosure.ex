defmodule Ixway.MCP.Toolsets.AdminSetup.Disclosure do
  @moduledoc """
  The last pass over every admin tool result (ADR-0281 decision 6).

  Each reader already leaves secrets out: a credential is reported as set or
  not, a URL as its host. This pass is the backstop for whatever a reader
  copies from a free-text field (a label, a row's sentence, a doc section):

    * a string in which `Ixway.Security.Redact` finds a structured secret
      (a JWT, an API key, a bearer token, a long hex or base64 run, which is
      what a token hash looks like) or an Ixway credential (`ixk_`, `ixa_`,
      `ixm_`) is withheld whole when it is short, and scrubbed when it is
      long text;
    * a URL loses its userinfo, query and fragment.

  Then the encoded result must fit `max_bytes/0`; a reader pages to stay
  under it, and a result that still does not fit is refused, never cut.
  """

  alias Ixway.Security.Redact

  @max_bytes 40_000
  @withheld "[withheld]"
  @secret_classes [:jwt, :api_key, :bearer, :hex_token, :base64_token]
  @ixway_credential ~r/\bix[kam]_[A-Za-z0-9_-]{8,}/
  # Below this a string is a value (a label, an id), and a secret in it
  # makes the whole value one. Above it, it is prose, which is scrubbed.
  @prose_bytes 200

  @doc "Largest encoded result a tool returns."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The placeholder a withheld value is replaced by."
  @spec withheld() :: String.t()
  def withheld, do: @withheld

  @doc "The result with every string checked, or an error when it is too large."
  @spec finish(result :: map()) :: {:ok, map()} | {:error, String.t()}
  def finish(result) when is_map(result) do
    clean = walk(result)

    if byte_size(Jason.encode!(clean)) <= @max_bytes,
      do: {:ok, clean},
      else:
        {:error,
         "The result is larger than #{div(@max_bytes, 1000)} KB. Ask for fewer rows with limit."}
  end

  @doc "Whether `result` encodes within `max_bytes/0`, before the final pass."
  @spec fits?(result :: term()) :: boolean()
  def fits?(result), do: byte_size(Jason.encode!(result)) <= @max_bytes

  defp walk(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp walk(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)
  defp walk(%Date{} = date), do: Date.to_iso8601(date)
  defp walk(%Decimal{} = decimal), do: Decimal.to_string(decimal, :normal)
  defp walk(%{__struct__: _} = struct), do: struct |> Map.from_struct() |> walk()

  defp walk(%{} = map),
    do: Map.new(map, fn {key, value} -> {to_string(key), walk(value)} end)

  defp walk(list) when is_list(list), do: Enum.map(list, &walk/1)
  defp walk(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> walk()
  defp walk(text) when is_binary(text), do: text |> url() |> secret()
  defp walk(value) when is_boolean(value) or is_nil(value) or is_number(value), do: value
  defp walk(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp secret(text) do
    {scrubbed, counts} = Redact.redact(text)
    found? = Enum.any?(@secret_classes, &Map.has_key?(counts, &1))
    ixway? = Regex.match?(@ixway_credential, text)

    cond do
      not found? and not ixway? -> text
      byte_size(text) <= @prose_bytes -> @withheld
      true -> Regex.replace(@ixway_credential, scrubbed, @withheld)
    end
  end

  defp url(text) do
    case URI.parse(text) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if uri.userinfo || uri.query || uri.fragment,
          do: URI.to_string(%URI{scheme: scheme, host: host, port: uri.port, path: uri.path}),
          else: text

      _not_a_url ->
        text
    end
  end
end
