defmodule Ixway.Agents.SessionTest do
  @moduledoc """
  The host seam's own guarantees (ADR-0108 decisions 5 and 6), asserted
  against a real Lemieux session rather than against the options list. Each
  of these holds because `Ixway.Agents.run/2` states a setting the library
  also has an opinion about, so each fails if that statement is dropped.
  """
  use ExUnit.Case, async: false

  alias Ixway.AgentProbeTool
  alias Ixway.Agents
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tool.Descriptor

  defmodule RefusingStore do
    @moduledoc false
    @behaviour Lemieux.Store

    @impl true
    def append(owner, _id, _entries) do
      send(owner, :caller_store_used)
      :ok
    end

    @impl true
    def read(_owner, _id), do: {:error, :not_found}

    @impl true
    def list_sessions(_owner), do: {:ok, []}
  end

  defmodule NeverStops do
    @moduledoc false
    @behaviour Lemieux.Session.Guard

    @impl true
    def decide(_state, _view), do: :continue
  end

  defp probe(tool \\ %AgentProbeTool{}, runtime \\ %{}) do
    Descriptor.new(
      tool,
      runtime: Map.merge(%{"concurrency" => %{"class" => "exclusive"}}, runtime)
    )
  end

  test "a transient provider failure belongs to the caller, not to an in-session retry" do
    provider = Scripted.new([Scripted.http_error(503), Scripted.complete("second attempt")])
    {:ok, observed} = Agent.start_link(fn -> nil end)
    started = System.monotonic_time(:millisecond)

    assert {:ok, %{reason: :error}} =
             Agents.run("hello",
               provider: provider,
               model: "test",
               emit: fn
                 {:error, reason} -> Agent.update(observed, fn _ -> reason end)
                 _other -> :ok
               end
             )

    # One attempt, no backoff, and the provider's own failure — not the
    # request budget's refusal of a second attempt it never asked for.
    assert length(Scripted.requests(provider)) == 1
    assert System.monotonic_time(:millisecond) - started < 1_000
    assert %ReqLLM.Error.API.Request{status: 503} = Agent.get(observed, & &1)
  end

  test "a caller cannot take over the storage, subscription or supervision of its session" do
    provider = Scripted.new([Scripted.complete("ok")])

    assert {:ok, snapshot} =
             Agents.run("hello",
               provider: provider,
               model: "test",
               timeout_ms: 5_000,
               store: {RefusingStore, self()},
               subscriber: spawn(fn -> Process.sleep(:infinity) end),
               supervisor: :ixway_agents_session_test_no_such_supervisor
             )

    # Reaching a snapshot at all settles two of the three: a session started
    # under a name nothing is registered under would have exited, and one
    # that published to somebody else's subscriber would have timed out.
    assert Agents.text(snapshot) == "ok"
    refute_received :caller_store_used
  end

  test "the session's tools have no filesystem or command authority" do
    provider = Scripted.new([Scripted.tool_call("1", "probe", %{}), Scripted.complete("done")])

    assert {:ok, snapshot} =
             Agents.run("hello",
               provider: provider,
               model: "test",
               host_tools: [probe()],
               max_turns: 3,
               max_requests: 3,
               timeout_ms: 5_000
             )

    assert [result] = Enum.filter(snapshot.entries, &(&1.type == :tool_result))
    refute result.payload["error"]

    # The tool reached its environment through `Lemieux.Environment.from_context/1`,
    # which raises rather than falling back to the launching machine — so a
    # successful call is itself half the assertion.
    assert Jason.decode!(result.payload["output"]) == %{
             "read_file" => "{:error, :not_found}",
             "list_dir" => "{:error, :not_found}",
             "write_file" => "{:error, :forbidden}",
             "run" => "{:error, :forbidden}"
           }
  end

  test "a caller's guard cannot spend more turns than the host allowed" do
    provider = Scripted.new(List.duplicate(Scripted.tool_call("1", "probe", %{}), 6))

    assert {:ok, %{reason: :max_turns}} =
             Agents.run("hello",
               provider: provider,
               model: "test",
               host_tools: [probe()],
               max_turns: 2,
               max_requests: 10,
               guard: NeverStops,
               timeout_ms: 5_000
             )

    assert length(Scripted.requests(provider)) == 2
  end

  test "the host's output ceiling cuts a tool result that declared a larger one" do
    tool = %AgentProbeTool{output: String.duplicate("x", 200_000)}
    provider = Scripted.new([Scripted.tool_call("1", "probe", %{}), Scripted.complete("done")])

    assert {:ok, snapshot} =
             Agents.run("hello",
               provider: provider,
               model: "test",
               host_tools: [probe(tool, %{"max_output_bytes" => 500_000})],
               max_turns: 3,
               max_requests: 3,
               timeout_ms: 5_000
             )

    # Cut to the host's 65,536 and not to the 500,000 the descriptor asked
    # for: what survives is that many bytes of the answer, plus the note
    # Lemieux writes where the rest was.
    assert [result] = Enum.filter(snapshot.entries, &(&1.type == :tool_result))
    assert [head, tail] = String.split(result.payload["output"], ~r/\n\n….*…\n\n/s)
    assert byte_size(head) + byte_size(tail) == 65_536
  end
end
