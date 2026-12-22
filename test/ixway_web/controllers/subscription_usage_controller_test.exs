defmodule IxwayWeb.SubscriptionUsageControllerTest do
  use IxwayWeb.ConnCase, async: false

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{CodexAccounts, Keys, Registry, Subscription, SubscriptionQuota}
  alias Ixway.Subscriptions.Usage
  alias IxwayWeb.APIContract

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    {:ok, key, token} = Keys.create_key(%{name: "quota-#{Ecto.UUID.generate()}"})

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{key: key, token: token, now: System.system_time(:second)}
  end

  test "gateway-key endpoint is read-only, private and empty without subscriptions", ctx do
    configure([])
    conn = read(ctx.token)
    assert json_response(conn, 200) == %{"schema_version" => 1, "data" => []}
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    for token <- [nil, "upstream-secret", "admin-secret", "telemetry-secret"] do
      assert token |> read() |> json_response(401)
    end

    project = Ixway.Repo.get!(Project, Project.default_id())

    {:ok, _, telemetry} =
      Ixway.Execution.create_credential(project.id, %{name: "quota-telemetry"})

    assert telemetry |> read() |> json_response(401)

    previous_admin = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, "admin-secret")
    on_exit(fn -> Application.put_env(:ixway, :admin_api_token, previous_admin) end)

    assert build_conn()
           |> put_req_header("authorization", "Bearer admin-secret")
           |> get("/v1/ixway/subscription-usage")
           |> json_response(401)

    {:ok, _} = Keys.revoke_key(ctx.key.name)
    assert ctx.token |> read() |> json_response(401)
    assert build_conn() |> post("/v1/ixway/subscription-usage", %{}) |> json_response(404)
  end

  test "Codex combines comparable owners, retains depleted members and separates plans", ctx do
    a = codex(ctx, "plus", 20)
    b = codex(ctx, "plus", 100)
    c = codex(ctx, "pro", 40)
    configure([a, b, c])
    [plus, pro] = ctx.token |> read() |> json_response(200) |> Map.fetch!("data")
    assert plus["plan"] == "plus"
    assert pro["plan"] == "pro"
    assert plus["provider"] == "openai"
    assert plus["subscription_type"] == "codex"
    assert plus["account_count"] == 2
    assert [%{"duration_seconds" => 18_000, "accounts" => accounts}] = plus["windows"]
    assert Enum.sort(Enum.map(accounts, & &1["remaining_percent"])) == [0, 80]
    assert Enum.all?(accounts, &(&1["expires_at"] == iso(ctx.now + 120)))
    encoded = Jason.encode!(plus)
    refute encoded =~ "sensitive"
    refute encoded =~ ctx.key.id
    refute encoded =~ a.codex_account_id
  end

  test "model grants filter both owners and independently metered buckets", ctx do
    a = codex(ctx, "plus", 20)
    hidden = codex(ctx, "plus", 30, key_ids: [Ecto.UUID.generate()])
    paused = codex(ctx, "plus", 30, state: "paused")
    configure([a, hidden, paused], [profile("ixway/visible", [a, hidden, paused])])
    {:ok, _} = Keys.update_key(ctx.key.name, %{allowed_intents: ["ixway/visible"]})
    snapshot = CodexAccounts.get(a.codex_account_id)

    windows = [
      window(18_000, 20, ctx.now + 3600, "all-models"),
      window(604_800, 30, ctx.now + 7200, "all-models"),
      window(18_000, 40, ctx.now + 3600, "gpt-test"),
      window(18_000, 50, ctx.now + 3600, "private-model")
    ]

    CodexAccounts.put(a.codex_account_id, %{
      snapshot
      | quota: Map.put(snapshot.quota, "windows", windows)
    })

    [pool] = ctx.token |> read() |> json_response(200) |> Map.fetch!("data")
    assert pool["account_count"] == 1
    assert length(pool["windows"]) == 3
    refute Jason.encode!(pool) =~ "private-model"

    CodexAccounts.put(a.codex_account_id, %{
      snapshot
      | policy: Map.put(snapshot.policy, "key_ids", [])
    })

    assert ctx.token |> read() |> json_response(200) == %{"schema_version" => 1, "data" => []}
  end

  test "generic subscriptions deduplicate shared ownership and preserve missing coverage", ctx do
    owner = Ecto.UUID.generate()
    a = generic("a", owner)
    duplicate = generic("alias", owner)
    b = generic("b", Ecto.UUID.generate())
    configure([a, duplicate, b])
    observe(a, ctx.now, 20)
    observe(duplicate, ctx.now - 5, 40)
    [pool] = ctx.token |> read() |> json_response(200) |> Map.fetch!("data")
    assert pool["account_count"] == 2
    assert pool["provider"] == "openai"
    assert pool["subscription_type"] == "coding"
    assert [%{"accounts" => accounts}] = pool["windows"]
    assert Enum.sort(Enum.map(accounts, & &1["remaining_percent"])) == [80, nil]
    assert Enum.uniq_by(accounts, & &1["id"]) == accounts

    configure([duplicate, b])
    [same_pool] = ctx.token |> read() |> json_response(200) |> Map.fetch!("data")
    assert same_pool["id"] == pool["id"]

    assert Enum.sort(Enum.map(hd(same_pool["windows"])["accounts"], & &1["id"])) ==
             Enum.sort(Enum.map(accounts, & &1["id"]))
  end

  test "stale, reset and unknown durations never turn into fresh measurements", ctx do
    a = generic("stale", Ecto.UUID.generate())
    configure([a])
    observe(a, ctx.now - 121, 100)
    {:ok, body} = Usage.snapshot(ctx.key, ctx.now)
    [account] = body["data"] |> hd() |> Map.fetch!("windows") |> hd() |> Map.fetch!("accounts")
    assert account["remaining_percent"] == nil
    assert account["observed_at"] == iso(ctx.now - 121)
    assert account["expires_at"] == iso(ctx.now - 1)

    observe(a, ctx.now, 100, reset: ctx.now)
    {:ok, body} = Usage.snapshot(ctx.key, ctx.now)
    assert hd(hd(hd(body["data"])["windows"])["accounts"])["remaining_percent"] == nil

    observe(a, ctx.now, 10, duration: nil)
    [pool] = ctx.token |> read() |> json_response(200) |> Map.fetch!("data")
    assert pool["account_count"] == 1
    assert pool["windows"] == []
  end

  test "independent pools, paused connections and restricted profiles stay isolated", ctx do
    a = generic("visible", Ecto.UUID.generate())
    b = generic("other", Ecto.UUID.generate(), %{"pool_id" => "independent"})
    paused = generic("paused", Ecto.UUID.generate(), %{"paused" => true})
    disabled = %{generic("disabled", Ecto.UUID.generate()) | lifecycle: :disabled}
    configure([a, b, paused, disabled], [profile("ixway/visible", [a])])
    assert length(json_response(read(ctx.token), 200)["data"]) == 2
    {:ok, _} = Keys.update_key(ctx.key.name, %{allowed_intents: ["ixway/visible"]})
    [pool] = json_response(read(ctx.token), 200)["data"]
    assert pool["account_count"] == 1
    {:ok, _} = Keys.update_key(ctx.key.name, %{allowed_intents: []})
    assert json_response(read(ctx.token), 200)["data"] == []
  end

  test "producer bounds fail unavailable rather than publishing incomplete denominators", ctx do
    configure(
      for n <- 1..101, do: generic("pool-#{n}", Ecto.UUID.generate(), %{"pool_id" => "pool-#{n}"})
    )

    assert ctx.token |> read() |> json_response(503)
    configure(for n <- 1..1_001, do: generic("owner-#{n}", Ecto.UUID.generate()))
    assert ctx.token |> read() |> json_response(503)
  end

  test "window and encoded-byte limits also refuse oversized snapshots", ctx do
    a = generic("windows-a", Ecto.UUID.generate())
    b = generic("windows-b", Ecto.UUID.generate())
    configure([a, b])

    for {backend, offset} <- [{a, 0}, {b, 17}] do
      put_windows(
        backend,
        ctx.now,
        for(n <- 1..17, do: quota_window("bucket-#{offset + n}", ctx.now))
      )
    end

    assert ctx.token |> read() |> json_response(503)

    backends = for n <- 1..200, do: generic("large-#{n}", Ecto.UUID.generate())
    configure(backends)
    windows = for n <- 1..32, do: quota_window("bucket-#{n}", ctx.now)
    for backend <- backends, do: put_windows(backend, ctx.now, windows)
    assert ctx.token |> read() |> json_response(503)
  end

  test "equal-time conflicting aliases are unknown and newer missing windows never revive old data",
       ctx do
    owner = Ecto.UUID.generate()
    a = generic("original", owner)
    b = generic("alias", owner)
    configure([a, b])
    observe(a, ctx.now - 10, 20)
    observe(b, ctx.now - 10, 40)
    [pool] = json_response(read(ctx.token), 200)["data"]
    assert pool["account_count"] == 1
    assert hd(hd(pool["windows"])["accounts"])["remaining_percent"] == nil

    observe(a, ctx.now - 10, 20)
    put_windows(b, ctx.now, [quota_window("different", ctx.now)])
    [pool] = json_response(read(ctx.token), 200)["data"]
    assert length(pool["windows"]) == 2
    assert Enum.count(pool["windows"], &(hd(&1["accounts"])["remaining_percent"] == nil)) == 1
  end

  test "managed independent groups and revoked accounts do not share capacity", ctx do
    a = codex(ctx, "plus", 20)
    b = codex(ctx, "plus", 30)
    revoked = codex(ctx, "plus", 40, state: "revoked")
    account = CodexAccounts.get(b.codex_account_id)

    CodexAccounts.put(b.codex_account_id, %{
      account
      | policy: Map.put(account.policy, "pool_id", "independent")
    })

    configure([a, b, revoked])
    pools = json_response(read(ctx.token), 200)["data"]
    assert length(pools) == 2
    assert Enum.all?(pools, &(&1["account_count"] == 1))
  end

  test "an explicitly shared owner is deduplicated across managed and generic sources", ctx do
    managed = codex(ctx, "plus", 20)

    alias_backend =
      generic("alias", managed.codex_account_id, %{
        "subscription_type" => "codex",
        "plan" => "plus"
      })

    configure([managed, alias_backend])

    put_windows(alias_backend, ctx.now - 5, [
      Map.put(quota_window("all", ctx.now), "bucket", "all-models")
    ])

    [pool] = json_response(read(ctx.token), 200)["data"]
    assert pool["account_count"] == 1
    assert length(pool["windows"]) == 1
    assert hd(hd(pool["windows"])["accounts"])["remaining_percent"] == 80
  end

  test "pre-upgrade Codex windows without bucket identity never imply all-model authority", ctx do
    backend = codex(ctx, "plus", 20)
    snapshot = CodexAccounts.get(backend.codex_account_id)
    legacy = Enum.map(snapshot.quota["windows"], &Map.drop(&1, ["bucket", "models"]))

    CodexAccounts.put(backend.codex_account_id, %{
      snapshot
      | quota: Map.put(snapshot.quota, "windows", legacy)
    })

    configure([backend])
    [pool] = json_response(read(ctx.token), 200)["data"]
    assert pool["account_count"] == 1
    assert pool["windows"] == []
    CodexAccounts.put(backend.codex_account_id, snapshot)
    [fresh] = json_response(read(ctx.token), 200)["data"]
    assert hd(hd(fresh["windows"])["accounts"])["remaining_percent"] == 80
  end

  test "publishes the exact version 1 response and capability under model authority" do
    api = APIContract.openapi()
    operation = get_in(api, ["paths", "/v1/ixway/subscription-usage", "get"])
    assert operation["operationId"] == "getSubscriptionUsage"

    assert get_in(operation, ["responses", "200", "content", "application/json", "schema", "$ref"]) ==
             "#/components/schemas/SubscriptionUsage"

    refute operation["security"] == []
    schema = get_in(api, ["components", "schemas", "SubscriptionUsage"])
    assert schema["properties"]["schema_version"]["const"] == 1
    assert schema["properties"]["data"]["maxItems"] == 100

    assert APIContract.instance()["subscription_usage"] == %{
             "url" => "/v1/ixway/subscription-usage",
             "schema_version" => 1
           }

    assert Ixway.ClientContract.client()["subscription_usage"]["authentication"] == "model"
  end

  test "quota reads keep observation timestamps and never refresh upstream credentials", ctx do
    a = codex(ctx, "plus", 20)
    b = generic("generic", Ecto.UUID.generate())
    configure([a, b])
    observe(b, ctx.now, 10)
    first = ctx.token |> read() |> json_response(200)
    second = ctx.token |> read() |> json_response(200)
    assert first == second
    assert CodexAccounts.get(a.codex_account_id).access_token == "sensitive-access-token"
    {:ok, backend} = Registry.backend(b.id)
    refute Jason.encode!(first) =~ Subscription.identity(backend)

    configure([a, %{b | auth: {:bearer, "rotated-sensitive-upstream"}}])
    pools = ctx.token |> read() |> json_response(200) |> Map.fetch!("data")
    [generic] = Enum.filter(pools, &(&1["subscription_type"] == "coding"))
    assert generic["account_count"] == 1
    assert generic["windows"] == []
  end

  defp read(nil), do: build_conn() |> get("/v1/ixway/subscription-usage")

  defp read(token),
    do:
      build_conn() |> put_req_header("x-ixway-key", token) |> get("/v1/ixway/subscription-usage")

  defp configure(backends, intents \\ []) do
    capabilities =
      for b <- backends,
          m <- b.models,
          do: %{backend: b.id, model: m, class: :standard, capabilities: []}

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      intents: intents,
      declared_capabilities: capabilities
    )

    Registry.reload()
  end

  defp codex(ctx, plan, used, opts \\ []) do
    id = Ecto.UUID.generate()

    CodexAccounts.put(id, %{
      revision: 1,
      state: Keyword.get(opts, :state, "active"),
      provider_account_id: "sensitive-" <> id,
      access_token: "sensitive-access-token",
      checked_at: ctx.now,
      token_expires_at: ctx.now + 3600,
      policy: %{"key_ids" => Keyword.get(opts, :key_ids, [ctx.key.id]), "models" => ["gpt-test"]},
      quota: %{
        "plan_type" => plan,
        "windows" => [window(18_000, used, ctx.now + 3600, "all-models")]
      }
    })

    %{
      id: "codex-" <> id,
      provider: :openai_codex,
      codex_account_id: id,
      models: ["gpt-test"],
      auth: :none
    }
  end

  defp generic(id, owner, extra \\ %{}) do
    %{
      id: id <> Ecto.UUID.generate(),
      provider: :openai,
      models: ["gpt-test"],
      auth: {:bearer, "sensitive-upstream"},
      lifecycle: :ready,
      subscription:
        Map.merge(
          %{"owner_id" => owner, "subscription_type" => "coding", "plan" => "standard"},
          extra
        )
    }
  end

  defp profile(name, backends) do
    %{
      name: name,
      capability: :light,
      targets: Enum.map(backends, &%{backend: &1.id, model: "gpt-test"})
    }
  end

  defp observe(backend, now, used, opts \\ []) do
    {:ok, current} = Registry.backend(backend.id)

    quota = %{
      "observed_at" => now,
      "source" => "fixture",
      "windows" => [
        %{
          "name" => "all",
          "used_percent" => used,
          "reset_at" => Keyword.get(opts, :reset, now + 3600),
          "duration_seconds" => Keyword.get(opts, :duration, 18_000)
        }
      ]
    }

    SubscriptionQuota.put(backend.id, Subscription.identity(current), quota)
  end

  defp quota_window(name, now),
    do: %{
      "name" => name,
      "used_percent" => 20,
      "reset_at" => now + 3600,
      "duration_seconds" => 18_000
    }

  defp put_windows(backend, now, windows) do
    {:ok, current} = Registry.backend(backend.id)

    SubscriptionQuota.put(backend.id, Subscription.identity(current), %{
      "observed_at" => now,
      "source" => "fixture",
      "windows" => windows
    })
  end

  defp window(duration, used, reset, bucket),
    do: %{
      "limit_window_seconds" => duration,
      "used_percent" => used,
      "reset_at" => reset,
      "bucket" => bucket
    }

  defp iso(time), do: time |> DateTime.from_unix!() |> DateTime.to_iso8601()
end
