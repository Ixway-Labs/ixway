defmodule IxwayWeb.WorkspaceReadUXTest do
  use Ixway.QueryCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures, only: [authenticated_fixture: 1]
  import IxwayWeb.ConnCase, only: [assert_no_page_diff: 1, log_in_user: 2]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.{Access, Repo}
  alias Ixway.Accounts.{AccessGrant, User}
  alias Ixway.Observe.{CaptureBody, RawCapture, RequestRecord}

  @endpoint IxwayWeb.Endpoint

  setup do
    member = user!(true)
    neighbor = user!(false)
    ids = seed_corpus(DateTime.utc_now(), %{alpha: member.id, beta: neighbor.id})

    for project <- [alpha_project(), beta_project()] do
      Repo.insert!(%AccessGrant{user_id: member.id, project_id: project, role: "member"})
    end

    body =
      Jason.encode!(%{
        "messages" => [%{"role" => "user", "content" => "Chunked workspace content #{member.id}"}]
      })

    chunks = CaptureBody.chunks(body)
    hashes = Enum.map(chunks, &elem(&1, 0))
    {:ok, _} = CaptureBody.put_chunks(chunks, Date.utc_today())

    Repo.insert!(%RawCapture{
      gateway_request_id: ids.requests.r1,
      method: "POST",
      path: "/v1/messages",
      request_body: nil,
      request_chunks: hashes,
      request_bytes: byte_size(body),
      request_sha256: :crypto.hash(:sha256, body),
      inserted_at: DateTime.utc_now()
    })

    user_ids = [member.id, neighbor.id]

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        Repo.delete_all(from g in AccessGrant, where: g.user_id in ^user_ids)
        Ixway.QueryCase.purge()

        Repo.delete_all(
          from c in "capture_chunks", where: c.hash in type(^hashes, {:array, :binary})
        )

        Repo.delete_all(from u in User, where: u.id in ^user_ids)
      after
        Sandbox.checkin(Repo)
      end
    end)

    %{
      member: member,
      neighbor: neighbor,
      ids: ids,
      body: body,
      conn: log_in_user(build_conn(), member)
    }
  end

  test "committed model activity shows known spend and unpriced requests without a neighbor's usage",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/workspace")

    assert has_element?(view, "#workspace-activity", "Activity from your personal keys")
    assert has_element?(view, "#workspace-request-count [aria-label='4']")
    assert has_element?(view, "#workspace-model-count [aria-label='2']")
    assert has_element?(view, "#workspace-known-spend", "$4.50")
    assert has_element?(view, "#workspace-known-spend", "+1")
    assert has_element?(view, "#workspace-models", "opus")
    assert has_element?(view, "#workspace-models", "haiku")

    assert Enum.any?(
             IxwayWeb.GridHelpers.page_rows(view, "workspace-models"),
             &(&1["unpriced_cost_usd"] == "1")
           )

    refute has_element?(view, "#workspace-models", "$10.00")

    view |> form("#workspace-project", project_id: beta_project()) |> render_change()
    assert has_element?(view, "#workspace-activity", "No activity in this window")
    assert has_element?(view, "#workspace-request-count [aria-label='0']")
    assert has_element?(view, "#workspace-known-spend", "—")
    refute has_element?(view, "#workspace-known-spend", "$0.00")
    refute has_element?(view, "#workspace-models")

    alpha = alpha_project()
    Repo.update_all(from(r in RequestRecord, where: r.project_id == ^alpha), set: [cost_usd: nil])
    view |> form("#workspace-project", project_id: alpha) |> render_change()

    assert has_element?(view, "#workspace-known-spend", "UNPRICED")
    assert has_element?(view, "#workspace-known-spend [title*='4 unpriced']")

    assert Enum.all?(
             IxwayWeb.GridHelpers.page_rows(view, "workspace-models"),
             &(&1["spend"] == "UNPRICED")
           )

    refute has_element?(view, "#workspace-known-spend", "$0.00")
    refute has_element?(view, "#workspace-models", "$0.00")
  end

  test "authorized chunked request content has a copy control and foreign details are denied",
       ctx do
    assert is_nil(Repo.get_by!(RawCapture, gateway_request_id: ctx.ids.requests.r1).request_body)
    path = "/workspace/requests/#{ctx.ids.requests.r1}"
    {:ok, view, _html} = live(ctx.conn, path)

    assert has_element?(view, "#workspace-request", ctx.ids.requests.r1)
    assert_no_page_diff(view)
    assert has_element?(view, "#workspace-request-content summary", "Request content")
    assert has_element?(view, "#workspace-request-body-value", "Chunked workspace content")
    assert has_element?(view, "#workspace-request-body-copy[aria-label='Copy request content']")

    foreign = get(ctx.conn, "/workspace/requests/#{ctx.ids.requests.r5}")
    assert redirected_to(foreign) == "/workspace"
    refute foreign.resp_body =~ "Chunked workspace content"

    Repo.update!(
      Ecto.Changeset.change(ctx.member,
        self_content: false,
        access_version: ctx.member.access_version + 1
      )
    )

    Access.notify_all()
    assert_redirect(view, "/me")

    {:ok, without_content, _html} = live(ctx.conn, path)
    assert has_element?(without_content, "#workspace-request", ctx.ids.requests.r1)
    refute has_element?(without_content, "#workspace-request-content")

    assert has_element?(
             without_content,
             "#workspace-request",
             "Content is unavailable or outside your access"
           )
  end

  defp user!(self_content) do
    Repo.insert!(%User{
      email: "workspace-reader-#{Ecto.UUID.generate()}@example.com",
      role: "member",
      status: "active",
      self_content: self_content,
      confirmed_at: DateTime.utc_now(:second)
    })
    |> authenticated_fixture()
  end
end
