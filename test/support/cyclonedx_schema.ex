defmodule Ixway.CycloneDXSchema do
  @moduledoc """
  Validates a document against the official CycloneDX 1.7 JSON schema,
  offline.

  `test/support/fixtures/cyclonedx/` holds the schema and the three schemas
  it references (`spdx`, `jsf-0.82`, `cryptography-defs`), unmodified from
  the CycloneDX specification repository (Apache License 2.0). This module
  is the `JSV.Resolver` that serves them by `$id`, so building the schema
  never reaches the network.

  Formats are validated with JSV's defaults (`date-time`, `iri-reference`
  and the rest). JSV has no `idn-email`, which the schema uses for contact
  addresses; `IdnEmail` supplies a minimal one so the schema builds with
  format checking on. A bill carries no contact address, so it never runs.
  """

  defmodule IdnEmail do
    @moduledoc false
    @behaviour JSV.FormatValidator

    @impl true
    def supported_formats, do: ["idn-email"]

    @impl true
    def applies_to_type?(_format, data), do: is_binary(data)

    @impl true
    def validate_cast("idn-email", data) do
      if String.valid?(data) and
           match?([local, domain] when local != "" and domain != "", String.split(data, "@")),
         do: {:ok, data},
         else: {:error, :invalid_idn_email}
    end
  end

  @behaviour JSV.Resolver

  @dir Path.expand("fixtures/cyclonedx", __DIR__)
  @prefix "http://cyclonedx.org/schema/"
  @key {__MODULE__, :root}

  @doc "`:ok`, or `{:error, error}` with JSV's validation error."
  @spec validate(document :: map()) :: :ok | {:error, term()}
  def validate(document) do
    # Through JSON and back: the schema validates JSON values, not Elixir terms.
    data = document |> Jason.encode!() |> Jason.decode!()

    case JSV.validate(data, root(), cast: false) do
      {:ok, _data} -> :ok
      {:error, error} -> {:error, JSV.normalize_error(error)}
    end
  end

  defp root do
    case :persistent_term.get(@key, nil) do
      nil ->
        root =
          JSV.build!(read!("bom-1.7.schema.json"),
            resolver: [__MODULE__],
            formats: [IdnEmail | JSV.default_format_validator_modules()]
          )

        :persistent_term.put(@key, root)
        root

      root ->
        root
    end
  end

  @impl JSV.Resolver
  def resolve(@prefix <> file, _opts) do
    if file in ~w(bom-1.7.schema.json spdx.schema.json jsf-0.82.schema.json cryptography-defs.schema.json),
      do: {:normal, read!(file)},
      else: {:error, {:not_vendored, file}}
  end

  def resolve(url, _opts), do: {:error, {:not_vendored, url}}

  defp read!(file), do: @dir |> Path.join(file) |> File.read!() |> Jason.decode!()
end
