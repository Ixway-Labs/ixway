defmodule IxwayWeb.Configure.PricingChange do
  @moduledoc """
  The changes Settings › Model Pricing stages in its review (ADR-0248 decision 2),
  one `IxwayWeb.Configure.ReviewObject` for each kind:

  * `:override`: a new rate in the price table. It takes effect when saved
    and closes the open rate it replaces at that moment, through
    `Ixway.Pricing.Overrides.declare/4`, the write a `prices.override` plan
    uses too.
  * `:tariff`: a route tariff for one provider and model. On a managed
    installation it becomes a proposal in Price approvals instead.
  * `:delete_tariff`: removes a local route tariff at its reviewed revision,
    retaining captured prices on requests already dispatched.
  * `:refresh`: Refresh provider pricing, the `pricing_seed` operation.
  * `:baseline`: one field of the savings baseline (`Ixway.Operator.BaselineDeclaration`).

  Every commit re-checks that the viewer may change pricing, then writes
  through the write path the change belongs to, which checks it again.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Access
  alias Ixway.Billing.{Authority, Governance}
  alias Ixway.Economics.Tariffs
  alias Ixway.Operator.{BaselineDeclaration, RouteTariffs}
  alias Ixway.Pricing.{Overrides, Refresh}
  alias IxwayWeb.TimeText

  @doc "The review key a staged override is held under: one per rate it would replace."
  @spec override_key(row :: map()) :: String.t()
  def override_key(row),
    do:
      Enum.join(
        ["pricing:override", row.pattern, row.usage_type, row.backend_id || "", row.provenance],
        ":"
      )

  @doc "The review key a staged route tariff is held under."
  @spec tariff_key(target :: map()) :: String.t()
  def tariff_key(target), do: "pricing:tariff:" <> Tariffs.key(target)

  @doc "The review key of a staged Refresh provider pricing."
  @spec refresh_key() :: String.t()
  def refresh_key, do: "pricing:refresh"

  @doc "The review key of one staged baseline field."
  @spec baseline_key(field :: String.t()) :: String.t()
  def baseline_key(field), do: "pricing:baseline:" <> field

  @impl true
  def review_entry(%{payload: %{kind: :delete_tariff} = payload}) do
    %{
      label: "Delete route price · #{Tariffs.label(payload.target)}",
      scope: "Instance",
      before: payload.before,
      after: "Deleted",
      consequences: [
        "Future requests and quotes use other applicable pricing; missing prices remain unpriced.",
        "Requests already settled keep their captured price. Nothing is recomputed."
      ]
    }
  end

  def review_entry(%{payload: %{kind: :override, row: row} = payload}) do
    %{
      label: "Override · #{row.pattern} · #{meter(row.usage_type)}",
      scope: "Instance",
      before: payload[:replaces] || "none",
      after: Overrides.rate_text(row),
      consequences: Overrides.consequences(row, %{missing: payload[:missing]})
    }
  end

  def review_entry(%{payload: %{kind: :tariff} = payload}) do
    %{
      label: "Route price · #{Tariffs.label(payload.target)}",
      scope: if(payload.hosted, do: "Financial scope", else: "Instance"),
      before: payload.before || "none",
      after: RouteTariffs.summary(payload.tariff),
      consequences:
        Enum.reject(
          [
            payload.tariff["coverage"] == "tokens" &&
              "Tokens only records a token cost but no request total, so these requests stay unpriced.",
            "Requests already settled keep the price they settled at; nothing is recomputed.",
            payload.hosted &&
              "Becomes a proposal that a second approver accepts in Price approvals."
          ],
          &(&1 in [nil, false])
        )
    }
  end

  def review_entry(%{payload: %{kind: :refresh} = payload}) do
    %{
      label: "Refresh provider pricing",
      scope: "Instance",
      before: "catalogue in force",
      after: "llm_db catalogue now",
      consequences: Refresh.consequences(payload[:preview])
    }
  end

  def review_entry(%{payload: %{kind: :baseline} = payload}) do
    %{
      label: BaselineDeclaration.label(payload.field),
      scope: "Instance",
      before: BaselineDeclaration.text(payload.field, payload.before),
      after: BaselineDeclaration.text(payload.field, payload.value),
      consequences: payload[:consequences] || []
    }
  end

  @impl true
  def commit(scope, %{payload: payload}) do
    with :ok <- Access.authorize(scope, :configure_pricing), do: write(scope, payload)
  end

  defp write(scope, %{kind: :delete_tariff} = payload),
    do: Tariffs.delete_checked(scope, payload.target, payload.previous)

  defp write(scope, %{kind: :override, row: row}),
    do: Overrides.declare(scope, [row], nil, source: "browser")

  defp write(scope, %{kind: :tariff} = payload) do
    current = Tariffs.all(payload.financial_scope)[Tariffs.key(payload.target)]

    cond do
      revision(current) != payload.previous ->
        {:error, :stale_revision}

      payload.hosted ->
        Governance.propose(
          payload.financial_scope,
          "tariff",
          %{"route" => stringify(payload.target), "tariff" => payload.tariff},
          Authority.user(scope.user.id)
        )

      true ->
        Tariffs.save(payload.target, Map.delete(payload.tariff, "revision"), scope.user.id)
    end
  end

  defp write(scope, %{kind: :refresh}), do: Refresh.request(scope, "settings_live")

  defp write(scope, %{kind: :baseline} = payload),
    do: BaselineDeclaration.put_field(scope, payload.field, payload.value, payload.before)

  defp revision(nil), do: nil
  defp revision(tariff), do: tariff["revision"]

  defp stringify(target), do: %{"backend" => target.backend, "model" => target.model}

  @doc "A meter's name as the page writes it."
  @spec meter(usage_type :: String.t()) :: String.t()
  def meter("input"), do: "Input"
  def meter("output"), do: "Output"
  def meter("cache_read"), do: "Cache read"
  def meter("cache_write"), do: "Cache write"
  def meter("cache_write_5m"), do: "Cache write · 5 min"
  def meter("cache_write_1h"), do: "Cache write · 1 hour"
  # A per-call fee in a per-million column (ADR-0277): $10,000 is $0.01 a search.
  def meter("web_search"), do: "Web search · per 1M searches"
  def meter(other), do: other

  @doc "When a rate started, as the page writes a date."
  @spec since(at :: DateTime.t() | nil) :: String.t()
  def since(nil), do: "—"
  def since(at), do: TimeText.display(at, :date)
end
