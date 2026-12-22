defmodule Ixway.Billing.Terms do
  @moduledoc """
  Validation and canonical snapshots for financial proposals. No inferred contract facts.

  A route price (`tariff`) is the only kind a new proposal may have. Savings
  agreements, quarterly statements and statement adjustments are retired
  kinds (ADR-0303): a proposal of one is refused with
  `:retired_document_kind`, while documents an earlier release recorded stay
  readable, verifiable and retirable. Their tables, triggers and stored
  bodies are unchanged.
  """
  alias Ixway.Economics.{Tariff, Tariffs}

  @retired_kinds ~w(agreement statement adjustment)

  @doc "Document kinds earlier releases created that no new proposal may have (ADR-0303)."
  @spec retired_kinds() :: [String.t()]
  def retired_kinds, do: @retired_kinds

  @doc "Validates proposed financial terms and rejects retired document kinds."
  @spec normalize(String.t(), String.t(), map(), String.t()) ::
          {:ok, String.t(), map()} | {:error, term()}
  def normalize(scope, "tariff", body, _actor) do
    with %{"route" => %{"backend" => b, "model" => m} = route, "tariff" => raw} <- body,
         true <- text?(b) and text?(m),
         true <- is_map(raw),
         {:ok, tariff} <- Tariff.normalize(Map.delete(raw, "revision")),
         true <- is_binary(scope) do
      {:ok, Tariffs.key(route),
       %{"route" => Map.take(route, ~w(backend model)), "tariff" => tariff}}
    else
      _ -> {:error, :invalid_tariff}
    end
  end

  def normalize(_scope, kind, _body, _actor) when kind in @retired_kinds,
    do: {:error, :retired_document_kind}

  def normalize(_, _, _, _), do: {:error, :invalid_document}

  @doc "Parses a bounded finite decimal string with no trailing data."
  @spec decimal(term()) :: {:ok, Decimal.t()} | :error
  def decimal(value) when is_binary(value) and byte_size(value) <= 64 do
    case Decimal.parse(value) do
      {%Decimal{coef: coef, exp: exp} = number, ""} when is_integer(coef) and exp in -18..18 ->
        {:ok, number}

      _ ->
        :error
    end
  end

  def decimal(_), do: :error

  @doc "Parses an ISO 8601 timestamp and returns its original UTC offset."
  @spec datetime(term()) :: {:ok, DateTime.t(), integer()} | {:error, atom()}
  def datetime(value) when is_binary(value), do: DateTime.from_iso8601(value)
  def datetime(_), do: {:error, :invalid_datetime}

  @doc "Checks for nonblank text within the financial document field limit."
  @spec text?(term()) :: boolean()
  def text?(value),
    do: is_binary(value) and byte_size(value) in 1..2048 and String.trim(value) != ""
end
