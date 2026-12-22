defmodule Ixway.Observe.Extract.Backend do
  @moduledoc """
  The labeling backend contract (ADR-0030): one call per changed turn digest,
  raw label out.

  Implementations are OpenAI-compatible and Anthropic-dialect
  clients via Req, and `self` (loopback through the gateway on a
  `role: extraction` key). The suite runs entirely against
  `Ixway.ExtractStubBackend`, because ExUnit tests the contract, never live
  label quality — that is the held-out evaluation's job.

  The returned label is wire-shaped (string keys, whatever the model
  produced); normalization is the changesets' problem, deliberately not the
  backend's. `model_id` names the model that actually answered — with
  `id/0` and the taxonomy version, the row's full unit of measurement.
  """

  @typedoc """
  Decoded label output: `"summary"`, `"activity"`, `"domain"`, `"keywords"`,
  `"work_products"` — every value untrusted until normalized.
  """
  @type raw_label :: %{optional(String.t()) => term()}

  @doc "Stable identifier for this backend, stored on every row it labels."
  @callback id() :: String.t()

  @doc "Labels one turn digest."
  @callback label_turn(digest :: String.t()) ::
              {:ok, %{label: raw_label(), model_id: String.t()}} | {:error, term()}

  @doc """
  Labels one call digest (the sampled tier). Its own callback rather
  than a mode flag on `label_turn/1`: the prompt and the label shape differ
  (`"summary"` only), and a shared callback would smuggle that difference
  into every implementation as a conditional.
  """
  @callback label_call(digest :: String.t()) ::
              {:ok, %{label: raw_label(), model_id: String.t()}} | {:error, term()}

  @doc """
  Labels one session digest (ADR-0034). Its own callback for the same reason
  `label_call/1` is: the prompt and the label shape differ — two prose fields
  and four closed axes rather than a turn's one summary — and folding it into
  `label_turn/1` would push that difference into every implementation as a
  conditional.
  """
  @callback label_session(digest :: String.t()) ::
              {:ok, %{label: raw_label(), model_id: String.t()}} | {:error, term()}

  @doc "Dispatch with current authority, carrying the check into backends that have multiple stages."
  @spec call(
          backend :: module(),
          kind :: :label_turn | :label_call | :label_session,
          digest :: String.t(),
          authorize :: (-> :ok | {:error, term()})
        ) :: {:ok, %{label: raw_label(), model_id: String.t()}} | {:error, term()}
  def call(backend, kind, digest, authorize)
      when kind in [:label_turn, :label_call, :label_session] do
    with :ok <- authorize.() do
      Code.ensure_loaded!(backend)

      if function_exported?(backend, kind, 2),
        do: apply(backend, kind, [digest, authorize]),
        else: apply(backend, kind, [digest])
    end
  end
end
