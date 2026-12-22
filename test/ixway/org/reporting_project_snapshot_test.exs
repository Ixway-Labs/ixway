defmodule Ixway.Org.ReportingProjectSnapshotTest do
  use Ixway.DataCase, async: false

  alias Ecto.Migration.Runner
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, RequestRecord, Spend}
  alias Ixway.Org
  alias Ixway.Repo.Migrations.SnapshotReportingIdentityProjects, as: Migration

  unless Code.ensure_loaded?(Migration),
    do:
      Code.require_file(
        Path.expand(
          "../../../priv/repo/migrations/20260929000205_snapshot_reporting_identity_projects.exs",
          __DIR__
        )
      )

  test "legacy migration freezes proved projects and preserves all financial rows with unknown custody" do
    other =
      Repo.insert!(Project.changeset(%Project{}, %{slug: "snapshot-reporting", name: "Other"}))

    {:ok, proved, _} = Keys.create_key(%{name: "reporting-proved"})
    {:ok, mixed, _} = Keys.create_key(%{name: "reporting-mixed"})
    at = DateTime.utc_now() |> DateTime.add(-7200) |> DateTime.truncate(:second)
    bucket = at |> DateTime.to_unix() |> div(3600) |> Kernel.*(3600) |> DateTime.from_unix!()
    emit(proved, proved.project_id, at)
    emit(mixed, mixed.project_id, at)
    emit(mixed, other.id, at)
    Observe.sync()

    ledger =
      Repo.all(from r in RequestRecord, order_by: r.id, select: {r.id, r.row_hash, r.project_id})

    Repo.delete_all(from s in "spend_rollups", where: s.dimension == "identity")

    legacy = [
      {Spend.identity_value(proved.id, nil, "same-claim", nil), 1},
      {Spend.identity_value(mixed.id, nil, "same-claim", nil), 2},
      {Spend.identity_value(nil, nil, "missing-history", nil), 3}
    ]

    for {value, count} <- legacy do
      Repo.insert_all("spend_rollups", [
        %{
          bucket_start: bucket,
          dimension: "identity",
          dimension_value: value,
          requests: count,
          cost_usd: Decimal.new("7.25"),
          saving_rows: 1,
          saving_usd: Decimal.new("1.50")
        }
      ])
    end

    rerun_migration()

    rows =
      Repo.all(
        from s in "spend_rollups",
          where: s.dimension == "identity",
          select: {s.dimension_value, s.requests, s.cost_usd, s.saving_rows, s.saving_usd}
      )

    expected =
      for {value, count} <- legacy do
        project = if count == 1, do: proved.project_id, else: "unknown"
        {"v2:#{project}|#{value}", count, Decimal.new("7.25"), 1, Decimal.new("1.50")}
      end

    assert Enum.sort(rows) == Enum.sort(expected)

    assert Repo.all(
             from r in RequestRecord, order_by: r.id, select: {r.id, r.row_hash, r.project_id}
           ) == ledger

    assert_raise Ecto.MigrationError, ~r/Cannot downgrade/, fn -> Migration.down() end

    assert :unattributed ==
             Org.resolve(
               "v2:unknown|#{Spend.identity_value(mixed.id, nil, "same-claim", nil)}",
               Org.global_mapping()
             )
  end

  defp rerun_migration do
    Repo.query!("DROP FUNCTION ixway_reporting_identity(uuid, uuid, text, text, text)")

    Runner.run(
      Repo,
      Repo.config(),
      20_260_929_000_205,
      Migration,
      :forward,
      :up,
      :up,
      log: false
    )
  end

  defp emit(key, project, at) do
    Observe.emit(%Envelope{
      key: key,
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: "reporting-snapshot",
      resolved_model: "reporting-snapshot",
      usage_override: %{"input_tokens" => 1, "output_tokens" => 1},
      session: %{
        id: Ecto.UUID.generate(),
        source: "client_header",
        project_id: project,
        asserted_user: "same-claim"
      },
      request_body: ~s({"model":"reporting-snapshot","messages":[]}),
      egress_path: :passthrough
    })
  end
end
