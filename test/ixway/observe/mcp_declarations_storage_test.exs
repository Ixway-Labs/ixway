defmodule Ixway.Observe.MCPDeclarationsStorageTest do
  @moduledoc """
  Settlement reads the MCP servers a request declared to its provider and the
  writer stores them beside the ledger row (ADR-0296): identically with
  capture on or off, outside the hash chain, once per request however often
  a batch is replayed, pruned with the ledger, and never holding a
  credential.
  """

  use Ixway.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ixway.Gateway.Key
  alias Ixway.Observe
  alias Ixway.Observe.{Chain, Envelope, Progress, RequestMCPServer, RequestRecord, Retention}
  alias Ixway.Observe.{Settlement, Writer}

  @token "FAKE-declared-mcp-token-0101-not-real"
  @userinfo "FAKE-declared-userinfo-0102"
  @authorization "FAKE-declared-authorization-0103"
  @header "FAKE-declared-header-0104"
  @tunnel "tunnel_fake0105fake0105fake0105fake01"
  @description "FAKE-declared-description-0106"
  @credentials [@token, @userinfo, @authorization, @header]

  setup do
    on_exit(&Observe.sync/0)
    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, gateway) end)
    :ok
  end

  defp capture(on?) do
    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, on?))
  end

  defp commit(settlements) do
    capture_log(fn ->
      Enum.each(settlements, fn _settlement -> Progress.accept() end)
      assert :ok = Writer.commit(settlements)
    end)
  end

  defp request_id(%Settlement{fields: %{idempotency_key: key}}) do
    Repo.one!(from r in RequestRecord, where: r.idempotency_key == ^key, select: r.id)
  end

  defp stored(request_id) do
    Repo.all(
      from d in RequestMCPServer,
        where: d.gateway_request_id == ^request_id,
        order_by: d.ordinal
    )
  end

  defp comparable(rows) do
    Enum.map(
      rows,
      &Map.drop(Map.from_struct(&1), [:__meta__, :gateway_request_id, :requested_at])
    )
  end

  test "declarations are stored identically with capture on and off" do
    capture(true)
    on = Settlement.prepare(anthropic_envelope())
    commit([on])

    capture(false)
    off = Settlement.prepare(anthropic_envelope())
    commit([off])

    on_rows = stored(request_id(on))
    off_rows = stored(request_id(off))

    assert [
             %RequestMCPServer{
               ordinal: 0,
               provider: "anthropic",
               label: "github",
               origin: "https://api.githubcopilot.com",
               connector_id: nil,
               transport: "url",
               auth_mode: "token"
             },
             %RequestMCPServer{ordinal: 1, label: "local", origin: "http://127.0.0.1:8080"}
           ] = on_rows

    assert comparable(on_rows) == comparable(off_rows)
    assert hd(on_rows).project_id == Ecto.UUID.load!(on.fields.project_id)
  end

  test "Responses declarations: url, connector and tunnel, with no secret in any column" do
    capture(true)
    settlement = Settlement.prepare(responses_envelope())
    commit([settlement])

    assert [
             %{transport: "url", origin: "https://mcp.example.com", auth_mode: "token"},
             %{transport: "connector", connector_id: "connector_gmail", auth_mode: "headers"},
             %{transport: "tunnel", origin: nil, connector_id: nil, auth_mode: "none"}
           ] = stored(request_id(settlement))

    capture(false)
    commit([Settlement.prepare(anthropic_envelope())])

    # A credential reaches no column of any table. The capture keeps the
    # client's body, tunnel id and description included, as capture does; the
    # declarations hold none of them, nor a header name.
    leaks = for secret <- @credentials, where <- columns_containing(secret), do: {secret, where}
    assert leaks == []

    declared =
      RequestMCPServer
      |> Repo.all()
      |> Enum.map(&(&1 |> Map.from_struct() |> Map.delete(:__meta__) |> Map.values()))
      |> inspect(limit: :infinity)

    for kept <- [@tunnel, @description, "X-Api-Key", ".com/mcp", "user:"] do
      refute declared =~ kept
    end
  end

  test "declarations ride beside the ledger row, outside the chain" do
    capture(false)
    settlement = Settlement.prepare(anthropic_envelope())
    assert [_, _] = settlement.mcp_servers

    # Nothing about the declarations is in the fields the chain stamps.
    refute settlement.fields |> inspect(limit: :infinity) =~ "githubcopilot"
    refute Map.has_key?(settlement.fields, :mcp_servers)

    # The row the ledger stores, and so its hash, is the fields alone.
    commit([settlement])
    row = Repo.one!(from r in RequestRecord, where: r.id == ^request_id(settlement))
    refute row |> Map.from_struct() |> inspect(limit: :infinity) =~ "githubcopilot"

    assert [_, _] = stored(request_id(settlement))
    # Earlier tests' rows were rolled back under this writer's chain, so the
    # walk starts at this one: its own hash is what is checked.
    report = Chain.verify(chain_id: Writer.chain_id(), since: row.requested_at)
    assert report.ok? and report.rows == 1
  end

  test "a replayed batch adds nothing, and a translated request declares nothing" do
    capture(false)
    settlement = Settlement.prepare(anthropic_envelope())
    commit([settlement])
    commit([settlement])

    assert length(stored(request_id(settlement))) == 2

    assert Repo.aggregate(
             from(d in RequestMCPServer,
               join: r in RequestRecord,
               on: r.id == d.gateway_request_id,
               where: r.idempotency_key == ^settlement.fields.idempotency_key
             ),
             :count
           ) == 2

    translated = Settlement.prepare(%{anthropic_envelope() | egress_path: :req_llm})
    assert translated.mcp_servers == []
  end

  test "private traffic records its declarations" do
    capture(false)
    key = %Key{id: Ecto.UUID.generate(), privacy_mode: true}
    envelope = %{anthropic_envelope() | key: key}
    assert Key.private?(envelope.key)

    assert [%{origin: "https://api.githubcopilot.com"}, _] =
             Settlement.prepare(envelope).mcp_servers
  end

  test "billing-history retention prunes declarations with their request" do
    capture(false)
    settlement = Settlement.prepare(anthropic_envelope())
    commit([settlement])
    id = request_id(settlement)
    assert [_, _] = stored(id)

    assert Retention.prune_ledger(DateTime.add(DateTime.utc_now(), 60, :second)) >= 1
    assert stored(id) == []
  end

  defp anthropic_envelope do
    body =
      Jason.encode!(%{
        "model" => "claude-opus-5",
        "max_tokens" => 64,
        "mcp_servers" => [
          %{
            "type" => "url",
            "url" => "https://user:#{@userinfo}@api.githubcopilot.com/mcp/",
            "name" => "github",
            "authorization_token" => @token
          },
          %{"type" => "url", "url" => "http://127.0.0.1:8080/mcp", "name" => "local"}
        ],
        "tools" => [
          %{"type" => "mcp_toolset", "mcp_server_name" => "github"},
          %{"type" => "mcp_toolset", "mcp_server_name" => "local"}
        ],
        "messages" => [%{"role" => "user", "content" => "list my issues"}]
      })

    envelope(
      :anthropic,
      "/v1/messages",
      body,
      ~s({"content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":10,"output_tokens":5}})
    )
  end

  defp responses_envelope do
    body =
      Jason.encode!(%{
        "model" => "gpt-5.5",
        "tools" => [
          %{
            "type" => "mcp",
            "server_label" => "example",
            "server_url" => "https://mcp.example.com/mcp",
            "authorization" => @authorization,
            "server_description" => @description
          },
          %{
            "type" => "mcp",
            "server_label" => "gmail",
            "connector_id" => "connector_gmail",
            "headers" => %{"X-Api-Key" => @header}
          },
          %{"type" => "mcp", "server_label" => "private", "tunnel_id" => @tunnel}
        ],
        "input" => [%{"role" => "user", "content" => "hello"}]
      })

    envelope(:responses, "/v1/responses", body, ~s({"object":"response","status":"completed",
      "output":[],"usage":{"input_tokens":10,"output_tokens":5,"total_tokens":15}}))
  end

  defp envelope(dialect, path, body, response) do
    %Envelope{
      ingress_dialect: dialect,
      method: "POST",
      path: path,
      requested_at: DateTime.add(DateTime.utc_now(), -1, :second),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "mcp-declarations-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_headers: [{"content-type", "application/json"}],
      request_body: body,
      response_body: response,
      requested_model: "mcp-declarations-model",
      resolved_model: "mcp-declarations-model",
      backend_id: "b",
      egress_path: :passthrough
    }
  end

  defp columns_containing(token) do
    %{rows: columns} =
      Repo.query!("""
      SELECT table_name, column_name, data_type
      FROM information_schema.columns c
      JOIN information_schema.tables t USING (table_schema, table_name)
      WHERE c.table_schema = 'public'
        AND t.table_type = 'BASE TABLE'
        AND data_type IN ('text', 'character varying', 'json', 'jsonb', 'bytea', 'ARRAY')
      """)

    for [table, column, type] <- columns, found?(table, column, type, token) do
      "#{table}.#{column}"
    end
  end

  defp found?(table, column, "bytea", token) do
    exists?(~s{SELECT 1 FROM "#{table}" WHERE position($1::bytea in "#{column}") > 0 LIMIT 1}, [
      token
    ])
  end

  defp found?(table, column, _type, token) do
    exists?(~s{SELECT 1 FROM "#{table}" WHERE strpos("#{column}"::text, $1) > 0 LIMIT 1}, [
      token
    ])
  end

  defp exists?(sql, params), do: Repo.query!(sql, params).num_rows > 0
end
