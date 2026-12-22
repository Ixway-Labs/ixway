defmodule IxwayWeb.Configure.IntelligenceChange do
  @moduledoc """
  A reviewed connection and its optional feature assignments. The draft carries
  vault references and the exact source identity shown at review. Rechecking
  the source, feature settings and privacy choices prevents a concurrent edit
  from changing where reviewed content goes.
  """
  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.{Access, ManagedPolicy}
  alias Ixway.Intelligence.{Assignments, Connections}
  alias Ixway.Observe.Extract
  alias Ixway.Operator.Settings
  alias Ixway.Pricing.Table
  alias IxwayWeb.Configure.RoleKeyChange

  @binding_keys %{
    "labeling" => ~w(extract.backend extract.model extract.gateway_url extract.gateway_key_secret
                    extract.classification_key_secret extract.session_tier extract.ephemeral),
    "ask" =>
      ~w(ask.enabled ask.model ask.mode ask.include_content ask.max_cost_usd_per_question ask.max_iterations query.enabled)
  }

  @doc "The settings whose revisions the connection editor records on open."
  @spec keys() :: [String.t()]
  def keys, do: [Connections.setting() | @binding_keys |> Map.values() |> List.flatten()]

  @doc "Prepare the change shown by Configure's review dialog."
  @spec prepare(
          mode :: :new | :edit | :use,
          name :: String.t(),
          entry :: map(),
          features :: [String.t()],
          revisions :: map()
        ) :: {:ok, map()} | {:error, String.t()}
  def prepare(mode, name, entry, features, revisions) do
    with true <-
           is_binary(name) and name != "" and
             Enum.all?(features, &Map.has_key?(@binding_keys, &1)),
         {:ok, normalized} <- Connections.validate(%{name => entry}),
         source = Map.fetch!(normalized, name),
         selector when is_binary(selector) <- Connections.selector(name, source),
         :ok <- applicable(features) do
      keys = [Connections.setting() | Enum.flat_map(features, &Map.fetch!(@binding_keys, &1))]

      {:ok,
       %{
         key: "intelligence:setup",
         object: __MODULE__,
         payload: %{
           mode: mode,
           name: name,
           source: source,
           selector: selector,
           features: features,
           effects:
             affected(mode, name) ++
               pricing(features, source, selector) ++ Enum.flat_map(features, &effects/1)
         },
         revision: Map.take(revisions, keys)
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, "Choose a connection name and a model available at that destination."}
    end
  end

  @doc "Stage removal of an unassigned connection without probing its endpoint."
  @spec removal(name :: String.t(), versions :: map()) :: {:ok, map()} | {:error, String.t()}
  def removal(name, versions) do
    if Assignments.removable?(name) do
      {:ok,
       %{
         key: "intelligence:setup",
         object: __MODULE__,
         payload: %{mode: :delete, name: name},
         revision: Map.take(versions, [Connections.setting()])
       }}
    else
      {:error, "Reassign every feature using this connection before removing it."}
    end
  end

  @impl true
  def review_entry(%{payload: %{mode: :delete, name: name}}) do
    %{
      label: "Remove Intelligence connection " <> name,
      scope: "Instance",
      before: "Saved connection",
      after: "Removed",
      consequences: ["Saved provider credentials and historical usage are retained."]
    }
  end

  def review_entry(%{payload: p}) do
    %{
      label: "Ixway Intelligence · " <> p.name,
      scope: "Instance",
      before: if(p.mode == :new, do: "New connection", else: "Saved connection"),
      after: Enum.join([p.source["model"], p.source["base_url"] || p.source["backend"]], " · "),
      consequences: [
        case p.mode do
          :use ->
            "Use the saved destination for the selected features."

          :edit ->
            "Changing this connection requires reviewing any existing feature assignments again."

          :new ->
            "This connection is private to Ixway Intelligence."
        end
        | p.effects
      ]
    }
  end

  @impl true
  def commit(scope, %{revision: versions, payload: %{mode: :delete, name: name}}) do
    with :ok <- Access.authorize(scope, :configure_intelligence),
         :ok <- Access.authorize(scope, :configure_gateway),
         true <- Assignments.removable?(name) do
      current = Settings.current_resolution(Connections.setting()).value

      Settings.put_checked(
        scope,
        Connections.setting(),
        Map.delete(current, name),
        versions[Connections.setting()]
      )
    else
      false ->
        {:error, "A feature uses this connection. Reassign it before removing the connection."}

      error ->
        error
    end
  end

  def commit(scope, %{revision: versions, payload: p}) do
    with :ok <- Access.authorize(scope, :configure_intelligence),
         :ok <- Access.authorize(scope, :configure_gateway),
         :ok <- ManagedPolicy.setting_write(Connections.setting()),
         true <- Enum.all?(versions, fn {key, rev} -> Settings.revision(key) == rev end),
         :ok <- applicable(p.features),
         true <- p.selector == Connections.selector(p.name, p.source),
         {:ok, _} <- save_connection(scope, p, versions[Connections.setting()]) do
      apply_each(p.features, p.name, &assign_feature(scope, &1, p.selector, versions))
    else
      false ->
        {:error,
         "The connection or its settings changed. Reopen setup to review the current destination."}

      error ->
        error
    end
  end

  defp save_connection(scope, p, revision) do
    current = Settings.current_resolution(Connections.setting()).value

    case {p.mode, Map.fetch(current, p.name)} do
      {:new, {:ok, _}} ->
        {:error, "Choose a different name. That connection already exists."}

      {:edit, :error} ->
        {:error, "The connection was removed."}

      {:use, {:ok, source}} when source == p.source ->
        {:ok, p.name}

      {:use, _} ->
        {:error, "The saved connection changed. Review its current settings."}

      {mode, _} when mode in [:edit, :new] ->
        Settings.put_checked(
          scope,
          Connections.setting(),
          Map.put(current, p.name, p.source),
          revision
        )
    end
  end

  defp applicable(features) do
    cond do
      "labeling" in features and not Extract.private_connection_compatible?() ->
        {:error,
         "Labeling currently uses another gateway or gateway credential. Review Labeling settings before assigning this connection."}

      "ask" in features and not Settings.value!("query.enabled") ->
        {:error,
         "Ask needs Data Explorer and the query API. Review the query setting under Ask first."}

      true ->
        :ok
    end
  end

  defp assign_feature(scope, feature, selector, versions) do
    {role, settings} =
      case feature do
        "labeling" -> {"extraction", [{"extract.model", selector}, {"extract.backend", "self"}]}
        "ask" -> {"ask", [{"ask.model", selector}, {"ask.enabled", true}]}
      end

    with {:ok, _} <- RoleKeyChange.commit(scope, RoleKeyChange.change(role)) do
      apply_each(settings, role, &set_if_changed(scope, &1, versions))
    end
  end

  defp apply_each(items, result, apply) do
    Enum.reduce_while(items, {:ok, result}, fn item, acc ->
      case apply.(item) do
        {:ok, _} -> {:cont, acc}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp set_if_changed(scope, {key, value}, versions) do
    if Settings.current_resolution(key).value == value,
      do: {:ok, :unchanged},
      else: Settings.put_checked(scope, key, value, Map.fetch!(versions, key))
  end

  defp pricing([], _source, _selector), do: []

  defp pricing(_features, %{"kind" => kind}, _selector) when kind in ["network", "same_host"],
    do: [
      "Calls consume capacity on your engine. Local token pricing follows the operator’s rates. Hardware and electricity costs depend on the deployment."
    ]

  defp pricing(_features, %{"kind" => "existing", "backend" => id}, _selector),
    do: [
      "The selected provider (#{id}) handles these calls under its configured pricing and capacity limits."
    ]

  defp pricing(_features, %{"model" => model}, selector) do
    rates =
      Enum.map(~w(input output), fn meter ->
        case Table.resolve(model, meter, DateTime.utc_now(), selector) do
          {:ok, %{usd_per_million: price}} -> "#{meter} #{IxwayWeb.Metric.rate(price)}"
          :unpriced -> "#{meter} unpriced"
        end
      end)

    [
      "Current token price table · " <>
        Enum.join(rates, ", ") <> ". The provider bills according to your account."
    ]
  end

  defp affected(:edit, name) do
    case Assignments.references()[name] do
      nil -> []
      features -> ["Currently assigned to " <> Enum.join(features, ", ") <> "."]
    end
  end

  defp affected(_, _), do: []

  defp effects("labeling") do
    [
      "Label turns and tool calls through the extraction role key. Ixway creates one if needed.",
      if(Settings.value!("extract.ephemeral"),
        do: "In-memory analysis is on. Digests may be sent even when bodies are not retained.",
        else: "Only stored input is eligible for labeling."
      ),
      if(Settings.value!("extract.session_tier"),
        do:
          "Session summaries are on. Turn summaries and each session’s opening line may also be sent.",
        else: "Session summaries are off."
      )
    ]
  end

  defp effects("ask") do
    [
      "Enable Ask using its own role key. Ixway creates one if needed. Each question may incur inference charges.",
      "Ask checks its #{IxwayWeb.Metric.money(Settings.value!("ask.max_cost_usd_per_question"))} spending threshold between calls, up to #{Settings.value!("ask.max_iterations")} model turns per question. Unpriced calls cannot be bounded by cost.",
      if(Settings.value!("ask.include_content"),
        do: "Ask may send stored content that the reader has permission to see.",
        else: "Ask sends questions and authorized query results. Stored-content access is off."
      )
    ]
  end
end
