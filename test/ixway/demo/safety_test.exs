defmodule Ixway.Demo.SafetyTest do
  use Ixway.DataCase, async: false

  alias Ixway.Accounts.OIDC
  alias Ixway.Demo.{Catalog, Safety}
  alias Ixway.Extensions
  alias Ixway.Gateway.Keys
  alias Ixway.Gateway.UsagePolicy
  alias Ixway.Installation
  alias Ixway.Observe.Extract
  alias Ixway.Observe.UsageReceipts
  alias Ixway.Org

  setup do
    Ixway.DemoRuntime.setup()
  end

  test "target selection refuses normal databases, remote hosts and overriding URLs" do
    assert :ok = Safety.validate_target(database: "ixway_demo_trial", hostname: "localhost")

    for database <- [nil, "ixway_dev", "ixway_prod", "ixway_demo_", "ixway_demo_a;drop"] do
      assert {:error, :not_demo_database} =
               Safety.validate_target(database: database, hostname: "localhost")
    end

    assert {:error, :remote_database} =
             Safety.validate_target(
               database: "ixway_demo_trial",
               hostname: "database.example.com"
             )

    assert {:error, :database_url_override} =
             Safety.validate_target(
               database: "ixway_demo_trial",
               hostname: "localhost",
               url: "postgres://localhost/ixway_dev"
             )

    assert {:error, :database_endpoints_override} =
             Safety.validate_target(
               database: "ixway_demo_trial",
               hostname: "localhost",
               endpoints: [{"database.example.com", 5432}]
             )
  end

  test "cannot reconfigure the running application into a demo" do
    assert {:error, :already_started} = Safety.configure(database: "ixway_demo_trial")
  end

  test "a separate session refuses another whole run and releases ownership afterwards" do
    parent = self()

    assert {:ok, :finished} =
             Safety.with_run_lock(fn ->
               assert {:error, :already_running} =
                        Safety.with_run_lock(fn -> send(parent, :competing_callback) end)

               # The run lock does not take the Sandbox's only checked-out
               # Repo connection away from the work it protects.
               assert Repo.query!("SELECT 1").rows == [[1]]
               :finished
             end)

    refute_received :competing_callback
    assert {:ok, :next_run} = Safety.with_run_lock(fn -> :next_run end)
  end

  test "callback failures release the run lock while retaining the original error" do
    assert_raise RuntimeError, "fixture failure", fn ->
      Safety.with_run_lock(fn -> raise "fixture failure" end)
    end

    assert {:ok, :recovered} = Safety.with_run_lock(fn -> :recovered end)
  end

  test "persists the first clock and rejects a different corpus or supplied clock" do
    anchor = DateTime.utc_now() |> DateTime.truncate(:second)

    opts = [
      dataset_id: "demo-v1",
      anchored_at: anchor,
      specification: %{"days" => 3, "cycles" => 1}
    ]

    assert {:ok, first} = Safety.authorize_seed(opts)
    assert :ok = Safety.validate_context(first)

    assert {:ok, ^first} = Safety.authorize_seed(Keyword.delete(opts, :anchored_at))

    assert {:error, :manifest_mismatch} =
             Safety.authorize_seed(Keyword.put(opts, :dataset_id, "demo-v2"))

    assert {:error, :manifest_mismatch} =
             Safety.authorize_seed(
               Keyword.put(opts, :specification, %{"days" => 4, "cycles" => 1})
             )

    assert {:error, :manifest_mismatch} =
             Safety.authorize_seed(Keyword.put(opts, :anchored_at, DateTime.add(anchor, 1)))

    assert {:error, :manifest_mismatch} =
             Safety.validate_context(%{first | dataset_id: "forged"})
  end

  test "an existing database requires its own prior manifest before any seed" do
    assert {:error, :missing_manifest} =
             Safety.authorize_seed(
               dataset_id: "demo-v1",
               specification: %{},
               existing_only: true
             )

    assert Repo.query!("SELECT to_regclass('ixway_demo_manifest')").rows == [[nil]]
  end

  test "first authorization never adopts an existing organization" do
    {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Existing Person"})

    assert {:error, {:nonempty_table, "principals"}} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    assert Repo.get!(Ixway.Org.Principal, person.id).display_name == "Existing Person"
    assert Repo.query!("SELECT to_regclass('ixway_demo_manifest')").rows == [[nil]]
  end

  test "first authorization refuses existing usage policy state without changing it" do
    insert_usage_policy_state!()

    assert {:error, {:nonempty_table, "usage_policy_state"}} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    assert Repo.query!("SELECT document FROM usage_policy_state").rows ==
             [[%{"fixture" => "external-control"}]]

    assert Repo.query!("SELECT to_regclass('ixway_demo_manifest')").rows == [[nil]]
  end

  test "a fixture manifest cannot authorize added usage policy state" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})
    insert_usage_policy_state!()
    assert {:error, {:nonempty_table, "usage_policy_state"}} = Safety.validate_context(context)

    assert Repo.query!("SELECT document FROM usage_policy_state").rows ==
             [[%{"fixture" => "external-control"}]]
  end

  defp insert_usage_policy_state! do
    Repo.query!(
      "INSERT INTO usage_policy_state(id, document, updated_at) VALUES ($1, $2, clock_timestamp())",
      ["foreign-control", %{"fixture" => "external-control"}]
    )
  end

  test "a marker never authorizes added live keys or foreign directory entries" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    {:ok, key, _token} =
      Keys.create_key(%{
        name: Catalog.namespace() <> ":" <> hd(Catalog.employees()).slug,
        status: "active"
      })

    assert {:error, :foreign_traffic} = Safety.validate_context(context)
    Repo.update!(Ecto.Changeset.change(key, status: "revoked"))
    assert :ok = Safety.validate_context(context)

    {:ok, _person} = Org.create_principal(%{kind: "human", display_name: "Existing Person"})
    assert {:error, {:foreign_directory, "principals"}} = Safety.validate_context(context)
  end

  test "a marker never authorizes an unknown unit or a changed database context" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    assert {:error, :manifest_mismatch} =
             Safety.validate_context(%{context | database: "ixway_dev"})

    {:ok, _unit} = Org.create_unit(%{name: "Existing Real Unit"})
    assert {:error, {:foreign_directory, "org_units"}} = Safety.validate_context(context)
  end

  test "an inherited queue setting cannot start background work during replay" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})
    oban = Application.fetch_env!(:ixway, Oban)
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, default: 1))
    assert {:error, {:unsafe_runtime, :queues}} = Safety.validate_context(context)
  end

  test "offline configuration disables inherited discovery, extension and usage callbacks" do
    Application.put_env(:ixway, OIDC, enabled: true, issuer: "https://identity.invalid")
    Application.put_env(:ixway, Extensions, module: UnexpectedIntegration)
    Application.put_env(:ixway, UsagePolicy, provider: UnexpectedIntegration)
    Application.put_env(:ixway, UsageReceipts, enabled: true)

    Enum.each(Safety.offline_settings(), fn {app, key, value} ->
      Application.put_env(app, key, value)
    end)

    assert :ignore = OIDC.Provider.start_link([])
    assert [] = Extensions.children()
    assert nil == Extensions.component(:navigation)
    assert {:ok, :local} = UsagePolicy.run(%{}, fn %{} -> :local end)
    # An enabled receipt path would try to interpret this as a settlement.
    assert :ok = UsageReceipts.insert!([{%{}, %{}}])
    assert Repo.aggregate("usage_receipts", :count) == 0
  end

  test "replay refuses integrations re-enabled after offline configuration" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    for {module, options, reason} <- [
          {OIDC, [enabled: true], :oidc},
          {Extensions, [module: UnexpectedIntegration], :extensions},
          {UsagePolicy, [provider: UnexpectedIntegration], :usage_policy},
          {UsageReceipts, [enabled: true], :usage_receipts}
        ] do
      previous = Application.fetch_env!(:ixway, module)

      try do
        Application.put_env(:ixway, module, options)
        assert {:error, {:unsafe_runtime, ^reason}} = Safety.validate_context(context)
      after
        Application.put_env(:ixway, module, previous)
      end
    end

    assert :ok = Safety.validate_context(context)
  end

  test "disabled OIDC configuration cannot conceal an already running discovery worker" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    start_supervised!(%{
      id: :demo_oidc_worker,
      start: {Agent, :start_link, [fn -> nil end, [name: :ixway_oidc]]}
    })

    refute OIDC.enabled?()
    assert {:error, {:unsafe_runtime, :oidc}} = Safety.validate_context(context)
  end

  test "managed deployment configuration is refused without changing ownership" do
    previous = Application.fetch_env(:ixway, Installation)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ixway, Installation, value)
        :error -> Application.delete_env(:ixway, Installation)
      end
    end)

    configured = [mode: :managed, expected_id: Ecto.UUID.generate()]
    Application.put_env(:ixway, Installation, configured)

    assert {:error, :managed_installation} = Safety.standalone_configuration()

    assert {:error, :managed_installation} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    assert Installation.configured() == configured
    assert Repo.query!("SELECT to_regclass('ixway_demo_manifest')").rows == [[nil]]
  end

  test "a managed database cannot be adopted even under standalone deployment configuration" do
    managed_identity!()
    original = Installation.current()

    assert {:error, :managed_installation} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    assert Installation.current() == original
    assert Repo.query!("SELECT to_regclass('ixway_demo_manifest')").rows == [[nil]]
  end

  test "a fixture manifest cannot authorize managed ownership" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})
    managed_identity!()
    assert {:error, :managed_installation} = Safety.validate_context(context)
  end

  test "a changed federation policy cannot be adopted or authorize replay" do
    assert {:ok, context} = Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    Repo.query!("UPDATE oidc_identity_policy SET revision=1,mode='required',connection='company'")

    assert {:error, :foreign_identity_policy} = Safety.validate_context(context)

    assert {:error, :foreign_identity_policy} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    assert Repo.query!("SELECT mode,connection FROM oidc_identity_policy").rows ==
             [["required", "company"]]
  end

  defp managed_identity! do
    # Install only the conflicting identity inside this test's rollback. The
    # real initialization API correctly refuses an already initialized DB.
    Repo.query!("DELETE FROM installation_identity")

    Repo.query!(
      """
      INSERT INTO installation_identity(id, mode, bootstrap_hash, bootstrap_expires_at)
      VALUES ($1::text::uuid, 'managed', $2, clock_timestamp() + interval '1 hour')
      """,
      [Ecto.UUID.generate(), :crypto.strong_rand_bytes(32)]
    )
  end

  test "fixture extraction requires a persisted opt-in and restores the inert runtime" do
    assert {:ok, context} =
             Safety.authorize_seed(dataset_id: Catalog.dataset_id(), specification: %{})

    assert {:error, :unauthorized_demo_phase} =
             Safety.with_fixture_extraction(context, fn -> flunk("unexpected phase") end)

    assert {:error, :unauthorized_demo_phase} = Safety.validate_context(context, phase: :showcase)
  end

  test "exact fixture backend is scoped to extraction and restored after callback failure" do
    assert {:ok, context} =
             Safety.authorize_seed(
               dataset_id: Catalog.dataset_id(),
               specification: %{"extraction" => "fixture-v2"}
             )

    assert_raise RuntimeError, "fixture stop", fn ->
      Safety.with_fixture_extraction(context, fn ->
        assert :ok = Safety.validate_context(context, phase: :extraction)
        assert {:error, {:unsafe_runtime, :extraction}} = Safety.validate_context(context)
        raise "fixture stop"
      end)
    end

    assert :off = Extract.configured_backend()
    assert :ok = Safety.validate_context(context)

    assert {:error, {:unsafe_runtime, :extraction}} =
             Safety.with_fixture_extraction(context, fn ->
               Application.put_env(:ixway, Extract, backend: String)
               Safety.validate_context(context, phase: :extraction)
             end)

    assert :off = Extract.configured_backend()
  end

  test "production declaration, active providers and inherited query target fail closed" do
    previous = Application.fetch_env(:ixway, :deployment)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ixway, :deployment, value)
        :error -> Application.delete_env(:ixway, :deployment)
      end
    end)

    Application.put_env(:ixway, :deployment, :production)
    configuration = Application.get_all_env(:ixway) |> Enum.sort()

    context = %{
      database: Repo.config()[:database],
      dataset_id: "demo-v1",
      anchored_at: DateTime.utc_now(),
      specification: %{}
    }

    assert {:error, :production} = Safety.configure(database: "ixway_demo_trial")

    assert {:error, :production} =
             Safety.with_run_lock(fn -> flunk("production run must not start") end)

    assert {:error, :production} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    assert {:error, :production} = Safety.validate_context(context)

    assert {:error, :production} =
             Safety.with_fixture_extraction(context, fn -> flunk("production extraction") end)

    assert {:error, :production} =
             Safety.with_gateway_rehearsal(context, %{}, fn -> flunk("production rehearsal") end)

    assert Enum.sort(Application.get_all_env(:ixway)) == configuration
    assert Repo.query!("SELECT to_regclass('ixway_demo_manifest')").rows == [[nil]]

    assert {:error, :catalog_changed} =
             Safety.validate_context(%{context | specification: %{"catalog_sha256" => "old"}})

    assert {:error, :unauthorized_demo_phase} =
             Safety.validate_context(context, phase: :extraction)

    Application.delete_env(:ixway, :deployment)

    gateway = Application.fetch_env!(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :backends, [%{id: "real"}]))

    assert {:error, {:unsafe_runtime, :providers}} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})

    Application.put_env(:ixway, Ixway.Gateway, gateway)
    original_url = System.get_env("QUERY_DATABASE_URL")

    on_exit(fn ->
      if original_url,
        do: System.put_env("QUERY_DATABASE_URL", original_url),
        else: System.delete_env("QUERY_DATABASE_URL")
    end)

    System.put_env("QUERY_DATABASE_URL", "postgres://localhost/ixway_dev")

    assert {:error, :query_database_url_override} =
             Safety.authorize_seed(dataset_id: "demo-v1", specification: %{})
  end
end
