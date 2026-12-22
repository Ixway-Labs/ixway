defmodule Ixway.Admin.Operations.RoutingProfilePut do
  @moduledoc """
  Create or change a routing profile: its models in order, strategy and
  options, mode, minimum quality, session pin, fallbacks and limits.

  Tier 2 ("change routing order, strategy, fallback targets or policy
  defaults"). See `Ixway.Admin.Operation`.

  ## Arguments

  `name` names the profile. A new name creates it from the editor's blank
  profile (Standard minimum, Declared order, Shadow, pinned) and needs
  `targets`; an existing name changes it, and every field the arguments
  leave out keeps its saved value. `targets` replaces the whole ordered list.
  A model is `"backend/model"` (split at the first `/`) or
  `{"backend", "model"}`. A strategy is named as
  `Ixway.Operator.RoutingChanges.strategy_name/1` spells it (`declared`,
  `stage`, `system_one`); choosing a different one starts from its defaults.
  `strategy_options` sets only the options the strategy's form draws
  (`Ixway.Gateway.Routing.Catalog.options/1`), and `null` clears one; no
  other option, such as a client module, can be set from a plan. Unknown
  arguments are refused.

  ## Checks, fence and write

  The profile is checked as the editor checks it
  (`Ixway.Operator.RoutingChanges.check_profile/4`): every model must exist,
  be served by its provider, carry a quality class at or above the minimum
  and meet the location rule; the strategy and its options must validate;
  each fallback must be one of the profile's models. It is checked against
  the topology the plan's earlier operations leave (`describe/3`), so a
  profile may name a model that a `provider.add` or `models.enable` earlier
  in the same plan provides. A System One profile's judge must exist or be
  created by a `judge.put` earlier in the plan; otherwise the refusal names
  the judges that do.

  The fence is the profile's own revision
  (`Ixway.Operator.GatewayEditor.profile_revision/1`), or `"absent"` for a
  new name. The write is `Ixway.Operator.RoutingChanges.put_profile/4`, the
  Profiles page's own path, which re-checks authority with assurance and
  the fence under the topology lock. `topology/2` lets a later operation in
  the plan see the profile.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.Operations
  alias Ixway.Admin.Operations.JudgePut
  alias Ixway.Gateway.Routing.{Catalog, SystemOne, TaskIntent}
  alias Ixway.Gateway.SubscriptionPool
  alias Ixway.Operator.{Connections, GatewayEditor, RoutingChanges, SubscriptionPools}
  alias Ixway.Routing.Readiness

  @fields ~w(name targets strategy strategy_options mode minimum_quality pin fallbacks
             requested_tier location latency max_cost_per_mtok display_name subscription_pool)
  @classes ~w(light standard frontier)
  @max_targets 256
  @max_name 128
  @max_tasks 16
  @max_lane 32

  @impl true
  def kind, do: "routing.profile.put"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Create or change a routing profile: name, targets in order (\"backend/model\"), " <>
        "strategy, mode, minimum_quality, pin, fallbacks and subscription_pool metadata " <>
        "(type, organization/team/user scope and scope_id). Omitted fields keep their saved values."

  @impl true
  def input_schema do
    target = %{
      "description" => "A model as \"backend/model\", or {\"backend\": …, \"model\": …}.",
      "oneOf" => [
        %{"type" => "string", "pattern" => "^[^/]+/.+$"},
        %{
          "type" => "object",
          "required" => ["backend", "model"],
          "additionalProperties" => false,
          "properties" => %{
            "backend" => %{"type" => "string"},
            "model" => %{"type" => "string"}
          }
        }
      ]
    }

    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name"],
      "properties" => %{
        "name" => %{
          "type" => "string",
          "description" => "The profile's name, such as ixway/auto or claude-ixway-auto."
        },
        "targets" => %{
          "type" => "array",
          "items" => target,
          "minItems" => 1,
          "maxItems" => @max_targets,
          "description" =>
            "The models in order. Declared order is what is sent in Shadow and when the strategy declines."
        },
        "strategy" => %{
          "type" => "string",
          "enum" => Enum.map(Catalog.strategies(), &RoutingChanges.strategy_name/1),
          "description" => "How the profile chooses among its models."
        },
        "strategy_options" => %{
          "type" => "object",
          "description" =>
            "Options of the strategy, as its form names them; null clears one to its default. " <>
              "task_intent's tasks is a list of {name, definition, targets}, each target " <>
              "\"backend/model\" or {backend, model}."
        },
        "mode" => %{"type" => "string", "enum" => ~w(shadow enforce)},
        "minimum_quality" => %{"type" => "string", "enum" => @classes},
        "pin" => %{"type" => "boolean", "description" => "Keep a session on its first model."},
        "fallbacks" => %{
          "type" => "object",
          "additionalProperties" => false,
          "description" =>
            "Reserved models for a safety refusal and for provider unavailability; each must be in targets, null turns it off.",
          "properties" => %{
            "safety" => Map.put(target, "oneOf", target["oneOf"] ++ [%{"type" => "null"}]),
            "capacity" => Map.put(target, "oneOf", target["oneOf"] ++ [%{"type" => "null"}])
          }
        },
        "requested_tier" => %{"type" => "string", "enum" => ~w(floor hint)},
        "location" => %{"type" => "string", "enum" => ~w(any prefer_local local_only)},
        "latency" => %{
          "description" => "First-token target: interactive, batch, milliseconds, or null.",
          "oneOf" => [
            %{"type" => "string", "enum" => ~w(interactive batch)},
            %{"type" => "integer", "minimum" => 1},
            %{"type" => "null"}
          ]
        },
        "max_cost_per_mtok" => %{
          "description" => "Most a model may cost per million tokens, in dollars, or null.",
          "oneOf" => [%{"type" => "number", "minimum" => 0}, %{"type" => "null"}]
        },
        "display_name" => %{"oneOf" => [%{"type" => "string"}, %{"type" => "null"}]},
        "subscription_pool" => %{
          "type" => ["object", "null"],
          "additionalProperties" => false,
          "required" => ["type", "scope"],
          "description" =>
            "A named homogeneous subscription pool. Use strategy pool. New pools default to model_selection all and include future shared discoveries. Selected mode requires every approved model on every member connection. Person scope admits only that person's personal keys; explicit sharing elsewhere remains available. Null removes pool scope. Get active scope_id choices from list_subscription_pools view people or teams.",
          "properties" => %{
            "type" => %{"type" => "string", "maxLength" => 128},
            "scope" => %{"type" => "string", "enum" => ~w(organization team user)},
            "model_selection" => %{"type" => "string", "enum" => ~w(all selected)},
            "scope_id" => %{"type" => ["string", "null"], "format" => "uuid"}
          }
        }
      }
    }
  end

  # ── cast ──

  @impl true
  def cast(args) when is_map(args) do
    with :ok <- known_fields(args),
         {:ok, name} <- name(args["name"]) do
      args |> Map.delete("name") |> Enum.reduce_while({:ok, %{"name" => name}}, &cast_field/2)
    end
  end

  def cast(_args), do: {:error, "Pass the profile's fields as an object."}

  defp cast_field({field, value}, {:ok, acc}) do
    case field(field, value) do
      {:ok, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
      {:error, message} -> {:halt, {:error, message}}
    end
  end

  defp known_fields(args) do
    case Map.keys(args) -- @fields do
      [] -> :ok
      unknown -> {:error, "Unknown field: #{unknown |> Enum.sort() |> Enum.join(", ")}."}
    end
  end

  defp name(name) when is_binary(name) do
    name = String.trim(name)

    if name != "" and String.length(name) <= @max_name,
      do: {:ok, name},
      else: {:error, "Name the routing profile, such as ixway/auto."}
  end

  defp name(_name), do: {:error, "Name the routing profile, such as ixway/auto."}

  defp field("targets", targets)
       when is_list(targets) and targets != [] and length(targets) <= @max_targets do
    parsed = Enum.map(targets, &target/1)

    cond do
      Enum.any?(parsed, &is_nil/1) ->
        {:error, "Give each target as \"backend/model\"."}

      length(Enum.uniq(parsed)) != length(parsed) ->
        {:error, "List each target once."}

      true ->
        {:ok, parsed}
    end
  end

  defp field("targets", _targets),
    do: {:error, "Give targets as a list of 1 to #{@max_targets} \"backend/model\" names."}

  defp field("strategy", name) do
    case RoutingChanges.strategy_named(name) do
      nil -> {:error, "Choose a shipped strategy, such as declared or stage."}
      module -> {:ok, RoutingChanges.strategy_name(module)}
    end
  end

  defp field("strategy_options", options) when is_map(options) do
    if Enum.all?(options, fn {key, value} -> option_value?(key, value) end),
      do: {:ok, Map.new(options, fn {key, value} -> {key, option_value(key, value)} end)},
      else:
        {:error,
         "Give each strategy option as text, a number, true/false or null, " <>
           "and tasks as a list of {name, definition, targets} objects."}
  end

  defp field("strategy_options", _options), do: {:error, "Give strategy_options as an object."}

  defp field("mode", mode) when mode in ~w(shadow enforce), do: {:ok, mode}
  defp field("mode", _mode), do: {:error, "Give mode as shadow or enforce."}

  defp field("minimum_quality", class) when class in @classes, do: {:ok, class}

  defp field("minimum_quality", _class),
    do: {:error, "Give minimum_quality as light, standard or frontier."}

  defp field("pin", pin) when is_boolean(pin), do: {:ok, pin}
  defp field("pin", _pin), do: {:error, "Give pin as true or false."}

  defp field("fallbacks", fallbacks) when is_map(fallbacks) do
    Enum.reduce_while(fallbacks, {:ok, %{}}, fn
      {trigger, nil}, {:ok, acc} when trigger in ~w(safety capacity) ->
        {:cont, {:ok, Map.put(acc, trigger, nil)}}

      {trigger, value}, {:ok, acc} when trigger in ~w(safety capacity) ->
        case target(value) do
          nil -> {:halt, {:error, "Give the #{trigger} fallback as \"backend/model\" or null."}}
          target -> {:cont, {:ok, Map.put(acc, trigger, target)}}
        end

      {trigger, _value}, _acc ->
        {:halt, {:error, "Unknown fallback trigger #{trigger}; use safety or capacity."}}
    end)
  end

  defp field("fallbacks", _fallbacks),
    do: {:error, "Give fallbacks as {\"safety\": …, \"capacity\": …}."}

  defp field("requested_tier", tier) when tier in ~w(floor hint), do: {:ok, tier}
  defp field("requested_tier", _tier), do: {:error, "Give requested_tier as floor or hint."}

  defp field("location", location) when location in ~w(any prefer_local local_only),
    do: {:ok, location}

  defp field("location", _location),
    do: {:error, "Give location as any, prefer_local or local_only."}

  defp field("latency", latency) when latency in [nil, "interactive", "batch"],
    do: {:ok, latency}

  defp field("latency", ms) when is_integer(ms) and ms > 0, do: {:ok, ms}

  defp field("latency", _latency),
    do: {:error, "Give latency as interactive, batch, milliseconds or null."}

  defp field("max_cost_per_mtok", nil), do: {:ok, nil}

  # The editor stores the amount as typed text.
  defp field("max_cost_per_mtok", cost) when is_integer(cost) and cost >= 0,
    do: {:ok, Integer.to_string(cost)}

  defp field("max_cost_per_mtok", cost) when is_float(cost) and cost >= 0,
    do: {:ok, :erlang.float_to_binary(cost, [:short])}

  defp field("max_cost_per_mtok", _cost),
    do: {:error, "Give max_cost_per_mtok as a dollar amount or null."}

  defp field("display_name", nil), do: {:ok, nil}

  defp field("display_name", name) when is_binary(name) and byte_size(name) <= 200,
    do: {:ok, String.trim(name)}

  defp field("display_name", _name), do: {:error, "Give display_name as text."}

  defp field("subscription_pool", pool) do
    pool =
      if is_map(pool),
        do: pool |> Map.put_new("scope_id", nil) |> Map.put_new("model_selection", "all"),
        else: pool

    pool = SubscriptionPool.metadata!(pool)

    {:ok,
     if(pool && pool["scope_id"],
       do: Map.update!(pool, "scope_id", &Ecto.UUID.cast!/1),
       else: pool
     )}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  # Task intent's `tasks` is the one structured option: a bounded list of
  # objects. Its fields and their meaning are checked where every save is
  # (`Ixway.Operator.GatewayConfig` and the strategy's own validation).
  defp option_value?("tasks", tasks) when is_list(tasks),
    do: length(tasks) <= @max_tasks and Enum.all?(tasks, &task_value?/1)

  defp option_value?(_key, value),
    do: is_nil(value) or is_binary(value) or is_number(value) or is_boolean(value)

  # A task's lane is bounded before it is mapped, as the task list is.
  defp task_value?(%{"targets" => targets}) when is_list(targets),
    do: length(targets) <= @max_lane

  defp task_value?(task), do: is_map(task)

  # A task's targets in the document's spelling; one that is neither form is
  # kept as given, so the save's own check names it.
  defp option_value("tasks", tasks), do: Enum.map(tasks, &task_targets/1)
  defp option_value(_key, value), do: value

  defp task_targets(%{"targets" => targets} = task) when is_list(targets),
    do: %{task | "targets" => Enum.map(targets, &(target(&1) || &1))}

  defp task_targets(task), do: task

  defp target(text) when is_binary(text) do
    case String.split(String.trim(text), "/", parts: 2) do
      [backend, model] when backend != "" and model != "" ->
        %{"backend" => backend, "model" => model}

      _invalid ->
        nil
    end
  end

  defp target(%{"backend" => backend, "model" => model} = target)
       when map_size(target) == 2 and is_binary(backend) and is_binary(model) and backend != "" and
              model != "",
       do: %{"backend" => backend, "model" => model}

  defp target(_value), do: nil

  # ── permitted?, describe, topology ──

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def permitted?(scope, _params), do: RoutingChanges.permitted?(scope)

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(scope, %{"name" => name} = params, prior) do
    document = Operations.planned_topology(prior)
    saved = RoutingChanges.saved_profile(document, name)
    revision = GatewayEditor.profile_revision(saved)

    with {:ok, profile} <- build(saved, params),
         :ok <- changed(saved, profile),
         :ok <- judge_named(profile, prior),
         :ok <- checked(RoutingChanges.check_profile(document, saved && name, profile, revision)) do
      review = RoutingChanges.profile_review(saved, profile)
      owners = SubscriptionPools.options(scope)

      {:ok,
       %{
         label: if(saved, do: "Change routing profile", else: "Create routing profile"),
         target: "routing profile #{name}",
         before: profile_text(saved, owners),
         after: profile_text(profile, owners),
         consequences: review.consequences ++ profile_reach(profile),
         fence: %{"profile" => name, "revision" => revision || RoutingChanges.absent()},
         egress: []
       }}
    end
  end

  defp profile_reach(%{"subscription_pool" => %{"scope" => "user"}}),
    do: [
      "This pool is available only to the named person's personal keys within current project and key limits; an administrator's own inference key gains no access."
    ]

  defp profile_reach(profile), do: RoutingChanges.profile_reach(profile["name"])

  defp profile_text(
         %{"subscription_pool" => %{"scope" => scope, "scope_id" => id}} = profile,
         owners
       )
       when scope in ~w(user team) do
    options = if scope == "user", do: owners.users, else: owners.teams
    label = Enum.find_value(options, id, fn {label, value} -> if value == id, do: label end)
    RoutingChanges.profile_text(profile) <> " · belongs to " <> label
  end

  defp profile_text(profile, _owners), do: RoutingChanges.profile_text(profile)

  @impl true
  def topology(document, %{"name" => name} = params) do
    saved = RoutingChanges.saved_profile(document, name)

    with {:ok, profile} <- build(saved, params) do
      GatewayEditor.put_profile(document, %{
        "original" => saved && name,
        "profile" => profile,
        "expected" => GatewayEditor.profile_revision(saved)
      })
    end
  end

  defp changed(saved, saved), do: {:error, "The profile already reads that way."}
  defp changed(_saved, _profile), do: :ok

  # A System One or Task intent profile must name a judge that exists, or
  # that a `judge.put` earlier in the plan creates: the page saves an unknown
  # name with a readiness warning, but a plan says which names would work.
  defp judge_named(profile, prior) do
    with key when is_binary(key) <- judge_option(RoutingChanges.strategy_module(profile)),
         name when is_binary(name) and name != "" <-
           get_in(profile, ["strategy", "opts", key]),
         judges = JudgePut.judges(prior),
         false <- name in judges do
      {:error,
       "No judge is named #{inspect(name)}. " <>
         case judges do
           [] -> "No judge exists yet"
           names -> "Judges: #{Enum.join(names, ", ")}"
         end <> ". Name one, or add a judge.put operation before this one."}
    else
      _named_or_not_judged -> :ok
    end
  end

  # The option that names a System One judge, for a strategy that has one.
  defp judge_option(SystemOne), do: "profile"
  defp judge_option(TaskIntent), do: "judge"
  defp judge_option(_module), do: nil

  defp checked(:ok), do: :ok
  defp checked({:error, :stale_revision}), do: {:error, message(:stale_revision)}
  defp checked({:error, reason}), do: {:error, message(reason)}

  # The profile as it will be stored: the saved one (or a blank one) with
  # each given field applied, in the editor's own spelling.
  defp build(nil, %{"targets" => _} = params),
    do: RoutingChanges.blank_profile() |> Map.put("name", params["name"]) |> apply_fields(params)

  defp build(nil, %{"name" => name}),
    do: {:error, "#{name} is a new routing profile; list its targets."}

  defp build(saved, params), do: apply_fields(saved, params)

  defp apply_fields(profile, params) do
    profile =
      profile
      |> put("targets", params)
      |> put_as("minimum_quality", "capability", params)
      |> put("mode", params)
      |> put("pin", params)
      |> put("requested_tier", params)
      |> put("latency", params)
      |> put("max_cost_per_mtok", params)
      |> put("display_name", params)
      |> put("subscription_pool", params)
      |> put_location(params)
      |> put_fallbacks(params)

    put_strategy(profile, params)
  end

  defp put(profile, field, params), do: put_as(profile, field, field, params)

  defp put_as(profile, field, key, params) do
    case Map.fetch(params, field) do
      {:ok, value} -> Map.put(profile, key, value)
      :error -> profile
    end
  end

  defp put_location(profile, %{"location" => "local_only"}),
    do: Map.merge(profile, %{"residency" => "local_only", "local_first" => false})

  defp put_location(profile, %{"location" => "prefer_local"}),
    do: Map.merge(profile, %{"residency" => "any", "local_first" => true})

  defp put_location(profile, %{"location" => "any"}),
    do: Map.merge(profile, %{"residency" => "any", "local_first" => false})

  defp put_location(profile, _params), do: profile

  defp put_fallbacks(profile, %{"fallbacks" => given}) do
    fallbacks =
      Enum.reduce(given, profile["fallbacks"] || %{}, fn
        {trigger, nil}, acc -> Map.delete(acc, trigger)
        {trigger, target}, acc -> Map.put(acc, trigger, target)
      end)

    Map.put(profile, "fallbacks", fallbacks)
  end

  defp put_fallbacks(profile, _params), do: profile

  defp put_strategy(profile, params) do
    current = RoutingChanges.strategy_module(profile)

    module =
      case params["strategy"] do
        nil -> current
        name -> RoutingChanges.strategy_named(name)
      end

    base =
      if module == current,
        do: get_in(profile, ["strategy", "opts"]) || %{},
        else: Readiness.defaults(module)

    with {:ok, opts} <- put_options(base, module, params["strategy_options"] || %{}) do
      if module == current and not Map.has_key?(params, "strategy_options"),
        do: {:ok, profile},
        else: {:ok, Map.put(profile, "strategy", %{"module" => inspect(module), "opts" => opts})}
    end
  end

  # Only the options the strategy's form draws may be set from a plan; any
  # other option the document holds is kept as it is.
  defp put_options(opts, module, given) do
    drawn = module |> Catalog.options() |> Enum.map(&Atom.to_string(&1.key))

    case Map.keys(given) -- drawn do
      [] ->
        {:ok,
         Enum.reduce(given, opts, fn
           {key, nil}, acc -> Map.delete(acc, key)
           {key, value}, acc -> Map.put(acc, key, value)
         end)}

      unknown ->
        {:error,
         "#{RoutingChanges.strategy_label(module)} has no option #{Enum.join(Enum.sort(unknown), ", ")}" <>
           if(drawn == [], do: ".", else: "; its options are #{Enum.join(drawn, ", ")}.")}
    end
  end

  # ── apply ──

  @impl true
  def apply(scope, %{"name" => name} = params, %{"profile" => name, "revision" => fence}) do
    saved = RoutingChanges.saved_profile(Connections.stored_document(), name)
    revision = GatewayEditor.profile_revision(saved) || RoutingChanges.absent()

    with :ok <- fenced(revision, fence),
         {:ok, profile} <- build(saved, params) do
      original = if fence == RoutingChanges.absent(), do: nil, else: name
      expected = if fence == RoutingChanges.absent(), do: nil, else: fence

      case RoutingChanges.put_profile(scope, original, profile, expected) do
        {:ok, _document} ->
          {:ok,
           %{summary: "Saved routing profile #{name}: #{RoutingChanges.profile_text(profile)}."}}

        {:error, reason} when is_atom(reason) ->
          {:error, reason}

        {:error, reason} ->
          {:error, message(reason)}
      end
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp fenced(fence, fence), do: :ok
  defp fenced(_revision, _fence), do: {:error, :stale_revision}

  defp message(:stale_revision), do: "The routing profile changed since this was planned."
  defp message(reason), do: RoutingChanges.refusal(reason)
end
