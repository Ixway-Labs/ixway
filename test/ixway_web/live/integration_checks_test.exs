defmodule IxwayWeb.IntegrationChecksTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Mailer, Repo}
  alias Ixway.Accounts.{Scope, UserToken}
  alias Ixway.Gateway.Keys
  alias Ixway.Mailer.OperatorMailbox
  alias Ixway.Operability.{IntegrationChecks, WebhookDelivery, Webhooks, WebhookWorker}
  alias Ixway.Operator.SettingsCache

  alias Ixway.AccountMailClient, as: MailClient

  setup :register_and_log_in_user

  defp override(app, key, value) do
    old = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case old do
        {:ok, previous} -> Application.put_env(app, key, previous)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  test "an operator can correct a rejected mail test, and configuration changes clear the receipt",
       %{conn: conn, user: user} do
    override(:swoosh, :api_client, MailClient)
    override(:ixway, Mailer, adapter: Swoosh.Adapters.Resend, api_key: "fixture")
    override(:ixway, MailClient, {self(), 422})
    override(:ixway, :mailer_from, {"Sender", "sender@example.test"})
    tokens = Repo.aggregate(UserToken, :count)
    {:ok, view, _} = live(conn, ~p"/configure/instance?tab=integrations")
    view |> element("#test-account-mail") |> render_click()
    assert has_element?(view, "#mail-probe-result", "provider rejected")
    refute render(view) =~ "private-provider-error"
    address = user.email
    assert_receive {:probe_mail, %{to: [{"", ^address}], text_body: body}}
    refute body =~ "http"
    Application.put_env(:ixway, MailClient, {self(), 200})
    render_click(view, :test_account_mail, %{"email" => "elsewhere@example.test"})
    assert_receive {:probe_mail, %{to: [{"", ^address}]}}
    assert has_element?(view, "#mail-probe-result", "provider accepted")
    Application.put_env(:ixway, :mailer_from, {"Updated", "updated@example.test"})
    send(view.pid, {SettingsCache, node(), {:changed, "mailer.from"}})
    refute render(view) =~ "Mail provider accepted"
    assert Repo.aggregate(UserToken, :count) == tokens
    render_click(view, :test_account_mail)
    assert has_element?(view, "#mail-probe-result", "provider accepted")

    Application.put_env(:ixway, Mailer,
      adapter: Swoosh.Adapters.Resend,
      api_key: "replacement-fixture"
    )

    send(view.pid, {Ixway.Operator.Secrets, node(), {:changed, "mail-provider"}})
    refute render(view) =~ "Mail provider accepted"
    render_click(view, :test_account_mail)
    assert has_element?(view, "#mail-probe-result", "limit reached")
  end

  test "operator sink preserves real mail during a forged test", %{conn: conn, user: user} do
    override(:ixway, Mailer, adapter: OperatorMailbox)

    {:ok, _} =
      Mailer.deliver(
        Swoosh.Email.new(to: user.email, from: "test@example.test", text_body: "existing sign-in")
      )

    {:ok, view, _} = live(conn, ~p"/configure/instance?tab=integrations")
    assert has_element?(view, "#integration-mail", "private operator mailbox")
    refute has_element?(view, "#test-account-mail")
    render_click(view, :test_account_mail)
    assert {:ok, "existing sign-in"} = OperatorMailbox.take(user.email)
  end

  test "recent deliveries reflect receiver acceptance across retries and omit sensitive fields",
       %{conn: conn} do
    {:ok, endpoint} =
      Webhooks.create_endpoint(%{
        name: "Delivery sink",
        url: "https://private.example.test/hook",
        thresholds: [50]
      })

    {:ok, key, _} = Keys.create_key(%{name: "private-key-name"})
    :ok = Webhooks.crossings([endpoint], key, "budget", "period", 60, 100)
    row = Repo.one!(WebhookDelivery)
    job = %Oban.Job{args: %{"delivery_id" => row.id}}
    override(:req, :default_options, plug: {Req.Test, __MODULE__})

    Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 503, "private response") end)
    assert {:error, "HTTP 503"} = WebhookWorker.perform(job)
    {:ok, view, _} = live(conn, ~p"/configure/instance?tab=integrations")
    assert has_element?(view, "#webhook-receipt-#{row.id}", "HTTP 503")

    Repo.update!(
      Ecto.Changeset.change(Repo.get!(WebhookDelivery, row.id),
        last_error: "private historical error"
      )
    )

    view |> element("#refresh-webhook-deliveries") |> render_click()
    assert has_element?(view, "#webhook-receipt-#{row.id}", "Transport failure")

    tracked_job = Repo.get_by!(Oban.Job, args: %{"delivery_id" => row.id})

    for {state, label} <- [{"retryable", "Retry scheduled"}, {"discarded", "Retries exhausted"}] do
      Repo.update!(Ecto.Changeset.change(tracked_job, state: state))
      view |> element("#refresh-webhook-deliveries") |> render_click()
      assert has_element?(view, "#webhook-receipt-#{row.id}", label)
    end

    Repo.delete!(tracked_job)
    view |> element("#refresh-webhook-deliveries") |> render_click()
    assert has_element?(view, "#webhook-receipt-#{row.id}", "No acceptance recorded")

    caller = self()
    Req.Test.set_req_test_to_shared()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        caller,
        {:receiver, Plug.Conn.get_req_header(conn, "idempotency-key"), Jason.decode!(body)}
      )

      Plug.Conn.send_resp(conn, 204, "")
    end)

    assert :ok = WebhookWorker.perform(job)
    id = row.id
    assert_receive {:receiver, [^id], %{"event" => "ixway.threshold.crossed", "event_id" => ^id}}
    view |> element("#refresh-webhook-deliveries") |> render_click()
    assert has_element?(view, "#webhook-receipt-#{row.id}", "Receiver accepted")
    assert has_element?(view, "#webhook-receipt-#{row.id}", "Attempts: 2")

    for hidden <- [
          "private.example.test",
          "private-key-name",
          "private historical error",
          "private response"
        ],
        do: refute(render(view) =~ hidden)

    view |> element("#test-webhook-#{endpoint.id}") |> render_click()

    assert_receive {:receiver, [synthetic],
                    %{
                      "event" => "ixway.webhook.test",
                      "event_id" => synthetic,
                      "synthetic" => true
                    } = payload}

    assert map_size(payload) == 3
    assert has_element?(view, "#webhook-probe-result", synthetic)
    assert Repo.aggregate(WebhookDelivery, :count) == 1
    assert Repo.get!(WebhookDelivery, id).attempts == 2
  end

  test "current authority and deployment mode protect reads and both probes", %{user: user} do
    member = user_fixture(%{role: "member"}) |> Scope.for_user()
    stale = Scope.for_user(user)
    Repo.update!(Ecto.Changeset.change(user, status: "suspended"))

    for caller <- [member, stale, Access.deployment_operator()] do
      assert {:error, :forbidden} = IntegrationChecks.overview(caller)
      assert {:error, :forbidden} = IntegrationChecks.test_mail(caller)
      assert {:error, :forbidden} = IntegrationChecks.test_webhook(caller, Ecto.UUID.generate())
    end

    active = user_fixture() |> Scope.for_user()
    override(:ixway, Ixway.Installation, mode: :managed)
    assert {:error, :forbidden} = IntegrationChecks.overview(active)
    assert {:error, :forbidden} = IntegrationChecks.test_mail(active)
    assert {:error, :forbidden} = IntegrationChecks.test_webhook(active, Ecto.UUID.generate())
  end
end
