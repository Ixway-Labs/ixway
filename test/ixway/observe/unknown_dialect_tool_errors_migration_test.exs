defmodule Ixway.Observe.UnknownDialectToolErrorsMigrationTest do
  use Ixway.DataCase, async: false

  alias Ecto.Migration.Runner
  alias Ixway.{Access, AccountsFixtures, EfficiencyFixtures}
  alias Ixway.Observe.ToolCall
  alias Ixway.Repo.Migrations.UnknownDialectToolErrors, as: Migration

  unless Code.ensure_loaded?(Migration),
    do:
      Code.require_file(
        Path.expand(
          "../../../priv/repo/migrations/20261109140000_unknown_dialect_tool_errors.exs",
          __DIR__
        )
      )

  setup do
    %{caller: Access.scope(AccountsFixtures.user_fixture(%{role: "owner"}))}
  end

  defp responses(caller, outputs) do
    EfficiencyFixtures.seed_responses(
      caller: caller,
      requests: 1,
      items: fn _i ->
        Enum.flat_map(Enum.with_index(outputs, 1), fn {output, n} ->
          [
            %{
              "type" => "function_call",
              "call_id" => "call-#{n}",
              "name" => "shell",
              "arguments" => ~s({"command":["make","#{n}"]})
            },
            %{"type" => "function_call_output", "call_id" => "call-#{n}", "output" => output}
          ]
        end)
      end
    )
  end

  defp states,
    do:
      Repo.all(
        from t in ToolCall,
          join: c in "content_blocks",
          on: c.hash == t.result_block_hash,
          order_by: [t.tool_name, t.tool_use_id],
          select: {t.tool_name, t.tool_use_id, t.is_error, c.tool_is_error}
      )

  test "a dialect-less false becomes unknown unless the output says otherwise", %{caller: caller} do
    responses(caller, [
      "Exit code: 2\nWall time: 0.1 seconds\nOutput:\nfail\n",
      "Exit code: 0\nWall time: 0.1 seconds\nOutput:\nok\n",
      "sample contents",
      "Exit code: 1\nOutput:\nforgotten\n"
    ])

    EfficiencyFixtures.seed_attempts(
      caller: caller,
      attempts: [%{tool: "Bash", input: %{"command" => "ls"}, error: false, result: "ok"}]
    )

    # As recorded before ADR-0285: every result `false`, and one result's
    # content no longer retained.
    Repo.update_all(ToolCall, set: [is_error: false])
    Repo.update_all("content_blocks", set: [tool_is_error: false])

    Repo.update_all(
      from(c in "content_blocks",
        join: t in ToolCall,
        on: t.result_block_hash == c.hash,
        where: t.tool_use_id == "call-4"
      ),
      set: [content: nil, content_omitted: true]
    )

    migrate()

    assert [
             {"Bash", _, false, false},
             {"shell", "call-1", true, true},
             {"shell", "call-2", false, false},
             {"shell", "call-3", nil, nil},
             {"shell", "call-4", nil, nil}
           ] = states()

    # Rerunning finds nothing left to change.
    migrate()
    assert [{"Bash", _, false, false} | _] = states()
  end

  defp migrate,
    do:
      Runner.run(
        Repo,
        Repo.config(),
        20_261_109_140_000,
        Migration,
        :forward,
        :up,
        :up,
        log: false
      )
end
