defmodule Ixway.Egress.ParityTest do
  @moduledoc """
  The parity suite: equivalent traffic through the passthrough path and the
  translation path must settle into the same ledger shape. The two egress
  paths are separate implementations of every hot-path concern — usage
  extraction, cost, counterfactual, timings, status — and without a shared
  oracle they drift apart invisibly until a billing discrepancy.

  Parity here means the *ledger* agrees, not that the bytes agree: the whole
  reason two paths exist is that only one can be byte-faithful.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.OpenAIStubProvider
  alias Ixway.Pricing.Table
  alias IxwayWeb.Plugs.Gateway

  @past ~U[2026-01-01 00:00:00Z]
  @model "claude-parity-test"

  setup do
    on_exit(fn -> Observe.sync() end)

    anthropic_stub = StubProvider.start([])
    openai_stub = OpenAIStubProvider.start([])
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "matched",
          dialect: :anthropic,
          engine: :ollama,
          location: :cloud,
          base_url: anthropic_stub,
          auth: :none,
          models: [@model],
          priority: 10
        },
        %{
          id: "translated",
          dialect: :openai_chat,
          engine: :ollama,
          location: :cloud,
          base_url: openai_stub,
          auth: :none,
          models: [@model],
          priority: 20
        }
      ],
      aliases: [
        %{name: "claude-parity-matched", targets: [%{backend: "matched", model: @model}]},
        %{name: "claude-parity-translated", targets: [%{backend: "translated", model: @model}]}
      ],
      baseline: %{model: "claude-parity-baseline", effective_from: @past},
      raw_capture: true
    )

    Registry.reload()

    {:ok, _n} =
      Table.put_rows(
        for {model, input, output, cache_read} <- [
              {@model, "1", "5", "0.1"},
              {"claude-parity-baseline", "3", "15", "0.3"}
            ],
            {usage_type, rate} <- [
              {"input", input},
              {"output", output},
              {"cache_read", cache_read}
            ] do
          %{
            pattern: model,
            usage_type: usage_type,
            usd_per_million: rate,
            effective_from: @past,
            provenance: "catalog",
            source_ref: "parity"
          }
        end
      )

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "parity-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp proxy(token, alias_name, session_id, stream?) do
    body =
      Jason.encode!(%{
        "model" => alias_name,
        "max_tokens" => 64,
        "stream" => stream?,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-claude-code-session-id", session_id)
    |> Gateway.call([])
  end

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  # The fields both paths must agree on. Values differ per request (token
  # counts come from the respective stubs), so parity is asserted on the
  # *shape*: which fields are populated, and which invariants hold.
  defp ledger_shape(row) do
    %{
      status: row.status,
      recorded_usage?: is_map(row.usage),
      input_present?: is_integer(row.usage["input_tokens"]),
      output_present?: is_integer(row.usage["output_tokens"]),
      discriminator_present?: is_boolean(row.input_includes_cached),
      priced?: not row.unpriced,
      cost_present?: not is_nil(row.cost_usd),
      counterfactual_present?: not is_nil(row.baseline_cost_usd),
      saving_present?: not is_nil(row.saving_usd),
      backend_recorded?: is_binary(row.backend_id),
      resolved_model_recorded?: is_binary(row.resolved_model),
      timings_recorded?: not is_nil(row.first_byte_at) and not is_nil(row.completed_at),
      chain_hashed?: byte_size(row.row_hash) == 32,
      policy_source: row.policy_source
    }
  end

  for stream? <- [false, true] do
    test "both egress paths settle into the same ledger shape (stream: #{stream?})", %{
      token: token
    } do
      stream? = unquote(stream?)
      matched_session = "parity-matched-#{System.unique_integer([:positive])}"
      translated_session = "parity-translated-#{System.unique_integer([:positive])}"

      assert proxy(token, "claude-parity-matched", matched_session, stream?).status == 200
      assert proxy(token, "claude-parity-translated", translated_session, stream?).status == 200

      matched = settled(matched_session)
      translated = settled(translated_session)

      # Compared against a literal, not only against each other. Two boolean
      # shapes agreeing proves nothing about what they agree *on*: if the
      # counterfactual stopped being computed on both paths, both read false
      # and the file whose whole job is catching billing discrepancies goes
      # green while every billing column is NULL.
      expected = %{
        status: "ok",
        recorded_usage?: true,
        input_present?: true,
        output_present?: true,
        discriminator_present?: true,
        priced?: true,
        cost_present?: true,
        counterfactual_present?: true,
        saving_present?: true,
        backend_recorded?: true,
        resolved_model_recorded?: true,
        timings_recorded?: true,
        chain_hashed?: true,
        policy_source: "oss_default"
      }

      assert ledger_shape(matched) == expected
      assert ledger_shape(translated) == expected

      # Both must record which path served the request, and disagree about it.
      assert matched.egress_path == "passthrough"
      assert translated.egress_path == "req_llm"

      # The input-includes-cached discriminator is dialect-specific and must
      # survive both paths.
      assert matched.input_includes_cached == false

      # Costs are real numbers on both sides, not silent zeros.
      assert Decimal.compare(matched.cost_usd, Decimal.new(0)) == :gt
      assert Decimal.compare(translated.cost_usd, Decimal.new(0)) == :gt
    end
  end
end
