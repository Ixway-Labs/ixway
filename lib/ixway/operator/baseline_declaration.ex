defmodule Ixway.Operator.BaselineDeclaration do
  @moduledoc """
  The savings baseline's write path, field by field, under the pricing
  capability.

  The baseline stays in the gateway topology document, so routing and its
  savings denominator share one revision. But the topology is written under
  `configure_gateway`, and Finance owns the baseline. This module writes only
  the topology's `baseline` field, under `configure_pricing`. It is the
  baseline's write path; `Ixway.Operator.Settings.put_checked/5` on the whole
  document still asks `configure_gateway`.

  A write:

  * authorizes `configure_pricing` with a current sign-in (`Ixway.Access.with_authority/4`);
  * takes the topology and edit locks `Settings` takes for `gateway.topology`;
  * fences on the field: the stored field must still be the value the change
    was staged against, so two fields staged in one review commit in turn, and
    a field someone else changed meanwhile is refused as stale;
  * rewrites only `baseline`, starting it now (no past or
    scheduled start), validates the whole document with
    `Ixway.Operator.GatewayConfig.validate/1`, and persists it through
    `Settings.persist/4`. That bumps the topology revision and records the
    `SettingChange` row History and Restore read, as any topology write does;
  * publishes the topology as `put_checked/5` does, so the registry reloads.

  Whether a managed installation may write it is `Ixway.ManagedPolicy`'s
  answer, asked through `Settings.persist/4` (`setting_value_write/2`, field
  by field), never decided here. The `baseline` field is customer-owned
  (`Ixway.ManagedPolicy.Gateway.topology_field_owner/1`), so a managed
  customer writes it through the same checks.
  """

  alias Ixway.Access
  alias Ixway.Operator.{GatewayConfig, Setting, Settings}
  alias Ixway.Repo

  @key "gateway.topology"
  @fields ~w(route basis ref effective_to monthly_cap_usd monthly_cap_tokens)
  @bases ~w(requested declared)

  @doc "The baseline fields a review may stage, in the order they commit."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc """
  The baseline in force as editable fields: `route` is the provider and model
  (`%{"backend", "model"}`), `basis` is what savings are priced against
  (`"requested"`, the default, or `"declared"`; ADR-0270), the rest as the
  topology document stores them.
  """
  @spec current() :: %{String.t() => term()}
  def current, do: GatewayConfig.editable() |> Map.get("baseline") |> to_fields()

  @doc "One field's value in a stored baseline document."
  @spec to_fields(baseline :: map() | nil) :: %{String.t() => term()}
  def to_fields(nil), do: @fields |> Map.new(&{&1, nil}) |> Map.put("basis", "requested")

  def to_fields(baseline) do
    %{
      "route" =>
        baseline["model"] && %{"backend" => baseline["backend"], "model" => baseline["model"]},
      "basis" => baseline["basis"] || "requested",
      "ref" => baseline["ref"],
      "effective_to" => baseline["effective_to"],
      "monthly_cap_usd" => baseline["monthly_cap_usd"],
      "monthly_cap_tokens" => baseline["monthly_cap_tokens"]
    }
  end

  @doc "A field's name as the review writes it."
  @spec label(field :: String.t()) :: String.t()
  def label("route"), do: "Baseline model"
  def label("basis"), do: "Price savings against"
  def label("ref"), do: "Declaration reference"
  def label("effective_to"), do: "Ends"
  def label("monthly_cap_usd"), do: "Monthly spend cap"
  def label("monthly_cap_tokens"), do: "Monthly token cap"

  @doc "A field's value as the review writes it."
  @spec text(field :: String.t(), value :: term()) :: String.t()
  def text("route", nil), do: "none"
  def text("route", %{"backend" => nil, "model" => model}), do: model
  def text("route", %{"backend" => backend, "model" => model}), do: backend <> " / " <> model
  def text("basis", "declared"), do: "One declared model for everything"
  def text("basis", _requested), do: "The model each request asked for"
  def text("effective_to", nil), do: "open-ended"
  def text(field, nil) when field in ~w(monthly_cap_usd monthly_cap_tokens), do: "none"
  def text("monthly_cap_usd", value), do: "$" <> to_string(value)
  def text("monthly_cap_tokens", value), do: "#{value} tokens"
  def text(_field, nil), do: "none"
  def text(_field, value), do: to_string(value)

  @doc """
  Writes one baseline field, if it is still `before`. Returns the resolved
  topology setting, or `{:error, reason}`: `:forbidden`, `:stale_revision`,
  `:no_baseline` (a field other than `route` while no baseline is declared),
  a managed or environment refusal, or the topology's own validation message.
  """
  @spec put_field(
          scope :: term(),
          field :: String.t(),
          value :: term(),
          before :: term(),
          source :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def put_field(scope, field, value, before, source \\ "settings_live") when field in @fields do
    action = Settings.effective_authority(scope, :configure_pricing)

    result =
      Access.with_authority(scope, action, nil, fn ->
        Repo.transaction(fn -> write(scope, field, value, before, source) end)
      end)

    # Published after the write as `put_checked/5` does: inside a checked
    # command it waits for the commit, and the registry reloads then.
    with {:ok, setting} <- result do
      Settings.publish(setting)
      {:ok, setting}
    end
  end

  defp write(scope, field, value, before, source) do
    lock()
    stored = stored_document()

    with :ok <- fenced(stored, field, before),
         {:ok, document} <- document(stored, field, value),
         {:ok, canonical} <- GatewayConfig.validate(document),
         {:ok, setting} <- Settings.persist(@key, canonical, actor(scope), source) do
      setting
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # Read under the lock from the table, not the cache: a review that stages
  # two fields commits the second against the first's write.
  defp stored_document do
    case Repo.get(Setting, @key) do
      %Setting{value: %{"value" => value}} when is_map(value) and value != %{} -> value
      _config_owned -> GatewayConfig.editable()
    end
  end

  # The same locks `Settings.put_checked/5` takes for the topology, in the
  # same order, so this cannot interleave with a whole-document save.
  defp lock do
    Repo.query!("SELECT pg_advisory_xact_lock(81473, 1)")
    Repo.query!("SELECT pg_advisory_xact_lock(29092026, hashtext($1))", [@key])
  end

  defp fenced(document, field, before) do
    current = document |> Map.get("baseline") |> to_fields() |> Map.fetch!(field)
    if current == before, do: :ok, else: {:error, :stale_revision}
  end

  defp document(document, field, value) do
    baseline = document["baseline"]

    case {field, value, baseline} do
      {"route", nil, _} ->
        {:ok, Map.put(document, "baseline", nil)}

      {"route", %{"model" => model} = route, _} when is_binary(model) ->
        updated =
          (baseline || %{})
          |> Map.put("model", model)
          |> Map.put("backend", blank(route["backend"]))

        {:ok, Map.put(document, "baseline", started(updated))}

      {_field, _value, nil} ->
        {:error, :no_baseline}

      {"basis", value, _baseline} when value not in @bases ->
        {:error, "baseline basis must be requested or declared"}

      {field, value, baseline} ->
        {:ok, Map.put(document, "baseline", started(Map.put(baseline, field, value)))}
    end
  end

  # A baseline takes effect when it is saved. Requests already
  # settled keep the baseline they were priced against (ADR-0017).
  defp started(baseline),
    do: Map.put(baseline, "effective_from", DateTime.to_iso8601(DateTime.utc_now(:second)))

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value

  defp actor(%{user: %{id: id}}), do: id
  defp actor(_scope), do: nil
end
