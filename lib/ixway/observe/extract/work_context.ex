defmodule Ixway.Observe.Extract.WorkContext do
  @moduledoc """
  Content-derived work context, independent of authorization project custody.

  The opening request's captured client header precedes body metadata, harness
  environment facts and model inference. Header provenance survives disabling
  or removing raw captures; reading it does not enable extraction or widen
  content disclosure.
  Contexts are bounded, normalized and sorted before entering the digest;
  no database identifiers or clocks contribute to the memo identity. Names
  alone are display labels: repository or workspace distinguishes same-name
  projects. Multiple contexts are retained, never collapsed into a guess.

  Native Lemieux repository announcements are read only inside a closed
  `lmx-environment` block in system or developer instructions, paired with
  that block's absolute working directory. User messages and unmarked URLs
  cannot supply this repository evidence.

  A work project is its repository. Turns carry only reported and observed
  evidence; what a turn was about is its topics, never its project. The
  session tier resolves directories against what the authorization project
  already knows (`WorkContext.Known`) and, without any evidence, chooses one
  project from that known list or names a new one. Throwaway directories —
  temporary and scratch paths, per-chat folders — are not projects.
  """

  import Ecto.Query

  alias Ixway.Gateway.WorkContext, as: ClientWorkContext
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.CaptureBody
  alias Ixway.Observe.ContentBlock
  alias Ixway.Observe.Message
  alias Ixway.Observe.NetworkTargets.Shell
  alias Ixway.Observe.Outputs.Parsers
  alias Ixway.Observe.RawCapture
  alias Ixway.Observe.RequestRecord
  alias Ixway.Observe.ToolShape
  alias Ixway.Repo

  @heading "## work context\n"
  @known_heading "## known projects\n"
  @source_strength ["reported", "observed", "inferred"]
  # Temporary trees and per-conversation folders (Codex desktop dates each
  # chat) are where a harness happened to run, not work anyone would group by.
  @throwaway ~r"\A(?:(?:/private)?/(?:var/)?tmp(?:/|\z)|(?:/private)?/var/folders/|~/Documents/Codex/\d{4}-\d{2}-\d{2}(?:/|\z))"
  # Claude Code announced `Working directory:` in its `<env>` block; current
  # releases list ` - Primary working directory:` under `# Environment`.
  @claude_cwd ~r/^[\t ]*(?:-[\t ]+)?(?:Primary working|Working) directory:[\t ]*([^\r\n]+)\r?$/m
  @tagged_cwd ~r/^[\t ]*<cwd>([^<>\r\n]+)<\/cwd>[\t ]*\r?$/m
  @observed_workspace ~r/\A(?:\/|~(?:\/|\z))[^\p{Cc}<>]*\z/u
  @lemieux_environment ~r/^<!-- lmx-environment:start -->[\t ]*\r?\n(.*?)^<!-- lmx-environment:end -->[\t ]*\r?$/ms
  @lemieux_cwd ~r/^- Working directory: ([^\r\n]+)\r?$/m
  @lemieux_remote ~r/^- Git remote: ([^\r\n]+)\r?$/m
  @repository ~r/^[a-zA-Z0-9.-]+\/[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+$/
  @git_command ~r/\Agit[\t ]/
  @shell_operators ~r/[\r\n;&|<>`$()]/
  @fetch_remote ~r/\A\S+[\t ]+(\S+)[\t ]+\(fetch\)\z/
  @network_remote ~r/\A(?:https?:\/\/|ssh:\/\/|git@|[a-zA-Z0-9.-]+:)\S+\z/

  @doc "Load the opening request's context, preferring captured client provenance over retained content."
  @spec load(turn_id :: Ecto.UUID.t()) :: map()
  def load(turn_id) do
    request_id = Repo.one(from m in Message, where: m.id == ^turn_id, select: m.first_request_id)

    load_request(request_id)
  end

  defp load_request(nil), do: normalize(nil)

  defp load_request(request_id) do
    provenance =
      Repo.one(from r in RequestRecord, where: r.id == ^request_id, select: r.capture_provenance)

    case ClientWorkContext.from_provenance(provenance) do
      %{} = context -> reported(context)
      nil -> load_content(request_id)
    end
  end

  defp load_content(request_id) do
    capture =
      Repo.one(
        from c in RawCapture,
          where: c.gateway_request_id == ^request_id,
          order_by: [asc: c.inserted_at],
          limit: 1
      )

    body =
      with %{} <- capture,
           bytes when is_binary(bytes) <- CaptureBody.request_body(capture),
           {:ok, %{} = body} <- Jason.decode(bytes),
           do: body

    case body do
      %{} ->
        from_body(body)

      _ ->
        texts =
          Repo.all(
            from b in Sequence.input_query(request_id),
              join: c in ContentBlock,
              on: c.hash == b.block_hash,
              where: b.section == "system" and not is_nil(c.content),
              order_by: b.position,
              select: c.content
          )
          |> Enum.flat_map(&decode_text/1)

        from_body(%{"system" => Enum.join(texts, "\n")})
    end
  end

  defp decode_text(content) do
    case Jason.decode(content) do
      {:ok, %{"text" => text}} -> [text]
      _ -> []
    end
  end

  @doc "Read captured client context before metadata and environment announcements in a protected body."
  @spec from_body(body :: map()) :: map()
  @spec from_body(body :: map(), provenance :: map() | nil) :: map()
  def from_body(body, provenance \\ nil) do
    case ClientWorkContext.from_provenance(provenance) do
      %{} = context -> reported(context)
      nil -> from_body_metadata(body)
    end
  end

  defp reported(context),
    do: normalize(%{"contexts" => [Map.put(context, "source", "reported")]})

  defp from_body_metadata(body) do
    metadata =
      case body["metadata"] do
        %{} = value -> value
        _ -> %{}
      end

    reported =
      case metadata["work_context"] || metadata["project"] do
        name when is_binary(name) -> [%{"name" => name, "source" => "reported"}]
        %{} = value -> [Map.put(value, "source", "reported")]
        _ -> []
      end

    reported = normalize(%{"contexts" => reported})["contexts"]

    contexts =
      if reported == [],
        do: body |> instruction_texts() |> Enum.flat_map(&observed_contexts/1),
        else: reported

    normalize(%{"contexts" => contexts})
  end

  defp instruction_texts(body) do
    Enum.map(texts(body["system"]) ++ texts(body["instructions"]), &{true, &1}) ++
      Enum.flat_map(List.wrap(body["input"] || body["messages"]), fn
        %{"role" => role} = message when role in ["system", "developer", "user"] ->
          Enum.map(texts(message["content"]), &{role != "user", &1})

        _ ->
          []
      end)
  end

  defp observed_contexts({environment?, text}) do
    # A native announcement pairs the repository with its own workspace,
    # so remove marked blocks before reading other announcements.
    native = if environment?, do: lemieux_environments(text), else: []
    other_text = Regex.replace(@lemieux_environment, text, "")

    instruction_directories =
      if environment?,
        do: environment_values(other_text, @claude_cwd) ++ json_directory(other_text),
        else: []

    # Codex also sends its tagged environment in a user-role text block.
    directories = environment_values(other_text, @tagged_cwd) ++ instruction_directories

    native ++ Enum.map(directories, &%{"workspace" => &1, "source" => "observed"})
  end

  defp json_directory(text) do
    with "{" <> _ = object <- String.trim_leading(text),
         {:ok, %{"cwd" => workspace}} when is_binary(workspace) <- Jason.decode(object) do
      [String.trim(workspace)]
    else
      _other -> []
    end
  end

  defp lemieux_environments(text) do
    for [_block, environment] <- Regex.scan(@lemieux_environment, text),
        [workspace] <- [environment_values(environment, @lemieux_cwd)],
        Path.type(workspace) == :absolute do
      remote =
        case environment_values(environment, @lemieux_remote) do
          [value] -> value
          _ -> nil
        end

      %{
        "name" => Path.basename(workspace),
        "workspace" => workspace,
        "repository" => remote,
        "source" => "observed"
      }
    end
  end

  defp environment_values(environment, pattern) do
    Regex.scan(pattern, environment)
    |> Enum.map(fn [_line, value] -> String.trim(value) end)
  end

  defp texts(text) when is_binary(text), do: [text]
  defp texts(blocks) when is_list(blocks), do: Enum.flat_map(blocks, &texts/1)
  defp texts(%{"text" => text}) when is_binary(text), do: [text]
  defp texts(_value), do: []

  @doc "Normalize optional context without allowing malformed model fields to reject a label."
  @spec normalize(value :: term()) :: map()
  def normalize(%{"contexts" => contexts}) when is_list(contexts) do
    contexts =
      contexts
      |> Enum.flat_map(&normalize_one/1)
      |> omit_resolved_workspaces()
      |> Enum.sort_by(&{&1["repository"] || "", &1["workspace"] || "", &1["name"], &1["source"]})
      # `Ixway` and `ixway` are one project; the sort keeps the survivor stable.
      |> Enum.uniq_by(
        &{String.downcase(&1["name"]), &1["repository"], &1["workspace"], &1["source"]}
      )
      |> Enum.take(16)

    %{"contexts" => contexts}
  end

  def normalize(_value), do: %{"contexts" => []}

  defp omit_resolved_workspaces(contexts) do
    resolved =
      MapSet.new(
        for %{"workspace" => workspace, "repository" => repo} <- contexts,
            is_binary(workspace) and is_binary(repo),
            do: workspace
      )

    Enum.reject(contexts, fn context ->
      context["source"] == "observed" and is_nil(context["repository"]) and
        MapSet.member?(resolved, context["workspace"])
    end)
  end

  defp normalize_one(%{} = context) do
    repository = repository(context["repository"])
    workspace = clean(context["workspace"], 400, &Parsers.workspace/1)
    name = clean(context["name"], 120) || basename(repository || workspace)

    source =
      if context["source"] in ["reported", "observed", "inferred"],
        do: context["source"],
        else: "inferred"

    if name && valid_workspace?(source, context["workspace"]) &&
         not throwaway?(source, repository, workspace) do
      [
        %{
          "name" => name,
          "repository" => repository,
          "workspace" => workspace,
          "source" => source
        }
      ]
    else
      []
    end
  end

  defp normalize_one(_value), do: []

  defp valid_workspace?("observed", workspace) when is_binary(workspace),
    do: Regex.match?(@observed_workspace, workspace)

  defp valid_workspace?(_source, _workspace), do: true

  # Directory-only observations of temporary trees. A repository observed
  # there (a clone pushed from /tmp) is still that repository's work.
  defp throwaway?("observed", nil, workspace) when is_binary(workspace),
    do: Regex.match?(@throwaway, workspace)

  defp throwaway?(_source, _repository, _workspace), do: false

  defp basename(nil), do: nil

  defp basename(value) do
    name = Path.basename(value)
    if name not in ["/", ".", "~"], do: clean(name, 120)
  end

  defp repository(value) when is_binary(value) do
    value = String.trim(value)
    # Already canonical names may literally end in `.git`. Removing the
    # transport suffix again on every normalize/merge changes their identity.
    remote = if Regex.match?(@repository, value), do: value, else: Parsers.canonical_remote(value)

    if byte_size(remote) <= 240 and
         Regex.match?(@repository, remote) and
         Enum.all?(String.split(remote, "/"), &(&1 not in [".", ".."])),
       do: remote
  end

  defp repository(_value), do: nil

  @doc "Supplement environment context with repositories named by Git result lines."
  @spec from_messages(messages :: [map()]) :: map()
  def from_messages(messages) do
    existing = merge(Enum.map(messages, &Map.get(&1, :work_context, %{})))

    contexts = existing["contexts"]

    if Enum.any?(contexts, &(&1["source"] == "reported")) do
      existing
    else
      observed = git_contexts(messages)
      enriched = Enum.map(contexts, &enrich_repository(&1, observed))
      remaining = Enum.reject(observed, &repository_represented?(&1, enriched))

      normalize(%{"contexts" => enriched ++ remaining})
    end
  end

  defp repository_represented?(remote, contexts) do
    Enum.any?(contexts, fn context ->
      context["repository"] == remote["repository"] and
        (is_nil(remote["workspace"]) or context["workspace"] == remote["workspace"])
    end)
  end

  defp git_contexts(messages) do
    paired = messages |> ToolShape.completed_calls() |> Enum.flat_map(&git_call_contexts/1)

    # A push prints its destination. Keep that evidence for older histories
    # where the issuing tool call is absent or the command was compounded.
    pushes =
      for %{blocks: blocks} <- messages,
          %{"type" => "tool_result", "content" => content} = result <- blocks,
          result["is_error"] != true,
          text <- texts(content),
          remote <- Parsers.remotes(text),
          repo = repository(remote),
          is_binary(repo),
          do: git_context(repo, nil)

    evidence = Enum.uniq(paired ++ pushes)

    located =
      MapSet.new(
        for %{"workspace" => workspace, "repository" => repo} <- evidence,
            is_binary(workspace),
            do: repo
      )

    Enum.reject(evidence, fn context ->
      is_nil(context["workspace"]) and MapSet.member?(located, context["repository"])
    end)
  end

  defp git_call_contexts(%{error?: true}), do: []

  defp git_call_contexts(call) do
    with command when is_binary(command) <- ToolShape.command(call),
         command = String.trim(command),
         true <- Regex.match?(@git_command, command),
         false <- Regex.match?(@shell_operators, command),
         [["git" | args]] <- Shell.commands(command),
         false <- ToolShape.failed?(call),
         output when is_binary(output) <- git_output(call) do
      {args, workspace} = git_workspace(args, call)

      for remote <- git_remotes(args, output),
          repo = repository(remote),
          is_binary(repo),
          do: git_context(repo, workspace)
    else
      _other -> []
    end
  end

  defp git_workspace(["-C", "/" <> _rest = path | args], _call),
    do: {args, absolute_workspace(path)}

  defp git_workspace(["-C" | _args], _call), do: {[], nil}
  defp git_workspace(args, call), do: {args, absolute_workspace(ToolShape.workdir(call))}

  defp absolute_workspace("/" <> _rest = path), do: clean(path, 400, &Parsers.workspace/1)
  defp absolute_workspace(_path), do: nil

  defp git_output(%{name: "exec_command", result: result}) do
    case :binary.split(result, ["\nOutput:\n", "\nFinal output:\n"]) do
      [header, output] ->
        unless String.contains?(header, "Process running with session ID"), do: output

      [_text] ->
        result
    end
  end

  defp git_output(call), do: ToolShape.output(call)

  defp git_remotes(["remote", "-v"], output) do
    for line <- String.split(output, "\n"),
        [_, remote] <- [Regex.run(@fetch_remote, String.trim(line))],
        Regex.match?(@network_remote, remote),
        do: remote
  end

  defp git_remotes(["remote", "get-url", _name], output) do
    remote = String.trim(output)
    if Regex.match?(@network_remote, remote), do: [remote], else: []
  end

  defp git_remotes(["push" | _args], output), do: Parsers.remotes(output)
  defp git_remotes(_args, _output), do: []

  defp git_context(repo, workspace) do
    %{
      "name" => Path.basename(repo),
      "repository" => repo,
      "workspace" => workspace,
      "source" => "observed"
    }
  end

  defp enrich_repository(%{"repository" => repo} = context, _observed) when is_binary(repo),
    do: context

  defp enrich_repository(context, observed) do
    matches =
      Enum.filter(observed, fn remote ->
        case remote["workspace"] do
          nil -> remote["name"] == context["name"]
          workspace -> workspace == context["workspace"]
        end
      end)

    case Enum.uniq_by(matches, & &1["repository"]) do
      [remote] -> Map.put(context, "repository", remote["repository"])
      _ -> context
    end
  end

  defp clean(value, cap, scrub \\ &Parsers.scrub/1)

  defp clean(value, cap, scrub) when is_binary(value) do
    value =
      value
      |> scrub.()
      |> String.replace(~r/[\r\n\t]/, " ")
      |> String.trim()
      |> String.slice(0, cap)

    if value != "", do: value
  end

  defp clean(_value, _cap, _scrub), do: nil

  @doc "Union contexts across all turns, including ones omitted from the session path."
  @spec merge(contexts :: [map()]) :: map()
  def merge(contexts),
    do: normalize(%{"contexts" => Enum.flat_map(contexts, &normalize(&1)["contexts"])})

  @doc "Stable JSON: a sorted tuple list avoids map enumeration in memo bytes."
  @spec render(context :: map()) :: String.t()
  def render(context) do
    contexts = normalize(context)["contexts"]

    if contexts == [] do
      ""
    else
      @heading <>
        Jason.encode!(
          Enum.map(contexts, &[&1["name"], &1["repository"], &1["workspace"], &1["source"]])
        ) <> "\n\n"
    end
  end

  @doc """
  Renders the known-project vocabulary a session without evidence chooses
  from, as stable `[name, repository]` JSON. Empty when nothing is known.
  """
  @spec render_known(projects :: [map()]) :: String.t()
  def render_known([]), do: ""

  def render_known(projects) do
    @known_heading <>
      Jason.encode!(Enum.map(projects, &[&1["name"], &1["repository"]])) <> "\n\n"
  end

  @doc """
  Recover authoritative context only from the digest's leading context section.

  Without one, `inferred` is the session tier's chosen project: a known
  project's name (any case, or its repository) takes that project's identity;
  any other name stands alone. Turns pass `nil` — a turn's guess is a topic.
  """
  @spec resolve(digest :: String.t(), inferred :: term()) :: map()
  def resolve(@heading <> rest, _inferred) do
    with [line | _] <- String.split(rest, "\n", parts: 2),
         {:ok, tuples} when is_list(tuples) <- Jason.decode(line) do
      normalize(%{
        "contexts" =>
          Enum.flat_map(tuples, fn
            [name, repository, workspace, source] ->
              [
                %{
                  "name" => name,
                  "repository" => repository,
                  "workspace" => workspace,
                  "source" => source
                }
              ]

            _ ->
              []
          end)
      })
    else
      _ -> normalize(nil)
    end
  end

  def resolve(digest, %{"name" => name}) when is_binary(name) do
    chosen =
      Enum.find(known_projects(digest), fn [known, repository] ->
        same?(known, name) or (is_binary(repository) and same?(repository, name))
      end)

    context =
      case chosen do
        [known, repository] -> %{"name" => known, "repository" => repository}
        nil -> %{"name" => name}
      end

    normalize(%{"contexts" => [Map.put(context, "source", "inferred")]})
  end

  def resolve(_digest, _inferred), do: normalize(nil)

  defp known_projects(@known_heading <> rest) do
    with [line | _] <- String.split(rest, "\n", parts: 2),
         {:ok, entries} when is_list(entries) <- Jason.decode(line) do
      for [name, repository] <- entries, is_binary(name), do: [name, repository]
    else
      _ -> []
    end
  end

  defp known_projects(_digest), do: []

  defp same?(left, right),
    do: String.downcase(String.trim(left)) == String.downcase(String.trim(right))

  @doc """
  A session's contexts for display: its summary's resolved contexts, plus turn
  contexts the summary does not cover (turns after it, or no summary at all).
  """
  @spec for_session(summary :: map() | nil, turns :: [map()]) :: map()
  def for_session(summary, turns) do
    summarized = normalize(summary)["contexts"]
    workspaces = for %{"workspace" => w} <- summarized, is_binary(w), into: MapSet.new(), do: w
    repositories = for %{"repository" => r} <- summarized, is_binary(r), into: MapSet.new(), do: r

    later =
      Enum.reject(merge(turns)["contexts"], fn context ->
        MapSet.member?(workspaces, context["workspace"]) or
          MapSet.member?(repositories, context["repository"])
      end)

    normalize(%{"contexts" => summarized ++ later})
  end

  @doc """
  One entry per project for badges: contexts sharing a repository (or, without
  one, a name in any case) collapse, keeping every workspace for the tooltip.
  """
  @spec projects(context :: map()) :: [map()]
  def projects(context) do
    normalize(context)["contexts"]
    |> Enum.group_by(&(&1["repository"] || String.downcase(&1["name"])))
    |> Enum.map(fn {_key, group} ->
      workspaces =
        group |> Enum.map(& &1["workspace"]) |> Enum.filter(&is_binary/1) |> Enum.uniq()

      # The strongest evidence names the project: a guess never respells it.
      group
      |> Enum.min_by(&Enum.find_index(@source_strength, fn source -> source == &1["source"] end))
      |> Map.put("workspace", if(workspaces != [], do: Enum.join(workspaces, ", ")))
    end)
    |> Enum.sort_by(&{String.downcase(&1["name"]), &1["repository"] || ""})
  end
end
