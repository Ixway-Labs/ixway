defmodule Ixway.Repo.Migrations.CreateOutputs do
  use Ecto.Migration

  # Outputs (ADR-0067): one durable row per concrete thing a session
  # produced — a commit, a pull request, a merge, a file, a deployment —
  # derived at accretion from `tool_calls` and the content in hand,
  # independent of the extraction backend.
  #
  # Row pointers (`agent_id`, `turn_id`, `tool_call_id`) nilify when a
  # session's thread is reset; the durable anchor is `(session_id,
  # tool_use_id)`, which `Ixway.Observe.Outputs.derive/2` re-points on the
  # next derive. `output_attributions` carries the same anchor per role so
  # "committed in turn 12, pushed in 14, PR opened in 15" is rows.

  @kinds ~w(commit pull_request merge tag release file document deployment message ticket page data_change)
  @locator_kinds ~w(sha url path key command)
  @provenances ~w(result input client llm resolved)
  @confidences ~w(exact inferred reported)
  @roles ~w(produced amended pushed opened merged edited)

  def change do
    create table(:outputs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict), null: false
      add :session_id, references(:sessions, type: :uuid, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, type: :uuid, on_delete: :nilify_all)
      add :turn_id, references(:messages, type: :uuid, on_delete: :nilify_all)
      add :tool_call_id, references(:tool_calls, type: :uuid, on_delete: :nilify_all)
      add :tool_use_id, :text
      add :kind, :text, null: false
      add :locator_kind, :text, null: false
      add :locator, :text, null: false
      add :repository, :text
      add :workspace, :text
      add :branch, :text
      add :title, :text
      add :provenance, :text, null: false
      add :confidence, :text, null: false
      add :evidence, :map, null: false, default: %{}
      add :observed_at, :utc_datetime_usec
      add :resolution, :map
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:outputs, :outputs_kind_check, check: "kind IN (#{quoted(@kinds)})")

    create constraint(:outputs, :outputs_locator_kind_check,
             check: "locator_kind IN (#{quoted(@locator_kinds)})"
           )

    create constraint(:outputs, :outputs_provenance_check,
             check: "provenance IN (#{quoted(@provenances)})"
           )

    create constraint(:outputs, :outputs_confidence_check,
             check: "confidence IN (#{quoted(@confidences)})"
           )

    # A sha seen in thirty-nine byte-identical turns is one output. A path
    # is only unique within its checkout — `lib/app.ex` exists in every
    # repository — so the path index carries the workspace too.
    create unique_index(:outputs, [:project_id, :kind, :locator],
             where: "locator_kind IN ('sha', 'url', 'key')",
             name: :outputs_locator_index
           )

    create unique_index(:outputs, [:project_id, :kind, "coalesce(workspace, '')", :locator],
             where: "locator_kind = 'path'",
             name: :outputs_path_locator_index
           )

    # A command-only locator (a `git commit -q` whose result carried no sha)
    # is one row per producing call, so a re-derive finds it rather than
    # minting a twin.
    create unique_index(:outputs, [:session_id, :tool_use_id, :kind],
             where: "locator_kind = 'command'",
             name: :outputs_command_locator_index
           )

    create index(:outputs, [:session_id, :tool_use_id])
    create index(:outputs, [:agent_id])
    create index(:outputs, [:turn_id])
    create index(:outputs, [:tool_call_id])
    create index(:outputs, [:kind])
    create index(:outputs, [:repository])
    create index(:outputs, [:observed_at])

    create table(:output_attributions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :output_id, references(:outputs, type: :uuid, on_delete: :delete_all), null: false
      add :session_id, references(:sessions, type: :uuid, on_delete: :delete_all), null: false
      add :tool_use_id, :text, null: false
      add :turn_id, references(:messages, type: :uuid, on_delete: :nilify_all)
      add :tool_call_id, references(:tool_calls, type: :uuid, on_delete: :nilify_all)
      add :role, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create constraint(:output_attributions, :output_attributions_role_check,
             check: "role IN (#{quoted(@roles)})"
           )

    create unique_index(:output_attributions, [:output_id, :session_id, :tool_use_id, :role])
    create index(:output_attributions, [:session_id, :tool_use_id])
    create index(:output_attributions, [:turn_id])
    create index(:output_attributions, [:tool_call_id])

    # The label's view points at the durable output; written by the labeler,
    # nullable and nilifying.
    alter table(:work_products) do
      add :output_id, references(:outputs, type: :uuid, on_delete: :nilify_all)
    end

    create index(:work_products, [:output_id])
  end

  defp quoted(values), do: Enum.map_join(values, ", ", &"'#{&1}'")
end
