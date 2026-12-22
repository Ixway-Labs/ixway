defmodule Ixway.MyUsageFixtures do
  @moduledoc """
  People with traffic of their own in one project, for the Personal tests.

  Every person gets a personal key, four replay requests on it (derived into
  one session, through `Ixway.EfficiencyFixtures`), a price and model on those
  requests, and one commit output on the first. A `:shared` person is the
  deployment's own key: traffic nobody owns personally.
  """
  import Ecto.Query
  import Ixway.AccountsFixtures

  alias Ixway.{Access, EfficiencyFixtures, Execution, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Observe.{Message, Output, RequestRecord}

  @doc "A project for the people below."
  def project do
    {:ok, project} =
      Execution.create_project(%{
        name: "Mine",
        slug: "mine-#{System.unique_integer([:positive])}"
      })

    project
  end

  @doc """
  A person with traffic. Options: `:role` (`"member"` by default, or
  `"owner"`), `:model` and `:cost` per request.
  """
  def person(project, opts \\ []) do
    role = Keyword.get(opts, :role, "member")
    model = Keyword.get(opts, :model, "claude-sonnet-4-5")
    cost = Keyword.get(opts, :cost, "0.50")

    user =
      if role == "owner",
        do: user_fixture(%{role: "owner", people_read: true, content_read: true}),
        else: user_fixture(%{role: "member", people_read: false, content_read: false})

    if role != "owner",
      do: Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})

    scope = Access.scope(user)
    fixture = EfficiencyFixtures.seed(project: project, caller: scope)
    fixture |> traffic(model, cost) |> Map.merge(%{user: user, scope: scope})
  end

  @doc "Traffic on the deployment's own (system) key, which no one owns personally."
  def shared(project, opts \\ []) do
    fixture = EfficiencyFixtures.seed(project: project)

    %{fixture: fixture}
    |> Map.merge(traffic(fixture, Keyword.get(opts, :model, "shared-model"), "9.00"))
  end

  defp traffic(fixture, model, cost) do
    Repo.update_all(
      from(r in RequestRecord, where: r.id in ^fixture.ids),
      set: [resolved_model: model, cost_usd: Decimal.new(cost), unpriced: false]
    )

    first = hd(fixture.ids)
    session_id = Repo.get!(RequestRecord, first).derived_session_id
    output(fixture, first, session_id)

    %{fixture: fixture, ids: fixture.ids, session_id: session_id, model: model}
  end

  defp output(fixture, request_id, session_id) do
    turn =
      Repo.one(
        from m in Message, where: m.first_request_id == ^request_id, limit: 1, select: m.id
      )

    Repo.insert!(%Output{
      id: Ecto.UUID.generate(),
      project_id: fixture.project.id,
      session_id: session_id,
      turn_id: turn,
      kind: "commit",
      locator_kind: "sha",
      locator: String.slice(Ecto.UUID.generate(), 0, 7),
      provenance: "result",
      confidence: "exact",
      observed_at: DateTime.utc_now()
    })
  end
end
