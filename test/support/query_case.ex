defmodule Ixway.QueryCase do
  @moduledoc """
  The case for tests that *execute* queries on `Ixway.QueryRepo`.

  The query repo has no sandbox: it reads what the primary committed, on
  its own pool, which is the property under test. So a test here writes
  its corpus through a non-sandboxed checkout of `Ixway.Repo` — the rows
  really commit — and every row carries a marker `purge/0` deletes in
  `on_exit`. Always `async: false`: ExUnit runs sync modules after every
  async one, so nothing else can observe the committed corpus.

  That primary checkout is shared while the test process owns it. Spawned
  Ask tasks can read the real current policy/authority store; analytical SQL
  still uses QueryRepo's separate connection pool. Sharing does not put the
  committed fixtures inside a sandbox transaction. When the test exits, its
  checkout returns automatically, and cleanup acquires its own non-sandboxed
  connection to remove the marked corpus.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @chain "ixq-test"
  @alpha "00000000-0000-4000-8000-00000000a1fa"
  @beta "00000000-0000-4000-8000-00000000be7a"

  using do
    quote do
      import Ixway.QueryCase

      alias Ixway.Query
      alias Ixway.Query.{Scope, Spec}
    end
  end

  setup tags do
    if tags[:async], do: raise(ArgumentError, "Ixway.QueryCase requires async: false")

    :ok = Sandbox.checkout(Repo, sandbox: false)
    :ok = Sandbox.mode(Repo, {:shared, self()})

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        Ixway.QueryCase.purge()
      after
        Sandbox.checkin(Repo)
      end
    end)

    Ixway.GlobalState.drain_on_exit(tags)
    :ok
  end

  @doc "The two projects the corpus spans."
  def alpha_project, do: @alpha
  def beta_project, do: @beta

  @doc """
  A small corpus over two projects and two keys, anchored on `now`:

    * `claude-code` (project alpha): four requests — two `opus` streamed
      ok at $1.00 and $3.00 (ttft 100/300 ms), one `haiku` streamed ok at
      $0.50 (ttft 50 ms) thirty-six hours ago, one `haiku` upstream_error, unstreamed,
      unpriced, two hours ago;
    * `ixq-batch` (project beta): one `opus` ok at $10.00, three days ago;

  plus a session per key, and spend rollup rows for the alpha key, the
  user `u_1`, and the model `opus`.

  The query surface also adds, on the same rows: an agent per session;
  two turns of the alpha session opened by its two `opus`
  requests — the first labeled `implement` (a `code_change` work product
  pointing at a `commit` output), the second `research` — and one
  unlabeled turn of the beta session; live token attributions (a
  `tool_result` block of 1,000 tokens on the first opus request and 500
  more as a repeat on the second, a `text` user block of 200, and a
  `tool_result` of 100 on the beta request); two tool calls (`Bash` ok
  with that result block, `Read` errored); and a roster — unit `ixq-eng`
  with child `ixq-platform`, `Ada` (human, bound to `u_1`, in platform)
  and `Bob` (agent, bound to the beta key, in beta's own `ixq-eng`) — so every alpha row
  resolves to Ada and every beta row to Bob.
  """
  def seed_corpus(now \\ DateTime.utc_now(), owners \\ %{}) do
    Repo.insert_all("projects", [
      project(@alpha, "ixq-alpha", now),
      project(@beta, "ixq-beta", now)
    ])

    alpha_key = Ecto.UUID.generate()
    beta_key = Ecto.UUID.generate()

    Repo.insert_all("virtual_keys", [
      key(alpha_key, "claude-code", @alpha, now) |> own_key(owners[:alpha]),
      key(beta_key, "ixq-batch", @beta, now) |> own_key(owners[:beta])
    ])

    alpha_session = Ecto.UUID.generate()
    beta_session = Ecto.UUID.generate()

    Repo.insert_all("sessions", [
      session(alpha_session, alpha_key, "u_1", now, -3, :hour),
      session(beta_session, beta_key, "u_2", now, -3, :day)
    ])

    alpha = %{key: alpha_key, project: @alpha, session: alpha_session, user: "u_1"}
    beta = %{key: beta_key, project: @beta, session: beta_session, user: "u_2"}
    [r1, r2, r5] = [Ecto.UUID.generate(), Ecto.UUID.generate(), Ecto.UUID.generate()]

    rows = [
      request(
        now,
        Map.merge(alpha, %{
          id: r1,
          # Same offset as its sibling below: two opus rows a fixed interval
          # apart straddle a UTC day boundary for part of every day, and Q1
          # expects them in one day bucket.
          n: -30,
          unit: :minute,
          model: "opus",
          backend: "alpha",
          status: "ok",
          stream: true,
          cost: "1.00",
          ttft: 100
        })
      ),
      request(
        now,
        Map.merge(alpha, %{
          id: r2,
          n: -30,
          unit: :minute,
          model: "opus",
          backend: "alpha",
          status: "ok",
          stream: true,
          cost: "3.00",
          ttft: 300
        })
      ),
      request(
        now,
        Map.merge(alpha, %{
          # 36 hours, not one day: the unpriced haiku row below sits two hours
          # ago, and a fixed day apart the two share a day bucket whenever the
          # suite runs between 00:00 and 02:00 UTC (Q1 asks for a null gap).
          n: -36,
          unit: :hour,
          model: "haiku",
          backend: "beta",
          status: "ok",
          stream: true,
          cost: "0.50",
          ttft: 50
        })
      ),
      request(
        now,
        Map.merge(alpha, %{
          n: -2,
          unit: :hour,
          model: "haiku",
          backend: "beta",
          status: "upstream_error",
          stream: false,
          cost: nil,
          ttft: nil
        })
      ),
      request(
        now,
        Map.merge(beta, %{
          id: r5,
          n: -3,
          unit: :day,
          model: "opus",
          backend: "alpha",
          status: "ok",
          stream: false,
          cost: "10.00",
          ttft: 200
        })
      )
    ]

    Repo.insert_all(RequestRecord, rows)

    plane = seed_plane(now, alpha, beta, %{r1: r1, r2: r2, r5: r5})
    roster = seed_roster(now, alpha_key, beta_key)

    bucket =
      now
      |> DateTime.add(-30, :minute)
      |> DateTime.truncate(:second)
      |> then(&%{&1 | minute: 0, second: 0})

    Repo.insert_all("spend_rollups", [
      rollup(bucket, "key", alpha_key, 2, "4.00"),
      rollup(bucket, "user", "u_1", 3, "4.50"),
      rollup(bucket, "model", "opus", 2, "4.00"),
      rollup(bucket, "model", "haiku", 1, "0.50"),
      rollup(bucket, "backend", "alpha", 2, "4.00")
    ])

    %{
      alpha_key: alpha_key,
      beta_key: beta_key,
      alpha_session: alpha_session,
      beta_session: beta_session,
      requests: %{r1: r1, r2: r2, r5: r5}
    }
    |> Map.merge(plane)
    |> Map.merge(roster)
  end

  # The observation plane over the alpha and beta sessions; see `seed_corpus/1`.
  defp seed_plane(now, alpha, beta, %{r1: r1, r2: r2, r5: r5}) do
    [alpha_agent, beta_agent] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    [t1, t2, t3] = [Ecto.UUID.generate(), Ecto.UUID.generate(), Ecto.UUID.generate()]
    [ti1, ti2] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    at = fn n, unit -> naive(DateTime.add(now, n, unit)) end

    Repo.insert_all("agents", [
      agent(alpha_agent, alpha.session, at.(-3, :hour)),
      agent(beta_agent, beta.session, at.(-3, :day))
    ])

    Repo.insert_all("messages", [
      turn(t1, alpha_agent, 1, r1, at.(-1, :hour)),
      turn(t2, alpha_agent, 3, r2, at.(-30, :minute)),
      turn(t3, beta_agent, 1, r5, at.(-3, :day))
    ])

    Repo.insert_all("turn_insights", [
      insight(ti1, "ixq-add login", "implement", "backend", ["auth", "login"], now),
      insight(ti2, "ixq-read the auth docs", "research", "backend", ["auth"], now)
    ])

    Repo.insert_all("labeled_turns", [
      %{
        id: uuid(Ecto.UUID.generate()),
        turn_id: uuid(t1),
        turn_insight_id: uuid(ti1),
        inserted_at: naive(now)
      },
      %{
        id: uuid(Ecto.UUID.generate()),
        turn_id: uuid(t2),
        turn_insight_id: uuid(ti2),
        inserted_at: naive(now)
      }
    ])

    [block_a, block_b, block_c] = [block_hash("a"), block_hash("b"), block_hash("c")]

    Repo.insert_all("content_blocks", [
      block(block_a, "tool_result", "messages", "user", "Bash", 4_000, now),
      block(block_b, "text", "messages", "user", nil, 800, now),
      block(block_c, "tool_result", "messages", "user", "Read", 400, now)
    ])

    Repo.insert_all("token_attributions", [
      attribution(r1, alpha_agent, block_a, 1_000, "delta", now),
      attribution(r1, alpha_agent, block_b, 200, "delta", now),
      attribution(r2, alpha_agent, block_a, 500, "repeat", now),
      attribution(r5, beta_agent, block_c, 100, "delta", now)
    ])

    [call_ok, call_err] = [Ecto.UUID.generate(), Ecto.UUID.generate()]

    Repo.insert_all("tool_calls", [
      tool_call(call_ok, alpha.session, alpha_agent, "ixq-tu1", "Bash", false, block_a, now),
      tool_call(call_err, alpha.session, alpha_agent, "ixq-tu2", "Read", true, nil, now)
    ])

    output = Ecto.UUID.generate()

    Repo.insert_all("outputs", [
      %{
        id: uuid(output),
        project_id: uuid(alpha.project),
        session_id: uuid(alpha.session),
        agent_id: uuid(alpha_agent),
        turn_id: uuid(t1),
        tool_call_id: uuid(call_ok),
        tool_use_id: "ixq-tu1",
        kind: "commit",
        locator_kind: "sha",
        locator: "ixq0000deadbeef",
        repository: "github.com/ixq/repo",
        branch: "main",
        title: "ixq: add login",
        provenance: "result",
        confidence: "exact",
        evidence: %{},
        observed_at: at.(-1, :hour),
        inserted_at: naive(now),
        updated_at: naive(now)
      }
    ])

    Repo.insert_all("work_products", [
      %{
        id: uuid(Ecto.UUID.generate()),
        turn_insight_id: uuid(ti1),
        turn_id: uuid(t1),
        tool_call_id: uuid(call_ok),
        output_id: uuid(output),
        kind: "code_change",
        source: "llm",
        title: "ixq-add login",
        detail: "ixq: wrote the login handler",
        refs: %{},
        inserted_at: naive(now),
        updated_at: naive(now)
      }
    ])

    %{
      alpha_agent: alpha_agent,
      beta_agent: beta_agent,
      turns: %{t1: t1, t2: t2, t3: t3},
      tool_calls: %{ok: call_ok, error: call_err},
      output: output
    }
  end

  # The roster: `ixq-eng` > `ixq-platform`; Ada (human, `u_1`) in platform,
  # Bob (agent, the beta key) in beta's separate eng, both placed ten days ago.
  defp seed_roster(now, _alpha_key, beta_key) do
    [eng, platform, beta_eng] = [Ecto.UUID.generate(), Ecto.UUID.generate(), Ecto.UUID.generate()]
    [ada, bob] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    since = DateTime.add(now, -10, :day)

    Repo.insert_all("org_units", [
      unit(eng, nil, "ixq-eng", "ixq-eng", "department", @alpha, now),
      unit(platform, eng, "ixq-platform", "ixq-eng/ixq-platform", "team", @alpha, now),
      unit(beta_eng, nil, "ixq-beta-eng", "ixq-eng", "department", @beta, now)
    ])

    Repo.insert_all("principals", [
      principal(ada, "human", "ixq-Ada", @alpha, now),
      principal(bob, "agent", "ixq-Bob", @beta, now)
    ])

    Repo.insert_all("principal_identities", [
      identity(ada, "account_uuid", "u_1", @alpha, since, now),
      identity(bob, "virtual_key", beta_key, @beta, since, now)
    ])

    Repo.insert_all("memberships", [
      membership(ada, platform, @alpha, since, now),
      membership(bob, beta_eng, @beta, since, now)
    ])

    %{
      units: %{eng: eng, platform: platform, beta_eng: beta_eng},
      principals: %{ada: ada, bob: bob}
    }
  end

  @doc "Deletes everything `seed_corpus/1` wrote."
  def purge do
    Repo.query!(
      "DELETE FROM memberships WHERE principal_id IN (SELECT id FROM principals WHERE display_name LIKE 'ixq-%')"
    )

    Repo.query!(
      "DELETE FROM principal_identities WHERE principal_id IN (SELECT id FROM principals WHERE display_name LIKE 'ixq-%')"
    )

    Repo.query!("DELETE FROM principals WHERE display_name LIKE 'ixq-%'")
    Repo.query!("DELETE FROM org_units WHERE path LIKE 'ixq-%'")
    Repo.query!("DELETE FROM work_products WHERE title LIKE 'ixq-%'")
    Repo.query!("DELETE FROM outputs WHERE locator LIKE 'ixq%'")
    Repo.query!("DELETE FROM tool_calls WHERE tool_use_id LIKE 'ixq-%'")

    Repo.query!("DELETE FROM token_attributions WHERE block_hash IN ($1, $2, $3)", [
      block_hash("a"),
      block_hash("b"),
      block_hash("c")
    ])

    Repo.query!("DELETE FROM content_blocks WHERE hash IN ($1, $2, $3)", [
      block_hash("a"),
      block_hash("b"),
      block_hash("c")
    ])

    Repo.query!(
      "DELETE FROM labeled_turns WHERE turn_insight_id IN (SELECT id FROM turn_insights WHERE summary LIKE 'ixq-%')"
    )

    Repo.query!("DELETE FROM turn_insights WHERE summary LIKE 'ixq-%'")

    Repo.query!(
      "DELETE FROM messages WHERE agent_id IN (SELECT id FROM agents WHERE session_id IN (SELECT id FROM sessions WHERE source = $1))",
      [@chain]
    )

    Repo.query!(
      "DELETE FROM agents WHERE session_id IN (SELECT id FROM sessions WHERE source = $1)",
      [@chain]
    )

    Repo.query!("DELETE FROM gateway_requests WHERE chain_id = $1", [@chain])
    Repo.query!("DELETE FROM sessions WHERE source = $1", [@chain])

    Repo.query!(
      "DELETE FROM spend_rollups WHERE dimension_value IN (SELECT id::text FROM virtual_keys WHERE name IN ('claude-code', 'ixq-batch')) OR dimension_value IN ('u_1', 'u_2', 'opus', 'haiku', 'alpha')"
    )

    # Audit history records each read and sign-in as it happens (ADR-0267),
    # so a test against this committed corpus commits audit rows too, and
    # they carry no marker. Nothing else commits while a sync module runs.
    Repo.query!("DELETE FROM account_access_audits")
    Repo.query!("DELETE FROM saved_queries WHERE name LIKE 'ixq-%'")
    Repo.query!("DELETE FROM virtual_keys WHERE name IN ('claude-code', 'ixq-batch')")
    Repo.query!("DELETE FROM projects WHERE slug LIKE 'ixq-%'")
    :ok
  end

  defp project(id, slug, now) do
    %{id: uuid(id), slug: slug, name: slug, inserted_at: naive(now), updated_at: naive(now)}
  end

  defp own_key(attrs, nil), do: Map.merge(attrs, %{owner_user_id: nil, custody_kind: "legacy"})

  defp own_key(attrs, owner),
    do: Map.merge(attrs, %{owner_user_id: uuid(owner), custody_kind: "personal"})

  defp key(id, name, project, now) do
    %{
      id: uuid(id),
      name: name,
      key_hash: :crypto.strong_rand_bytes(32),
      project_id: uuid(project),
      inserted_at: naive(now),
      updated_at: naive(now)
    }
  end

  defp session(id, key, user, now, n, unit) do
    started = DateTime.add(now, n, unit)

    %{
      id: uuid(id),
      virtual_key_id: uuid(key),
      source: @chain,
      account_uuid: user,
      started_at: naive(started),
      last_seen_at: naive(DateTime.add(started, 10, :minute)),
      request_count: 2,
      tree_total_tokens: 1_000,
      inserted_at: naive(started),
      updated_at: naive(started)
    }
  end

  defp request(now, a) do
    at = DateTime.add(now, a.n, a.unit)

    %{
      id: Map.get(a, :id) || Ecto.UUID.generate(),
      chain_id: @chain,
      chain_seq: System.unique_integer([:positive]),
      idempotency_key: :crypto.strong_rand_bytes(16),
      row_hash: :crypto.strong_rand_bytes(32),
      hash_version: 1,
      inserted_at: at,
      requested_at: at,
      first_byte_at: a.ttft && DateTime.add(at, a.ttft, :millisecond),
      completed_at: DateTime.add(at, 2, :second),
      virtual_key_id: a.key,
      project_id: a.project,
      derived_session_id: a.session,
      account_uuid: a.user,
      request_class: "main",
      requested_model: a.model,
      resolved_model: a.model,
      backend_id: a.backend,
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      stream: a.stream,
      status: a.status,
      http_status: if(a.status == "ok", do: 200, else: 502),
      error:
        if(a.status == "ok",
          do: nil,
          else: %{"type" => "overloaded_error", "message" => "secret body"}
        ),
      unpriced: is_nil(a.cost),
      cost_usd: a.cost && Decimal.new(a.cost),
      usage: %{"input_tokens" => 1_000, "output_tokens" => 100, "cache_read_tokens" => 500},
      total_input_tokens: 1_500
    }
  end

  defp rollup(bucket, dimension, value, requests, cost) do
    %{
      bucket_start: naive(bucket),
      dimension: dimension,
      dimension_value: value,
      requests: requests,
      errors: 0,
      unpriced: 0,
      baseline_unpriced: 0,
      interrupted: 0,
      saving_rows: 0,
      baseline_rows: 0,
      token_rows: requests,
      cost_usd: Decimal.new(cost),
      saving_usd: Decimal.new("0"),
      baseline_cost_usd: Decimal.new(cost),
      input_tokens: requests * 1_000,
      output_tokens: requests * 100,
      cache_read_tokens: requests * 500,
      last_inserted_at: naive(bucket)
    }
  end

  defp agent(id, session, at) do
    %{
      id: uuid(id),
      session_id: uuid(session),
      agent_key: nil,
      kind: "main",
      first_seen_at: at,
      last_seen_at: at,
      inserted_at: at,
      updated_at: at
    }
  end

  defp turn(id, agent, seq, request, at) do
    %{
      id: uuid(id),
      agent_id: uuid(agent),
      identity: :crypto.strong_rand_bytes(16),
      role: "user",
      seq: seq,
      turn_id: uuid(id),
      turn_boundary: true,
      first_request_id: uuid(request),
      inserted_at: at,
      provenance: "client"
    }
  end

  defp insight(id, summary, activity, domain, keywords, now) do
    %{
      id: uuid(id),
      digest_hash: :crypto.strong_rand_bytes(32),
      summary: summary,
      activity: activity,
      domain: domain,
      keywords: keywords,
      model_id: "labeler",
      backend_id: "local",
      taxonomy_version: "test",
      inserted_at: naive(now),
      updated_at: naive(now)
    }
  end

  defp block_hash(tag), do: :crypto.hash(:sha256, "ixq-block-" <> tag)

  defp block(hash, type, section, role, tool, bytes, now) do
    %{
      hash: hash,
      block_hash_version: 1,
      block_type: type,
      section: section,
      role: role,
      tool_name: tool,
      char_len: bytes,
      byte_len: bytes,
      content_omitted: true,
      first_seen_at: naive(now)
    }
  end

  defp attribution(request, agent, hash, tokens, basis, now) do
    %{
      id: uuid(Ecto.UUID.generate()),
      gateway_request_id: uuid(request),
      agent_id: uuid(agent),
      block_hash: hash,
      direction: "input",
      tokens: tokens,
      method: "usage_exact",
      basis: basis,
      inserted_at: naive(now)
    }
  end

  defp tool_call(id, session, agent, use_id, name, error?, result_hash, now) do
    %{
      id: uuid(id),
      session_id: uuid(session),
      agent_id: uuid(agent),
      tool_use_id: use_id,
      tool_name: name,
      is_error: error?,
      result_block_hash: result_hash,
      inserted_at: naive(now),
      updated_at: naive(now)
    }
  end

  defp unit(id, parent, name, path, kind, project, now) do
    %{
      id: uuid(id),
      project_id: uuid(project),
      parent_id: parent && uuid(parent),
      kind: kind,
      name: name,
      path: path,
      status: "active",
      roster_complete: false,
      inserted_at: naive(now),
      updated_at: naive(now)
    }
  end

  defp principal(id, kind, name, project, now) do
    %{
      id: uuid(id),
      project_id: uuid(project),
      kind: kind,
      display_name: name,
      status: "active",
      inserted_at: naive(now),
      updated_at: naive(now)
    }
  end

  defp identity(principal, kind, value, project, since, now) do
    %{
      id: uuid(Ecto.UUID.generate()),
      principal_id: uuid(principal),
      project_id: uuid(project),
      kind: kind,
      value: value,
      source: "manual",
      valid_from: since,
      inserted_at: naive(now),
      updated_at: naive(now)
    }
  end

  defp membership(principal, unit, project, since, now) do
    %{
      id: uuid(Ecto.UUID.generate()),
      project_id: uuid(project),
      principal_id: uuid(principal),
      org_unit_id: uuid(unit),
      valid_from: since,
      primary: true,
      inserted_at: naive(now),
      updated_at: naive(now)
    }
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)
  defp naive(dt), do: dt |> DateTime.truncate(:microsecond) |> DateTime.to_naive()
end
