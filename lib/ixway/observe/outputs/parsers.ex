defmodule Ixway.Observe.Outputs.Parsers do
  @moduledoc """
  The deterministic output parsers (ADR-0067): pure functions from one
  completed tool call — its input and its result text — to the locators it
  produced. No model, no row ids, no network; a locator is minted only from
  bytes the producing call itself carried, which is what lets
  `mix ixway.audit` verify an `exact` one against the result while content
  is retained.

  ## What each parser reads

  The result shapes are the ones real harness traffic produces:

  * **commit** — `git commit` in the command and one of three result shapes:
    the summary line `[branch sha] subject` (`exact`), the `sha subject` line
    a chained `git log --oneline -1` prints after `-q` (`inferred`), or the
    `old..new branch -> branch` line of a chained `git push` (`inferred`,
    plus a `pushed` attribution). A successful commit whose result carries
    none of these still happened; it anchors to the command.
  * **push** — `git push` without a commit attributes `pushed` to the sha the
    push line names, and every `To <remote>` line names the repository.
  * **pull_request** — `gh pr create`; the result is the PR URL (`exact`).
  * **merge** — `gh pr merge <url|number>`; the result carries nothing
    usable, so the locator is the URL when the command named one and the
    command otherwise, with the number kept for `Ixway.Observe.Outputs` to
    resolve against the session's repository.
  * **file** — `Write`/`Edit`/`MultiEdit`/`NotebookEdit` paths, and a shell
    `cat >`/`tee`/`touch` target. Repo-relative when the cwd is known.
  * **deployment** — `wrangler deploy`, `vercel`, `fly deploy`; the URL in
    the result when one is printed.

  A shell call is any shape `Ixway.Observe.ToolShape.command/1` reads —
  Claude Code's and Lemieux's `Bash`/`bash`, Codex's `exec_command` and
  legacy `shell`, and a one-command code-mode `exec` program — and its
  result is the text `ToolShape.output/1` unwraps. A code-mode program that
  did not print its command's success keeps only `result`-provenance
  candidates.

  Every parser demands a successful call. Paths and the workspace have the
  home prefix stripped *here*, so nothing downstream ever holds a username.
  """

  @title_cap 120
  @command_cap 200

  @git_commit ~r/\bgit(\s+-\S+)*\s+commit\b/
  @git_push ~r/\bgit(\s+-\S+)*\s+push\b/
  @gh_pr_create ~r/\bgh pr create\b/
  @gh_pr_merge ~r/\bgh pr merge\s+(\S+)/

  # `[main 0123abc] subject` — also `[detached HEAD …]`, `[main (root-commit) …]`.
  @summary_line ~r/^\[(.+?) ([0-9a-f]{7,40})\] (.+)$/m
  @stat_line ~r/^\s*(\d+) files? changed(?:, (\d+) insertions?\(\+\))?(?:, (\d+) deletions?\(-\))?/m
  @log_line ~r/^([0-9a-f]{7,40}) (\S.*)$/m
  @push_line ~r/^\s*[0-9a-f]{7,40}\.\.([0-9a-f]{7,40})\s+(\S+) -> (\S+)/m
  @remote_line ~r/^To ((?:https?:\/\/|git@|ssh:\/\/)?[\w.-]+[:\/][\w.\/-]+)\s*$/m
  @pr_url ~r/https?:\/\/[\w.-]+\/[\w.-]+\/[\w.-]+\/(?:pull|merge_requests)\/\d+/
  @trailer_co_authored ~r/Co-Authored-By:\s*(.+)/i
  @trailer_assisted ~r/Assisted-by:\s*(.+)/i
  @cli_title ~r/(?:--title|-t)\s+(?:"([^"]*)"|'([^']*)'|(\S+))/
  @cli_head ~r/--head\s+(?:"([^"]*)"|'([^']*)'|(\S+))/
  @shell_file ~r/(?:^|[;&|]\s*)(?:cat\s*>>?|tee\s+(?:-a\s+)?|touch\s+)\s*(?:"([^"]+)"|'([^']+)'|(\S+))/m
  @deploy_command ~r/\b(?:wrangler\s+(?:pages\s+)?(?:deploy|publish)|vercel(?:\s+deploy|\s+--prod|\s*$)|fly\s+deploy)\b/m
  @deploy_url ~r/https:\/\/[\w.-]+\.(?:workers\.dev|pages\.dev|vercel\.app|fly\.dev)[\w\/.-]*/
  @refused ~r/^Permission for this action was denied/

  @home ~r/^\/+(?:Users|home)\/+[^\/]+(?=\/|$)/
  # Anywhere in free text — a `cd /Users/name/… && git commit` locator, a
  # subject that quotes a path — not only at the start of one.
  @home_anywhere ~r/\/(?:Users|home)\/[^\/\s"'`]+(?=\/|$|\s|["'`])/
  @env_cwd ~r/(?:Primary working|Working) directory:\s*(\S+)/
  @env_branch ~r/Current branch:\s*(\S+)/

  alias Ixway.Observe.ToolShape

  @typedoc "One completed tool call, decoded: the `t:Ixway.Observe.Extract.Digest.call/0` shape."
  @type call :: %{
          tool_use_id: String.t(),
          name: String.t() | nil,
          input: map(),
          result: String.t(),
          error?: boolean()
        }

  @typedoc "The producing request's environment, read off its system prompt."
  @type env :: %{cwd: String.t() | nil, branch: String.t() | nil}

  @typedoc """
  One minted output with the role the call played in it. `pr_number` rides
  along on a merge-by-number so the caller can resolve it to a URL against
  the session's repository.
  """
  @type candidate :: %{
          required(:kind) => String.t(),
          required(:locator_kind) => String.t(),
          required(:locator) => String.t(),
          required(:repository) => String.t() | nil,
          required(:branch) => String.t() | nil,
          required(:title) => String.t() | nil,
          required(:provenance) => String.t(),
          required(:confidence) => String.t(),
          required(:evidence) => map(),
          required(:role) => String.t(),
          required(:tool_use_id) => String.t(),
          optional(:pr_number) => pos_integer()
        }

  @doc """
  Every output one completed call produced, in a deterministic order. A
  failed call produced nothing.
  """
  @spec parse(call(), env()) :: [candidate()]
  def parse(%{error?: true}, _env), do: []

  def parse(call, env) do
    cond do
      command = ToolShape.command(call) ->
        call |> bash(command, ToolShape.output(call), env) |> attested(call)

      shape = ToolShape.file(call) ->
        {path, role} = shape
        [file(call, path, role, call.name, env)]

      true ->
        []
    end
  end

  @doc "Every repository a result's `To <remote>` lines name, canonical, in order of first appearance."
  @spec remotes(result :: String.t()) :: [String.t()]
  def remotes(result) when is_binary(result) do
    @remote_line
    |> Regex.scan(result)
    |> Enum.map(fn [_line, remote] -> canonical_remote(remote) end)
    |> Enum.uniq()
  end

  @doc """
  The cwd and branch the producing request's system prompt states — Claude
  Code's `<env>` block and its `gitStatus` block — or nils.
  """
  @spec env(system_texts :: [String.t()]) :: env()
  def env(texts) do
    %{cwd: first_capture(texts, @env_cwd), branch: first_capture(texts, @env_branch)}
  end

  @doc "A cwd as stored: the home prefix replaced by `~`, whoever the user is."
  @spec workspace(cwd :: String.t() | nil) :: String.t() | nil
  def workspace(nil), do: nil
  def workspace(cwd), do: Regex.replace(@home, cwd, "~")

  @doc """
  Free text as stored: every home prefix inside it replaced by `~`. Applied
  to command locators, titles and matched lines, so a `cd /Users/name/repo
  && git commit` anchored to its command names no one.
  """
  @spec scrub(text :: String.t() | nil) :: String.t() | nil
  def scrub(nil), do: nil
  def scrub(text), do: Regex.replace(@home_anywhere, text, "~")

  # -- shell ------------------------------------------------------------------

  defp bash(_call, "", _result, _env), do: []
  # A code-mode script that did not complete: its output is not its command's.
  defp bash(_call, _command, nil, _env), do: []

  defp bash(call, command, result, env) do
    cond do
      # The harness refused the command; nothing ran.
      result =~ @refused -> []
      command =~ @git_commit -> commit(call, command, result, env)
      command =~ @git_push -> pushed(call, result, env)
      command =~ @gh_pr_create -> pull_request(call, command, result, env)
      command =~ @gh_pr_merge -> merge(call, command, env)
      command =~ @deploy_command -> deployment(call, command, result, env)
      true -> shell_files(call, command, env)
    end
  end

  # A code-mode program that did not print its command's success stands only
  # on what its result names; a command-only locator would be a guess.
  defp attested(candidates, call) do
    if ToolShape.printed_only?(call),
      do: Enum.filter(candidates, &(&1.provenance == "result")),
      else: candidates
  end

  # -- commit -----------------------------------------------------------------

  defp commit(call, command, result, env) do
    role = if command =~ ~r/--amend\b/, do: "amended", else: "produced"
    remote = result |> remotes() |> List.first()

    base = %{
      kind: "commit",
      repository: remote,
      branch: env.branch,
      provenance: "result",
      evidence: trailers(command),
      role: role,
      tool_use_id: call.tool_use_id
    }

    produced =
      cond do
        summaries = nonempty(Regex.scan(@summary_line, result)) ->
          for [line, branch, sha, subject] <- summaries do
            base
            |> Map.merge(%{
              locator_kind: "sha",
              locator: sha,
              branch: summary_branch(branch) || env.branch,
              title: clip(subject, @title_cap),
              confidence: "exact",
              evidence:
                Map.merge(base.evidence, Map.merge(%{"line" => scrub(line)}, stat(result)))
            })
          end

        log = Regex.run(@log_line, result) ->
          [line, sha, subject] = log

          [
            Map.merge(base, %{
              locator_kind: "sha",
              locator: sha,
              title: clip(subject, @title_cap),
              confidence: "inferred",
              evidence:
                Map.merge(base.evidence, Map.merge(%{"line" => scrub(line)}, stat(result)))
            })
          ]

        push = Regex.run(@push_line, result) ->
          [line, sha, _from, to] = push
          evidence = Map.merge(base.evidence, Map.merge(%{"line" => scrub(line)}, stat(result)))

          produced =
            Map.merge(base, %{
              locator_kind: "sha",
              locator: sha,
              branch: to,
              title: nil,
              confidence: "inferred",
              evidence: evidence
            })

          [produced]

        true ->
          [
            Map.merge(base, %{
              locator_kind: "command",
              locator: clip_command(command),
              title: nil,
              provenance: "input",
              confidence: "inferred",
              evidence: Map.merge(base.evidence, stat(result))
            })
          ]
      end

    pushes = if command =~ @git_push, do: pushed(call, result, env), else: []
    produced ++ pushes
  end

  defp summary_branch("detached HEAD"), do: nil
  defp summary_branch(branch), do: branch |> String.split(" ") |> List.first()

  defp stat(result) do
    case Regex.run(@stat_line, result) do
      [_line, files | rest] ->
        [insertions, deletions] = Enum.take(rest ++ [nil, nil], 2)

        %{"files_changed" => String.to_integer(files)}
        |> put_count("insertions", insertions)
        |> put_count("deletions", deletions)

      nil ->
        %{}
    end
  end

  defp put_count(map, _key, nil), do: map
  defp put_count(map, _key, ""), do: map
  defp put_count(map, key, value), do: Map.put(map, key, String.to_integer(value))

  defp trailers(command) do
    %{}
    |> put_capture("co_authored_by", command, @trailer_co_authored)
    |> put_capture("assisted_by", command, @trailer_assisted)
  end

  defp put_capture(map, key, text, regex) do
    case Regex.run(regex, text) do
      [_match, value] -> Map.put(map, key, String.trim(value))
      nil -> map
    end
  end

  # -- push -------------------------------------------------------------------

  defp pushed(call, result, env) do
    remote = result |> remotes() |> List.first()

    for [line, sha, _from, to] <- Regex.scan(@push_line, result) do
      %{
        kind: "commit",
        locator_kind: "sha",
        locator: sha,
        repository: remote,
        branch: to || env.branch,
        title: nil,
        provenance: "result",
        confidence: "inferred",
        evidence: %{"line" => scrub(line)},
        role: "pushed",
        tool_use_id: call.tool_use_id
      }
    end
  end

  # -- pull request -----------------------------------------------------------

  defp pull_request(call, command, result, env) do
    base = %{
      kind: "pull_request",
      repository: nil,
      branch: cli_capture(command, @cli_head) || env.branch,
      title: cli_capture(command, @cli_title) |> clip(@title_cap),
      evidence: %{},
      role: "opened",
      tool_use_id: call.tool_use_id
    }

    case Regex.run(@pr_url, result) do
      [url] ->
        [
          Map.merge(base, %{
            locator_kind: "url",
            locator: url,
            repository: repository_of_url(url),
            provenance: "result",
            confidence: "exact",
            evidence: %{"line" => url}
          })
        ]

      nil ->
        [
          Map.merge(base, %{
            locator_kind: "command",
            locator: clip_command(command),
            provenance: "input",
            confidence: "inferred"
          })
        ]
    end
  end

  # -- merge ------------------------------------------------------------------

  defp merge(call, command, env) do
    [_match, target] = Regex.run(@gh_pr_merge, command)

    base = %{
      kind: "merge",
      repository: nil,
      branch: env.branch,
      title: nil,
      provenance: "input",
      confidence: "inferred",
      evidence: %{},
      role: "merged",
      tool_use_id: call.tool_use_id
    }

    cond do
      target =~ @pr_url ->
        [
          Map.merge(base, %{
            locator_kind: "url",
            locator: target,
            repository: repository_of_url(target)
          })
        ]

      target =~ ~r/^\d+$/ ->
        [
          Map.merge(base, %{
            locator_kind: "command",
            locator: clip_command(command),
            pr_number: String.to_integer(target)
          })
        ]

      true ->
        [Map.merge(base, %{locator_kind: "command", locator: clip_command(command)})]
    end
  end

  # -- files ------------------------------------------------------------------

  defp shell_files(call, command, env) do
    for [_match | groups] <- Regex.scan(@shell_file, command),
        path = groups |> Enum.reject(&(&1 in [nil, ""])) |> List.first(),
        String.starts_with?(path, "/") or String.starts_with?(path, "~") do
      file(call, path, "produced", call.name, env)
    end
  end

  defp file(call, path, role, tool, env) do
    %{
      kind: "file",
      locator_kind: "path",
      locator: normalize_path(path, env.cwd),
      repository: nil,
      branch: env.branch,
      title: Path.basename(path),
      provenance: "input",
      confidence: "inferred",
      evidence: %{"tool" => tool},
      role: role,
      tool_use_id: call.tool_use_id
    }
  end

  @doc """
  A path as stored: relative to the cwd when it lies inside it, otherwise
  with the home prefix replaced by `~`. Never carries a username.
  """
  @spec normalize_path(path :: String.t(), cwd :: String.t() | nil) :: String.t()
  def normalize_path(path, cwd) when is_binary(cwd) and cwd != "" do
    cwd = Path.expand(cwd)
    path = if Path.type(path) == :absolute, do: Path.expand(path), else: path
    prefix = String.trim_trailing(cwd, "/") <> "/"

    if String.starts_with?(path, prefix) do
      String.replace_prefix(path, prefix, "")
    else
      workspace(path)
    end
  end

  def normalize_path(path, _cwd), do: workspace(path)

  # -- deployment -------------------------------------------------------------

  defp deployment(call, command, result, env) do
    base = %{
      kind: "deployment",
      repository: nil,
      branch: env.branch,
      title: nil,
      evidence: %{},
      role: "produced",
      tool_use_id: call.tool_use_id
    }

    case Regex.run(@deploy_url, result) do
      [url] ->
        [
          Map.merge(base, %{
            locator_kind: "url",
            locator: url,
            provenance: "result",
            confidence: "exact",
            evidence: %{"line" => url}
          })
        ]

      nil ->
        [
          Map.merge(base, %{
            locator_kind: "command",
            locator: clip_command(command),
            provenance: "input",
            confidence: "inferred"
          })
        ]
    end
  end

  # -- helpers ----------------------------------------------------------------

  @doc "`host/org/repo` from a remote as git prints it — scp-ish, https, or ssh — without credentials or `.git`."
  @spec canonical_remote(remote :: String.t()) :: String.t()
  def canonical_remote(remote) do
    remote
    |> String.replace(~r/^(?:https?:\/\/|ssh:\/\/)(?:[^@\/]+@)?/, "")
    |> String.replace(~r/^git@/, "")
    |> String.replace(~r/^([\w.-]+):(?!\/\/)/, "\\1/")
    |> String.replace_suffix(".git", "")
    |> String.trim_trailing("/")
  end

  defp repository_of_url(url) do
    case Regex.run(~r/^https?:\/\/([\w.-]+)\/([\w.-]+)\/([\w.-]+)\//, url) do
      [_match, host, org, repo] -> "#{host}/#{org}/#{repo}"
      nil -> nil
    end
  end

  defp cli_capture(command, regex) do
    case Regex.run(regex, command) do
      nil -> nil
      [_match | groups] -> groups |> Enum.reject(&(&1 in [nil, ""])) |> List.first()
    end
  end

  defp first_capture(texts, regex) do
    Enum.find_value(texts, fn text ->
      case Regex.run(regex, text) do
        [_match, value] -> value
        nil -> nil
      end
    end)
  end

  defp nonempty([]), do: nil
  defp nonempty(list), do: list

  defp clip(nil, _cap), do: nil

  defp clip(text, cap) do
    text = text |> String.trim() |> scrub()
    if String.length(text) > cap, do: String.slice(text, 0, cap - 1) <> "…", else: text
  end

  defp clip_command(command) do
    command
    |> String.split(~r/\s+/, trim: true)
    |> Enum.join(" ")
    |> scrub()
    |> clip(@command_cap)
  end
end
