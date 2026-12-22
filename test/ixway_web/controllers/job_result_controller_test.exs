defmodule IxwayWeb.JobResultControllerTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures
  import Ixway.BatchesFixtures
  alias Ixway.Batches.{Cipher, Item}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo

  setup do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    project = project_fixture("Results")
    user = user_fixture(%{role: "member", self_content: true})
    grant = grant_fixture(user, project, "member")
    batch = batch_fixture(personal_key_fixture(user, project), "Result-job")
    item = Repo.get_by!(Item, batch_id: batch.id)

    Repo.update!(
      Ecto.Changeset.change(item,
        state: "completed",
        result: Cipher.seal(%{"body" => "PRIVATE-RESULT"}, item.id <> ":result")
      )
    )

    %{
      user: user,
      project: project,
      grant: grant,
      path: "/me/jobs/#{batch.id}/results/#{item.custom_id}"
    }
  end

  test "own result reads need current custody and content; no result is cached", ctx do
    conn = log_in_user(ctx.conn, ctx.user)
    response = get(conn, ctx.path)
    assert json_response(response, 200)["data"]["result"]["body"] == "PRIVATE-RESULT"
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    Repo.update!(Ecto.Changeset.change(ctx.user, self_content: false))

    assert get(conn, ctx.path) |> json_response(404) == %{
             "error" => %{
               "type" => "not_found",
               "message" => "Result unavailable."
             }
           }

    Repo.update!(Ecto.Changeset.change(ctx.user, self_content: true))
    Repo.delete!(ctx.grant)

    assert get(conn, ctx.path) |> json_response(404) == %{
             "error" => %{
               "type" => "not_found",
               "message" => "Result unavailable."
             }
           }
  end

  test "finance content prohibition survives an old custody key and self-content bit", ctx do
    Repo.update!(Ecto.Changeset.change(ctx.user, role: "finance", self_content: true))
    response = get(log_in_user(ctx.conn, ctx.user), ctx.path)
    assert json_response(response, 404)["error"]["type"] == "not_found"
    refute response.resp_body =~ "PRIVATE-RESULT"
  end

  test "shared-project readers and operators do not inherit browser result custody", ctx do
    other = user_fixture(%{role: "member", self_content: true})
    grant_fixture(other, ctx.project, "member", %{content_read: true})
    operator = user_fixture(%{role: "operator", content_read: true})

    for user <- [other, operator] do
      response = get(log_in_user(ctx.conn, user), ctx.path)

      assert json_response(response, 404) == %{
               "error" => %{
                 "type" => "not_found",
                 "message" => "Result unavailable."
               }
             }

      refute response.resp_body =~ "PRIVATE-RESULT"
    end

    assert get(ctx.conn, ctx.path) |> redirected_to() == "/users/log-in"
  end
end
