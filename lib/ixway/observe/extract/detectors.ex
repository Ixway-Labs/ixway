defmodule Ixway.Observe.Extract.Detectors do
  @moduledoc """
  The L0 work-product detectors (ADR-0030): a registry of per-tool extractors
  over one turn's accreted messages, emitting the candidates the labeling
  layer reconciles against. Detector hits are **authoritative for
  existence** — the LLM may title and describe a commit, never invent one —
  and `detect/1` is a pure function of the same message list `Digest.build/2`
  consumes, so candidates fold into the digest bytes and the memo key covers
  detector output: a detector change is a re-label, never silent drift.

  Open-list discipline, same as the wire format: tools without a registered
  extractor contribute nothing and break nothing. Every extractor demands a
  *successful* call — a result present and not errored — because a failed
  `git commit` produced no commit. Evidence comes from content in hand
  (commit lines parsed from the tool output, paths from tool inputs), never
  from row ids; the one row-shaped field, `tool_use_id`, is the wire id, and
  `attach_tool_call_ids/2` resolves it to `tool_calls` rows at label time.

  What is detectable is bounded by what the traffic shows: `data_change` and
  `message_sent` have no extractor yet — they arrive with traffic that
  exercises them, not from guessed name patterns that would fire wrongly.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract.Digest
  alias Ixway.Observe.{Message, ToolCall, ToolShape}
  alias Ixway.Repo

  @title_cap 120
  @command_cap 200
  @answer_floor_chars 200

  # `[branch abc1234] subject` — also `[detached HEAD …]`, `[main (root-commit) …]`.
  @commit_line ~r/^\[.+? ([0-9a-f]{7,40})\] (.+)$/m
  @git_commit ~r/\bgit(\s+-\S+)*\s+commit\b/

  # `gh pr create` prints the PR's URL as its result — the one locator the
  # producer states outright. The same shapes `Ixway.Observe.Outputs.Parsers`
  # reads, so the candidate and the output agree on the URL by construction.
  @gh_pr_create ~r/\bgh pr create\b/
  @pr_url ~r/https?:\/\/[\w.-]+\/[\w.-]+\/[\w.-]+\/(?:pull|merge_requests)\/\d+/
  @cli_title ~r/(?:--title|-t)\s+(?:"([^"]*)"|'([^']*)'|(\S+))/

  @test_runners [
    ~r/\bmix test\b/,
    ~r/\bpytest\b/,
    ~r/\b(npm|yarn|pnpm) (run )?test\b/,
    ~r/\bgo test\b/,
    ~r/\bcargo test\b/,
    ~r/\brspec\b/,
    ~r/\bjest\b/,
    ~r/\bvitest\b/
  ]

  @deploy_commands [
    ~r/\bfly deploy\b/,
    ~r/\bkubectl apply\b/,
    ~r/\bterraform apply\b/,
    ~r/\bhelm (install|upgrade)\b/,
    ~r/\bdocker push\b/,
    ~r/\b(npm|cargo|yarn) publish\b/,
    ~r/\bmix hex\.publish\b/,
    ~r/\bgem push\b/,
    ~r/\bgh release create\b/,
    ~r/\bwrangler deploy\b/
  ]

  @config_extensions ~w(.toml .yaml .yml .ini .conf)

  @typedoc """
  One detector hit: the kind is authoritative, refs are the evidence,
  `tool_use_id` is the wire id of the producing call (nil for aggregates).
  """
  @type candidate :: %{
          required(:kind) => String.t(),
          required(:title) => String.t() | nil,
          required(:refs) => map(),
          required(:tool_use_id) => String.t() | nil,
          optional(:tool_call_id) => Ecto.UUID.t() | nil
        }

  @doc """
  Runs every registered extractor over one turn's messages (the
  `Digest.load_turn/1` shape). Deterministic: per-call candidates in call
  order, then the aggregates, then the answer.
  """
  @spec detect(messages :: [Digest.message()]) :: [candidate()]
  def detect(messages) do
    calls =
      messages
      |> ToolShape.completed_calls()
      |> Enum.map(&%{&1 | error?: &1.error? or ToolShape.failed?(&1)})

    Enum.flat_map(calls, &call_candidates/1) ++
      file_change_candidates(calls) ++
      test_run_candidates(calls) ++
      answer_candidates(messages)
  end

  @doc """
  Resolves each candidate's wire `tool_use_id` to the `tool_calls` row inside
  the given turn, putting `tool_call_id` (nil when there is none to resolve).
  The row id is looked up at label time and never stored in digest bytes —
  reingest re-mints it.
  """
  @spec attach_tool_call_ids(candidates :: [candidate()], turn_id :: Ecto.UUID.t()) ::
          [candidate()]
  def attach_tool_call_ids(candidates, turn_id) do
    ids =
      Repo.all(
        from(tc in ToolCall,
          join: m in Message,
          on: m.id == tc.use_message_id,
          where: m.turn_id == ^turn_id,
          select: {tc.tool_use_id, type(tc.id, Ecto.UUID)}
        )
      )
      |> Map.new()

    Enum.map(candidates, fn candidate ->
      Map.put(candidate, :tool_call_id, ids[candidate.tool_use_id])
    end)
  end

  # -- per-call extractors ----------------------------------------------------

  defp call_candidates(%{error?: true}), do: []

  defp call_candidates(%{name: "Artifact"} = call) do
    path = string_or_nil(call.input["file_path"])

    [
      %{
        kind: "artifact",
        title: string_or_nil(call.input["title"]),
        refs: if(path, do: %{"path" => path}, else: %{}),
        tool_use_id: call.tool_use_id
      }
    ]
  end

  defp call_candidates(call) do
    command = ToolShape.command(call)

    if is_nil(command) or is_nil(ToolShape.output(call)) do
      []
    else
      (commit_candidates(call, command) ++
         pull_request_candidates(call, command) ++ deploy_candidates(call, command))
      |> attested(call)
    end
  end

  # A code-mode program that did not print its command's success stands only
  # on the sha or URL its result names, never on its command alone.
  defp attested(candidates, call) do
    if ToolShape.printed_only?(call),
      do:
        Enum.filter(candidates, &(Map.has_key?(&1.refs, "sha") or Map.has_key?(&1.refs, "url"))),
      else: candidates
  end

  defp commit_candidates(call, command) do
    if command =~ @git_commit do
      commit_rows(Regex.scan(@commit_line, ToolShape.output(call)), call, command)
    else
      []
    end
  end

  # No parsable commit line in the output: the commit still happened (the
  # command matched and succeeded), so one untitled candidate anchored to the
  # command rather than none.
  defp commit_rows([], call, command) do
    [
      %{
        kind: "commit",
        title: nil,
        refs: %{"command" => clip(command, @command_cap)},
        tool_use_id: call.tool_use_id
      }
    ]
  end

  defp commit_rows(lines, call, _command) do
    for [_line, sha, subject] <- lines do
      %{
        kind: "commit",
        title: clip(subject, @title_cap),
        refs: %{"sha" => sha},
        tool_use_id: call.tool_use_id
      }
    end
  end

  # A successful `gh pr create` whose result carries the PR URL. Without a
  # URL in the result there is no candidate: a pull request the producer did
  # not name is not something a label may assert (ADR-0067).
  defp pull_request_candidates(call, command) do
    with true <- command =~ @gh_pr_create,
         [url] <- Regex.run(@pr_url, ToolShape.output(call)) do
      [
        %{
          kind: "pull_request",
          title: cli_title(command),
          refs: %{"url" => url},
          tool_use_id: call.tool_use_id
        }
      ]
    else
      _no_pr -> []
    end
  end

  defp cli_title(command) do
    case Regex.run(@cli_title, command) do
      nil ->
        nil

      [_all | groups] ->
        groups |> Enum.find(&(is_binary(&1) and &1 != "")) |> then(&(&1 && clip(&1, @title_cap)))
    end
  end

  defp deploy_candidates(call, command) do
    if Enum.any?(@deploy_commands, &(command =~ &1)) do
      [
        %{
          kind: "deployment",
          title: clip(command, @title_cap),
          refs: %{"command" => clip(command, @command_cap)},
          tool_use_id: call.tool_use_id
        }
      ]
    else
      []
    end
  end

  # -- aggregates -------------------------------------------------------------

  defp file_change_candidates(calls) do
    paths =
      for call <- calls,
          not call.error?,
          {path, _role} <- List.wrap(ToolShape.file(call)) do
        path
      end
      |> Enum.uniq()
      |> Enum.sort()

    {config, code} = Enum.split_with(paths, &config_path?/1)

    Enum.flat_map([{"code_change", code}, {"config_change", config}], fn
      {_kind, []} ->
        []

      {kind, paths} ->
        [%{kind: kind, title: paths_title(paths), refs: %{"paths" => paths}, tool_use_id: nil}]
    end)
  end

  defp config_path?(path) do
    "config" in Path.split(path) or
      Path.extname(path) in @config_extensions or
      String.starts_with?(Path.basename(path), ".env")
  end

  defp paths_title([path]), do: clip(path, @title_cap)
  defp paths_title(paths), do: "#{length(paths)} files"

  defp test_run_candidates(calls) do
    runs =
      for call <- calls,
          not is_nil(ToolShape.command(call)),
          known_outcome?(call),
          command = command_of(call),
          Enum.any?(@test_runners, &(command =~ &1)) do
        call
      end

    case List.last(runs) do
      nil ->
        []

      last ->
        [
          %{
            kind: "test_run",
            title: clip(command_of(last), @title_cap),
            refs: %{
              "command" => clip(command_of(last), @command_cap),
              "outcome" => if(last.error?, do: "failed", else: "passed"),
              "runs" => length(runs)
            },
            tool_use_id: nil
          }
        ]
    end
  end

  # -- answer -----------------------------------------------------------------

  defp answer_candidates(messages) do
    blocks = Enum.flat_map(messages, & &1.blocks)
    final = final_text(messages)

    if Enum.any?(blocks, &(&1["type"] == "tool_use")) or
         String.length(final) < @answer_floor_chars do
      []
    else
      title = final |> String.split("\n", parts: 2) |> hd() |> clip(@title_cap)
      [%{kind: "answer", title: title, refs: %{}, tool_use_id: nil}]
    end
  end

  defp final_text(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value("", &assistant_text/1)
  end

  defp assistant_text(%{role: "assistant", blocks: blocks}) do
    case for %{"type" => "text", "text" => text} <- blocks, do: text do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end

  defp assistant_text(_message), do: nil

  # -- helpers ----------------------------------------------------------------

  defp command_of(call), do: ToolShape.command(call) || ""

  # A code-mode run that neither failed nor printed its command's success
  # says neither "passed" nor "failed".
  defp known_outcome?(call),
    do: call.error? or (not ToolShape.printed_only?(call) and ToolShape.output(call) != nil)

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  defp clip(text, cap) do
    if String.length(text) <= cap, do: text, else: String.slice(text, 0, cap) <> "…"
  end
end
