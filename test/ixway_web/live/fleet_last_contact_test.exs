defmodule IxwayWeb.FleetLastContactTest do
  @moduledoc """
  Each Fleet card says whether its backend has been reached and how its
  latest request ended, so a backend saved a minute ago no longer reads like
  a healthy idle one — and a first request flips it without a reload.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Registry
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, TailDigest}
  alias Ixway.Operator.SettingsCache

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    :ets.delete(SettingsCache.table(), "gateway.topology")

    backend = fn id ->
      %{
        id: id,
        dialect: :anthropic,
        engine: :ollama,
        base_url: "http://127.0.0.1:11434",
        auth: :none,
        models: ["contact-model"],
        priority: 10
      }
    end

    Application.put_env(:ixway, Ixway.Gateway,
      backends: Enum.map(~w(contact-idle contact-failing contact-recovered), backend),
      aliases: [],
      intents: [],
      baseline: nil
    )

    :ok = Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Observe.sync()
    end)

    :ok
  end

  defp settle!(backend_id, at, attrs) do
    Observe.emit(
      struct!(
        %Envelope{
          ingress_dialect: :anthropic,
          method: "POST",
          path: "/v1/messages",
          requested_at: at,
          upstream_started_at: at,
          completed_at: DateTime.add(at, 600, :millisecond),
          status: :ok,
          http_status: 200,
          stream: false,
          requested_model: "contact-model",
          resolved_model: "contact-model",
          backend_id: backend_id,
          inflight_at_dispatch: 0,
          session: %{
            id: "contact-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header"
          },
          request_body: ~s({"model":"contact-model","messages":[]}),
          egress_path: :passthrough
        },
        attrs
      )
    )
  end

  test "a backend without traffic says so; one whose latest request failed shows the error", %{
    conn: conn
  } do
    now = DateTime.utc_now()
    # Always exercise the prior-UTC-day display, including when the suite
    # runs across midnight. The earlier success must precede this error.
    day_start = DateTime.new!(DateTime.to_date(now), ~T[00:00:00], "Etc/UTC")
    failed_at = DateTime.add(day_start, -120, :second)

    settle!("contact-failing", DateTime.add(failed_at, -480, :second), [])
    settle!("contact-failing", failed_at, status: :upstream_error, http_status: 401)
    settle!("contact-recovered", DateTime.add(now, -600, :second), status: :upstream_error)
    settle!("contact-recovered", DateTime.add(now, -300, :second), [])
    Observe.sync()

    {:ok, view, _html} = live(conn, ~p"/fleet")

    assert has_element?(
             view,
             "#backend-contact-idle-contact[data-state=none]",
             "No requests yet"
           )

    # A prior-day error includes its date, while the status and HTTP code
    # remain independently visible.
    failing = "#backend-contact-failing-contact[data-state=failed]"
    assert has_element?(view, failing, "Last error")
    assert has_element?(view, failing, IxwayWeb.TimeText.format(failed_at, :short))
    assert has_element?(view, failing, "· 401")

    assert has_element?(
             view,
             "#backend-contact-recovered-contact[data-state=ok]",
             "m ago · OK"
           )

    assert has_element?(
             view,
             ~s(#backend-contact-failing-contact a[href^="/requests?backend=contact-failing"])
           )
  end

  test "a first request reaches the card from the settled tail without a reload", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fleet")
    assert has_element?(view, "#backend-contact-idle-contact", "No requests yet")

    row = %{
      backend_id: "contact-idle",
      requested_at: DateTime.utc_now(),
      status: "ok",
      http_status: 200
    }

    send(view.pid, {:tail_digest, TailDigest.digest([{:row, row}])})

    assert has_element?(
             view,
             "#backend-contact-idle-contact[data-state=ok]",
             "Last request just now · OK"
           )
  end
end
