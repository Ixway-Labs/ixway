defmodule Ixway.Query.IronRuleTest do
  @moduledoc """
  Analytics stay on the dedicated query repo; the only primary reads in a
  trusted query run are bounded current-policy lookups (ADR-0151). The
  query repo emits nothing while a request is proxied. `.reach.exs` holds
  the static half; this counts Ecto telemetry in the calling process.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Query
  alias Ixway.Query.{ReadPolicy, Scope}
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  test "a trusted query run uses the query repo and only bounded current-policy primary reads" do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "1d"},
      "group_by" => ["model"],
      "aggregate" => [%{"count" => true}]
    }

    {primary, secondary} =
      count([:ixway, :repo, :query], [:ixway, :query_repo, :query], fn ->
        assert {:ok, _} = Query.run(spec, Scope.universal())
        assert is_map(Query.describe())
      end)

    assert primary != []

    for %{query: sql, params: [keys]} <- primary do
      assert Enum.sort(keys) == Enum.sort(ReadPolicy.keys())

      assert Regex.match?(
               ~r/\ASELECT [^;]+ FROM "operator_settings" AS o\d+ WHERE \(o\d+\."key" = ANY\(\$1\)\)\z/,
               sql
             ),
             "the query surface performed an unbounded primary read: #{sql}"
    end

    assert Enum.all?(primary, &match?(%{params: [_keys]}, &1))
    assert secondary != []
  end

  test "a proxied request never touches the query repo" do
    stub = StubProvider.start()
    configure!(stub)

    {:ok, _key, token} =
      Keys.create_key(%{name: "query-iron-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()

    {_primary, secondary} =
      count([:ixway, :repo, :query], [:ixway, :query_repo, :query], fn ->
        conn =
          conn(
            :post,
            "/v1/messages",
            Jason.encode!(%{
              model: "claude-iron-1",
              max_tokens: 8,
              messages: [%{role: "user", content: "hi"}]
            })
          )
          |> put_req_header("content-type", "application/json")
          |> put_req_header("x-api-key", token)
          |> Gateway.call(Gateway.init([]))

        assert conn.status == 200
      end)

    assert secondary == [], "the request path reached Ixway.QueryRepo: #{inspect(secondary)}"
  end

  defp configure!(base_url) do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "stub",
          base_url: base_url,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-iron-1"]
        }
      ],
      aliases: [%{name: "claude-iron-1", targets: [%{backend: "stub", model: "claude-iron-1"}]}],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)
  end

  # Process-scoped, like the gateway rule: the pipeline's own writers are
  # supposed to query from their processes.
  defp count(primary_event, secondary_event, fun) do
    test_pid = self()
    id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach_many(
      id,
      [primary_event, secondary_event],
      fn event, _m, metadata, _c ->
        if self() == test_pid,
          do: send(test_pid, {:query, event, Map.take(metadata, [:query, :params])})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    drain({[], []}, primary_event)
  end

  defp drain({primary, secondary}, primary_event) do
    receive do
      {:query, ^primary_event, q} -> drain({[q | primary], secondary}, primary_event)
      {:query, _other, q} -> drain({primary, [q | secondary]}, primary_event)
    after
      0 -> {Enum.reverse(primary), Enum.reverse(secondary)}
    end
  end
end
