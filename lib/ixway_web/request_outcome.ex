defmodule IxwayWeb.RequestOutcome do
  @moduledoc """
  How a request's outcome reads on a page: the one place that turns a stored
  status into words, a colour and a one-line meaning.

  The ledger stores four status tokens (`ok`, `upstream_error`,
  `gateway_error`, `client_cancelled`) and they must not move: filters, URLs,
  rollups and the audit read them. A reader should not have to. And one of
  those tokens covers two very different things. A `gateway_error` is usually
  ixway failing to serve a request, but when the row's `error` names a
  `dimension` — `rpm`, `tpm` or `budget` — it is the gateway doing exactly
  what an operator asked: refusing a key that hit its limit. Painting that red
  beside real faults tells an operator watching a burst that the gateway is
  broken.

  So a refusal is *derived*, never stored: `gateway_error` plus a known
  `error.dimension`, decided by `Ixway.Gateway.Refusal.refused?/2` — the same
  predicate the hourly rollups count refusals by, so a refused badge here and
  the refused count on Overview cannot disagree. Every surface that shows a
  status — the status badge on the request list, the live tail, the request
  page and the routing page — asks this module, so they cannot disagree about
  what a row was either.
  """

  alias Ixway.Gateway.Refusal
  alias IxwayWeb.Terms

  @typedoc """
  A presented outcome. `detail` is the limit a refusal hit ("RPM limit"),
  `gloss` the sentence a badge carries on hover, `class` its badge colour.
  """
  @type t :: %{
          kind: :ok | :refused | :failed | :cancelled | :other,
          label: String.t(),
          detail: String.t() | nil,
          gloss: String.t() | nil,
          class: String.t()
        }

  # Every `Refusal.dimensions/0` value has a name here; a test holds the two
  # lists together. The fallback keeps an unnamed one a refusal rather than
  # letting it read as a failure.
  @limits %{"rpm" => "RPM limit", "tpm" => "TPM limit", "budget" => "budget"}

  @doc """
  The outcome of a row with `status` and, where the row carries one, `error`.

      iex> IxwayWeb.RequestOutcome.describe("upstream_error", nil).label
      "Backend error"
      iex> IxwayWeb.RequestOutcome.describe("gateway_error", %{"dimension" => "rpm"}).label
      "Refused"
  """
  @spec describe(status :: String.t() | nil, error :: map() | nil) :: t()
  def describe(status, error) do
    case limit(status, error) do
      nil -> status_outcome(status)
      limit -> refused(error["dimension"], limit, error)
    end
  end

  @doc "True when the row was refused by the gateway's own policy rather than failed."
  @spec refused?(row :: map()) :: boolean()
  def refused?(row), do: limit(row_status(row), row_error(row)) != nil

  @doc """
  The sentence a request page leads with when the request was refused, or
  `nil` when it was not: which limit, for which key, and — for a per-minute
  limit — which UTC minute.
  """
  @spec explanation(row :: map()) :: String.t() | nil
  def explanation(row) do
    error = row_error(row)

    case limit(row_status(row), error) do
      nil ->
        nil

      limit ->
        "Refused by this gateway: #{limit}#{for_key(error)}#{minute(error, row)}. " <>
          "Nothing was sent to a backend."
    end
  end

  @doc """
  The refusal message the client was sent, as recorded, when the row carries
  one. Rows refused before messages were recorded return `nil`.
  """
  @spec client_message(row :: map()) :: String.t() | nil
  def client_message(row) do
    error = row_error(row)

    with limit when is_binary(limit) <- limit(row_status(row), error),
         message when is_binary(message) and message != "" <- error["message"] do
      message
    else
      _ -> nil
    end
  end

  defp limit(status, error) do
    if Refusal.refused?(status, error),
      do: Map.get(@limits, error["dimension"], "limit set on the key")
  end

  defp refused(dimension, limit, error) do
    %{
      kind: :refused,
      label: "Refused",
      detail: limit,
      gloss: "Refused by this gateway: " <> refusal_gloss(dimension, error),
      class: "badge-warning ix-badge ix-badge-warn"
    }
  end

  defp refusal_gloss("rpm", _error),
    do: "the key used its requests-per-minute limit. Nothing was sent to a backend."

  defp refusal_gloss("tpm", _error),
    do: "the request would have passed the key's tokens-per-minute limit. Nothing was sent."

  defp refusal_gloss("budget", %{"cause" => "would_exceed"}),
    do: "this request's worst case would have exceeded the key's budget. Nothing was sent."

  defp refusal_gloss("budget", _error),
    do: "the key has reached its budget for this window. Nothing was sent to a backend."

  defp refusal_gloss(_dimension, _error),
    do: "the key hit a limit set on it. Nothing was sent to a backend."

  defp status_outcome("ok"),
    do:
      outcome(
        :ok,
        "OK",
        "Served: the backend answered successfully.",
        "badge-success ix-badge ix-badge-ok"
      )

  defp status_outcome("upstream_error"),
    do:
      outcome(
        :failed,
        "Backend error",
        "The backend answered with an error, or its response ended before it finished.",
        "badge-error ix-badge ix-badge-err"
      )

  defp status_outcome("gateway_error"),
    do:
      outcome(
        :failed,
        "Gateway error",
        "ixway could not serve this request, for example because no backend could take it.",
        "badge-error ix-badge ix-badge-err"
      )

  defp status_outcome("client_cancelled"),
    do:
      outcome(
        :cancelled,
        "Cancelled",
        "The client disconnected before the response finished.",
        "badge-warning ix-badge ix-badge-neutral"
      )

  defp status_outcome(other),
    do: outcome(:other, Terms.humanize(other), nil, "badge-ghost ix-badge ix-badge-neutral")

  defp outcome(kind, label, gloss, class),
    do: %{kind: kind, label: label, detail: nil, gloss: gloss, class: class}

  defp for_key(%{"key" => key}) when is_binary(key) and key != "", do: ~s( for key "#{key}")
  defp for_key(_error), do: ""

  defp minute(%{"dimension" => dimension}, row) when dimension in ["rpm", "tpm"] do
    case Map.get(row, :requested_at) do
      %DateTime{} = at -> ", minute " <> IxwayWeb.TimeText.format(at, :clock_minute)
      _ -> ""
    end
  end

  defp minute(_error, _row), do: ""

  defp row_status(row), do: Map.get(row, :status)

  # Rows broadcast by a node that predates the field carry no `:error`.
  defp row_error(row) do
    case Map.get(row, :error) do
      %{} = error -> error
      _ -> nil
    end
  end
end
