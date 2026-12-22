defmodule IxwayWeb.ProviderLabelsTest do
  @moduledoc """
  A provider's label: set in its editor, shown beside its id wherever a
  person reads the provider, never a key. An unlabelled ChatGPT connection is
  named by its signed-in account.
  """
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.{CodexAccounts, Registry}
  alias Ixway.Gateway.Qualification.Identity
  alias Ixway.Operator.{Connections, Settings, SettingsCache}
  alias IxwayWeb.Configure.ProvidersModels

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      Ixway.Observe.sync()
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "gpu-box",
                 "base_url" => closed_url(),
                 "dialect" => "openai_chat",
                 "engine" => "ollama",
                 "location" => "local",
                 "models" => "qwen3-coder:30b",
                 "auth" => "none"
               },
               nil
             )

    :ok
  end

  defp label!(id, label) do
    assert {:ok, _} =
             Connections.add_provider(%{"original_id" => id, "id" => id, "label" => label}, nil)
  end

  test "a label saved in the editor is shown with the id beside it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    assert has_element?(view, "#connection-gpu-box-name", "gpu-box")
    refute has_element?(view, "#connection-gpu-box-name [data-provider-label]")

    view |> element("#connection-gpu-box-edit") |> render_click()
    view |> form("#provider-form", provider: %{label: "Studio GPU"}) |> render_submit()

    assert has_element?(view, "#connection-gpu-box-name [data-provider-label]", "Studio GPU")
    assert has_element?(view, "#connection-gpu-box-name .font-mono", "gpu-box")

    assert {:ok, %{label: "Studio GPU", models: ["qwen3-coder:30b"]}} =
             Registry.backend("gpu-box")

    # The id is still the key.
    assert [%{"id" => "gpu-box", "label" => "Studio GPU"}] =
             Settings.value!("gateway.topology")["backends"]
  end

  test "an unlabelled ChatGPT connection is named by its account", %{conn: conn} do
    plus = codex_backend("ChatGPT plus · 1a2b3c4d", "plus")
    pro = codex_backend("Personal", "pro")

    {:ok, view, _} = live(conn, ~p"/configure/providers")

    assert has_element?(
             view,
             "#connection-#{plus}-name [data-provider-label]",
             ~r/^\s*ChatGPT plus · 1a2b3c4d\s*$/
           )

    assert has_element?(view, "#connection-#{pro}-name [data-provider-label]", "Personal · pro")
    assert has_element?(view, "#connection-#{pro}-name .font-mono", pro)
    refute render(view) =~ "synthetic-secret"

    # A label of its own wins over the account's name.
    view |> element("#connection-#{pro}-edit", "Edit label") |> render_click()
    refute has_element?(view, "#provider-form [name='provider[models]']")
    assert has_element?(view, "#provider-form-account-note")
    view |> form("#provider-form", provider: %{label: "Codex — work"}) |> render_submit()

    assert has_element?(view, "#connection-#{pro}-name [data-provider-label]", "Codex — work")
    assert {:ok, %{label: "Codex — work", models: ["gpt-5.1-codex"]}} = Registry.backend(pro)
  end

  test "the models filter and the provider select read the label", %{conn: conn} do
    label!("gpu-box", "Studio GPU")
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

    assert has_element?(
             view,
             "#model-filter-provider option[value=gpu-box]",
             "Studio GPU · gpu-box"
           )

    assert has_element?(
             view,
             row("gpu-box", "qwen3-coder:30b") <> "-provider-label",
             "Studio GPU"
           )

    view |> form("#model-filter", filter: %{query: "studio"}) |> render_change()
    assert has_element?(view, row("gpu-box", "qwen3-coder:30b"))

    view |> form("#model-filter", filter: %{query: "nothing-like-it"}) |> render_change()
    refute has_element?(view, row("gpu-box", "qwen3-coder:30b"))
  end

  test "a label changes no staged model change and no qualification identity", %{user: user} do
    {:ok, before} = Registry.backend("gpu-box")

    {:ok, change} =
      ProvidersModels.change(
        Connections.stored_document(),
        "gpu-box",
        "qwen3-coder:30b",
        %{},
        %{"class" => "frontier"}
      )

    label!("gpu-box", "Studio GPU")
    {:ok, labelled} = Registry.backend("gpu-box")

    assert Identity.deployment(labelled, "qwen3-coder:30b") ==
             Identity.deployment(before, "qwen3-coder:30b")

    assert {:ok, _} = ProvidersModels.commit(Scope.for_user(user), change)
    assert {:ok, %{label: "Studio GPU"}} = Registry.backend("gpu-box")
  end

  test "a label edit by a role without provider rights saves nothing", %{conn: conn, user: user} do
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    view |> element("#connection-gpu-box-edit") |> render_click()

    before = Settings.value!("gateway.topology")
    Ixway.Repo.update!(Ecto.Changeset.change(user, role: "member"))

    view
    |> with_target("#backend-management")
    |> render_submit("add_provider", %{
      "provider" => %{"original_id" => "gpu-box", "id" => "gpu-box", "label" => "Forged"}
    })

    assert Settings.value!("gateway.topology") == before
    assert {:ok, %{label: nil}} = Registry.backend("gpu-box")
  end

  test "the label names the provider in a routing profile, search and a request", %{conn: conn} do
    label!("gpu-box", "Studio GPU")

    {:ok, view, _} = live(conn, ~p"/configure/routing?profile=new")

    view
    |> form("#routing-profile-form",
      profile: %{
        name_suffix: "labelled",
        targets_present: "1",
        targets: [Jason.encode!(["gpu-box", "qwen3-coder:30b"])]
      }
    )
    |> render_change()

    target = "#routing-target-gpu-box-qwen3-coder-30b"
    assert has_element?(view, target <> " [data-provider-label]", "Studio GPU")
    assert has_element?(view, target, "gpu-box / qwen3-coder:30b")

    assert Enum.any?(palette_search(view, "studio"), &(&1["name"] == "Studio GPU · gpu-box"))

    request = settled_request("gpu-box")
    {:ok, show, _} = live(conn, ~p"/requests/#{request}")
    assert has_element?(show, "#request-backend-name [data-provider-label]", "Studio GPU")
    assert has_element?(show, "#request-backend-name", "gpu-box")
  end

  defp codex_backend(name, plan) do
    account = Ecto.UUID.generate()
    id = "codex-" <> account

    document = Connections.stored_document()

    backend = %{
      "id" => id,
      "codex_account_id" => account,
      "provider" => "openai_codex",
      "auth" => "none",
      "models" => ["gpt-5.1-codex"]
    }

    assert {:ok, _} =
             Settings.put(
               "gateway.topology",
               Map.update!(document, "backends", &(&1 ++ [backend]))
             )

    :ok =
      CodexAccounts.put(account, %{
        revision: 1,
        state: "active",
        label: name,
        quota: %{"plan_type" => plan},
        access_token: "synthetic-secret-#{plan}"
      })

    id
  end

  defp settled_request(backend) do
    session = "labels-" <> Ecto.UUID.generate()

    Ixway.Observe.emit(%Ixway.Observe.Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      first_byte_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session, agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"qwen3-coder:30b","messages":[{"role":"user","content":"hi"}]}),
      response_body:
        ~s({"id":"msg_1","model":"qwen3-coder:30b","role":"assistant","stop_reason":"end_turn",) <>
          ~s("content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":3,"output_tokens":1}}),
      requested_model: "qwen3-coder:30b",
      resolved_model: "qwen3-coder:30b",
      backend_id: backend,
      egress_path: :passthrough
    })

    Ixway.Observe.sync()

    Ixway.Repo.one!(
      from r in "gateway_requests", where: r.session_id == ^session, select: type(r.id, Ecto.UUID)
    )
  end

  defp row(backend, model),
    do: "#model-" <> Base.url_encode64(Jason.encode!([backend, model]), padding: false)

  defp closed_url do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    "http://127.0.0.1:#{port}"
  end
end
