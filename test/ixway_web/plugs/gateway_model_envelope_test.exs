defmodule IxwayWeb.Plugs.GatewayModelEnvelopeTest do
  @moduledoc """
  ADR-0269: a project's model list (ADR-0250's envelope) bounds the models its
  keys name directly, not only the profiles its admins build. A profile the
  key may use keeps its own targets.

  `async: false`: the gateway topology is node-global application env.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Plug.Conn
  import Plug.Test

  alias Ixway.{Access, Execution, Observe}
  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{KeyCache, Keys, ProfileAccess, Registry}
  alias IxwayWeb.Plugs.Gateway

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "envelope-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["envelope-inside", "envelope-outside"],
          priority: 10
        }
      ],
      aliases: [
        %{
          name: "envelope-alias-outside",
          targets: [%{backend: "envelope-stub", model: "envelope-outside"}]
        }
      ],
      intents: [
        %{
          name: "ixway/envelope-org",
          capability: :standard,
          targets: [%{backend: "envelope-stub", model: "envelope-outside"}]
        }
      ],
      declared_capabilities: [
        %{
          backend: "envelope-stub",
          model: "envelope-outside",
          class: :standard,
          capabilities: [:completion, :tools]
        }
      ],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    owner = Scope.for_user(user_fixture(%{role: "owner"}))
    %{owner: owner}
  end

  defp project!(owner, allowed_models) do
    slug = "envelope-#{System.unique_integer([:positive])}"
    {:ok, project} = Execution.create_project(%{slug: slug, name: slug})

    case allowed_models do
      nil ->
        project

      models ->
        {:ok, project} =
          Execution.update_envelope(
            owner,
            project.id,
            %{"allowed_models" => models},
            project.revision
          )

        project
    end
  end

  # A member's personal key: the custody a project's ceilings clamp.
  defp member_key!(project) do
    user = user_fixture(%{role: "member"})
    Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})
    name = "envelope-key-#{System.unique_integer([:positive])}"
    {:ok, key, token} = Keys.create_key(Access.scope(user), %{name: name, project_id: project.id})
    {key, token}
  end

  describe "a project with a model list" do
    setup %{owner: owner} do
      project = project!(owner, ["envelope-stub/envelope-inside"])
      {key, token} = member_key!(project)
      %{project: project, key: key, token: token}
    end

    test "serves a model inside the list", %{token: token} do
      conn = request(token, "envelope-inside")
      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["envelope-inside"]
    end

    test "refuses a model outside it, naming the model and the cause", %{token: token} do
      conn = request(token, "envelope-outside")
      assert conn.status == 403
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "envelope-outside"
      assert body["error"]["message"] =~ "project"
      refute_received {:stub_hit, _, _}
    end

    test "refuses an alias whose targets are all outside it", %{token: token} do
      assert request(token, "envelope-alias-outside").status == 403
    end

    test "leaves a profile the key may name on its own targets", %{token: token} do
      conn = request(token, "ixway/envelope-org")
      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["envelope-outside"]
    end

    test "lists only the envelope's models, and its profiles", %{token: token} do
      ids = model_ids(token)
      assert "envelope-inside" in ids
      assert "ixway/envelope-org" in ids
      refute "envelope-outside" in ids
      refute "envelope-alias-outside" in ids
    end

    test "keeps the key off the native batch lane", %{token: token} do
      assert {:ok, key} = Keys.authenticate(token)
      refute ProfileAccess.native_policy_eligible?(key)
    end
  end

  describe "no model list applies" do
    test "a project with no list leaves direct requests alone", %{owner: owner} do
      {_key, token} = member_key!(project!(owner, nil))

      assert request(token, "envelope-outside").status == 200
      assert "envelope-outside" in model_ids(token)
      assert {:ok, key} = Keys.authenticate(token)
      assert ProfileAccess.native_policy_eligible?(key)
    end

    test "a key no project ceiling clamps is unaffected by its project's list", %{owner: owner} do
      project = project!(owner, ["envelope-stub/envelope-inside"])
      name = "envelope-system-#{System.unique_integer([:positive])}"
      {:ok, _key, token} = Keys.create_key(%{name: name, project_id: project.id})

      assert request(token, "envelope-outside").status == 200
      assert "envelope-outside" in model_ids(token)
    end
  end

  test "changing the envelope re-projects the project's keys", %{owner: owner} do
    project = project!(owner, nil)
    {_key, token} = member_key!(project)
    assert request(token, "envelope-outside").status == 200

    {:ok, narrowed} =
      Execution.update_envelope(
        owner,
        project.id,
        %{"allowed_models" => ["envelope-stub/envelope-inside"]},
        project.revision
      )

    KeyCache.await_idle()
    assert request(token, "envelope-outside").status == 403
    refute "envelope-outside" in model_ids(token)

    {:ok, _widened} =
      Execution.update_envelope(owner, project.id, %{"allowed_models" => nil}, narrowed.revision)

    KeyCache.await_idle()
    assert request(token, "envelope-outside").status == 200
  end

  defp model_ids(token) do
    conn = conn(:get, "/v1/models") |> put_req_header("x-ixway-key", token) |> Gateway.call([])
    assert conn.status == 200
    conn.resp_body |> Jason.decode!() |> Map.fetch!("data") |> Enum.map(& &1["id"])
  end

  defp request(token, model) do
    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 32,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> Gateway.call([])
  end
end
