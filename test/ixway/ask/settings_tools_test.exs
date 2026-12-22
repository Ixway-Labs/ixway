defmodule Ixway.Ask.SettingsToolsTest do
  @moduledoc """
  The settings tools in the loop: offered by the areas the asker may open,
  bounded apart from the data budget, grounding an answer as data, and — for
  a Configure-only question — the only tools there are.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Ask.{Loop, Prompt, Tools}
  alias Ixway.AskStubBackend
  alias Ixway.Query.Scope
  alias Lemieux.Providers.Scripted

  @query %{"from" => "projects", "aggregate" => [%{"count" => true}]}
  @pricing %{"keys" => ["pricing.tariffs", "gateway.topology"]}

  defp run(script, opts) do
    provider = AskStubBackend.provider(script)

    config = %{
      model: "ask-stub-model",
      backend_id: "stub",
      include_content: false,
      mode: Keyword.get(opts, :mode, :tools),
      limits: %{max_cost_usd: 5.0, max_tool_calls: 8, max_iterations: 12, result_row_cap: 200}
    }

    outcome =
      Loop.run(Keyword.get(opts, :question, "What is pricing set to?"),
        config: config,
        provider: provider,
        scope: Keyword.get(opts, :scope, Scope.universal()),
        toolset: Keyword.get(opts, :toolset, :full),
        configure_areas: Keyword.get(opts, :configure_areas, []),
        record: false
      )

    {outcome, Scripted.requests(provider)}
  end

  defp tool_names(request), do: Enum.map(request.tools, &Lemieux.Tool.name/1)

  test "the settings tools are offered by the areas, and a Configure question gets nothing else" do
    names = &Enum.map(Tools.definitions(&1), fn definition -> definition["name"] end)

    refute "setup_status" in names.(configure_areas: ["setup", "pricing"])
    assert "setup_status" in names.(configure_areas: ["setup", "instance"])
    refute "get_settings" in names.([])
    assert "get_settings" in names.(configure_areas: ["pricing"])
    refute "get_routing_policy" in names.(configure_areas: ["pricing"])
    assert "get_routing_policy" in names.(configure_areas: ["routing"])

    assert names.(toolset: :configure, configure_areas: ["pricing"]) ==
             ~w(read_docs get_settings)

    assert names.(toolset: :configure, configure_areas: ["routing"], context: true) ==
             ~w(read_docs get_settings get_routing_policy page_context)
  end

  test "a settings read grounds the answer as data and spends nothing from the data budget" do
    {result, [first | _]} =
      run(
        [
          {:tool_call, "get_settings", @pricing},
          {:tool_call, "run_query", %{"query" => @query}},
          {:text, ["Tariffs are unset (setting:pricing.tariffs)."]}
        ],
        configure_areas: ["pricing"]
      )

    assert result.outcome == "answered"
    assert result.grounding == :data
    assert first.system =~ "Current values come from get_settings, never from the docs"

    assert [%{ok: true, keys: ["pricing.tariffs"], row_count: 1}] =
             Enum.filter(result.tool_calls, &(&1.name == "get_settings"))

    assert [%{ok: true}] = Enum.filter(result.tool_calls, &(&1.name == "run_query"))
  end

  test "an operator can ground a setup question in the authorized checklist" do
    owner = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})

    {result, [first | _]} =
      run([{:tool_call, "setup_status", %{}}, {:text, ["Review the mail readiness row."]}],
        scope: Scope.for_user(owner),
        configure_areas: ["setup", "instance"],
        question: "What is missing from setup?",
        toolset: :configure
      )

    assert "setup_status" in tool_names(first)
    assert result.outcome == "answered"
    assert result.grounding == :data
    assert [%{name: "setup_status", ok: true, row_count: 1}] = result.tool_calls
  end

  test "settings reads have their own cap of six" do
    {result, _} =
      run(
        [
          {:tool_calls, for(_ <- 1..7, do: {"get_settings", @pricing})},
          {:text, ["Unset."]}
        ],
        configure_areas: ["pricing"]
      )

    reads = Enum.filter(result.tool_calls, &(&1.name == "get_settings"))
    assert Enum.count(reads, & &1.ok) == 6
    assert [%{ok: false, error: error}] = Enum.reject(reads, & &1.ok)
    assert error =~ "settings read limit"
  end

  test "a Configure-only question is offered no data tool and cannot run one" do
    {result, [first | _]} =
      run(
        [
          {:tool_call, "run_query", %{"query" => @query}},
          {:tool_call, "get_settings", @pricing},
          {:text, ["Tariffs are unset."]}
        ],
        toolset: :configure,
        configure_areas: ["pricing"],
        mode: :auto
      )

    assert tool_names(first) == ~w(read_docs get_settings)

    assert first.system ==
             Prompt.system(%{}, first_now(first), toolset: :configure, routing: false)

    refute first.system =~ "run_query"

    assert [%{ok: false}] = Enum.filter(result.tool_calls, &(&1.name == "run_query"))
    assert result.results == %{}
    assert result.outcome == "answered"
  end

  test "a Configure-only question never falls back to the single-query rung" do
    {result, requests} =
      run([{:text, ["A guess."]}, {:text, ["Another guess."]}],
        toolset: :configure,
        configure_areas: ["pricing"],
        mode: :single_query
      )

    assert result.outcome == "ungrounded"
    refute Enum.any?(result.tool_calls, &(&1.name == "single_query"))
    assert Enum.all?(requests, &(tool_names(&1) == ~w(read_docs get_settings)))
  end

  # The prompt carries the clock to the minute; read it back from the request.
  defp first_now(request) do
    [_, stamp] = Regex.run(~r/The time now is (\S+) \(UTC\)/, request.system)
    {:ok, now, 0} = DateTime.from_iso8601(String.replace(stamp, "Z", ":00Z"))
    now
  end
end
