defmodule Ixway.Gateway.Routing.TaskIntent do
  @moduledoc """
  Prefers an operator-configured lane of models for the kind of work a
  request is doing.

  ## What it decides

  An operator names tasks on the profile (`architecture`, `ui`, `subagent`,
  ...) and, for each, the profile targets that should serve it, in order. A
  request whose task is known moves that task's surviving targets to the
  front in their configured order; every other candidate keeps declared order
  behind them. It is a permutation and nothing else: the router's hard
  filters, policy, reserves, floors and cooldowns all run outside it, so a
  task can never add or re-admit a candidate a filter excluded.

  ## Where the task comes from

  Sources are consulted in precedence order (`sources/0`), and the first
  that names a task the profile defines wins:

    1. **Explicit**: the client's `x-ixway-task: <label>` header. Advisory: it
       only reorders eligible targets and grants no authority. A label the
       profile does not define, or a malformed value, is ignored — never a
       4xx, because it constrains nothing — and recorded as
       `unknown_explicit_task` without echoing the value.
    2. **Agent**: the plug's already-resolved agent identity, bounded to
       `:subagent | :main`. A sub-agent request takes the reserved `subagent`
       task when the profile defines one. Client-asserted, so reorder-only.

    3. **Judged**: a System One `kind` judgment of this exact ask (ADR-0287),
       made off the request path after an earlier request with the same ask
       settled (`Ixway.Routing.Intelligence.Worker`), read from the scoped
       ETS cache. Only an accepted label at or above `threshold` decides.
    4. **Carried**: the session's last accepted judged label, reused for a
       new ask until a decisive judgment replaces it (a confident other
       task replaces it, a confident `other` clears it; an uncertain one
       leaves it, recorded) or it is older than `carry_ttl_ms/0`.
    5. **Blocking**: with `discovery: "blocking"`, the install-wide consent
       `routing.task_intent.on_path` and `mode: :enforce`, one synchronous
       judge call (`Ixway.Gateway.Routing.TaskIntent.Judge`) for an ask never
       judged. Never in a preview or quote, and never in shadow (an
       observe-only key included), where it could change nothing.

  Judged, carried and blocking labels are scoped to
  `{virtual key, session, intent, evidence_generation/2}`, the generation
  partitioning `generation/2` by agent, so a sub-agent never inherits or
  overwrites the main thread's label. None is consulted for a private key,
  a session the client did not name, an ask a judge cannot read, or a
  judge that is missing, disabled or not allowed for the profile's
  residency; ixway's own traffic never reaches a source at all.

  Anything uncertain falls back: declared order is returned with a recorded
  `fallback` reason, which is what lets the router reinstate a requested-tier
  floor under `requested_tier: :hint`. The reason is one of `fallback_reasons/0`.

  ## The session pin

  A decided replay names the task as `pin_scope`. Under `mode: :enforce` the
  router keys the session pin on `{session, intent, task}` for it, so one
  session holds one pin per task; an unlabelled or fallen-back request uses
  the ordinary `{session, intent}` pin. Shadow mode never scopes a pin, so a
  shadowed profile dispatches exactly what declared order would.

  ## Options

    * `tasks` — required, 1..#{16} entries of
      `%{name: "ui", definition: "…", targets: [%{backend: "…", model: "…"}]}`.
      Names match `^[a-z][a-z0-9_]{0,31}$`, are unique, and are never
      `unknown` or `other`. `definition` is one line of at most 240
      characters, required when a `judge` is named except on `subagent`.
      Every target must be one of the profile's own primary targets
      (`validate_targets/2`, at intent load).
    * `judge` — a `routing.system_one.profiles` entry, or absent.
    * `discovery` — `"deferred"` (default), `"blocking"` or `"off"`. `off`
      disables the judged, carried and blocking sources; the header and the
      agent signal still apply. Without a judge, `blocking` has nothing to
      block on; readiness says so.
    * `threshold` — in `(0.5, 1.0]`, default `0.9`: the least probability
      a judged or carried label is accepted at.

  ## What a replay records

  The label, its source (`header`, `agent`, `judge`, `carried`, `blocking`),
  the judgment's probability, id and age, the ask hash and generations, and
  what each judge source met. Never request text, and never a header value
  that is not a defined task.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.Key
  alias Ixway.Gateway.Routing.SystemOne
  alias Ixway.Gateway.Routing.SystemOne.{Cache, Input}
  alias Ixway.Gateway.Routing.TaskIntent.Judge
  alias Ixway.Operator.Settings
  alias Ixway.Routing.Intelligence.Config

  @version 1
  @known_opts [:tasks, :judge, :discovery, :threshold]
  @task_keys [:name, :definition, :targets]
  @max_tasks 16
  @max_lane 32
  @max_definition 240
  # Graphemes bound what an operator reads; bytes bound what one grapheme
  # built of combining marks could otherwise make of it.
  @max_definition_bytes 960
  @max_judge 128
  @default_threshold 0.9
  @discoveries ~w(deferred blocking off)
  @reserved ~w(unknown other)
  @subagent "subagent"
  @name ~r/\A[a-z][a-z0-9_]{0,31}\z/
  # A header value is bounded before anything else reads it.
  @max_header 64
  # A judged or carried label is usable for a day after it was judged: the
  # session pin's own idle lifetime (ADR-0287). Only a decisive judgment
  # restarts it, so a run of uncertain ones cannot keep a label forever.
  @carry_ttl_ms 86_400_000
  @on_path_setting "routing.task_intent.on_path"
  @timeout_setting "routing.task_intent.timeout_blocking_ms"
  @default_blocking_timeout_ms 1_000
  # The setting's own ceiling (`Ixway.Operator.Settings`), held here too.
  @max_blocking_timeout_ms 5_000

  @fallback_reasons ~w(no_label unknown_explicit_task low_confidence unknown_task stale
                       judge_unavailable judge_timeout targets_unavailable internal_request
                       private discovery_off ask_unavailable)

  @typedoc """
  What the plug states about the request. `explicit` and `agent` are
  bounded and content-free and are what the sources read. `private` keeps a
  private key's traffic away from any judge. `key` and `request_id` are
  only for a blocking judge call's budget check and ledger row, and
  `requested_at` keys its claim on the request's arrival as the deferred
  worker does; none is ever recorded in a replay.
  """
  @type signals :: %{
          required(:explicit) => nil | :malformed | {:label, String.t()},
          required(:agent) => :subagent | :main,
          optional(:private) => boolean(),
          optional(:key) => map() | nil,
          optional(:request_id) => String.t() | nil,
          optional(:requested_at) => DateTime.t() | nil
        }

  @doc "The closed vocabulary a fallback replay's `fallback` is drawn from."
  @spec fallback_reasons() :: [String.t()]
  def fallback_reasons, do: @fallback_reasons

  @doc "The name of the reserved task a sub-agent request takes."
  @spec subagent() :: String.t()
  def subagent, do: @subagent

  @doc """
  The bounded signals the plug derives from a request: the `x-ixway-task`
  header's value (nil when absent) and the resolved agent/parent ids.

  A parent id marks a sub-agent. An agent id without one does not: under the
  `x-ixway-agent-id` convention the root agent carries an id as well. Pass
  `agent_header: :claude_code` to `signals/4` when the id came from
  `x-claude-code-agent-id`, whose main loop sends none.

  The header is never echoed: a value that is not a well-formed label is
  `:malformed`, and a well-formed one the profile does not define is told
  apart only by the strategy, which records the fact and not the value.
  """
  @spec signals(
          header :: String.t() | nil,
          agent_id :: String.t() | nil,
          parent_agent_id :: String.t() | nil
        ) :: signals()
  def signals(header, agent_id, parent_agent_id) do
    %{explicit: explicit(header), agent: agent(:ixway, agent_id, parent_agent_id)}
  end

  @doc """
  `signals/3` plus what a judge needs to know about the authenticating key:
  whether it is private (`Ixway.Gateway.Key.private?/1`), and the key and
  request id a blocking call is budgeted and ledgered against. `agent_header`
  (`:claude_code | :ixway`, default `:ixway`) names the header the agent id
  came from.
  """
  @spec signals(
          header :: String.t() | nil,
          agent_id :: String.t() | nil,
          parent_agent_id :: String.t() | nil,
          request :: keyword()
        ) :: signals()
  def signals(header, agent_id, parent_agent_id, request) do
    key = Keyword.get(request, :key)

    agent = agent(Keyword.get(request, :agent_header, :ixway), agent_id, parent_agent_id)

    %{explicit: explicit(header), agent: agent}
    |> Map.merge(%{
      private: Key.private?(key),
      key: key,
      request_id: Keyword.get(request, :request_id),
      requested_at: Keyword.get(request, :requested_at)
    })
  end

  defp explicit(nil), do: nil

  defp explicit(value) when is_binary(value) and byte_size(value) <= @max_header do
    label = value |> String.trim() |> String.downcase()
    if Regex.match?(@name, label), do: {:label, label}, else: :malformed
  end

  defp explicit(_value), do: :malformed

  # A parent id always marks a sub-agent. An agent id alone does so only in
  # Claude Code's shape, where the main loop sends none; under the
  # `x-ixway-agent-id` convention the root carries an id too (docs/api.md), so
  # there an id without a parent is the root.
  defp agent(_header, _agent_id, parent) when is_binary(parent) and parent != "", do: :subagent

  defp agent(:claude_code, agent_id, _parent) when is_binary(agent_id) and agent_id != "",
    do: :subagent

  defp agent(_header, _agent_id, _parent), do: :main

  # ── Options ──

  @impl true
  def options do
    [
      %{key: :tasks, label: "Tasks", type: :tasks, default: nil, required: true},
      %{key: :judge, label: "Judge", type: :judge, default: nil},
      %{
        key: :discovery,
        label: "Discovery",
        type:
          {:enum,
           [
             {"After the request", "deferred"},
             {"Before the first request", "blocking"},
             {"Header and agent only", "off"}
           ]},
        default: "deferred"
      },
      %{
        key: :threshold,
        label: "Judge threshold",
        type: {:number, 0.5, 1},
        default: @default_threshold
      }
    ]
  end

  @impl true
  @spec validate_opts(opts :: keyword()) :: :ok | {:error, String.t()}
  def validate_opts(opts) when is_list(opts) do
    with :ok <- keyword(opts),
         :ok <- known_keys(opts),
         :ok <- judge_opt(opts[:judge]),
         {:ok, _discovery} <- discovery_opt(opts),
         {:ok, _threshold} <- threshold_opt(opts) do
      tasks_opt(opts[:tasks], not is_nil(opts[:judge]))
    end
  end

  def validate_opts(_opts), do: {:error, "options must be a keyword list"}

  @doc """
  Checks every task target is one of the profile's own primary targets, at
  intent load (`Ixway.Gateway.Intent.from_config!/1`). A reserve fallback is
  not one: it never reaches a strategy.
  """
  @impl true
  @spec validate_targets(targets :: [map()], opts :: keyword()) :: :ok | {:error, String.t()}
  def validate_targets(targets, opts) do
    allowed = MapSet.new(targets, &{&1.backend, &1.model})

    case for(
           task <- opts[:tasks] || [],
           target <- task.targets,
           not MapSet.member?(allowed, {target.backend, target.model}),
           do: "#{task.name}: #{target.backend}/#{target.model}"
         ) do
      [] ->
        :ok

      outside ->
        {:error, "task targets must be the profile's own models: #{Enum.join(outside, ", ")}"}
    end
  end

  defp keyword(opts) do
    if Keyword.keyword?(opts), do: :ok, else: {:error, "options must be a keyword list"}
  end

  defp known_keys(opts) do
    case Keyword.keys(opts) -- @known_opts do
      [] -> :ok
      unknown -> {:error, "unknown option(s) #{inspect(unknown)}"}
    end
  end

  defp judge_opt(nil), do: :ok

  defp judge_opt(judge) when is_binary(judge) and judge != "" and byte_size(judge) <= @max_judge,
    do: :ok

  defp judge_opt(_judge), do: {:error, "judge must name a System One judge"}

  defp discovery_opt(opts) do
    case Keyword.get(opts, :discovery, "deferred") do
      value when is_atom(value) and not is_nil(value) -> discovery_value(Atom.to_string(value))
      value -> discovery_value(value)
    end
  end

  defp discovery_value(value) when value in @discoveries, do: {:ok, value}

  defp discovery_value(_value),
    do: {:error, "discovery must be one of #{Enum.join(@discoveries, ", ")}"}

  defp threshold_opt(opts) do
    case Keyword.get(opts, :threshold, @default_threshold) do
      value when is_number(value) and value > 0.5 and value <= 1 -> {:ok, value * 1.0}
      _other -> {:error, "threshold must be a number above 0.5 and at most 1.0"}
    end
  end

  defp tasks_opt(tasks, judged?) when is_list(tasks) and tasks != [] do
    names = Enum.map(tasks, &task_name/1)

    cond do
      length(tasks) > @max_tasks ->
        {:error, "tasks holds at most #{@max_tasks} entries"}

      length(Enum.uniq(names)) != length(names) ->
        {:error, "task names must be unique"}

      true ->
        Enum.find_value(tasks, :ok, &task_error(&1, judged?))
    end
  end

  defp tasks_opt(_tasks, _judged?),
    do: {:error, "tasks must list 1 to #{@max_tasks} tasks, each with a name and targets"}

  defp task_error(task, judged?) do
    case task(task, judged?) do
      :ok -> nil
      error -> error
    end
  end

  defp task_name(%{name: name}), do: name
  defp task_name(_task), do: nil

  defp task(%{name: name, targets: targets} = task, judged?) when is_map(task) do
    with :ok <- task_keys(task),
         :ok <- name(name),
         :ok <- definition(name, Map.get(task, :definition), judged?) do
      lane(name, targets)
    end
  end

  defp task(_task, _judged?), do: {:error, "each task needs a name and targets"}

  defp task_keys(task) do
    case Map.keys(task) -- @task_keys do
      [] -> :ok
      unknown -> {:error, "unknown task field(s) #{inspect(unknown)}"}
    end
  end

  defp name(name) when is_binary(name) and name in @reserved,
    do: {:error, "task name #{name} is reserved"}

  defp name(name) when is_binary(name) do
    if Regex.match?(@name, name),
      do: :ok,
      else: {:error, "task names are lowercase letters, digits and _, starting with a letter"}
  end

  defp name(_name), do: {:error, "task names are lowercase letters, digits and _"}

  defp definition(_name, nil, false), do: :ok
  defp definition(@subagent, nil, _judged?), do: :ok
  defp definition(name, nil, true), do: {:error, "task #{name} needs a definition for the judge"}

  defp definition(name, text, _judged?) when is_binary(text) do
    cond do
      String.trim(text) == "" -> {:error, "task #{name}'s definition is empty"}
      String.contains?(text, ["\n", "\r"]) -> {:error, "task #{name}'s definition is one line"}
      String.length(text) > @max_definition -> {:error, "task #{name}'s definition is too long"}
      byte_size(text) > @max_definition_bytes -> {:error, "task #{name}'s definition is too long"}
      true -> :ok
    end
  end

  defp definition(name, _text, _judged?), do: {:error, "task #{name}'s definition is text"}

  defp lane(name, targets) when is_list(targets) and targets != [] do
    cond do
      length(targets) > @max_lane ->
        {:error, "task #{name} lists at most #{@max_lane} targets"}

      not Enum.all?(targets, &target?/1) ->
        {:error, "task #{name}'s targets are each a backend and a model"}

      length(Enum.uniq(targets)) != length(targets) ->
        {:error, "task #{name} lists a target twice"}

      true ->
        :ok
    end
  end

  defp lane(name, _targets), do: {:error, "task #{name} needs at least one target"}

  defp target?(%{backend: backend, model: model} = target)
       when map_size(target) == 2 and is_binary(backend) and backend != "" and is_binary(model) and
              model != "",
       do: true

  defp target?(_target), do: false

  # ── Generation ──

  @doc """
  The taxonomy's identity: a fingerprint over the task list (names,
  definitions, targets in order), the judge and the threshold, scoped to
  the intent. Editing any of them changes it, so a label judged or carried
  under an older taxonomy can never be read under a newer one.
  """
  @spec generation(intent :: map(), opts :: keyword()) :: String.t()
  def generation(intent, opts) do
    {:ok, threshold} = threshold_opt(opts)

    tasks =
      for task <- opts[:tasks] || [] do
        {task.name, Map.get(task, :definition), Enum.map(task.targets, &{&1.backend, &1.model})}
      end

    Config.fingerprint({@version, intent.name, tasks, opts[:judge], threshold})
  end

  # ── Ranking ──

  @impl true
  def rank(%{key_role: role}, candidates, _opts) when is_binary(role) and role != "" do
    {:ranked, candidates, record(internal_features(), nil, "internal_request")}
  end

  def rank(context, candidates, opts) do
    signals = Map.get(context, :task_signals) || %{}

    walk = %{
      context: context,
      opts: opts,
      signals: signals,
      defined: MapSet.new(opts[:tasks], & &1.name),
      features: features(context.intent, opts, signals),
      scope: nil
    }

    case discover(walk) do
      {:label, label, source, features} ->
        features = Map.merge(features, %{"label" => label, "source" => source})
        lane_ranking(candidates, opts, label, features)

      {:none, reason, features} ->
        {:ranked, candidates, record(features, nil, reason)}
    end
  end

  @doc """
  The sources in precedence order. Each takes the walk so far (the request
  context, the opts, the signals and the features recorded so far) and
  answers `{:label, name, source, walk}` for a task the profile defines, or
  `{:next, walk}` to defer to the next.
  """
  @spec sources() :: [atom()]
  def sources, do: [:explicit, :agent, :judged, :carried, :blocking]

  defp discover(walk) do
    Enum.reduce_while(sources(), {:next, walk}, fn source, {:next, walk} ->
      case source(source, walk) do
        {:label, _label, _source, _walk} = found -> {:halt, found}
        {:next, walk} -> {:cont, {:next, walk}}
      end
    end)
    |> case do
      {:next, walk} ->
        features = judge_wanted(walk)
        {:none, none_reason(walk.opts, features), features}

      {:label, label, source, walk} ->
        {:label, label, source, judge_wanted(walk)}
    end
  end

  defp source(:explicit, %{signals: %{explicit: {:label, label}}} = walk) do
    if MapSet.member?(walk.defined, label),
      do: {:label, label, "header", note(walk, "explicit", "defined")},
      else: {:next, note(walk, "explicit", "unknown_explicit_task")}
  end

  defp source(:explicit, %{signals: %{explicit: :malformed}} = walk),
    do: {:next, note(walk, "explicit", "unknown_explicit_task")}

  defp source(:explicit, walk), do: {:next, walk}

  defp source(:agent, %{signals: %{agent: :subagent}} = walk) do
    if MapSet.member?(walk.defined, @subagent),
      do: {:label, @subagent, "agent", walk},
      else: {:next, walk}
  end

  defp source(:agent, walk), do: {:next, walk}

  defp source(:judged, walk) do
    case judge_scope(walk) do
      {:ok, scope, walk} -> judged(walk, scope, "judge")
      {:error, walk} -> {:next, walk}
    end
  end

  defp source(:carried, %{scope: {:ok, scope}} = walk) do
    if walk.features["judged"] == "unknown_task_outside",
      do: {:next, walk},
      else: carried(walk, scope)
  end

  defp source(:carried, walk), do: {:next, walk}

  defp source(:blocking, %{scope: {:ok, scope}} = walk) do
    cond do
      discovery(walk.opts) != "blocking" -> {:next, walk}
      walk.features["judged"] not in ["none", "stale"] -> {:next, walk}
      not on_path?() -> {:next, note(walk, "blocking", "consent_off")}
      Map.get(walk.context, :preview) == true -> {:next, note(walk, "blocking", "preview")}
      # Shadow, and an observe-only key the router shadows, cannot change
      # what is dispatched: a call there would only add latency. The
      # deferred judge still reads the ask after it settles.
      Map.get(walk.context.intent, :mode) != :enforce -> {:next, note(walk, "blocking", "shadow")}
      true -> blocking(walk, scope)
    end
  end

  defp source(:blocking, walk), do: {:next, walk}

  # ── Judged evidence ──

  # Everything a judged, carried or blocking label needs, resolved once: a
  # named, enabled judge allowed for the profile's residency, a client-named
  # session, a key that is not private, and an ask the judge could read.
  # Nothing here reads Postgres: the judge profile is a settings-cache read
  # and the ask is projected from the bytes in hand, as System One does.
  defp judge_scope(%{scope: {:ok, scope}} = walk), do: {:ok, scope, walk}
  defp judge_scope(%{scope: {:error, _reason}} = walk), do: {:error, walk}

  defp judge_scope(walk) do
    case resolve_scope(walk) do
      {:ok, scope} ->
        walk = %{walk | scope: {:ok, scope}}

        walk =
          walk
          |> note("ask_hash", scope.ask_hash)
          |> note("evidence_generation", scope.generation)
          |> note("judge", "ready")

        {:ok, scope, walk}

      {:error, reason} ->
        {:error, %{note(walk, "judge", reason) | scope: {:error, reason}}}
    end
  end

  defp resolve_scope(%{opts: opts, context: context, signals: signals}) do
    with {:ok, judge} <- named_judge(opts),
         :ok <- discovery_on(opts),
         :ok <- something_to_judge(opts),
         {:ok, session} <- client_session(context),
         :ok <- not_private(signals),
         {:ok, profile} <- judge_profile(judge, context.intent),
         {:ok, ask} <- ask(context) do
      generation = evidence_generation(generation(context.intent, opts), agent_of(signals))
      ask_hash = SystemOne.ask_hash(ask)
      key_id = context[:virtual_key_id]

      {:ok,
       %{
         judge: judge,
         profile: profile,
         ask: ask,
         ask_hash: ask_hash,
         generation: generation,
         session: session,
         key_id: key_id,
         intent: context.intent.name,
         exact_key:
           SystemOne.cache_key(key_id, session, context.intent.name, generation, ask_hash),
         carry_key: carry_key(key_id, session, context.intent.name, generation)
       }}
    end
  end

  defp named_judge(opts) do
    case opts[:judge] do
      judge when is_binary(judge) -> {:ok, judge}
      _none -> {:error, "none"}
    end
  end

  defp discovery_on(opts), do: if(discovery(opts) == "off", do: {:error, "off"}, else: :ok)

  # A profile whose only task is the sub-agent lane offers a judge nothing
  # to choose; asking would claim and exclude a judgment per ask.
  defp something_to_judge(opts),
    do: if(judgeable_tasks(opts) == [], do: {:error, "nothing_to_judge"}, else: :ok)

  defp client_session(%{session_id: session}) when is_binary(session), do: {:ok, session}
  defp client_session(_context), do: {:error, "no_session"}

  defp not_private(%{private: true}), do: {:error, "private"}
  defp not_private(_signals), do: :ok

  defp judge_profile(judge, intent) do
    with {:ok, %{"enabled" => true} = profile} <- Config.fetch(judge),
         true <- Config.allowed?(profile, Map.get(intent, :residency)) do
      {:ok, profile}
    else
      _ -> {:error, "judge_unavailable"}
    end
  end

  defp ask(%{parsed_body: body}) do
    case Input.ask(body) do
      {:ok, ask} -> {:ok, ask}
      :error -> {:error, "ask_unavailable"}
    end
  end

  defp ask(_context), do: {:error, "ask_unavailable"}

  defp agent_of(%{agent: :subagent}), do: :subagent
  defp agent_of(_signals), do: :main

  # This exact ask's own judgment. Only a fresh accepted label decides;
  # every other outcome is noted, so a later source and the fallback reason
  # can say what the judge said.
  defp judged(walk, scope, source) do
    case Cache.lookup(scope.exact_key) do
      {:ok, %{"kind" => kind}} -> judged_kind(walk, kind, source)
      {:ok, _other_purposes} -> {:next, note(walk, "judged", "none")}
      :none -> {:next, note(walk, "judged", "none")}
      :unavailable -> {:next, note(walk, "judged", unavailable())}
    end
  end

  defp judged_kind(walk, kind, source) do
    age = age_ms(kind["evaluated_at_ms"])
    walk = evidence_notes(walk, kind, age)

    cond do
      not fresh?(age) ->
        {:next, note(walk, "judged", "stale")}

      kind["reason"] == "outside_tasks" ->
        {:next, note(walk, "judged", "unknown_task_outside")}

      is_binary(kind["reason"]) ->
        {:next, note(walk, "judged", kind["reason"])}

      accepted?(walk, kind) ->
        {:label, kind["label"], source, note(walk, "judged", "accepted")}

      true ->
        {:next, note(walk, "judged", "low_confidence")}
    end
  end

  # The session's carried label: the last accepted judgment of any earlier
  # ask in this scope, until a decisive newer one replaces it or it ages
  # out. An uncertain judgment since then leaves it in place, recorded.
  defp carried(walk, scope) do
    case Cache.lookup(scope.carry_key) do
      {:ok, %{"carry" => %{"accepted" => %{} = accepted} = carry}} ->
        age = age_ms(accepted["evaluated_at_ms"])

        cond do
          not fresh?(age) ->
            {:next, note(walk, "carried", "stale")}

          accepted?(walk, accepted) ->
            walk =
              walk
              |> evidence_notes(accepted, age)
              |> note("carried", carried_note(carry, accepted))

            {:label, accepted["label"], "carried", walk}

          true ->
            {:next, note(walk, "carried", "undefined")}
        end

      {:ok, %{"carry" => _cleared_or_uncertain}} ->
        {:next, note(walk, "carried", "none")}

      {:ok, _other} ->
        {:next, note(walk, "carried", "none")}

      :none ->
        {:next, note(walk, "carried", "none")}

      :unavailable ->
        {:next, note(walk, "carried", unavailable())}
    end
  end

  # A cache that refused new keys is told apart from one not yet warmed: a
  # full node cannot read a judgment back, so it does not block on one, but
  # it still asks for the deferred judgment (`judge_wanted`), which every
  # other node, and this one after a restart, can use.
  defp unavailable, do: if(Cache.full?(), do: "cache_full", else: "unavailable")

  # Whether a newer judgment, uncertain, has been seen since the label was
  # accepted: the label is still carried, and the record says so.
  defp carried_note(%{"latest" => %{"judgment_id" => latest}}, %{"judgment_id" => accepted})
       when latest != accepted,
       do: "carried_over_uncertain"

  defp carried_note(_carry, _accepted), do: "carried"

  defp accepted?(walk, evidence) do
    label = evidence["label"]
    probability = evidence["probability"]

    is_binary(label) and label != @subagent and MapSet.member?(walk.defined, label) and
      is_number(probability) and probability >= threshold(walk.opts)
  end

  defp evidence_notes(walk, evidence, age) do
    walk
    |> note("probability", evidence["probability"])
    |> note("judgment_id", evidence["judgment_id"])
    |> note("evidence_age_ms", age)
  end

  defp age_ms(at) when is_integer(at), do: max(System.system_time(:millisecond) - at, 0)
  defp age_ms(_at), do: nil

  defp fresh?(age), do: is_integer(age) and age <= @carry_ttl_ms

  # ── Blocking ──

  # One synchronous judge call, only when nothing earlier named a task and
  # this ask was never judged (ADR-0287). The judge stores what it learns in
  # the same cache a deferred judgment fills, so the result is read back
  # through the judged and carried sources: this request takes it as
  # `blocking`, and a concurrent request that shared the call takes the
  # session's carried label.
  defp blocking(walk, scope) do
    request = %{
      scope: scope,
      tasks: judgeable_tasks(walk.opts),
      threshold: threshold(walk.opts),
      signals: walk.signals,
      project_id: Map.get(walk.context, :project_id),
      timeout_ms: blocking_timeout_ms()
    }

    case Judge.call(request) do
      :ok ->
        case judged(walk, scope, "blocking") do
          {:label, label, source, walk} ->
            {:label, label, source, note(walk, "blocking", "judged")}

          {:next, %{features: %{"judged" => judged}} = walk} when judged in ["none", "stale"] ->
            # The call judged another ask in this scope (or its judgment was
            # not cached here): this ask takes the session's carried label
            # and is still wanted for a deferred judgment of its own.
            carried(note(walk, "blocking", "shared"), scope)

          {:next, walk} ->
            {:next, note(walk, "blocking", "judged")}
        end

      {:error, reason} ->
        {:next, note(walk, "blocking", Atom.to_string(reason))}
    end
  end

  @doc "The tasks a judge is asked to choose between: every task but `subagent`."
  @spec judgeable_tasks(opts :: keyword()) :: [%{name: String.t(), definition: String.t()}]
  def judgeable_tasks(opts) do
    for %{name: name} = task <- opts[:tasks] || [],
        name != @subagent,
        is_binary(Map.get(task, :definition)),
        do: %{name: name, definition: task.definition}
  end

  @doc "The install-wide consent a blocking judge call needs (default on)."
  @spec on_path_setting() :: String.t()
  def on_path_setting, do: @on_path_setting

  @doc "Whether an operator has consented to a task judge call on the request path."
  @spec on_path?() :: boolean()
  def on_path?, do: Settings.value!(@on_path_setting) == true

  @doc """
  How long a blocking task judge step may hold a request (default
  #{@default_blocking_timeout_ms} ms, at most #{@max_blocking_timeout_ms} ms).
  """
  @spec blocking_timeout_ms() :: pos_integer()
  def blocking_timeout_ms do
    case Settings.value!(@timeout_setting) do
      value when is_integer(value) and value > 0 -> min(value, @max_blocking_timeout_ms)
      _unset -> @default_blocking_timeout_ms
    end
  end

  # ── Scopes ──

  @doc """
  The cache generation a `kind` judgment is stored under: the taxonomy's
  `generation/2`, partitioned by agent, so a sub-agent's asks never share
  a carried label with the main thread's.
  """
  @spec evidence_generation(generation :: String.t(), agent :: :main | :subagent) :: String.t()
  def evidence_generation(generation, agent) when agent in [:main, :subagent],
    do: Config.fingerprint({:task_intent_evidence, generation, agent})

  @doc "The cache key of a session's carried label (ADR-0287)."
  @spec carry_key(
          key_id :: term(),
          session :: String.t(),
          intent :: String.t(),
          generation :: String.t()
        ) :: tuple()
  def carry_key(key_id, session, intent, generation),
    do: {:task_carry, key_id, session, intent, generation}

  @doc "How long a judged or carried label stays usable after it was judged."
  @spec carry_ttl_ms() :: pos_integer()
  def carry_ttl_ms, do: @carry_ttl_ms

  # ── Fallback ──

  # Whether a deferred judgment of this request would teach the session
  # anything: the judge was consulted, and this ask has no fresh judgment.
  # A request a header, the agent signal or a blocking call of its own ask
  # decided, or whose ask was judged already, schedules nothing; one that
  # shared another ask's blocking call, or met a full cache, still does.
  defp judge_wanted(walk) do
    wanted =
      match?({:ok, _scope}, walk.scope) and
        walk.features["judged"] in ["none", "stale", "cache_full"] and
        walk.features["blocking"] != "judged"

    Map.put(walk.features, "judge_wanted", wanted)
  end

  # The most informative reason a request with no label falls back for: a
  # header naming nothing the profile defines says more than silence, and
  # what the judge path met says more than "no label".
  defp none_reason(opts, features) do
    cond do
      features["explicit"] == "unknown_explicit_task" -> "unknown_explicit_task"
      discovery(opts) == "off" -> "discovery_off"
      true -> judge_reason(features) || "no_label"
    end
  end

  defp judge_reason(%{"judge" => "private"}), do: "private"
  defp judge_reason(%{"judge" => "ask_unavailable"}), do: "ask_unavailable"
  defp judge_reason(%{"judge" => "judge_unavailable"}), do: "judge_unavailable"
  defp judge_reason(%{"blocking" => "judge_timeout"}), do: "judge_timeout"

  # Any other refusal of a call that was due (local admission, the key's
  # budget, a failing judge) is the judge being unavailable to this request.
  defp judge_reason(%{"blocking" => refusal})
       when is_binary(refusal) and
              refusal not in ~w(consent_off preview shadow sampled_out judged shared),
       do: "judge_unavailable"

  defp judge_reason(%{"judged" => "unknown_task_outside"}), do: "unknown_task"

  defp judge_reason(%{"judged" => reason}) when reason in ~w(unknown_task low_confidence),
    do: reason

  defp judge_reason(%{"judged" => judged}) when judged in ~w(unavailable cache_full),
    do: "judge_unavailable"

  defp judge_reason(%{"judged" => "stale"}), do: "stale"
  defp judge_reason(%{"carried" => "stale"}), do: "stale"
  defp judge_reason(_features), do: nil

  defp discovery(opts) do
    {:ok, discovery} = discovery_opt(opts)
    discovery
  end

  defp threshold(opts) do
    {:ok, threshold} = threshold_opt(opts)
    threshold
  end

  defp note(walk, key, value), do: %{walk | features: Map.put(walk.features, key, value)}

  defp lane_ranking(candidates, opts, label, features) do
    %{targets: targets} = Enum.find(opts[:tasks], &(&1.name == label))
    lane = Enum.filter(targets, &(&1 in candidates))

    features =
      Map.merge(features, %{"lane_size" => length(targets), "lane_available" => length(lane)})

    case lane do
      [] ->
        {:ranked, candidates, record(features, nil, "targets_unavailable")}

      lane ->
        {:ranked, lane ++ (candidates -- lane), record(features, label, nil)}
    end
  end

  defp features(intent, opts, signals) do
    %{
      "generation" => generation(intent, opts),
      "label" => nil,
      "source" => nil,
      "probability" => nil,
      "ask_hash" => nil,
      "explicit" => if(Map.get(signals, :explicit), do: nil, else: "absent"),
      "agent" => signals |> Map.get(:agent) |> agent_feature()
    }
  end

  # An internal request is refused before anything about it is read.
  defp internal_features do
    %{
      "generation" => nil,
      "label" => nil,
      "source" => nil,
      "probability" => nil,
      "ask_hash" => nil
    }
  end

  defp agent_feature(agent) when agent in [:subagent, :main], do: Atom.to_string(agent)
  defp agent_feature(_agent), do: nil

  defp record(features, label, fallback) do
    %{
      strategy: "task_intent",
      version: @version,
      feature_values: features,
      scores: [],
      verdict: if(fallback, do: "fallback", else: "task_lane"),
      pin_scope: label,
      fallback: fallback
    }
  end

  # ── Replay ──

  @doc """
  Re-derives the ranking from the label and source this strategy recorded.
  The lane is recomputed from `opts`, so an evaluation can try a different
  task-to-target mapping over the same recorded labels; a recorded fallback
  stays one. A judged, carried or blocking label recorded below a replayed
  `threshold` falls back as `low_confidence`, so a threshold sweep needs no
  new judgment.
  """
  @impl true
  def replay(
        %{"strategy" => "task_intent", "version" => @version} = recorded,
        _ctx,
        candidates,
        opts
      ) do
    features = recorded["feature_values"] || %{}
    defined = MapSet.new(opts[:tasks] || [], & &1.name)

    case {features["label"], features["source"]} do
      {label, source} when is_binary(label) and is_binary(source) ->
        replay_label(candidates, opts, defined, label, source, features)

      _unlabelled ->
        {:ranked, candidates, record(features, nil, recorded["fallback"] || "no_label")}
    end
  end

  def replay(_recorded, _context, _candidates, _opts), do: :fallback

  defp replay_label(candidates, opts, defined, label, source, features) do
    cond do
      not MapSet.member?(defined, label) ->
        {:ranked, candidates, record(features, nil, replay_miss(source))}

      below_threshold?(source, features["probability"], opts) ->
        {:ranked, candidates, record(features, nil, "low_confidence")}

      true ->
        lane_ranking(candidates, opts, label, features)
    end
  end

  defp below_threshold?(source, probability, opts) when source in ~w(judge carried blocking),
    do: not is_number(probability) or probability < threshold(opts)

  defp below_threshold?(_source, _probability, _opts), do: false

  defp replay_miss("header"), do: "unknown_explicit_task"
  defp replay_miss(_source), do: "no_label"
end
