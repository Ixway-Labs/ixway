defmodule Ixway.AIBOMFixtures do
  @moduledoc "Shapes the tree corpus for inventory, declaration and export tests."

  import Ecto.Query
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.LocalInference.{Deployment, DeploymentFacts}
  alias Ixway.Observe.AIBOM
  alias Ixway.Observe.{ContentBlock, RequestRecord, Session, ToolCall, ToolCallOutcome}
  alias Ixway.Query.Filter
  alias Ixway.{Repo, TreeCorpus}

  @now ~U[2026-11-30 12:00:00Z]
  @revision "0123456789abcdef0123456789abcdef01234567"
  @digest "sha256:" <> String.duplicate("e", 64)

  def seed_inventory(_context) do
    original = Registry.snapshot()
    on_exit(fn -> Registry.restore(original) end)
    Enum.each(Registry.backends(), &Registry.delete_backend(&1.id))

    :ok =
      Registry.put_backend(%Backend{
        id: "anthropic",
        provider: :anthropic,
        # Everything a careless declaration could carry: user info, a path,
        # a query and a literal key. None of it may reach a bill.
        base_url: "https://svc-user:hunter2@api.anthropic.com/v1/messages?api_key=leak#frag",
        auth: {:api_key, "sk-ant-literal-secret"},
        models: ["claude-sonnet-5", "claude-opus-5", "made-up-model-zz"]
      })

    :ok =
      Registry.put_backend(%Backend{
        id: "ollama-local",
        provider: :ollama,
        engine: :ollama,
        location: :local,
        base_url: "http://127.0.0.1:11434",
        models: ["llama3:8b"],
        model_profiles: %{
          "llama3:8b" => %{
            "revision" => @revision,
            "quantization" => "Q4_K_M",
            "source_ref" => "https://huggingface.co/meta-llama/Meta-Llama-3-8B"
          }
        }
      })

    session_id = TreeCorpus.seed_and_derive()
    requests = Repo.all(from r in RequestRecord, order_by: r.requested_at, select: r)

    shape_requests(requests)

    Repo.update_all(from(s in Session, where: s.id == ^session_id),
      set: [harness: "claude_code", harness_source: "client_reported"]
    )

    calls = shape_calls()

    Repo.insert!(%Deployment{
      backend: "ollama-local",
      model: "llama3:8b",
      deployment_fingerprint: "fp",
      treatment_fingerprint: "tfp",
      source_revision: "rev",
      facts:
        DeploymentFacts.ollama(
          %{"digest" => @digest},
          %{"details" => %{"quantization_level" => "Q4_K_M"}},
          %{"version" => "0.5.1"}
        ),
      observed_at: ~U[2026-11-01 00:00:00.000000Z]
    })

    %{requests: requests, session_id: session_id, calls: calls}
  end

  # Every request on the hosted backend under one person's identity; the
  # sonnet rows asked by alias, opus priced, the last three served locally
  # and the second by a model no catalogue knows.
  defp shape_requests(requests) do
    ids = Enum.map(requests, & &1.id)

    # Rows as recorded before the ledger kept the provider's answer
    # (ADR-0295); the provider-reported tests below set their own.
    set_rows(ids,
      backend_id: "anthropic",
      account_uuid: "alice-account-uuid",
      asserted_user: "alice@example.com",
      device_id: "alice-laptop",
      served_model: nil,
      served_source: nil,
      resolved_model: "claude-sonnet-5"
    )

    # The 2.1.332 recording ran on one model throughout; as with the earlier
    # one, the first request (the quota probe) is the lone opus row and every
    # other request is sonnet.
    sonnet = tl(ids)
    {aliased, _direct} = Enum.split(sonnet, div(length(sonnet), 2))
    set_rows(aliased, requested_model: "sonnet")
    set_rows(sonnet -- aliased, requested_model: "claude-sonnet-5")

    opus = [hd(ids)]

    set_rows(opus,
      resolved_model: "claude-opus-5",
      requested_model: "claude-opus-5",
      cost_usd: Decimal.new("0.25"),
      unpriced: false
    )

    local = ids |> Enum.take(-3)

    set_rows(local,
      backend_id: "ollama-local",
      resolved_model: "llama3:8b",
      requested_model: "llama3:8b"
    )

    set_rows([Enum.at(ids, 1)],
      resolved_model: "made-up-model-zz",
      requested_model: "made-up-model-zz"
    )

    set_rows(Enum.slice(ids, 2, 3),
      application_name: "billing-bot",
      environment: "prod",
      release: "1.2.3"
    )
  end

  def set_rows(ids, set),
    do: Repo.update_all(from(r in RequestRecord, where: r.id in ^ids), set: set)

  # MCP spellings on four Bash calls, the last of them also under a skill and
  # two reaching network destinations, as `MCPUsageTest` and `NetworkUsageTest` do.
  defp shape_calls do
    calls =
      Repo.all(
        from t in ToolCall,
          where: not is_nil(t.use_block_hash),
          order_by: [t.inserted_at, t.id]
      )

    [a, b, c, d] = calls |> Enum.filter(&(&1.tool_name == "Bash")) |> Enum.take(4)
    rename(a, "mcp__github__create_issue")
    rename(b, "mcp__github__create_issue")
    rename(c, "mcp__github__list_prs")
    rename(d, "mcp__claude_ai_Gmail__search")
    Repo.update_all(from(t in ToolCall, where: t.id == ^a.id), set: [is_error: true])

    Repo.update_all(from(t in ToolCall, where: t.id == ^d.id),
      set: [attributed_kind: "skill", attributed_name: "pdf", attributed_source: "self"]
    )

    mark(b, [target("http", "api.github.com"), target("package_registry", nil)])
    mark(c, [target("http", "localhost")])

    %{github: a, gmail: d}
  end

  def rename(call, name),
    do: Repo.update_all(from(t in ToolCall, where: t.id == ^call.id), set: [tool_name: name])

  def target(category, host) do
    %{
      "category" => category,
      "host" => host,
      "port" => nil,
      "scheme" => "https",
      "executed_by" => "agent",
      "confidence" => "parsed",
      "via" => "curl"
    }
  end

  def mark(call, targets) do
    Repo.update_all(from(c in ContentBlock, where: c.hash == ^call.use_block_hash),
      set: [tool_network: %{"v" => 1, "targets" => targets}]
    )
  end

  def outcome(call, origin) do
    Repo.insert!(%ToolCallOutcome{
      id: Ecto.UUID.generate(),
      project_id: Project.default_id(),
      event_key: :crypto.strong_rand_bytes(32),
      call_id: "call-" <> Ecto.UUID.generate(),
      tool_call_id: call.id,
      tool_name: call.tool_name,
      mcp: true,
      success: true,
      mcp_server_origin: origin
    })
  end

  def all, do: Filter.new(:requests) |> Map.put(:time_range, %{window: :all, from: nil, to: nil})

  def bill(filter \\ all(), opts \\ []),
    do: AIBOM.report(filter, Keyword.merge([now: @now], opts))

  def component(report, id),
    do: Enum.find(report.components, &(&1.id == id)) || flunk("no #{id}")

  def of_kind(report, kind), do: Enum.filter(report.components, &(&1.kind == kind))

  def unknowns(report, id),
    do: for(u <- report.unknowns, u.subject == id, into: %{}, do: {u.field, u.reason})
end
