defmodule Ixway.ManagedPolicyTest do
  use Ixway.DataCase, async: false
  import Ixway.OIDCFixtures
  alias Ixway.{Access, Accounts, ManagedPolicy, Management}
  alias Ixway.Accounts.{Admission, Scope}
  alias Ixway.Installation.Guard
  alias Ixway.Operability.{Webhooks, WebhookWorker}
  alias Ixway.Operator.{Operation, Operations, Secret, Secrets, Setting, Settings, SettingsCache}
  alias Ixway.Routing.Allocation

  setup do
    previous = Application.get_env(:ixway, ManagedPolicy, [])
    on_exit(fn -> Application.put_env(:ixway, ManagedPolicy, previous) end)
    {f, user, binding} = external_user_fixture()
    {_, authenticated} = external_session_fixture(binding)
    %{f: f, user: user, binding: binding, scope: Scope.for_user(authenticated)}
  end

  test "deployment settings refuse raw, checked, reset and internal-source writes", f do
    key = "gateway.admission.max_in_flight"
    on_exit(fn -> SettingsCache.delete(key) end)
    assert {:error, :managed_setting} = Settings.put(key, :infinity, nil, "internal")
    assert {:error, :managed_setting} = Settings.persist(key, 100, nil, "provisioner")
    assert {:error, :managed_setting} = Settings.reset(key)
    assert {:error, :managed_setting} = Settings.put_checked(f.scope, key, 100, 0)
    assert {:error, :managed_setting} = Settings.reset_checked(f.scope, key, 0)
    refute Repo.get(Setting, key)
    assert Settings.revision(key) == 0
  end

  test "stored deployment overrides cannot become effective in managed mode" do
    key = "gateway.max_body_bytes"
    original = Settings.value!(key)
    on_exit(fn -> SettingsCache.delete(key) end)
    Repo.insert!(%Setting{key: key, value: %{"value" => 1}})
    SettingsCache.refresh(key)
    assert Settings.value!(key) == original
    assert Settings.current_values([key])[key] == original
  end

  test "validated deployment defaults override stale SQL and cache values" do
    key = "gateway.max_body_bytes"
    on_exit(fn -> SettingsCache.delete(key) end)
    Repo.insert!(%Setting{key: key, value: %{"value" => 1}})
    SettingsCache.refresh(key)
    Application.put_env(:ixway, ManagedPolicy, settings: %{key => "1048576"})
    assert :ok = Settings.configure_deployment(:managed)
    assert Settings.value!(key) == 1_048_576
    assert Settings.current_values([key])[key] == 1_048_576
    assert {:error, :managed_setting} = Settings.put(key, 2)
  end

  test "invalid deployment configuration stops the boot barrier without exposing values", f do
    for invalid <- [
          nil,
          [],
          %{"unknown.setting" => "synthetic-sensitive-value"},
          %{"gateway.raw_capture" => true},
          %{"gateway.max_body_bytes" => -1},
          %{"routing.system_one.profiles" => %{"bad" => nil}}
        ] do
      Application.put_env(:ixway, ManagedPolicy, settings: invalid)

      assert {:stop, :invalid_managed_settings} =
               Guard.init(mode: :managed, expected_id: f.f.id)
    end
  end

  # ADR-0252: System One profiles are the customer's, field by field. The
  # host's document is the default, and a stored one carrying a value the host
  # owns (here a host environment credential) never becomes effective.
  test "System One profile reads fall back to the host's document over an inadmissible stored one" do
    alias Ixway.Routing.Intelligence.Config
    key = Config.setting()
    on_exit(fn -> SettingsCache.delete(key) end)

    stale = %{
      "stale" => %{
        "provider" => "endpoint",
        "base_url" => "https://stale.example.invalid",
        "model" => "fixture-1",
        "residency" => "local",
        "credential" => %{"env" => "HOST_SECRET"}
      }
    }

    Repo.insert!(%Setting{key: key, value: %{"value" => stale}})
    SettingsCache.refresh(key)

    Application.put_env(:ixway, ManagedPolicy,
      settings: %{
        key => %{
          "managed" => %{
            "provider" => "endpoint",
            "base_url" => "https://system-one.example.invalid",
            "model" => "fixture-1",
            "residency" => "local"
          }
        }
      }
    )

    assert :ok = Settings.configure_deployment(:managed)
    assert {:ok, current} = Config.fetch_current("managed")
    assert {:ok, ^current} = Config.fetch("managed")
    assert current["base_url"] == "https://system-one.example.invalid"
    assert {:error, :profile_unavailable} = Config.fetch("stale")
  end

  test "shared allocation cannot exceed deployment capacity stored behind a stale larger policy" do
    key = "routing.dispatch"
    backend = "managed-#{System.unique_integer([:positive])}"
    on_exit(fn -> SettingsCache.delete(key) end)
    stored = %{backend => %{"limit" => 100, "dynamic" => true}}
    Repo.insert!(%Setting{key: key, value: %{"value" => stored}})
    SettingsCache.refresh(key)

    Application.put_env(:ixway, ManagedPolicy,
      settings: %{key => %{backend => %{"limit" => 2, "dynamic" => true}}}
    )

    assert :ok = Settings.configure_deployment(:managed)
    report = %{"revision" => nil, "active" => 0, "queued" => 100}

    assert {:ok, %{grant: %{"held" => 2}}} =
             Allocation.heartbeat(backend, "managed-a", report)

    assert {:ok, %{grant: %{"held" => 0}}} =
             Allocation.heartbeat(backend, "managed-b", report)
  end

  test "local invitations and deployment email recovery cannot admit managed users", f do
    assert {:error, :externally_managed} =
             Admission.invite(f.scope, %{email: "new@example.invalid", role: "member"})

    assert {:error, :externally_managed} = Admission.register(%{email: "new@example.invalid"})
    assert {:error, :externally_managed} = Admission.accept_invitation(f.scope, "forged")
    assert {:error, :externally_managed} = Admission.bootstrap_owner("new@example.invalid")

    assert {:error, :externally_managed} =
             Admission.recover_owner("new@example.invalid", "managed recovery")

    assert {:error, :externally_managed} =
             Admission.reset_mfa(f.user.email, "managed recovery")
  end

  test "local access changes cannot promote or demote external ownership", f do
    binding = binding_payload()

    {:ok, result} =
      Management.Directory.bind(directory_assertion(f.f, "directory.bind", binding), binding)

    Ixway.AuthorityFixtures.publish_fixture(f.f, [f.binding, binding], %{"revision" => 2})
    user = Accounts.get_user!(result["user_id"])

    assert {:error, :externally_managed} =
             Access.update_user(f.scope, user.id, %{role: "owner"}, user.access_version)

    assert {:error, :externally_managed} =
             Access.update_user(
               f.scope,
               f.user.id,
               %{"role" => "operator"},
               f.user.access_version
             )

    assert {:ok, operator} =
             Access.update_user(f.scope, user.id, %{role: "operator"}, user.access_version)

    assert operator.role == "operator"
    refute operator.content_read
  end

  test "managed mode refuses deployment maintenance before queuing" do
    assert {:error, :managed_operation} =
             Operations.request("rollups_rebuild", %{"confirm" => "rollups_rebuild"})

    assert Operations.list() == []
  end

  test "every setting and maintenance operation has an explicit ownership decision" do
    assert Map.keys(ManagedPolicy.settings()) |> Enum.sort() == Settings.keys()

    assert Map.keys(ManagedPolicy.operations()) |> Enum.sort() ==
             Operations.definitions() |> Enum.map(& &1.kind) |> Enum.sort()

    assert {:error, :managed_setting} = ManagedPolicy.setting_write("new.unreviewed")
    assert {:error, :managed_operation} = ManagedPolicy.operation_write("new_unreviewed")
    assert Enum.all?(Settings.definitions(), &(&1.management_owner in [:customer, :deployment]))
  end

  test "all deployment-owned settings reject every raw mutation path without side effects" do
    for {key, :deployment} <- ManagedPolicy.settings() do
      assert {:error, :managed_setting} = Settings.put(key, nil)
      assert {:error, :managed_setting} = Settings.persist(key, nil, nil, "deployment")
      assert {:error, :managed_setting} = Settings.reset(key)
      assert Settings.revision(key) == 0
      refute Repo.get(Setting, key)
    end
  end

  test "customer preference writes still require current local authority", f do
    key = "gateway.raw_capture"
    on_exit(fn -> SettingsCache.delete(key) end)
    assert {:ok, %{value: true}} = Settings.put_checked(f.scope, key, true, 0)
    assert {:ok, _} = Settings.reset_checked(f.scope, key, 1)
    assert {:error, :forbidden} = Settings.put_checked(nil, key, true, 2)
  end

  test "queued maintenance is rechecked before execution, including legacy system jobs" do
    operation =
      Repo.insert!(%Operation{
        kind: "rollups_rebuild",
        lock_key: "rollup-repair",
        status: "queued",
        params: %{"authority_actor_type" => "system"}
      })

    assert :ok = Operations.perform(operation.id)

    assert %{status: "failed", error_code: "authority_revoked"} =
             Repo.get!(Operation, operation.id)
  end

  test "deployment credential names and export purposes cannot be overwritten or deleted", f do
    for {name, purpose} <- [{"deployment.provider", "provider"}, {"trace-export", "export"}] do
      # Represents an existing deployment credential. It is never decrypted.
      Repo.insert!(%Secret{
        name: name,
        purpose: purpose,
        ciphertext: <<1>>,
        nonce: <<1>>,
        tag: <<1>>
      })

      assert {:error, :managed_secret} = Secrets.delete(name)
      assert {:error, :managed_secret} = Secrets.delete_checked(f.scope, name)

      assert {:error, :managed_secret} =
               Secrets.put(%{name: name, purpose: "provider", value: "synthetic"})

      assert Repo.get!(Secret, name).ciphertext == <<1>>
    end

    assert {:error, :managed_secret} =
             Secrets.persist_new(
               %{name: "new-export", purpose: "export", value: "synthetic"},
               nil,
               "internal"
             )

    assert {:ok, secret} =
             Secrets.put(%{name: "customer-provider", purpose: "provider", value: "synthetic"})

    assert {:ok, _} = Secrets.delete(secret.name)
  end

  test "an external deny cannot be undone with a local active status", f do
    binding = binding_payload()

    {:ok, result} =
      Management.Directory.bind(directory_assertion(f.f, "directory.bind", binding), binding)

    Ixway.AuthorityFixtures.publish_fixture(f.f, [f.binding, binding], %{"revision" => 2})

    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "directory_id" => binding["directory_id"],
      "expected_revision" => 1
    }

    {:ok, _} =
      Management.Directory.revoke(directory_assertion(f.f, "directory.revoke", payload), payload)

    user = Accounts.get_user!(result["user_id"])

    assert {:error, :externally_managed} =
             Access.update_user(f.scope, user.id, %{status: "active"}, user.access_version)

    assert Accounts.get_user!(user.id).status == "suspended"
  end

  test "managed webhooks cannot configure arbitrary URLs or dispatch old queued jobs" do
    assert {:error, :managed_operation} =
             Webhooks.create_endpoint(%{
               url: "http://169.254.169.254/",
               secret_env: "AWS_SECRET_ACCESS_KEY"
             })

    assert Webhooks.enabled_endpoints() == []
    # A nonexistent job would raise if the worker crossed the guard into delivery.
    assert {:cancel, :managed_operation} =
             WebhookWorker.perform(%Oban.Job{
               args: %{"delivery_id" => Ecto.UUID.generate()}
             })
  end
end
