defmodule IxwayWeb.RequestRefusalTest do
  @moduledoc """
  A request the gateway refused by policy reads as that on the request list
  and the request page: amber, named for the limit it hit, headed by the model
  it asked for — never as a red "gateway_error · unknown model" fault.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  # The envelope the gateway emits for a refusal: no body, no backend, the
  # model it asked for, and the limit in `error`.
  defp refused_request(error, http_status, requested_model \\ "claude-sonnet-4"),
    do: recorded_request(:gateway_error, error, http_status, requested_model)

  defp recorded_request(status, error, http_status, requested_model \\ "claude-sonnet-4") do
    marker = Ecto.UUID.generate()
    requested_at = DateTime.utc_now() |> DateTime.add(-5, :second) |> DateTime.truncate(:second)

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      completed_at: requested_at,
      status: status,
      http_status: http_status,
      stream: false,
      session: %{id: marker, agent_id: nil, parent: nil, source: "client_header"},
      requested_model: requested_model,
      error: error,
      request_ids: %{ours: marker, upstream: nil},
      relay: %{us: 0, chunks: 0}
    })

    Observe.sync()

    Repo.one!(
      from r in "gateway_requests",
        where: r.session_id == ^marker,
        select: type(r.id, Ecto.UUID)
    )
  end

  test "a rate refusal's page is headed by its model and says which limit refused it", %{
    conn: conn
  } do
    id =
      refused_request(
        %{
          "type" => "rate_limit_error",
          "dimension" => "rpm",
          "key" => "laptop",
          "message" => "Key \"laptop\" has used its limit of 60 requests per minute."
        },
        429
      )

    {:ok, view, _html} = live(conn, ~p"/requests/#{id}")

    assert has_element?(view, ~s(#request-status[class*="badge-warning"]), "Refused")
    assert has_element?(view, "#request-status", "RPM limit")
    refute has_element?(view, ~s(#request-status[class*="badge-error"]))
    assert has_element?(view, "h1", "claude-sonnet-4")

    assert has_element?(
             view,
             "#request-refusal",
             ~s(Refused by this gateway: RPM limit for key "laptop", minute )
           )

    assert has_element?(view, "#request-refusal", "has used its limit of 60 requests per minute")

    html = render(view)
    assert html =~ "refused by this gateway before dispatch"
    refute html =~ "never reached dispatch"
    refute html =~ "unknown model"
  end

  test "a refusal recorded before the model was carried says so rather than 'unknown'", %{
    conn: conn
  } do
    id = refused_request(%{"type" => "rate_limit_error", "dimension" => "tpm"}, 429, nil)

    {:ok, view, _html} = live(conn, ~p"/requests/#{id}")

    assert has_element?(view, "h1", "Model not recorded")
    assert has_element?(view, "#request-refusal", "Refused by this gateway: TPM limit, minute ")
  end

  test "a budget refusal reads as one on the request list", %{conn: conn} do
    id =
      refused_request(
        %{"type" => "permission_error", "dimension" => "budget", "cause" => "reached"},
        403
      )

    {:ok, view, _html} = live(conn, ~p"/requests")

    row = "#requests-#{id}"
    assert has_element?(view, row <> ~s( .badge-warning), "Refused")
    assert has_element?(view, row <> ~s( .badge-warning), "budget")
    assert has_element?(view, row, "claude-sonnet-4")
    refute has_element?(view, row <> " .badge-error")
  end

  describe "the outcome filter" do
    setup do
      %{
        refused: refused_request(%{"type" => "rate_limit_error", "dimension" => "tpm"}, 429),
        fault: refused_request(%{"message" => "all candidate backends failed"}, 529),
        upstream: recorded_request(:upstream_error, %{"type" => "overloaded_error"}, 529),
        cancelled: recorded_request(:client_cancelled, nil, 200),
        ok: recorded_request(:ok, nil, 200)
      }
    end

    # A refusal shares `gateway_error` with a real fault, so no status filter
    # could select it alone; the outcome filter is the one that can.
    test "outcome=refused lists the refusals and nothing else", %{conn: conn} = rows do
      {:ok, view, _html} = live(conn, ~p"/requests?outcome=refused")

      assert has_element?(view, "#requests-#{rows.refused}")

      for other <- [rows.fault, rows.upstream, rows.cancelled, rows.ok] do
        refute has_element?(view, "#requests-#{other}")
      end

      assert has_element?(view, "#filter-chip-outcome-refused", "Outcome: Refused")
    end

    test "failed is both kinds of fault, and never a refusal", %{conn: conn} = rows do
      {:ok, view, _html} = live(conn, ~p"/requests?outcome=failed")

      assert has_element?(view, "#requests-#{rows.fault}")
      assert has_element?(view, "#requests-#{rows.upstream}")

      for other <- [rows.refused, rows.cancelled, rows.ok] do
        refute has_element?(view, "#requests-#{other}")
      end
    end

    test "a negated outcome keeps every other row", %{conn: conn} = rows do
      {:ok, view, _html} = live(conn, ~p"/requests?not[outcome]=refused")

      refute has_element?(view, "#requests-#{rows.refused}")

      for other <- [rows.fault, rows.upstream, rows.cancelled, rows.ok] do
        assert has_element?(view, "#requests-#{other}")
      end
    end

    test "the bar offers each outcome as a chip, with what it means", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")

      for value <- ~w(ok failed refused cancelled) do
        assert has_element?(
                 view,
                 ~s(#request-filters select[name="outcome[]"] option[value="#{value}"])
               )
      end

      assert has_element?(
               view,
               ~s(#request-filters option[title^="Refused by this gateway because the key hit"]),
               "Refused"
             )

      assert has_element?(view, "#request-filters dt", "Cancelled")
    end
  end

  test "a gateway error with no limit behind it stays a fault", %{conn: conn} do
    id = refused_request(%{"message" => "all candidate backends failed"}, 529)

    {:ok, view, _html} = live(conn, ~p"/requests/#{id}")

    assert has_element?(view, ~s(#request-status[class*="badge-error"]), "Gateway error")
    refute has_element?(view, "#request-refusal")
  end
end
