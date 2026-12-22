defmodule Ixway.Gateway.Routing.External do
  @moduledoc """
  An HTTP adapter to a router service speaking Switchyard's `POST
  /v1/decision` contract (ADR-0082), advisory by default and never the
  origin of a candidate — see `Ixway.Gateway.Routing.External.TargetKey`'s
  moduledoc for the join rule that keeps that true.

  ## What it decides

  **Advisory (`call: :advisory`, the default).** One ETS read,
  `Ixway.Gateway.Routing.External.Cache.lookup/2` — the same cost and the
  same fallback shape as `Ixway.Gateway.RoutingScorer`. It never calls
  Switchyard itself: the cached verdict is refreshed off-path, at
  settlement, by a sibling worker this package does not implement (ADR-0082
  decision 4). A miss, or a cached target that no longer names one of this
  request's candidates, is a fallback that still ranks — declared order,
  with the specific reason recorded so an operator can tell a cold cache
  from a stale one.

  **Inline (`call: :inline`, opt-in per intent).** A synchronous call inside
  `rank/3`: the live `parsed_body`, with `"model"` rewritten to the
  intent's declared `route_id` and every identifiable text field redacted
  (`Ixway.Security.Redact.redact/1` — ADR-0082 decision 6, its scrubber
  moved out from under `Ixway.Intel` precisely so a request-path caller can
  reach it), goes to the configured `client`. `decision.selected`, then each
  of `decision.fallbacks` in order, is matched against `candidates`; the
  first match wins and moves
  to the head. No match anywhere, or a client error, is a fallback with the
  reason recorded. This is a real network hop and belongs on its own bench
  lane (ADR-0082 decision 7) — never assume it is free.

  **Privacy mode.** A request on a private key or project is never sent to
  the router and reads no cached verdict, in either mode: it ranks in
  declared order with `:privacy_mode` recorded.

  ## The join

  Neither mode ever trusts a decision's `model` string. Every match goes
  through `TargetKey.slug/2`: advisory re-derives a slug from the cached
  `%{backend:, model:}` pair (because that value crossed a worker boundary
  and struct equality is not the contract); inline compares a decision
  target's own `target` field — the TOML key the generator assigned as
  `slug(backend_id, model)` — against the same slug computed from each
  candidate. An unmatched slug is `:target_not_in_candidates` or
  `:no_candidate_matched`, never a silent pass-through: this is what keeps
  ADR-0053 intact — External may only reorder candidates the router already
  filtered, never cause dispatch to a target ixway did not itself declare.

  ## Options

  Declared on the intent as `strategy: {#{inspect(__MODULE__)}, opts}` and
  validated at intent load, like every other strategy:

    * `route_id` — **required**, no default. The model name this intent is
      addressed as in Switchyard's `routes.toml`.
    * `client` — a module implementing `Ixway.Gateway.Routing.External.Client`.
      Default `Client.HTTP`. Only used by inline mode; advisory never calls it.
    * `call` — `:advisory` (default) or `:inline`.
    * `capable` / `efficient` — the same two-tier capability-class vocabulary
      `Ixway.Gateway.Routing.Stage` declares (`stage_router` is the default
      target algorithm Switchyard-side — ADR-0082 §4). `rank/3` does not read
      either: they exist so the reference `routes.toml` generator, a sibling
      package, knows which of an intent's candidates are Switchyard's
      `capable_target`/`efficient_target`. Validated here anyway, because an
      opt that cannot configure anything downstream is still a misconfiguration
      to catch at boot, not on a request.
    * `confidence_threshold` — `0.0..1.0`, default `0.5`, passed through by
      `mix ixway.switchyard.routes` to the generated `stage_router` route.
    * `picker` — `:efficient_first` / `"efficient_first"` (default) or
      `:capable_first` / `"capable_first"`, likewise consumed by the generator.

  ## What it does not do

  It never builds a `routes.toml`, never runs the advisory-refresh worker,
  and never projects a stored thread into Switchyard's expected message
  shape for the advisory path — those are sibling packages. This module is
  the on-path seam alone: one cache read, or one redacted synchronous call,
  reordering the candidates the router already filtered.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.Routing.External.{Cache, Client, TargetKey}
  alias Ixway.Security.Redact

  @version "external@1"

  @classes [:light, :standard, :frontier]
  @call_modes [:advisory, :inline]

  @default_client Client.HTTP
  @default_capable :frontier
  @default_efficient :standard
  @default_call :advisory
  @default_threshold 0.5
  @default_picker :efficient_first

  # The external projection is another request-path copy. Its bound is small
  # enough to keep the detector pass inside this lane's measured latency, not
  # the gateway's much larger admission or capture ceiling.
  @max_redaction_bytes Application.compile_env(
                         :ixway,
                         [__MODULE__, :max_redaction_bytes],
                         512 * 1_024
                       )

  @known_opts [
    :client,
    :capable,
    :efficient,
    :call,
    :route_id,
    :confidence_threshold,
    :picker
  ]

  @excluded_block_types ~w(thinking redacted_thinking)
  @message_roles ~w(user assistant system developer tool)
  @block_types ~w(text input_text tool_use tool_result function function_call function_call_output
                  image image_url input_image input_file input_audio file base64)

  @doc "The identity this strategy stamps on every replay it records."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The maximum total text bytes inline projection will redact before it falls back."
  @spec redaction_max_bytes() :: pos_integer()
  def redaction_max_bytes, do: @max_redaction_bytes

  @impl true
  def options do
    [
      %{key: :route_id, label: "Router route", type: :text, default: nil, required: true},
      %{
        key: :call,
        label: "Call",
        type:
          {:enum,
           [{"Advisory: cached verdict", "advisory"}, {"Inline: on each request", "inline"}]},
        default: "advisory"
      },
      %{key: :capable, label: "Escalates to", type: :class, default: "frontier"},
      %{key: :efficient, label: "Starts on", type: :class, default: "standard"},
      %{
        key: :confidence_threshold,
        label: "Router threshold",
        type: {:number, 0, 1},
        default: @default_threshold
      },
      %{
        key: :picker,
        label: "Router default class",
        type:
          {:enum,
           [{"Starts on class", "efficient_first"}, {"Escalates to class", "capable_first"}]},
        default: "efficient_first"
      }
    ]
  end

  @impl true
  @spec validate_opts(keyword()) :: :ok | {:error, String.t()}
  def validate_opts(opts) when is_list(opts) do
    with :ok <- known_keys(opts),
         {:ok, _client} <- client_opt(opts),
         {:ok, capable} <- class_opt(opts, :capable, @default_capable),
         {:ok, efficient} <- class_opt(opts, :efficient, @default_efficient),
         :ok <- distinct(capable, efficient),
         {:ok, _call} <- call_opt(opts),
         {:ok, _route_id} <- route_id_opt(opts),
         {:ok, _threshold} <- threshold_opt(opts),
         {:ok, _picker} <- picker_opt(opts) do
      :ok
    end
  end

  def validate_opts(opts), do: {:error, "expected a keyword list, got #{inspect(opts)}"}

  @impl true
  # Privacy mode keeps a key's or project's traffic from any router service:
  # inline mode never sends it, and advisory mode reads no verdict for it.
  def rank(%{task_signals: %{private: true}}, candidates, opts) do
    call = Keyword.get(opts, :call, @default_call)
    fallback(candidates, Atom.to_string(call), %{}, :privacy_mode)
  end

  def rank(context, candidates, opts) do
    case Keyword.get(opts, :call, @default_call) do
      :advisory -> rank_advisory(context, candidates)
      :inline -> rank_inline(context, candidates, opts)
    end
  end

  # --- advisory -----------------------------------------------------------

  defp rank_advisory(%{session_id: nil}, candidates) do
    fallback(candidates, "advisory", %{}, :no_session_id)
  end

  defp rank_advisory(context, candidates) do
    case Cache.lookup(context.session_id, context.intent.name) do
      {:ok, target, written_at_ms, source} ->
        features = %{source: source, cache_age_ms: age_ms(written_at_ms)}

        case find_by_backend_model(candidates, target) do
          nil -> fallback(candidates, "advisory", features, :target_not_in_candidates)
          matched -> hit(candidates, matched, "advisory", :advisory_hit, features)
        end

      :none ->
        fallback(candidates, "advisory", %{}, :no_cached_verdict)
    end
  end

  # --- inline ---------------------------------------------------------------

  defp rank_inline(context, candidates, opts) do
    case map_dialect(context.dialect) do
      {:ok, input_format} ->
        route_id = Keyword.fetch!(opts, :route_id)
        client = Keyword.get(opts, :client, @default_client)

        rank_inline_request(context.parsed_body, route_id, input_format, candidates, client, opts)

      :error ->
        fallback(candidates, "inline", %{}, {:unmapped_dialect, context.dialect})
    end
  end

  defp map_dialect(:anthropic), do: {:ok, :anthropic_messages}
  defp map_dialect(:openai_chat), do: {:ok, :openai_chat}
  defp map_dialect(:responses), do: {:ok, :openai_responses}
  defp map_dialect(_other), do: :error

  defp rank_inline_request(parsed_body, route_id, input_format, candidates, client, opts) do
    with {:ok, request} <- build_request(parsed_body, route_id),
         {:ok, decision} <- client.decide(input_format, request, opts) do
      match_decision(candidates, decision)
    else
      {:error, :redaction_limit_exceeded} ->
        fallback(candidates, "inline", %{}, :redaction_limit_exceeded)

      {:error, reason} ->
        fallback(candidates, "inline", %{}, {:client_error, reason})
    end
  end

  defp build_request(parsed_body, route_id) do
    with {:ok, request, _used_bytes} <- redact_request(parsed_body || %{}) do
      {:ok, Map.put(request, "model", route_id)}
    end
  end

  defp match_decision(candidates, %{selected: selected, fallbacks: fallbacks}) do
    [selected | fallbacks]
    |> Enum.find_value(&find_by_target_key(candidates, &1.target))
    |> case do
      nil -> fallback(candidates, "inline", %{}, :no_candidate_matched)
      matched -> hit(candidates, matched, "inline", :inline_hit, %{})
    end
  end

  # --- the target-key join --------------------------------------------------

  # No catch-all: the only caller hands this the cache's own target, which
  # is `%{backend: binary(), model: binary()}` by construction, and Dialyzer
  # rightly refused a second clause nothing could reach. A malformed entry
  # would raise here and be recorded by the router's boundary as
  # `{:raised, FunctionClauseError}` rather than read as a silent miss.
  defp find_by_backend_model(candidates, %{backend: backend, model: model}) do
    find_by_target_key(candidates, TargetKey.slug(backend, model))
  end

  defp find_by_target_key(candidates, target_key) when is_binary(target_key) do
    Enum.find(candidates, &(TargetKey.slug(&1.backend, &1.model) == target_key))
  end

  defp find_by_target_key(_candidates, _target_key), do: nil

  # --- redaction (ADR-0082 decision 6) ---------------------------------------

  # The recursive walk records redactable leaves as indexed placeholders, then
  # scrubs them in one detector pass. The framing boundary is accepted only
  # after splitting the pre-redaction batch reproduces the exact leaf list;
  # unlike a repeated-NUL delimiter, that proof includes cross-leaf seams.
  # The byte budget keeps the single pass bounded on the request path.
  defp redact_request(request) when is_map(request) do
    with {:ok, projected, state} <- collect(request, %{texts: [], count: 0, bytes: 0}, :root) do
      redacted = state.texts |> Enum.reverse() |> redact_texts() |> List.to_tuple()
      {:ok, restore_redacted(projected, redacted), state.bytes}
    end
  end

  defp collect(text, state, _context) when is_binary(text) do
    if state.bytes + byte_size(text) <= @max_redaction_bytes do
      placeholder = {:ixway_redact_leaf, state.count}

      {:ok, placeholder,
       %{
         state
         | texts: [text | state.texts],
           count: state.count + 1,
           bytes: state.bytes + byte_size(text)
       }}
    else
      {:error, :redaction_limit_exceeded}
    end
  end

  defp collect(values, state, context) when is_list(values) do
    Enum.reduce_while(values, {:ok, [], state}, fn value, {:ok, projected, state} ->
      case collect(value, state, context) do
        {:ok, value, state} -> {:cont, {:ok, [value | projected], state}}
        :drop -> {:cont, {:ok, projected, state}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, projected, state} -> {:ok, Enum.reverse(projected), state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect(%{"type" => type}, _state, _context) when type in @excluded_block_types,
    do: :drop

  defp collect(value, state, context) when is_map(value) do
    Enum.reduce_while(value, {:ok, %{}, state}, fn {key, nested}, {:ok, projected, state} ->
      case collect_field(value, key, nested, state, context) do
        {:ok, nested, state} -> {:cont, {:ok, Map.put(projected, key, nested), state}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp collect(value, state, _context), do: {:ok, value, state}

  defp collect_field(parent, key, value, state, context) do
    cond do
      protocol_identifier?(parent, key, value, context) ->
        {:ok, value, state}

      opaque_payload_field?(parent, key, context) ->
        {:ok, value, state}

      true ->
        collect(value, state, child_context(parent, key, context))
    end
  end

  defp redact_texts([]), do: []
  defp redact_texts([text]), do: [Redact.scrub(text)]

  defp redact_texts(texts) do
    # Repeated protocol strings and replayed leaves need only one scrub.
    # Collection still charges every occurrence against the byte budget;
    # deduplication changes neither admission nor the restored structure.
    unique = Enum.uniq(texts)
    {separator, joined} = framed_texts(unique)
    redacted = Redact.scrub(joined)

    case :binary.split(redacted, separator, [:global]) do
      parts when length(parts) == length(unique) ->
        by_text = Map.new(Enum.zip(unique, parts))
        Enum.map(texts, &Map.fetch!(by_text, &1))

      _unexpected ->
        Enum.map(texts, &Redact.scrub/1)
    end
  end

  defp framed_texts(texts) do
    separator = redact_separator()
    joined = texts |> Enum.intersperse(separator) |> IO.iodata_to_binary()

    if :binary.split(joined, separator, [:global]) == texts do
      {separator, joined}
    else
      framed_texts(texts)
    end
  end

  defp redact_separator do
    token =
      12
      |> :crypto.strong_rand_bytes()
      |> Base.encode16(case: :upper)

    # Twenty-four hex characters stay below the redactor's 32-character
    # token floor; the control-byte brackets break every other detector.
    <<0>> <> "[IXWAY-REDACT:" <> token <> "]" <> <<0>>
  end

  defp restore_redacted({:ixway_redact_leaf, index}, texts), do: elem(texts, index)

  defp restore_redacted(values, texts) when is_list(values),
    do: Enum.map(values, &restore_redacted(&1, texts))

  defp restore_redacted(value, texts) when is_map(value),
    do: Map.new(value, fn {key, nested} -> {key, restore_redacted(nested, texts)} end)

  defp restore_redacted(value, _texts), do: value

  # Identifiers are preserved only where the enclosing protocol object gives
  # the field that meaning. A metadata map with an `id`, `name`, `model`,
  # `status`, or `signature` key is ordinary text and is scrubbed.
  defp protocol_identifier?(%{"role" => role}, "role", role, _context)
       when role in @message_roles,
       do: true

  defp protocol_identifier?(%{"type" => type}, "type", type, _context) when type in @block_types,
    do: true

  defp protocol_identifier?(%{"type" => "tool_use"}, key, value, _context)
       when key in ["id", "name"] and is_binary(value),
       do: true

  defp protocol_identifier?(%{"type" => "tool_result"}, "tool_use_id", value, _context)
       when is_binary(value),
       do: true

  defp protocol_identifier?(%{"type" => "function_call"}, key, value, _context)
       when key in ["id", "call_id", "name"] and is_binary(value),
       do: true

  defp protocol_identifier?(%{"type" => "function_call_output"}, "call_id", value, _context)
       when is_binary(value),
       do: true

  defp protocol_identifier?(%{"type" => "function"}, key, value, _context)
       when key in ["id", "name"] and is_binary(value),
       do: true

  defp protocol_identifier?(_parent, "name", value, :tool_call_function) when is_binary(value),
    do: true

  defp protocol_identifier?(_parent, "name", value, :tool_definition_function)
       when is_binary(value),
       do: true

  defp protocol_identifier?(_parent, "format", value, :input_audio) when is_binary(value),
    do: true

  defp protocol_identifier?(_parent, "mimeType", value, :inline_data) when is_binary(value),
    do: true

  defp protocol_identifier?(_parent, _key, _value, _context), do: false

  defp child_context(%{"type" => "function", "id" => id}, "function", _context)
       when is_binary(id),
       do: :tool_call_function

  defp child_context(%{"type" => "function"}, "function", _context), do: :tool_definition_function
  defp child_context(%{"type" => "input_audio"}, "input_audio", _context), do: :input_audio
  defp child_context(%{"inlineData" => %{}}, "inlineData", _context), do: :inline_data
  defp child_context(_parent, _key, context), do: context

  defp opaque_payload_field?(%{"type" => "base64"}, "data", _context), do: true

  defp opaque_payload_field?(%{"type" => type}, key, _context)
       when type in ["image", "image_url", "input_image"] and key in ["image_url", "url"],
       do: true

  defp opaque_payload_field?(%{"type" => type}, "file_data", _context)
       when type in ["file", "input_file"],
       do: true

  defp opaque_payload_field?(%{"type" => "input_audio"}, "data", _context), do: true
  defp opaque_payload_field?(_parent, "data", :input_audio), do: true
  defp opaque_payload_field?(_parent, "data", :inline_data), do: true

  defp opaque_payload_field?(_value, _key, _context), do: false

  # --- replay -----------------------------------------------------------------

  defp hit(candidates, matched, call_mode, verdict, features) do
    {:ranked, [matched | List.delete(candidates, matched)],
     replay_map(
       Map.put(features, :call, call_mode),
       verdict,
       [%{target: matched, score: 1.0}],
       nil
     )}
  end

  defp fallback(candidates, call_mode, features, reason) do
    {:ranked, candidates, replay_map(Map.put(features, :call, call_mode), :fallback, [], reason)}
  end

  @doc """
  Declines, always (ADR-0085 decision 1).

  This strategy's ranking came from a service, not from anything on the
  decision record: inline mode asked Switchyard during the request and
  advisory mode read a verdict a settlement-time call had cached. Neither
  is re-derivable offline, and re-asking today's router about last week's
  turn would be a fresh capture wearing a replay's name. So it declines,
  and `mix ixway.routing.eval` counts the decision as `not_replayable`
  rather than quietly scoring it as declared order.
  """
  @impl true
  def replay(_recorded, _context, _candidates, _opts), do: :fallback

  defp replay_map(feature_values, verdict, scores, fallback_reason) do
    %{
      strategy: "external",
      version: @version,
      feature_values: feature_values,
      scores: scores,
      verdict: verdict,
      fallback: fallback_reason
    }
  end

  defp age_ms(written_at_ms), do: System.monotonic_time(:millisecond) - written_at_ms

  # --- opt validation -----------------------------------------------------

  defp known_keys(opts) do
    case Enum.reject(Keyword.keys(opts), &(&1 in @known_opts)) do
      [] -> :ok
      unknown -> {:error, "unknown option(s) #{inspect(unknown)}"}
    end
  end

  defp client_opt(opts) do
    case Keyword.get(opts, :client, @default_client) do
      module when is_atom(module) ->
        if Code.ensure_loaded?(module) and function_exported?(module, :decide, 3) do
          {:ok, module}
        else
          {:error,
           "client #{inspect(module)} does not implement Ixway.Gateway.Routing.External.Client"}
        end

      other ->
        {:error, "client must be a module atom, got #{inspect(other)}"}
    end
  end

  defp class_opt(opts, key, default) do
    case Keyword.get(opts, key, default) do
      class when class in @classes -> {:ok, class}
      other -> {:error, "#{key} must be one of #{inspect(@classes)}, got #{inspect(other)}"}
    end
  end

  defp distinct(class, class), do: {:error, "capable and efficient must name different classes"}
  defp distinct(_capable, _efficient), do: :ok

  defp call_opt(opts) do
    case Keyword.get(opts, :call, @default_call) do
      call when call in @call_modes -> {:ok, call}
      other -> {:error, "call must be one of #{inspect(@call_modes)}, got #{inspect(other)}"}
    end
  end

  defp route_id_opt(opts) do
    case Keyword.get(opts, :route_id) do
      route_id when is_binary(route_id) and route_id != "" ->
        {:ok, route_id}

      other ->
        {:error, "route_id is required and must be a non-empty string, got #{inspect(other)}"}
    end
  end

  defp threshold_opt(opts) do
    case Keyword.get(opts, :confidence_threshold, @default_threshold) do
      value when is_number(value) and value >= 0 and value <= 1 ->
        {:ok, value * 1.0}

      other ->
        {:error, "confidence_threshold must be a number in 0.0..1.0, got #{inspect(other)}"}
    end
  end

  defp picker_opt(opts) do
    case Keyword.get(opts, :picker, @default_picker) do
      picker when picker in [:efficient_first, :capable_first] -> {:ok, picker}
      "efficient_first" -> {:ok, :efficient_first}
      "capable_first" -> {:ok, :capable_first}
      other -> {:error, "picker must be efficient_first or capable_first, got #{inspect(other)}"}
    end
  end
end
