defmodule Ixway.Gateway.Routing.Escalation do
  @moduledoc """
  Efficient-first, answer-aware routing between requests (ADR-0092).

  `call: :off` is the default. `:deferred` consents to a background judge;
  intent shadow/enforce, requested-tier floor and pin still govern dispatch.
  A ready empty cache means an explicit initial efficient choice, not an
  adequate-answer judgment. Unavailable state declines. Latches are scoped
  to the configuration generation, including mode, pool and operator `epoch`.
  Changing an epoch starts new evidence; nothing automatically de-escalates.
  """
  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.Routing.Classifier.{Ask, Document}
  alias Ixway.Gateway.Routing.Escalation.Cache

  @classes [:light, :standard, :frontier]
  @answer_revision "answer@3"
  @opts [:model, :prompt_file, :call, :capable, :efficient, :epoch, :timeout_ms, :client]

  @impl true
  def options do
    [
      %{key: :model, label: "Judge model", type: :text, default: nil, required: true},
      %{key: :prompt_file, label: "Prompt file", type: :text, default: nil, required: true},
      %{
        key: :call,
        label: "Call",
        type: {:enum, [{"Off", "off"}, {"Deferred: after each answer", "deferred"}]},
        default: "off"
      },
      %{key: :capable, label: "Escalates to", type: :class, default: "frontier"},
      %{key: :efficient, label: "Starts on", type: :class, default: "standard"},
      %{key: :epoch, label: "Evidence epoch", type: :text, default: "1"},
      %{
        key: :timeout_ms,
        label: "Judge timeout (ms)",
        type: {:integer, 1, 60_000},
        default: 10_000
      }
    ]
  end

  @impl true
  def validate_opts(opts) when is_list(opts) do
    valid = Keyword.keyword?(opts) and Keyword.keys(opts) -- @opts == []

    if valid and valid_values?(opts) and valid_tiers?(opts) do
      with {:ok, _} <- Document.load(opts[:prompt_file]) do
        validate_client(opts)
      end
    else
      {:error,
       "escalation requires model, prompt_file, distinct tier classes, call off/deferred, string epoch and timeout_ms in 1..60000"}
    end
  end

  def validate_opts(_opts), do: {:error, "escalation opts must be a keyword list"}

  @doc "The bounded answer/work projection revision included in policy generations."
  @spec answer_revision() :: String.t()
  def answer_revision, do: @answer_revision

  defp valid_values?(opts) do
    timeout = Keyword.get(opts, :timeout_ms, 10_000)

    is_binary(opts[:model]) and opts[:model] != "" and
      Keyword.get(opts, :call, :off) in [:off, :deferred] and
      is_binary(Keyword.get(opts, :epoch, "1")) and is_integer(timeout) and timeout in 1..60_000
  end

  defp valid_tiers?(opts) do
    capable = Keyword.get(opts, :capable, :frontier)
    efficient = Keyword.get(opts, :efficient, :standard)
    capable in @classes and efficient in @classes and capable != efficient
  end

  defp validate_client(opts) do
    client = Keyword.get(opts, :client, Ixway.Observe.Routing.Escalation.Client)

    if is_atom(client) and Code.ensure_loaded?(client) and function_exported?(client, :judge, 2) and
         function_exported?(client, :validate_config, 0) do
      client.validate_config()
    else
      {:error, "escalation client must export judge/2 and validate_config/0"}
    end
  end

  @doc "Content-addressed identity for policy and judgment inputs; never reads a file on path."
  @spec revision(intent :: map(), opts :: keyword(), key_id :: String.t() | nil) :: String.t()
  def revision(intent, opts, key_id \\ nil) do
    prompt =
      case Document.fetch(opts[:prompt_file] || "") do
        {:ok, document} -> document.revision
        :error -> nil
      end

    {1, key_id, Ask.ask_revision(), @answer_revision, prompt, opts[:model], opts[:client],
     Keyword.get(opts, :efficient, :standard), Keyword.get(opts, :capable, :frontier),
     Keyword.get(opts, :epoch, "1"), Map.get(intent, :mode), Map.get(intent, :targets)}
    |> :erlang.term_to_binary()
    |> Document.revision()
  end

  @impl true
  def rank(%{key_role: role}, _candidates, _opts) when is_binary(role) and role != "",
    do: :fallback

  def rank(%{session_id: nil}, _candidates, _opts), do: :fallback

  def rank(context, candidates, opts) do
    if Keyword.get(opts, :call, :off) == :deferred do
      generation = revision(context.intent, opts, Map.get(context, :virtual_key_id))

      case Cache.lookup(context.session_id, context.intent.name, generation) do
        :unavailable ->
          ranking(context, candidates, opts, nil, %{}, :state_unavailable)

        :none ->
          ranking(context, candidates, opts, :efficient, %{generation: generation}, nil)

        {:ok, evidence} ->
          ranking(
            context,
            candidates,
            opts,
            :capable,
            Map.put(evidence, :generation, generation),
            nil
          )
      end
    else
      :fallback
    end
  end

  @impl true
  def replay(
        %{"strategy" => "escalation", "fallback" => nil, "verdict" => verdict} = recorded,
        context,
        candidates,
        opts
      )
      when verdict in ["efficient", "capable"] do
    tier = if verdict == "capable", do: :capable, else: :efficient
    ranking(context, candidates, opts, tier, Map.get(recorded, "feature_values", %{}), nil)
  end

  def replay(_recorded, _context, _candidates, _opts), do: :fallback

  defp ranking(context, candidates, opts, tier, evidence, fallback) do
    class =
      if tier == :capable,
        do: Keyword.get(opts, :capable, :frontier),
        else: Keyword.get(opts, :efficient, :standard)

    states =
      Map.new(
        context.candidate_states,
        &{{&1["backend"], &1["model"]}, to_string(&1["capability_class"])}
      )

    {preferred, rest} =
      Enum.split_with(candidates, &(states[{&1.backend, &1.model}] == to_string(class)))

    reason = fallback || if(preferred == [], do: :tier_unavailable)
    ranked = if reason, do: candidates, else: preferred ++ rest

    {:ranked, ranked,
     %{
       strategy: "escalation",
       version: 1,
       feature_values: evidence,
       scores: [],
       verdict: if(reason, do: nil, else: tier),
       fallback: reason,
       decision_source:
         if(reason,
           do: nil,
           else: if(tier == :capable, do: :answer_latch, else: :initial_efficient)
         )
     }}
  end
end
