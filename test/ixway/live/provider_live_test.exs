defmodule Ixway.Live.ProviderLiveTest do
  @moduledoc """
  Live provider qualification: real requests through the real gateway plug.

  Excluded from every ordinary run (`:live_provider`). Run with
  `mix test.live`. A provider runs only when its credential variable is set,
  and is skipped otherwise; nothing here reads a credential file.

  - Hosted presets: `LIVE_<PRESET>_API_KEY` (for example `LIVE_GROQ_API_KEY`).
    `LIVE_<PRESET>_MODEL` overrides the chat model; the default is the
    cheapest priced, tool-capable chat model the bundled catalogue lists for
    the provider *and* the provider's own model list still serves (catalogue
    rows outlive retirements). `LIVE_<PRESET>_EMBED_MODEL` names an embedding
    model; the default is the cheapest catalogue embedding model, when the
    catalogue lists one. `LIVE_<PRESET>_URL` overrides the endpoint (required
    for the region- or resource-scoped Bedrock and Azure presets).
  - Local Ollama: `LIVE_OLLAMA_URL` (for example `http://localhost:11434`).
    `LIVE_OLLAMA_MODEL` overrides the model; the default is the smallest
    installed model whose `/api/show` capabilities include completion and
    tools. `LIVE_OLLAMA_EMBED_MODEL` adds an embeddings case. It is exercised
    through all three raw dialects, plus translated Chat into the Responses
    and Anthropic backends.

  Each hosted provider runs these cases through its native ingress:

    * `buffered`, `streamed` — one-word chat, 32 output tokens.
    * `tool` — one tool-call turn; `tool_result` — the follow-up turn that
      returns the tool's output (the model's own call when it made one, so
      provider signatures round-trip; a synthetic call otherwise).
    * `responses`, `responses_stream` — OpenAI Responses ingress translated
      onto the provider's Chat backend.
    * `embeddings` — when an embedding model is known.
    * `cache` — the same ~1.5k-token prefix twice; whatever cached-token count
      the provider reports must be what settled.
    * `bad_model`, `bad_key` — upstream refusals are relayed (4xx, a JSON
      error body) and settle as errors, not as successes.

  Successful cases assert HTTP 200, a well-formed body and a successful
  settlement. Usage cases assert that the settled counts account for the
  provider's own `total_tokens` and cached-token count, and that each settled
  row is either priced or explicitly UNPRICED. Whether a model chose to call
  the tool or hit the cache is reported, not asserted. A per-provider summary
  with settled tokens and cost is printed at the end of the suite.
  Credentials are read only by the gateway from the environment, and every
  printed upstream snippet is scrubbed of the credential value.
  """
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Dialect.SSE
  alias Ixway.Egress.StreamEnd
  alias Ixway.Gateway.{Backend, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{GatewayConfig, GatewayEditor, ModelDiscovery}
  alias Ixway.Pricing.{Seeder, Table}
  alias IxwayWeb.Configure.ProvidersWizard
  alias IxwayWeb.Plugs.Gateway

  @moduletag :live_provider
  @moduletag timeout: 600_000

  @max_tokens 32
  # Reasoning models spend a 32-token cap before they reach a tool call.
  @tool_max_tokens 256
  @results {__MODULE__, :results}
  @bad_model "ixway-live-no-such-model"
  @bad_key_env "IXWAY_LIVE_INVALID_CREDENTIAL"

  # Providers with no catalogue to choose a model from.
  @fallback_models %{"perplexity" => "openai/gpt-6-luna"}

  @presets ProvidersWizard.kinds()
           |> Enum.filter(&(&1.id in ~w(openai anthropic openrouter cloudflare_workers_ai)))
           |> Kernel.++(ProvidersWizard.more_kinds("cloud"))
           |> Enum.map(&Map.take(&1, [:id, :name, :fields]))

  setup_all do
    :persistent_term.put(@results, [])
    ExUnit.after_suite(fn _ -> print_summary() end)
    :ok
  end

  setup do
    on_exit(fn -> Observe.sync() end)
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "live-#{System.unique_integer([:positive])}"})
    Keys.warm_cache()
    %{token: token}
  end

  for preset <- @presets do
    env = "LIVE_" <> String.upcase(preset.id) <> "_API_KEY"

    if System.get_env(env) in [nil, ""],
      do: @tag(skip: "set #{env} to run #{preset.name}")

    test "#{preset.name} through the gateway", %{token: token} do
      preset = unquote(Macro.escape(preset))
      run_hosted(preset, unquote(env), token)
    end
  end

  if System.get_env("LIVE_OLLAMA_URL") in [nil, ""],
    do: @tag(skip: "set LIVE_OLLAMA_URL to run local Ollama")

  test "local Ollama through all three dialects", %{token: token} do
    url = System.fetch_env!("LIVE_OLLAMA_URL") |> String.trim_trailing("/")
    model = System.get_env("LIVE_OLLAMA_MODEL") || smallest_ollama_model(url)
    embed = blank_to_nil(System.get_env("LIVE_OLLAMA_EMBED_MODEL"))

    backends =
      for dialect <- [:openai_chat, :responses, :anthropic] do
        %{
          id: "live-ollama-#{dialect}",
          dialect: dialect,
          engine: :ollama,
          location: :local,
          base_url: url,
          auth: :none,
          models: Enum.reject([model, if(dialect == :openai_chat, do: embed)], &is_nil/1)
        }
      end

    for backend <- backends do
      configure([backend])
      label = "ollama/#{backend.dialect}"
      ingress = backend.dialect

      kinds =
        [:buffered, :streamed, :tool, :tool_result] ++
          if(ingress == :openai_chat and embed, do: [:embeddings], else: [])

      run_cases(label, ingress, %{chat: model, embed: embed}, token, nil, kinds)
    end

    # Translation into a provider-less Responses server and into Anthropic
    # Messages: the paths the provider-coverage review could not exercise.
    for backend <- tl(backends) do
      configure([backend])
      label = "ollama/chat→#{backend.dialect}"
      result = check(label, :buffered, :openai_chat, %{chat: model}, token, nil, %{})
      record(label, result)
      assert result.status == 200, "#{label}: HTTP #{result.status} #{result.snippet}"
      assert result.well_formed, "#{label}: malformed body #{result.snippet}"
      assert result.settled
      assert result.egress == "req_llm"
    end
  end

  ## Hosted presets

  defp run_hosted(preset, env, token) do
    {base_url, model, embed} = hosted_models(preset, env)
    models = Enum.reject([model, embed, @bad_model], &is_nil/1)
    configure_hosted(preset, env, base_url, models)
    ingress = if preset.fields["dialect"] == "anthropic", do: :anthropic, else: :openai_chat

    kinds =
      [:buffered, :streamed, :tool, :tool_result, :responses, :responses_stream] ++
        [:cache_warm, :cache] ++
        if(embed && ingress == :openai_chat, do: [:embeddings], else: []) ++ [:bad_model]

    secret = System.get_env(env)
    results = run_cases(preset.id, ingress, %{chat: model, embed: embed}, token, secret, kinds)

    # A rejected credential, through a second connection whose key is invalid.
    System.put_env(@bad_key_env, "ixway-live-invalid-credential")

    try do
      configure_hosted(preset, @bad_key_env, base_url, [model])
      result = check(preset.id, :bad_key, ingress, %{chat: model}, token, secret, %{})
      record(preset.id, result)
      assert_refused(preset.id, result)
    after
      System.delete_env(@bad_key_env)
    end

    results
  end

  defp hosted_models(preset, env) do
    prefix = "LIVE_" <> String.upcase(preset.id)
    base_url = System.get_env(prefix <> "_URL") || preset.fields["base_url"]

    if base_url in [nil, ""] and preset.fields["provider"] != "cloudflare_workers_ai",
      do: flunk("#{preset.name}: set #{prefix}_URL")

    discovered =
      preset |> configure_hosted(env, base_url, ["ixway-live-probe"]) |> discovered_ids()

    model = blank_to_nil(System.get_env(prefix <> "_MODEL")) || default_model(preset, discovered)

    embed =
      blank_to_nil(System.get_env(prefix <> "_EMBED_MODEL")) || embed_model(preset, discovered)

    if is_nil(model), do: flunk("#{preset.name}: set #{prefix}_MODEL")
    {base_url, model, embed}
  end

  # The preset as an operator adds it, plus — for ids its catalogue does not
  # carry (an unlisted embedding model, the deliberately unknown model) — a
  # provider-less copy, since a hosted catalogue connection serves only ids
  # the catalogue or the provider's confirmed list establishes (ADR-0111).
  defp configure_hosted(preset, env, base_url, models) do
    params =
      preset.fields
      |> Map.merge(%{
        "id" => "live-" <> preset.id,
        "base_url" => base_url,
        "auth" => "env",
        "auth_scheme" => "recommended",
        "credential_env" => env,
        "models" => Enum.join(models, ",")
      })
      |> then(&if(base_url in [nil, ""], do: Map.delete(&1, "base_url"), else: &1))
      |> account(preset)

    {:ok, document} = GatewayEditor.add_backend(%{}, params)
    configure(GatewayConfig.to_runtime!(document)[:backends])
    {:ok, hosted} = Registry.backend("live-" <> preset.id)
    unserved = Enum.reject(models, &Backend.serves?(hosted, &1))

    if unserved != [] do
      compat =
        params
        |> Map.drop(["provider", "account_id"])
        |> Map.merge(%{
          "id" => "live-" <> preset.id <> "-compat",
          "base_url" => hosted.base_url,
          "api_prefix" => Backend.api_prefix(hosted),
          "transport_provider" => "",
          "models" => Enum.join(unserved, ",")
        })

      {:ok, document} = GatewayEditor.add_backend(document, compat)
      configure(GatewayConfig.to_runtime!(document)[:backends])
    end

    {:ok, _summary} = Seeder.run()
    Table.refresh()
    hosted
  end

  defp account(params, %{fields: %{"provider" => "cloudflare_workers_ai"}}) do
    case System.get_env("CLOUDFLARE_ACCOUNT_ID") do
      id when id not in [nil, ""] and not is_map_key(params, "base_url") ->
        Map.put(params, "account_id", id)

      _ ->
        params
    end
  end

  defp account(params, _preset), do: params

  # The provider's own list, when its endpoint offers one; `nil` when it
  # cannot be asked (the catalogue is then the only source).
  defp discovered_ids(backend) do
    case ModelDiscovery.discover_ids(backend) do
      {:ok, [_ | _] = ids} -> MapSet.new(ids, &String.replace_prefix(&1, "models/", ""))
      _ -> nil
    end
  end

  defp default_model(preset, discovered) do
    Map.get(@fallback_models, preset.id) ||
      cheapest(preset, discovered, &chat_model?/1)
  end

  defp embed_model(preset, discovered), do: cheapest(preset, discovered, &embedding_model?/1)

  defp cheapest(%{fields: %{"provider" => provider}}, discovered, kind?)
       when provider not in [nil, ""] do
    provider
    |> String.to_existing_atom()
    |> LLMDB.models()
    |> Enum.filter(&(candidate?(&1, kind?) and served?(&1, discovered)))
    # A paid model, when there is one, so settlement prices a real total.
    |> Enum.min_by(&{rate(&1) == 0, rate(&1)}, fn -> nil end)
    |> then(&(&1 && &1.id))
  end

  defp cheapest(_custom, _discovered, _kind?), do: nil

  defp candidate?(model, kind?),
    do: priced?(model) and kind?.(model) and not (model.deprecated || false)

  defp served?(_model, nil), do: true
  defp served?(model, discovered), do: MapSet.member?(discovered, model.id)

  defp rate(model), do: model.cost.input + (model.cost[:output] || 0)

  defp priced?(%{cost: %{input: i}}) when is_number(i), do: true
  defp priced?(_model), do: false

  defp chat_model?(model),
    do:
      is_number(model.cost[:output]) and
        get_in(model.capabilities || %{}, [:tools, :enabled]) == true and
        :image not in (get_in(model.modalities || %{}, [:output]) || [])

  defp embedding_model?(model) do
    caps = model.capabilities || %{}
    outputs = get_in(model.modalities || %{}, [:output]) || []
    caps[:embeddings] not in [nil, false] or :embedding in outputs
  end

  ## The cases

  defp run_cases(label, ingress, models, token, secret, kinds) do
    {results, _state} =
      Enum.map_reduce(kinds, %{label: label}, fn kind, state ->
        result = check(label, kind, ingress, models, token, secret, state)
        {result, Map.put(state, kind, result)}
      end)

    record(label, results)

    for result <- results do
      if result.kind == :bad_model do
        assert_refused(label, result)
      else
        assert_served(label, result)
      end
    end

    results
  end

  defp assert_served(label, result) do
    assert result.status == 200,
           "#{label} #{result.kind}: HTTP #{result.status} #{result.snippet}"

    assert result.well_formed, "#{label} #{result.kind}: malformed body #{result.snippet}"
    assert result.settled, "#{label} #{result.kind}: request did not settle successfully"

    assert result.priced_or_unpriced,
           "#{label} #{result.kind}: settled without a cost or an UNPRICED mark"

    assert result.usage_faithful,
           "#{label} #{result.kind}: settled usage #{inspect(result.usage)} " <>
             "does not account for the provider's #{inspect(result.reported)}"
  end

  defp assert_refused(label, result) do
    assert result.status in 400..499,
           "#{label} #{result.kind}: expected a relayed 4xx, got #{result.status} #{result.snippet}"

    assert result.error_body, "#{label} #{result.kind}: no JSON error body #{result.snippet}"

    assert result.row_status not in [nil, "ok"],
           "#{label} #{result.kind}: refusal settled as #{inspect(result.row_status)}"
  end

  defp check(label, kind, ingress, models, token, secret, state) do
    session = "live-#{label}-#{kind}-#{System.unique_integer([:positive])}"
    {path, body, stream} = request(kind, ingress, models, state)

    conn = post(path, body, token, session)
    row = settled(session)
    dump(label, kind, conn, secret)
    {usage_faithful, reported} = usage_faithful(kind, ingress, stream, conn.resp_body, row)

    %{
      kind: kind,
      model: body["model"],
      status: conn.status,
      well_formed: well_formed?(kind, ingress, stream, conn.resp_body),
      tool_call: tool_call?(kind, ingress, stream, conn.resp_body),
      tool_reply: kind == :tool_result and String.contains?(conn.resp_body || "", "Paris"),
      body: conn.resp_body,
      error_body: error_body?(conn.resp_body),
      settled: match?(%{status: "ok"}, row),
      row_status: row && row.status,
      egress: row && row.egress_path,
      usage: row && row.usage,
      reported: reported,
      usage_faithful: usage_faithful,
      cost: row && row.cost_usd,
      unpriced: row && row.unpriced,
      priced_or_unpriced: priced_or_unpriced?(row),
      snippet: scrub(conn.resp_body, secret)
    }
  end

  defp post(path, body, token, session) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("anthropic-version", "2023-06-01")
    |> put_req_header("x-ixway-session-id", session)
    |> Gateway.call([])
  end

  ## Requests

  defp request(:buffered, ingress, %{chat: m}, _), do: chat(ingress, m, false, prompt(false))
  defp request(:streamed, ingress, %{chat: m}, _), do: chat(ingress, m, true, prompt(false))
  defp request(:bad_key, ingress, %{chat: m}, _), do: chat(ingress, m, false, prompt(false))

  defp request(:bad_model, ingress, _models, _),
    do: chat(ingress, @bad_model, false, prompt(false))

  defp request(:responses, _ingress, %{chat: m}, _),
    do: chat(:responses, m, false, prompt(false))

  defp request(:responses_stream, _ingress, %{chat: m}, _),
    do: chat(:responses, m, true, prompt(false))

  defp request(:tool, ingress, %{chat: m}, _) do
    {path, body, stream} = chat(ingress, m, false, prompt(true))
    {path, body |> with_tools(ingress) |> cap(ingress, @tool_max_tokens), stream}
  end

  defp request(:tool_result, ingress, %{chat: m}, state) do
    {path, body, stream} = chat(ingress, m, false, prompt(true))

    body =
      body
      |> with_tools(ingress)
      |> cap(ingress, @tool_max_tokens)
      |> Map.update!(
        messages_key(ingress),
        &(&1 ++ tool_turn(ingress, state[:tool], state[:label]))
      )

    {path, body, stream}
  end

  defp request(:cache_warm, ingress, models, state), do: request(:cache, ingress, models, state)

  defp request(:cache, ingress, %{chat: m}, _) do
    {path, body, stream} = chat(ingress, m, false, prompt(false))

    body =
      if ingress == :anthropic,
        do: Map.put(body, "system", preamble()),
        else:
          Map.update!(body, "messages", &[%{"role" => "system", "content" => preamble()} | &1])

    {path, body, stream}
  end

  defp request(:embeddings, _ingress, %{embed: m}, _),
    do: {"/v1/embeddings", %{"model" => m, "input" => ["ixway live embeddings check"]}, false}

  defp chat(:anthropic, model, stream, text) do
    {"/v1/messages",
     %{
       "model" => model,
       "stream" => stream,
       "max_tokens" => @max_tokens,
       "messages" => [%{"role" => "user", "content" => text}]
     }, stream}
  end

  defp chat(:responses, model, stream, text) do
    {"/v1/responses",
     %{
       "model" => model,
       "stream" => stream,
       "max_output_tokens" => @max_tokens,
       "input" => [%{"role" => "user", "content" => text}]
     }, stream}
  end

  defp chat(:openai_chat, model, stream, text) do
    base = %{
      "model" => model,
      "stream" => stream,
      "max_tokens" => @max_tokens,
      "messages" => [%{"role" => "user", "content" => text}]
    }

    base = if stream, do: Map.put(base, "stream_options", %{"include_usage" => true}), else: base
    {"/v1/chat/completions", base, stream}
  end

  defp messages_key(:responses), do: "input"
  defp messages_key(_ingress), do: "messages"

  defp cap(body, :responses, tokens), do: Map.put(body, "max_output_tokens", tokens)
  defp cap(body, _ingress, tokens), do: Map.put(body, "max_tokens", tokens)

  defp with_tools(body, :anthropic),
    do:
      Map.put(body, "tools", [
        %{
          "name" => "lookup_capital",
          "description" => "Find a capital",
          "input_schema" => schema()
        }
      ])

  defp with_tools(body, :responses),
    do:
      Map.put(body, "tools", [
        %{
          "type" => "function",
          "name" => "lookup_capital",
          "description" => "Find a capital",
          "parameters" => schema()
        }
      ])

  defp with_tools(body, :openai_chat),
    do:
      Map.put(body, "tools", [
        %{
          "type" => "function",
          "function" => %{
            "name" => "lookup_capital",
            "description" => "Find a capital",
            "parameters" => schema()
          }
        }
      ])

  @tool_output ~s({"capital":"Paris"})
  @synthetic_id "call_ixway_live_1"
  @synthetic_args ~s({"country":"France"})

  # The model's own call, replayed verbatim so provider signatures (Gemini's
  # `extra_content`, Anthropic thinking blocks) survive; synthetic otherwise.
  defp tool_turn(:openai_chat, previous, label) do
    message =
      previous
      |> decode()
      |> case do
        %{"choices" => [%{"message" => %{"tool_calls" => [_ | _]} = message} | _]} ->
          message
          |> Map.take(~w(role content tool_calls extra_content reasoning_content))

        _ ->
          %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => @synthetic_id,
                "type" => "function",
                "function" => %{"name" => "lookup_capital", "arguments" => @synthetic_args}
              }
            ]
          }
      end
      |> null_content(label)

    results =
      for call <- message["tool_calls"],
          do: %{"role" => "tool", "tool_call_id" => call["id"], "content" => @tool_output}

    [message | results]
  end

  defp tool_turn(:anthropic, previous, _label) do
    content =
      case decode(previous) do
        %{"content" => content} when is_list(content) ->
          if Enum.any?(content, &(&1["type"] == "tool_use")), do: content

        _ ->
          nil
      end ||
        [
          %{
            "type" => "tool_use",
            "id" => "toolu_ixway_live_1",
            "name" => "lookup_capital",
            "input" => %{"country" => "France"}
          }
        ]

    results =
      for %{"type" => "tool_use", "id" => id} <- content,
          do: %{"type" => "tool_result", "tool_use_id" => id, "content" => @tool_output}

    [%{"role" => "assistant", "content" => content}, %{"role" => "user", "content" => results}]
  end

  defp tool_turn(:responses, previous, _label) do
    calls =
      case decode(previous) do
        %{"output" => output} when is_list(output) ->
          Enum.filter(output, &(&1["type"] == "function_call"))

        _ ->
          []
      end

    calls =
      if calls == [],
        do: [
          %{
            "type" => "function_call",
            "call_id" => @synthetic_id,
            "name" => "lookup_capital",
            "arguments" => @synthetic_args
          }
        ],
        else: calls

    calls ++
      for call <- calls,
          do: %{
            "type" => "function_call_output",
            "call_id" => call["call_id"],
            "output" => @tool_output
          }
  end

  # Workers AI answers a tool call with `content: null` and then refuses that
  # same message on the next turn ("Type mismatch of '/messages/1/content',
  # 'string' not in 'null'"); OpenAI allows null. Passthrough relays client
  # bytes unchanged, so the client has to send "" there.
  defp null_content(%{"content" => nil} = message, "cloudflare_workers_ai"),
    do: Map.put(message, "content", "")

  defp null_content(message, _label), do: message

  defp decode(%{body: body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> nil
    end
  end

  defp decode(_previous), do: nil

  defp prompt(true), do: "Call lookup_capital for France. Do not answer in text."
  defp prompt(false), do: "Reply with one word: ready"

  # A stable prefix long enough (~1.5k tokens) for automatic prompt caches.
  defp preamble do
    rule =
      "You are a terse assistant used by an automated gateway qualification. " <>
        "Answer with exactly the word requested and nothing else. "

    Enum.map_join(1..60, "", &"Rule #{&1}: #{rule}")
  end

  defp schema,
    do: %{
      "type" => "object",
      "properties" => %{"country" => %{"type" => "string"}},
      "required" => ["country"]
    }

  ## Verdicts

  defp well_formed?(:embeddings, _ingress, _stream, body),
    do: match?({:ok, %{"data" => [%{"embedding" => [_ | _]} | _]}}, Jason.decode(body || ""))

  defp well_formed?(kind, _ingress, true, body) when kind == :responses_stream do
    responses_terminated?(body)
  end

  defp well_formed?(kind, _ingress, false, body) when kind == :responses,
    do: well_formed_body?(:responses, body)

  defp well_formed?(_kind, :responses, true, body) do
    responses_terminated?(body)
  end

  defp well_formed?(_kind, ingress, true, body), do: StreamEnd.terminated?(ingress, body)
  defp well_formed?(_kind, ingress, false, body), do: well_formed_body?(ingress, body)

  defp well_formed_body?(ingress, body) do
    case Jason.decode(body || "") do
      {:ok, %{"choices" => [_ | _]}} ->
        ingress == :openai_chat

      {:ok, %{"type" => "message", "content" => content}} when is_list(content) ->
        ingress == :anthropic

      {:ok, %{"object" => "response", "output" => output}} when is_list(output) ->
        ingress == :responses

      _ ->
        false
    end
  end

  # A cap reached mid-answer ends a Responses stream with
  # `response.incomplete` (reason `max_output_tokens`): still a terminal event.
  @responses_terminal ~w(response.completed response.incomplete)

  defp responses_terminated?(body),
    do: SSE.any_complete?(body, @responses_terminal, &(&1.event in @responses_terminal))

  # Relayed unchanged, so each provider's own envelope: OpenAI's `error`,
  # Google's list, Cerebras's bare `message`/`type`, Cloudflare's `errors`.
  defp error_body?(body) do
    case Jason.decode(body || "") do
      {:ok, %{"error" => _}} -> true
      {:ok, [%{"error" => _} | _]} -> true
      {:ok, %{"type" => "error"}} -> true
      {:ok, %{"message" => message, "type" => _}} when is_binary(message) -> true
      {:ok, %{"errors" => [_ | _]}} -> true
      _ -> false
    end
  end

  defp tool_call?(kind, ingress, false, body) when kind in [:tool, :tool_result] do
    case {ingress, Jason.decode(body || "")} do
      {:openai_chat, {:ok, %{"choices" => choices}}} when is_list(choices) ->
        Enum.any?(
          choices,
          &match?(
            %{
              "message" => %{"tool_calls" => [%{"function" => %{"name" => "lookup_capital"}} | _]}
            },
            &1
          )
        )

      {:anthropic, {:ok, %{"content" => content}}} when is_list(content) ->
        Enum.any?(content, &match?(%{"type" => "tool_use", "name" => "lookup_capital"}, &1))

      {:responses, {:ok, %{"output" => output}}} when is_list(output) ->
        Enum.any?(output, &match?(%{"type" => "function_call", "name" => "lookup_capital"}, &1))

      _ ->
        false
    end
  end

  defp tool_call?(_kind, _ingress, _stream, _body), do: false

  # Known cost or an explicit UNPRICED mark; never a silent nil or a zero
  # standing in for an unknown price.
  defp priced_or_unpriced?(nil), do: false
  defp priced_or_unpriced?(%{unpriced: true, cost_usd: nil}), do: true
  defp priced_or_unpriced?(%{unpriced: false, cost_usd: %Decimal{}}), do: true
  defp priced_or_unpriced?(_row), do: false

  # Settled usage must account for what the provider itself reported, read
  # straight off the relayed body rather than through Ixway's parser.
  defp usage_faithful(kind, :openai_chat, false, body, row)
       when kind in [:buffered, :tool, :tool_result, :cache_warm, :cache] do
    case Jason.decode(body || "") do
      {:ok, %{"usage" => reported}} when is_map(reported) ->
        {openai_usage_faithful?(reported, row_usage(row)), reported}

      _ ->
        {true, nil}
    end
  end

  defp usage_faithful(:embeddings, _ingress, _stream, body, row) do
    case Jason.decode(body || "") do
      {:ok, %{"usage" => %{"prompt_tokens" => input} = reported}} ->
        {is_map(row && row.usage) and row.usage["input_tokens"] == input, reported}

      _ ->
        {true, nil}
    end
  end

  defp usage_faithful(_kind, _ingress, _stream, _body, row),
    do: {is_map(row && row.usage) and is_integer(row.usage["input_tokens"]), nil}

  defp row_usage(nil), do: nil
  defp row_usage(%{usage: nil}), do: nil

  defp row_usage(row),
    do: Map.put_new(row.usage, "input_includes_cached", row.input_includes_cached)

  defp openai_usage_faithful?(_reported, nil), do: false

  defp openai_usage_faithful?(reported, usage) do
    input = prompt_tokens(usage)
    output = usage["output_tokens"]
    cached = get_in(reported, ["prompt_tokens_details", "cached_tokens"])

    input == reported["prompt_tokens"] and is_integer(output) and
      output >= (reported["completion_tokens"] || 0) and
      covers_total?(input + output, reported["total_tokens"]) and
      (is_nil(cached) or usage["cache_read_tokens"] == cached)
  end

  # Translation settles Anthropic-shaped usage, where input excludes reads.
  defp prompt_tokens(%{"input_includes_cached" => false} = usage),
    do: (usage["input_tokens"] || 0) + (usage["cache_read_tokens"] || 0)

  defp prompt_tokens(usage), do: usage["input_tokens"]

  defp covers_total?(settled, total) when is_integer(total), do: settled >= total
  defp covers_total?(_settled, _total), do: true

  defp settled(session) do
    Observe.sync()
    Repo.one(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp configure(backends) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()
  end

  defp smallest_ollama_model(url) do
    {:ok, %{status: 200, body: %{"models" => models}}} = Req.get(url <> "/api/tags", retry: false)

    models
    |> Enum.sort_by(& &1["size"])
    |> Enum.find_value(&chat_and_tools(url, &1["name"])) ||
      flunk("no installed Ollama model offers completion and tools")
  end

  defp chat_and_tools(url, name) do
    with {:ok, %{status: 200, body: %{"capabilities" => caps}}} <-
           Req.post(url <> "/api/show", json: %{model: name}, retry: false),
         true <- "completion" in caps and "tools" in caps do
      name
    else
      _other -> nil
    end
  end

  # `LIVE_DUMP_DIR` keeps each scrubbed response for contract fixtures.
  defp dump(label, kind, conn, secret) do
    case System.get_env("LIVE_DUMP_DIR") do
      dir when dir not in [nil, ""] ->
        File.mkdir_p!(dir)
        name = String.replace("#{label}-#{kind}", ~r/[^A-Za-z0-9_.-]+/, "_")

        body =
          if secret in [nil, ""],
            do: conn.resp_body,
            else: String.replace(conn.resp_body || "", secret, "[redacted]")

        File.write!(Path.join(dir, name <> ".txt"), "HTTP #{conn.status}\n" <> (body || ""))

      _ ->
        :ok
    end
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  # The credential never leaves the gateway, but a provider may echo part of
  # it in an error; nothing printed carries it.
  defp scrub(body, secret) do
    body = if is_binary(body), do: body, else: inspect(body)
    body = if secret in [nil, ""], do: body, else: String.replace(body, secret, "[redacted]")
    String.slice(body, 0, 240)
  end

  ## Summary

  defp record(label, results) do
    :persistent_term.put(
      @results,
      :persistent_term.get(@results, []) ++
        [{label, results |> List.wrap() |> Enum.map(&Map.drop(&1, [:body]))}]
    )
  end

  defp print_summary do
    ran = :persistent_term.get(@results, [])

    skipped =
      for preset <- @presets,
          env = "LIVE_" <> String.upcase(preset.id) <> "_API_KEY",
          System.get_env(env) in [nil, ""],
          do: {preset.id, "skipped (set #{env})"}

    skipped =
      if System.get_env("LIVE_OLLAMA_URL") in [nil, ""],
        do: skipped ++ [{"ollama", "skipped (set LIVE_OLLAMA_URL)"}],
        else: skipped

    IO.puts("\nLive provider summary (max_tokens #{@max_tokens}, tool turns #{@tool_max_tokens})")

    for {label, results} <- ran, result <- results do
      IO.puts(
        "  " <>
          Enum.join(
            [
              String.pad_trailing(label, 24),
              String.pad_trailing(to_string(result.kind), 16),
              String.pad_trailing(verdict(result), 12),
              "http=#{result.status}",
              "egress=#{result.egress}",
              "model=#{result.model}",
              "tokens in=#{usage(result, "input_tokens")} out=#{usage(result, "output_tokens")}" <>
                " cached=#{usage(result, "cache_read_tokens")}",
              "cost=#{cost(result)}",
              extra(result)
            ],
            " "
          )
      )
    end

    for {label, total} <- spend(ran),
        do:
          IO.puts(
            "  spend " <> String.pad_trailing(label, 24) <> " $" <> Decimal.to_string(total)
          )

    for {label, reason} <- skipped,
        do: IO.puts("  " <> String.pad_trailing(label, 24) <> " " <> reason)
  end

  defp spend(ran) do
    ran
    |> Enum.group_by(fn {label, _} -> label |> String.split("/") |> hd() end, &elem(&1, 1))
    |> Enum.map(fn {label, groups} ->
      {label,
       groups
       |> List.flatten()
       |> Enum.map(&(&1.cost || Decimal.new(0)))
       |> Enum.reduce(Decimal.new(0), &Decimal.add/2)}
    end)
  end

  defp extra(%{kind: kind} = result) when kind in [:tool, :tool_result],
    do:
      "tool_call=#{result.tool_call}" <>
        if(kind == :tool_result, do: " paris=#{result.tool_reply}", else: "")

  defp extra(%{kind: kind} = result) when kind in [:bad_model, :bad_key],
    do: "row=#{result.row_status} " <> String.slice(result.snippet, 0, 100)

  defp extra(_result), do: ""

  defp verdict(%{kind: kind} = result) when kind in [:bad_model, :bad_key] do
    if result.status in 400..499 and result.error_body and result.row_status not in [nil, "ok"],
      do: "pass",
      else: "FAIL"
  end

  defp verdict(%{status: 200, well_formed: true, settled: true} = result) do
    cond do
      not result.priced_or_unpriced -> "FAIL cost"
      not result.usage_faithful -> "FAIL usage"
      result.kind == :tool and not result.tool_call -> "no tool call"
      result.kind == :cache and usage(result, "cache_read_tokens") in ["?", 0] -> "pass (miss)"
      true -> "pass"
    end
  end

  defp verdict(_), do: "FAIL"

  defp cost(%{unpriced: true}), do: "UNPRICED"
  defp cost(%{cost: %Decimal{} = cost}), do: Decimal.to_string(cost)
  defp cost(_), do: "?"

  defp usage(%{usage: usage}, key) when is_map(usage), do: usage[key] || "?"
  defp usage(_result, _key), do: "?"
end
