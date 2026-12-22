defmodule Ixway.Ask.Config do
  @moduledoc """
  Whether Ask is on, and for which model, through which backend (ADR-0069).

  Resolution mirrors `Ixway.Observe.Extract.configured_backend/0`: the
  feature is off unless every half is present — the switch, a model the
  gateway routes, and an active `role: ask` key in ETS — and an absent
  half resolves off *with a named reason* the page renders, never a
  half-configured loop that fails on its first question.

  `consent/0` is the copy at the toggle. It is derived from the routing
  table rather than written by hand, so it names the backend the question
  will actually reach and says whether that backend is remote — the same
  "consent at the point of change" posture as extraction (ADR-0032).
  `content_consent/0` is the same derivation for `ask.include_content`, the
  separate consent to let a question read stored content (ADR-0138).
  """

  alias Ixway.AskContent
  alias Ixway.Gateway.{Backend, Capability, Key, Keys, Registry}
  alias Ixway.Intelligence.{Connections, ModelRoute}
  alias Ixway.Operator.Settings

  @typedoc "Per-question spending, iteration, tool and row limits."
  @type limits :: %{
          max_cost_usd: float(),
          max_tool_calls: pos_integer(),
          max_iterations: pos_integer(),
          result_row_cap: pos_integer()
        }

  @typedoc "How Ask chooses between tool calls and a single query."
  @type mode :: :auto | :tools | :single_query

  @type resolved :: %{
          model: String.t(),
          backend_id: String.t(),
          remote?: boolean(),
          key: Key.t(),
          mode: mode(),
          limits: limits(),
          include_content: boolean()
        }

  @type reason ::
          :disabled
          | :query_disabled
          | :no_model
          | :no_key
          | :authority_unavailable
          | {:no_route, String.t()}
          | {:no_tools, String.t()}

  @type prerequisite ::
          %{id: :enabled | :query, met?: boolean()}
          | %{id: :model, met?: boolean(), model: String.t() | nil}
          | %{id: :key, met?: boolean()}
          | %{
              id: :route,
              met?: boolean(),
              model: String.t() | nil,
              backend_id: String.t() | nil
            }
          | %{id: :tools, met?: boolean(), backend_id: String.t() | nil}

  @doc """
  Every half `resolve/0` needs, each with whether it is in place, in the
  order an operator sets them up: the switch, the model, the `role: ask`
  key, and a backend that routes the model — plus, only under `ask.mode`
  `tools`, a backend that calls tools.

  `resolve/0` stops at the first missing half, which is right for deciding
  whether a question may run and wrong for a setup page: a reader shown one
  reason at a time fixes it, reloads, and meets the next. This answers all
  of them at once. A route cannot be checked before a model is set, so it
  reads unmet with a `nil` model rather than being skipped.
  """
  @spec prerequisites() :: [prerequisite()]
  def prerequisites do
    model =
      case model() do
        {:ok, model} -> model
        {:off, :no_model} -> nil
      end

    backend =
      case model && backend_for(model) do
        {:ok, backend} -> backend
        _unrouted -> nil
      end

    [
      %{id: :enabled, met?: enabled() == :ok},
      %{id: :query, met?: query_enabled() == :ok},
      %{id: :model, met?: not is_nil(model), model: model},
      %{id: :key, met?: match?({:ok, _key}, key())},
      %{id: :route, met?: not is_nil(backend), model: model, backend_id: backend && backend.id}
    ] ++ tools_prerequisite(mode(), backend, model)
  end

  defp tools_prerequisite(:tools, backend, model) do
    [
      %{
        id: :tools,
        met?: not is_nil(backend) and tools?(backend, model, :tools) == :ok,
        backend_id: backend && backend.id
      }
    ]
  end

  defp tools_prerequisite(_mode, _backend, _model), do: []

  @doc "The resolved configuration, or why Ask is off."
  @spec resolve() :: {:ok, resolved()} | {:off, reason()}
  def resolve do
    with :ok <- enabled(),
         :ok <- query_enabled(),
         {:ok, model} <- model(),
         {:ok, key} <- key(),
         {:ok, backend} <- backend_for(model),
         :ok <- tools?(backend, model, mode()) do
      {:ok,
       %{
         model: model,
         backend_id: backend.id,
         remote?: remote?(backend),
         key: key,
         mode: mode(),
         limits: limits(),
         include_content: include_content?()
       }}
    end
  end

  @doc """
  Whether a question may read stored content (`ask.include_content`,
  ADR-0138). Read when a question starts, to decide whether `get_content`
  is offered at all; `Ixway.Ask.Tools` reads it again on every call.
  """
  @spec include_content?() :: boolean()
  def include_content?, do: Settings.value!("ask.include_content")

  @doc """
  The same configuration pointed at a different model — the evaluation
  harness's `--model` override (`mix ixway.ask.eval`).

  It resolves the backend the way `resolve/0` does rather than keeping
  the one already there, because the backend decides the price snapshot
  the cost ceiling is enforced against; a model swapped without its
  backend would be budgeted against the wrong rates.
  """
  @spec put_model(resolved :: resolved(), model :: String.t()) ::
          {:ok, resolved()} | {:off, reason()}
  def put_model(resolved, model) do
    case backend_for(model) do
      {:ok, backend} ->
        {:ok, %{resolved | model: model, backend_id: backend.id, remote?: remote?(backend)}}

      {:off, reason} ->
        {:off, reason}
    end
  end

  @doc """
  Which rung of the ladder a question starts on (ADR-0069).

    * `:tools` — the loop, and nothing after it.
    * `:single_query` — rung 3 only: one validated spec, run and rendered
      by ixway.
    * `:auto` — the loop, falling through to rung 3 for the same question
      when the loop would settle `ungrounded`.
  """
  @spec mode() :: mode()
  def mode do
    case Settings.value!("ask.mode") do
      "tools" -> :tools
      "single_query" -> :single_query
      _auto -> :auto
    end
  end

  @doc "The per-question limits, read once per question and handed to the loop."
  @spec limits() :: limits()
  def limits do
    %{
      max_cost_usd: Settings.value!("ask.max_cost_usd_per_question") * 1.0,
      max_tool_calls: Settings.value!("ask.max_tool_calls"),
      max_iterations: Settings.value!("ask.max_iterations"),
      result_row_cap: Settings.value!("ask.result_row_cap")
    }
  end

  @doc """
  What enabling Ask sends where, derived from the routing table for the
  model currently set — true for the model actually chosen, not a generic
  warning.
  """
  @spec consent() :: String.t()
  def consent do
    destination() <> " " <> mode_text(mode())
  end

  @doc "How the current `ask.mode` asks, in a sentence the toggle can carry."
  @spec mode_text(mode()) :: String.t()
  def mode_text(:tools),
    do:
      "Mode tools (ask.mode): the model must call the tools itself; one that cannot answers " <>
        "ungrounded rather than answering."

  def mode_text(:single_query),
    do:
      "Mode single_query (ask.mode): the model is asked for one query object and nothing else, " <>
        "ixway runs it and renders the result; the model writes no answer prose."

  def mode_text(:auto),
    do:
      "Mode auto (ask.mode): the tool loop first, falling through to a single validated query — " <>
        "run and rendered by ixway — for the same question when the loop would answer ungrounded."

  defp destination do
    case model() do
      {:off, :no_model} ->
        "No model is set (ask.model), so Ask stays off. Once one is set, questions, query " <>
          "results and session summaries go to whichever backend serves it; prompt and " <>
          "response bodies never do."

      {:ok, model} ->
        case backend_for(model) do
          {:ok, backend} ->
            "Questions, query results and session summaries are sent to #{reader(model, backend)}. " <>
              "#{bodies_sentence()} " <>
              "Every question settles as an ixway_ask ledger row and is netted from savings."

          {:off, {:no_route, _model}} ->
            "No configured backend serves #{display_model(model)}, so Ask stays off. Add a provider that " <>
              "routes it, or set ask.model to one the gateway already serves."
        end
    end
  end

  @doc """
  What allowing `ask.include_content` sends where, derived like
  `consent/0`: the model and backend that would read it, and whether that
  backend is remote. Shown at that toggle, whichever way it is set.
  """
  @spec content_consent() :: String.t()
  def content_consent do
    reader =
      with {:ok, model} <- model(),
           {:ok, backend} <- backend_for(model) do
        reader(model, backend)
      else
        _unset -> "the model that serves ask.model"
      end

    "Allowing this lets a question read stored prompt text and tool-call input and output — " <>
      "up to #{AskContent.max_bytes()} bytes per read — and send it to #{reader}. " <>
      "A question reads content only for rows its queries can already see, never content a key " <>
      "did not capture or retention has forgotten, and only while this is on. Off by default, " <>
      "and separate from enabling Ask."
  end

  defp bodies_sentence do
    if include_content?(),
      do:
        "Stored prompt and tool-call content may also be read and sent, a bounded amount per " <>
          "question (ask.include_content).",
      else: "Prompt and response bodies are never sent."
  end

  @doc "The sentence the page shows for an off reason."
  @spec reason_text(reason()) :: String.t()
  def reason_text(:disabled), do: "Ask is off (ask.enabled)."

  def reason_text(:query_disabled),
    do: "Ask needs Data Explorer and the query API enabled (query.enabled)."

  def reason_text(:no_model), do: "Ask is on but no model is set (ask.model)."

  def reason_text(:no_key),
    do:
      "Ask is on but no active ask key is minted — run `mix ixway.gen.key --name ask --role ask`."

  def reason_text({:no_route, model}),
    do: "Ask is on but no configured backend serves #{display_model(model)} (ask.model)."

  def reason_text(:authority_unavailable),
    do:
      "Ask is temporarily unavailable while the gateway refreshes its credential authority. Retry shortly."

  def reason_text({:no_tools, backend_id}),
    do:
      "Ask is on but #{backend_id}'s capability descriptor states no tool calling, and ask.mode " <>
        "is tools — an answer from it could only be ungrounded. Set ask.mode to auto or " <>
        "single_query, point ask.model at a model whose backend reports tools, or refresh the " <>
        "descriptor with `mix ixway.probe_capabilities`."

  defp enabled do
    if Settings.value!("ask.enabled"), do: :ok, else: {:off, :disabled}
  end

  defp query_enabled do
    if Settings.value!("query.enabled"), do: :ok, else: {:off, :query_disabled}
  end

  defp model do
    case Settings.value!("ask.model") do
      model when is_binary(model) and model != "" -> {:ok, model}
      _unset -> {:off, :no_model}
    end
  end

  defp key do
    case Keys.key_for_role("ask") do
      {:ok, key} -> {:ok, key}
      :error -> {:off, :no_key}
      {:error, :authority_unavailable} -> {:off, :authority_unavailable}
    end
  end

  defp backend_for("ixway-intelligence/" <> _ = model) do
    with {:ok, target} <- Connections.target(model, "ask"),
         {:ok, backend} <- Registry.dispatch_backend(target.backend) do
      {:ok, backend}
    else
      _ -> {:off, {:no_route, model}}
    end
  end

  defp backend_for(model) do
    with {:ok, %{selected: %{backend: id}}} <- ModelRoute.preview(model, "ask"),
         {:ok, backend} <- Registry.backend(id) do
      {:ok, backend}
    else
      _none -> {:off, {:no_route, model}}
    end
  end

  # Silence is not a refusal (`Capability.supports?/3`): only a backend that
  # was actually probed and came back without `:tools` resolves off here, and
  # only under `ask.mode` `tools`, the one mode where a question could only
  # ever produce an ungrounded answer. `auto` and `single_query` both have a
  # rung that needs no tool call, so a backend without tools is exactly what
  # they are for.
  defp tools?(_backend, _model, mode) when mode != :tools, do: :ok

  defp tools?(backend, model, _tools) do
    concrete =
      case Connections.target(model, "ask") do
        {:ok, target} -> target.model
        :error -> model
      end

    if Capability.supports?(backend.id, concrete, :tools),
      do: :ok,
      else: {:off, {:no_tools, backend.id}}
  end

  @doc "Human-readable name for a selected Intelligence assignment or gateway model."
  @spec display_model(model :: String.t()) :: String.t()
  def display_model("ixway-intelligence/" <> binding),
    do: "the " <> (binding |> String.split("/", parts: 2) |> hd()) <> " Intelligence assignment"

  def display_model(model), do: model

  defp reader("ixway-intelligence/" <> _ = selector, backend) do
    with [_prefix, name, _revision] <- String.split(selector, "/", parts: 3),
         %{"model" => concrete, "kind" => kind} <- Map.get(Connections.list(), name) do
      "#{concrete} on the #{name} Intelligence connection (#{placement(kind, backend)})"
    else
      _ -> "the configured Intelligence connection"
    end
  end

  defp reader(model, backend) do
    "#{model} on backend #{backend.id}, which is #{placement("existing", backend)}" <>
      other_destinations(model, backend)
  end

  # List all declared destinations of a dynamic route. Today's rank, cooldowns
  # and pins can change between the disclosure and the next model request.
  defp other_destinations(model, selected) do
    declared =
      case ModelRoute.preview(model, "ask") do
        {:ok, decision} -> decision.candidates
        :error -> []
      end

    others =
      for %{backend: id} <- Enum.uniq_by(declared, & &1.backend),
          id != selected.id,
          {:ok, backend} <- [Registry.backend(id)],
          do: placement("existing", backend)

    case others do
      [] ->
        ""

      _ ->
        ". Other configured destinations on this route may be " <>
          Enum.join(Enum.uniq(others), ", ")
    end
  end

  defp placement("same_host", backend) do
    if loopback?(backend),
      do: "same host or pod, via loopback",
      else: "configured as same host or pod, via its network endpoint"
  end

  defp placement("network", _), do: "self-hosted network endpoint"
  defp placement("hosted", _), do: "hosted API"
  defp placement("existing", %{location: :unknown}), do: "of unknown location"

  defp placement("existing", backend) do
    cond do
      not Backend.local?(backend) -> "remote"
      loopback?(backend) -> "on this node’s loopback (#{backend.engine})"
      true -> "a self-hosted network endpoint (#{backend.engine})"
    end
  end

  defp remote?(backend), do: not (Backend.local?(backend) and loopback?(backend))

  defp loopback?(%{base_url: url}) when is_binary(url),
    do: URI.parse(url).host in ["localhost", "127.0.0.1", "::1"]

  defp loopback?(_backend), do: false
end
