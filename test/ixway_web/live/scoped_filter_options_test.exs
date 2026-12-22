defmodule IxwayWeb.ScopedFilterOptionsTest do
  use Ixway.DataCase, async: false
  import Ecto.Query
  alias Ixway.Observe.Extract.{LabeledTurn, TurnInsight, WorkContext}
  alias Ixway.Observe.{Ledger, RequestRecord}
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus
  alias IxwayWeb.OverviewShared
  alias Phoenix.LiveView.Socket

  @dims [:key, :model, :backend, :request_class, :org_unit, :principal, :work_repository]

  setup do
    corpus = WorkforceCorpus.seed()

    Repo.update_all(
      from(r in RequestRecord,
        where: r.account_uuid == "acct-bob" or r.virtual_key_id == ^corpus.keys.orphan.id
      ),
      set: [resolved_model: "foreign-model", backend_id: "foreign-backend"]
    )

    repository(corpus.turns.t1.id, "github.com/team/owned")
    repository(corpus.turns.t2.id, "github.com/team/owned")
    repository(corpus.turns.t3.id, "github.com/other/foreign")

    Repo.insert!(%TurnInsight{
      digest_hash: :crypto.hash(:sha256, "unanchored-repo"),
      summary: "Unanchored repository memo",
      activity: "explore",
      domain: "backend",
      model_id: "fixture",
      backend_id: "fixture",
      taxonomy_version: "v1",
      work_context: context("github.com/other/memo-only")
    })

    %{corpus: corpus}
  end

  test "shared-key counts include only granted requests and foreign traffic choices are absent",
       %{corpus: c} do
    selected = Filter.new(:requests) |> Filter.put({:model, :eq, "foreign-model"})
    socket = socket([c.platform.id], selected)
    withheld = OverviewShared.grant_options(socket)
    refute Map.has_key?(withheld.assigns.options, :key)
    refute Map.has_key?(withheld.assigns.options, :work_repository)
    assert withheld.assigns.counts == %{}

    scoped = OverviewShared.grant_read_options(withheld)
    assert scoped.assigns.counts.key == %{c.keys.shared.name => 2, c.keys.bot.name => 1}
    assert scoped.assigns.counts.model == %{"wf-model" => 3}
    assert scoped.assigns.counts.backend == %{"alpha" => 3}
    assert scoped.assigns.counts.request_class == %{"main" => 3}

    assert Enum.sort(scoped.assigns.options.key) ==
             Enum.sort([c.keys.shared.name, c.keys.bot.name])

    refute c.keys.orphan.name in scoped.assigns.options.key
    assert scoped.assigns.options.model == ["wf-model"]
    assert scoped.assigns.options.backend == ["alpha"]
    assert "github.com/team/owned" in scoped.assigns.options.work_repository

    assert {"__ixway_unknown_context__", "No repository"} in scoped.assigns.options.work_repository

    refute "github.com/other/foreign" in scoped.assigns.options.work_repository
    refute "github.com/other/memo-only" in scoped.assigns.options.work_repository
  end

  test "an empty grant has no traffic-derived choices or counts" do
    empty =
      socket([], Filter.new(:requests))
      |> OverviewShared.grant_options()
      |> OverviewShared.grant_read_options()

    assert empty.assigns.counts == %{key: %{}, model: %{}, backend: %{}, request_class: %{}}

    assert Enum.all?(
             [:key, :model, :backend, :request_class, :work_repository],
             &(empty.assigns.options[&1] == [])
           )
  end

  test "scoped ledger facets preserve population while normal facets retain their existing window-only behavior",
       %{corpus: c} do
    scoped = Filter.new(:requests) |> Filter.put({:org_unit, :eq, c.platform.id})

    assert Ledger.scoped_facet_counts(scoped, [:key]).key == %{
             c.keys.shared.name => 2,
             c.keys.bot.name => 1
           }

    assert Ledger.facet_counts(scoped, [:key]).key == %{
             c.keys.shared.name => 4,
             c.keys.bot.name => 1,
             c.keys.orphan.name => 1
           }

    assert Ledger.facet_counts(scoped, [:model]).model == %{"wf-model" => 5, "foreign-model" => 2}
    assert Ledger.scoped_facet_counts(scoped, [:user]) == %{}

    # Expanded grants contain both a parent and its child. A shared request
    # belongs to the population once, even when both units cover it.
    expanded =
      socket([c.engineering.id, c.platform.id], Filter.new(:requests))
      |> OverviewShared.grant_read_options()

    assert expanded.assigns.counts.key == %{c.keys.shared.name => 3, c.keys.bot.name => 1}
  end

  test "unrestricted readers keep their supplied options and counts unchanged" do
    socket = socket(nil, Filter.new(:requests))
    assert OverviewShared.grant_options(socket) == socket
    assert OverviewShared.grant_read_options(socket) == socket
  end

  defp socket(grant, filter) do
    %Socket{
      assigns: %{
        __changed__: %{},
        grant: grant,
        filter: filter,
        dims: @dims,
        counts: %{key: %{"foreign-key" => 999}},
        options: %{
          key: ["foreign-key"],
          model: ["foreign-model"],
          backend: ["foreign-backend"],
          request_class: ["foreign-class"],
          work_repository: ["github.com/other/foreign"],
          org_unit: [],
          principal: []
        }
      }
    }
  end

  defp context(repository),
    do:
      WorkContext.normalize(%{
        "contexts" => [%{"repository" => repository, "source" => "observed"}]
      })

  defp repository(turn_id, value) do
    id = Repo.one!(from t in LabeledTurn, where: t.turn_id == ^turn_id, select: t.turn_insight_id)

    Repo.get!(TurnInsight, id)
    |> Ecto.Changeset.change(work_context: context(value))
    |> Repo.update!()
  end
end
