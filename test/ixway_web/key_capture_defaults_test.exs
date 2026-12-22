defmodule IxwayWeb.KeyCaptureDefaultsTest do
  @moduledoc """
  Pins `raw_capture` on a new key for every path that mints one, under each
  value of New key capture (`gateway.new_key_capture`):

    * `creator_choice` (the default): a key starts with capture on, and its
      creator may choose off;
    * `on` / `off`: every new client key gets that value, a form shows the box
      locked, and a request for the opposite is refused, never overridden.

  Ixway's own role keys start with capture off under every value, and an
  existing key keeps its stored flag when the setting changes. Each path is
  minted without touching the capture control, so a path that drifts fails by
  name.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.{HarnessBundleCreate, KeyCreate}
  alias Ixway.ChangeLogFixtures
  alias Ixway.Changes
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Keys, NewKeyCapture, Registry}
  alias Ixway.Harness
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo
  alias IxwayWeb.Configure.{CodexKeyChange, RoleKeyChange}

  @admin_token "capture-defaults-admin-token"
  @policies ~w(creator_choice on off)

  setup ctx do
    original = Application.get_env(:ixway, Ixway.Gateway)
    original_token = Application.get_env(:ixway, :admin_api_token)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "capture-defaults",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["capture-defaults-model"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Application.put_env(:ixway, :admin_api_token, @admin_token)
    :ok = Registry.reload()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Application.put_env(:ixway, :admin_api_token, original_token)
      Registry.reload()
      SettingsCache.delete("gateway.new_key_capture")
      Mix.shell(Mix.Shell.IO)
    end)

    owner = user_fixture(%{role: "owner"})

    %{
      owner: owner,
      scope: Scope.for_user(owner),
      token_scope: Access.scope(%{id: owner.id}),
      conn: log_in_user(ctx.conn, owner)
    }
  end

  test "the setting defaults to the creator's choice, starting ticked" do
    assert Settings.declared_default("gateway.new_key_capture") == {:boot, "creator_choice"}
    assert NewKeyCapture.policy() == :creator_choice
    assert NewKeyCapture.default()
  end

  for policy <- @policies do
    describe "New key capture #{policy}" do
      setup do
        {:ok, _} = Settings.put("gateway.new_key_capture", unquote(policy))
        %{policy: unquote(policy), expected: unquote(policy) != "off"}
      end

      test "Keys & connections (/me/keys)", ctx do
        {:ok, view, _} = live(ctx.conn, ~p"/me/keys")
        name = unique_name()

        locked? = ctx.policy != "creator_choice"
        assert has_element?(view, "#inference-capture-locked") == locked?
        assert has_element?(view, "#inference-capture[disabled]") == locked?
        assert has_element?(view, "#inference-capture[checked]") == ctx.expected

        view
        |> form("#inference-key-form", inference: %{name: name, project_id: Project.default_id()})
        |> render_submit()

        assert captures?(name) == ctx.expected

        if not locked? do
          render_hook(view, "dismiss_token", %{})
          other = unique_name()

          view
          |> form("#inference-key-form",
            inference: %{name: other, project_id: Project.default_id(), raw_capture: "false"}
          )
          |> render_submit()

          refute captures?(other)
        end
      end

      test "Configure › Access › Credentials", ctx do
        {:ok, view, _} = live(ctx.conn, "/configure/access?tab=credentials&new=key")
        name = unique_name()
        locked? = ctx.policy != "creator_choice"

        assert has_element?(view, "#mint-capture-locked") == locked?

        if locked?,
          do: assert(has_element?(view, "#mint-capture-locked-box[disabled]")),
          else: refute(has_element?(view, "#mint-capture-locked-box"))

        view |> form("#mint-key-form", key: %{name: name}) |> render_submit()

        assert captures?(name) == ctx.expected
      end

      test "Connect a harness and the workspace bundle (Harness.create_bundle/2)", ctx do
        name = unique_name()
        assert {:ok, _bundle} = Harness.create_bundle(ctx.scope, bundle_attrs(name))
        assert captures?(name <> "-model") == ctx.expected
      end

      test "the workspace's personal key", ctx do
        {:ok, view, _} = live(ctx.conn, ~p"/workspace")
        name = unique_name()

        render_submit(view, "issue_key", %{"name" => name})

        assert captures?(name) == ctx.expected
      end

      test "the ChatGPT account's new key", ctx do
        name = unique_name()

        assert {:ok, %Key{}} = CodexKeyChange.commit(ctx.scope, %{payload: %{name: name}})
        assert captures?(name) == ctx.expected
      end

      test "the admin API (POST /api/admin/keys)", ctx do
        name = unique_name()
        api_create(%{name: name}) |> json_response(201)
        assert captures?(name) == ctx.expected

        # Asking for the setting's own value is fine; the opposite of a lock is refused.
        opposite = not ctx.expected
        other = unique_name()
        response = api_create(%{name: other, raw_capture: opposite})

        if ctx.policy == "creator_choice" do
          json_response(response, 201)
          assert captures?(other) == opposite
        else
          assert response.status == 422
          assert response.resp_body =~ "New key capture"
          refute Repo.get_by(Key, name: other)
        end
      end

      test "mix ixway.gen.key", ctx do
        name = unique_name()
        Mix.Tasks.Ixway.Gen.Key.run(["--name", name])
        assert captures?(name) == ctx.expected

        other = unique_name()
        flag = if ctx.expected, do: "--no-raw-capture", else: "--raw-capture"

        if ctx.policy == "creator_choice" do
          Mix.Tasks.Ixway.Gen.Key.run(["--name", other, flag])
          assert captures?(other) == not ctx.expected
        else
          assert_raise Mix.Error, ~r/New key capture/, fn ->
            Mix.Tasks.Ixway.Gen.Key.run(["--name", other, flag])
          end

          refute Repo.get_by(Key, name: other)
        end
      end

      test "a control-MCP key.create plan", ctx do
        name = unique_name()
        {:ok, params} = KeyCreate.cast(plan_args(name))
        assert {:ok, %{fence: fence} = row} = KeyCreate.describe(ctx.token_scope, params)
        assert row.after =~ "raw capture #{if ctx.expected, do: "on", else: "off"}"

        {_plan, result} =
          ChangeLogFixtures.in_plan(ctx.owner, fn -> KeyCreate.apply(ctx.scope, params, fence) end)

        assert {:ok, _} = result
        assert captures?(name) == ctx.expected

        {:ok, opposite} =
          KeyCreate.cast(Map.put(plan_args(unique_name()), "raw_capture", not ctx.expected))

        if ctx.policy == "creator_choice" do
          assert {:ok, row} = KeyCreate.describe(ctx.token_scope, opposite)
          assert row.after =~ "raw capture #{if ctx.expected, do: "off", else: "on"}"
        else
          assert {:error, message} = KeyCreate.describe(ctx.token_scope, opposite)
          assert message == NewKeyCapture.message(String.to_existing_atom(ctx.policy))
        end
      end

      test "a control-MCP harness.bundle.create plan", ctx do
        name = unique_name()
        {:ok, params} = HarnessBundleCreate.cast(bundle_plan_args(name))
        assert {:ok, %{fence: fence}} = HarnessBundleCreate.describe(ctx.token_scope, params)

        {_plan, result} =
          ChangeLogFixtures.in_plan(
            ctx.owner,
            fn -> HarnessBundleCreate.apply(ctx.scope, params, fence) end,
            public_url: "https://ixway.example"
          )

        assert {:ok, _} = result
        assert captures?(name <> "-model") == ctx.expected

        {:ok, opposite} =
          HarnessBundleCreate.cast(
            Map.put(bundle_plan_args(unique_name()), "raw_capture", not ctx.expected)
          )

        if ctx.policy == "creator_choice",
          do: assert({:ok, _} = HarnessBundleCreate.describe(ctx.token_scope, opposite)),
          else: assert({:error, _} = HarnessBundleCreate.describe(ctx.token_scope, opposite))
      end

      test "Ixway's own role keys start with capture off", ctx do
        assert {:ok, %Key{raw_capture: false}} =
                 Changes.with_source("test", fn ->
                   RoleKeyChange.commit(ctx.scope, %{payload: %{"role" => "extraction"}})
                 end)

        name = unique_name()
        Mix.Tasks.Ixway.Gen.Key.run(["--name", name, "--role", "ask"])
        refute captures?(name)
      end
    end
  end

  test "a plan described under one value is refused as stale once the setting changes it", ctx do
    name = unique_name()
    {:ok, params} = KeyCreate.cast(plan_args(name))

    assert {:ok, %{fence: %{"raw_capture" => true} = fence}} =
             KeyCreate.describe(ctx.token_scope, params)

    {:ok, _} = Settings.put("gateway.new_key_capture", "off")

    {_plan, result} =
      ChangeLogFixtures.in_plan(ctx.owner, fn -> KeyCreate.apply(ctx.scope, params, fence) end)

    assert result == {:error, :stale_revision}
    refute Repo.get_by(Key, name: name)
  end

  test "an existing key keeps its stored flag when the setting changes", ctx do
    {:ok, private, _} = Keys.create_key(ctx.scope, %{name: unique_name(), raw_capture: false})
    {:ok, captured, _} = Keys.create_key(ctx.scope, %{name: unique_name()})

    {:ok, _} = Settings.put("gateway.new_key_capture", "on")
    refute Repo.get!(Key, private.id).raw_capture

    {:ok, _} = Settings.put("gateway.new_key_capture", "off")
    assert Repo.get!(Key, captured.id).raw_capture
  end

  defp api_create(body) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> @admin_token)
    |> post("/api/admin/keys", body)
  end

  defp bundle_attrs(name),
    do: %{
      name: name,
      project_id: Project.default_id(),
      dialect: "anthropic",
      model: "capture-defaults-model",
      base_url: "https://ixway.example"
    }

  defp plan_args(name),
    do: %{
      "name" => name,
      "project_id" => Project.default_id(),
      "budget_usd" => 5,
      "expires_in_days" => 7
    }

  defp bundle_plan_args(name),
    do:
      Map.merge(plan_args(name), %{
        "dialect" => "anthropic",
        "model" => "capture-defaults-model"
      })

  defp unique_name, do: "capture-default-#{System.unique_integer([:positive])}"

  defp captures?(name), do: Repo.get_by!(Key, name: name).raw_capture
end
