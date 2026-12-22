defmodule Ixway.Observe.Extract.WorkTopicsMigrationTest do
  use Ixway.DataCase, async: false

  alias Ecto.Migration.Runner
  alias Ixway.Observe.Extract.{SessionDigest, SessionInsight, Taxonomy, TurnInsight}
  alias Ixway.Repo.Migrations.SeparateWorkTopicsFromProjects, as: Migration

  unless Code.ensure_loaded?(Migration),
    do:
      Code.require_file(
        Path.expand(
          "../../../../priv/repo/migrations/20261202120000_separate_work_topics_from_projects.exs",
          __DIR__
        )
      )

  @observed %{
    "name" => "ixway",
    "repository" => "github.com/team/ixway",
    "workspace" => "~/src/ixway",
    "source" => "observed"
  }

  @scratch %{
    "name" => "repo",
    "repository" => nil,
    "workspace" => "/private/tmp/claude-501/x/scratchpad/repo",
    "source" => "observed"
  }

  defp inferred(name),
    do: %{"name" => name, "repository" => nil, "workspace" => nil, "source" => "inferred"}

  # Labels as written before topics existed: the stored JSON, bypassing the
  # current changeset's normalization.
  defp turn!(contexts) do
    insight =
      Repo.insert!(
        TurnInsight.changeset(%TurnInsight{}, %{
          digest_hash: :crypto.hash(:sha256, Ecto.UUID.generate()),
          summary: "work",
          activity: hd(Taxonomy.activity_names()),
          domain: hd(Taxonomy.domain_names()),
          model_id: "m",
          backend_id: "b"
        })
      )

    Repo.update_all(from(i in TurnInsight, where: i.id == ^insight.id),
      set: [work_context: %{"contexts" => contexts}]
    )

    insight.id
  end

  defp session!(contexts) do
    insight =
      Repo.insert!(
        SessionInsight.changeset(%SessionInsight{}, %{
          session_key_hash: :crypto.hash(:sha256, Ecto.UUID.generate()),
          purpose: "plan",
          primary_activity: hd(Taxonomy.activity_names()),
          primary_domain: hd(Taxonomy.domain_names()),
          archetype: "focused_task",
          outcome: "partial",
          model_id: "m",
          backend_id: "b",
          digest_version: SessionDigest.version()
        })
      )

    Repo.update_all(from(i in SessionInsight, where: i.id == ^insight.id),
      set: [work_context: %{"contexts" => contexts}]
    )

    insight.id
  end

  test "inferred names become topics and evidence stays, without touching other labels" do
    guessed = turn!([inferred("OpenRouter"), inferred("Bifrost"), inferred("OpenRouter")])
    mixed = turn!([@observed, @scratch])
    evidence = turn!([@observed])
    many = turn!(Enum.map(~w(a b c d e f g), &inferred/1))
    summary = session!([inferred("Baselining plan"), @observed])

    untouched = Repo.get!(TurnInsight, evidence).updated_at

    Runner.run(Repo, Repo.config(), 20_261_202_120_000, Migration, :forward, :up, :up, log: false)

    assert %{topics: ["Bifrost", "OpenRouter"], work_context: %{"contexts" => []}} =
             Repo.get!(TurnInsight, guessed)

    assert %{topics: [], work_context: %{"contexts" => [@observed]}} =
             Repo.get!(TurnInsight, mixed)

    assert %{topics: [], work_context: %{"contexts" => [@observed]}, updated_at: ^untouched} =
             Repo.get!(TurnInsight, evidence)

    assert Repo.get!(TurnInsight, many).topics == ~w(a b c d e)

    assert %{topics: ["Baselining plan"], work_context: %{"contexts" => [@observed]}} =
             Repo.get!(SessionInsight, summary)
  end
end
