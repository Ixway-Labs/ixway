defmodule Ixway.Observe.NetworkTargets do
  @moduledoc """
  The network destinations a tool call states: web fetches and searches,
  shell commands that reach a host (`curl`, `ssh`, `git clone`, `npm
  install`, `psql -h`), browser navigation and provider-run server tools.

  Read from bytes in hand during the block walk, as
  `Ixway.Observe.Invocations` is, and stored beside the block's identity
  (`content_blocks.tool_network`), so a deployment that retains no content
  still knows which hosts its agents reached. A call can name several
  destinations (a pipeline, a code-mode program); they are deduplicated
  and capped at `@max_targets`.

  ## What is kept, and what never is

  A target is a host, an explicit non-default port, a scheme, a category,
  who executed it, how sure the reading is and the program or tool that
  did it. Paths, query strings, fragments, userinfo, search queries,
  headers, bodies and a remote shell's command are never read into a
  target (`Ixway.Observe.NetworkTargets.Address`): a token in a URL or a
  password in `https://user:pass@host` cannot be stored because nothing
  past the host is kept.

  ## Who executed it

    * **`agent`** — the agent's machine connected (shell commands, Claude
      Code `WebFetch`, OpenCode `webfetch`, browser actions).
    * **`provider`** — the model provider ran it on its side: Anthropic
      `server_tool_use` web search and fetch, OpenAI Responses
      `web_search_call` (Codex's hosted search), Claude Code `WebSearch`
      (Anthropic's search backend), Gemini CLI `google_web_search` and
      `web_fetch` (URL context).
    * **`mcp_server`** — an MCP server's process connected on the agent's
      behalf (Playwright `browser_navigate`, a fetch server). Its own
      further egress is not visible.
    * **`unknown`** — a tool whose execution side the wire does not say
      (`web_search` in an unrecognized harness).

  ## Confidence

  `exact` from a structured field (`WebFetch.url`), `parsed` from a shell
  command, `implied` for a program's conventional destination (`npm
  install` → `registry.npmjs.org`; a configured mirror changes it), and
  `dynamic` when the destination is built at run time (`curl "$URL"`).

  Shell commands are read by `Ixway.Observe.NetworkTargets.Shell` and
  `Ixway.Observe.NetworkTargets.Programs`; what neither recognizes states
  no target. A script that reaches the network internally (`python
  sync.py`, `make deploy`) is invisible to this reading.
  """

  alias Ixway.Dialect.Responses.CodeMode
  alias Ixway.Observe.NetworkTargets.{Address, Programs, Shell}
  alias Ixway.Observe.ToolSource

  @typedoc "One destination a call states."
  @type t :: %{
          category: String.t(),
          host: String.t() | nil,
          port: pos_integer() | nil,
          scheme: String.t() | nil,
          executed_by: String.t(),
          confidence: String.t(),
          via: String.t()
        }

  # Bumped when a rule changes what a block yields: a block stored under an
  # earlier version is read again when it is next reconsidered
  # (`Ixway.Observe.Blocks.Store`).
  @version 1
  @max_targets 32
  @use_block_types ~w(tool_use server_tool_use web_search_call)

  @categories ~w(web_fetch web_search http remote_shell file_transfer vcs package_registry
                 container_registry cloud_cli database network_probe browser)
  @executors ~w(agent provider mcp_server unknown)
  @confidences ~w(exact parsed implied dynamic)

  @shell_tools ~w(Bash bash shell PowerShell powershell run_shell_command run_terminal_cmd
                  execute_command run_in_terminal shell_command terminal developer__shell
                  exec_command local_shell)

  @browser_navigation ~w(browser_navigate navigate_page new_page navigate puppeteer_navigate
                         playwright_navigate browserbase_stagehand_navigate browser_open)
  @mcp_fetch ~w(fetch fetch_url fetch_html fetch_markdown fetch_txt fetch_json fetch_webpage
                web_fetch firecrawl_scrape scrape_url read_url)

  @gemini_prompt_urls 20
  @url_in_text ~r/https?:\/\/[^\s"'<>()\[\]{}]+/i

  @doc "The parser version stored with each block's targets."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "Every category, for a filter's options and a stable display order."
  @spec categories() :: [String.t()]
  def categories, do: @categories

  @doc "Every `executed_by` value."
  @spec executors() :: [String.t()]
  def executors, do: @executors

  @doc "Every confidence value."
  @spec confidences() :: [String.t()]
  def confidences, do: @confidences

  @doc "Where a host sits: loopback, private, public or unknown (`Address.scope/1`)."
  @spec scope(host :: String.t() | nil) :: String.t()
  defdelegate scope(host), to: Address

  @doc """
  The destinations one use block states, or `nil` when it states none.
  `raw` is the canonical `tool_use` or `server_tool_use` block.
  """
  @spec of_block(block_type :: String.t(), raw :: map()) :: [t()] | nil
  def of_block("server_tool_use", %{"name" => name} = raw) when is_binary(name),
    do: name |> server_tool(Map.get(raw, "input")) |> finish()

  def of_block("tool_use", %{"name" => name} = raw) when is_binary(name),
    do: name |> tool(Map.get(raw, "input")) |> finish()

  def of_block("web_search_call", raw),
    do: raw |> Map.get("action") |> hosted_search() |> finish()

  def of_block(_block_type, _raw), do: nil

  @doc "The block types whose destinations are read and stored."
  @spec use_block_types() :: [String.t()]
  def use_block_types, do: @use_block_types

  @doc """
  The `content_blocks.tool_network` value for one block: its targets under
  the current version, an empty list for a use block that states none (so
  a re-sent block is not read again), and NULL for any other block.
  """
  @spec column(block_type :: String.t(), canonical :: map()) :: map() | nil
  def column(block_type, canonical) when block_type in @use_block_types do
    targets = of_block(block_type, canonical) || []
    %{"v" => @version, "targets" => Enum.map(targets, &stringify/1)}
  end

  def column(_block_type, _canonical), do: nil

  defp stringify(target), do: Map.new(target, fn {key, value} -> {Atom.to_string(key), value} end)

  @doc "The version a stored column was written under, or nil for none."
  @spec column_version(map() | nil) :: pos_integer() | nil
  def column_version(%{"v" => version}) when is_integer(version), do: version
  def column_version(_column), do: nil

  # -- provider server tools -------------------------------------------

  defp server_tool("web_search", _input), do: [web_search("provider", "web_search")]

  defp server_tool("web_fetch", %{"url" => url}) when is_binary(url),
    do: url_target(url, "web_fetch", "provider", "web_fetch", "exact")

  defp server_tool(_name, _input), do: []

  # OpenAI's hosted search (Codex `web_search_call`): a `search` names no
  # host (its query is never kept); `open_page` and `find_in_page` (`find`
  # in OpenAI's documentation) name the page the provider opened.
  defp hosted_search(%{"type" => "search"}), do: [web_search("provider", "web_search")]

  defp hosted_search(%{"type" => type, "url" => url})
       when type in ["open_page", "find_in_page", "find"] and is_binary(url),
       do: url_target(url, "web_fetch", "provider", "web_search", "exact")

  defp hosted_search(_action), do: []

  # -- client tools ----------------------------------------------------

  defp tool(name, input) when name in @shell_tools, do: shell(name, input)
  defp tool("exec", program) when is_binary(program), do: program(program)
  defp tool(name, input), do: web_tool(name, input) || mcp_tool(name, input) || []

  defp web_tool(name, %{"url" => url})
       when name in ~w(WebFetch webfetch fetch web_fetch) and is_binary(url),
       do: url_target(url, "web_fetch", "agent", name, "exact")

  # Gemini CLI's `web_fetch` names its URLs inside a prompt, and fetches
  # them through the Gemini API's URL context.
  defp web_tool("web_fetch", %{"prompt" => prompt}) when is_binary(prompt) do
    @url_in_text
    |> Regex.scan(prompt)
    |> Enum.take(@gemini_prompt_urls)
    |> Enum.flat_map(fn [url] ->
      url_target(url, "web_fetch", "provider", "web_fetch", "exact")
    end)
  end

  defp web_tool("fetch_webpage", %{"urls" => urls}) when is_list(urls) do
    for url <- urls,
        is_binary(url),
        target <- url_target(url, "web_fetch", "agent", "fetch_webpage", "exact"),
        do: target
  end

  defp web_tool(name, _input) when name in ~w(WebSearch google_web_search),
    do: [web_search("provider", name)]

  defp web_tool(name, _input) when name in ~w(websearch codesearch),
    do: [web_search("agent", name)]

  defp web_tool("web_search", _input), do: [web_search("unknown", "web_search")]

  defp web_tool("browser_action", %{"action" => "launch", "url" => url}) when is_binary(url),
    do: url_target(url, "browser", "agent", "browser_action", "exact")

  defp web_tool("open_simple_browser", %{"url" => url}) when is_binary(url),
    do: url_target(url, "browser", "agent", "open_simple_browser", "exact")

  defp web_tool(_name, _input), do: nil

  # A browser or fetch tool of an MCP server, by the server's own tool name.
  defp mcp_tool(name, %{"url" => url}) when is_binary(url) do
    case ToolSource.classify(name) do
      %{kind: "mcp", tool: tool} when tool in @browser_navigation ->
        url_target(url, "browser", "mcp_server", tool, "exact")

      %{kind: "mcp", tool: tool} when tool in @mcp_fetch ->
        url_target(url, "web_fetch", "mcp_server", tool, "exact")

      _other ->
        nil
    end
  end

  defp mcp_tool(_name, _input), do: nil

  # -- shells and programs ---------------------------------------------

  defp shell(_name, %{"command" => command}) when is_binary(command), do: script(command)
  defp shell(_name, %{"cmd" => command}) when is_binary(command), do: script(command)
  defp shell(_name, %{"command" => [_ | _] = argv}), do: argv(argv)
  defp shell(_name, %{"action" => %{"command" => [_ | _] = argv}}), do: argv(argv)
  defp shell(_name, _input), do: []

  defp script(command) do
    if mentions_program?(command),
      do: command |> Shell.commands() |> Enum.flat_map(&command_targets/1),
      else: []
  end

  defp argv(argv) do
    if Enum.all?(argv, &is_binary/1),
      do: argv |> Shell.argv_commands() |> Enum.flat_map(&command_targets/1),
      else: []
  end

  defp command_targets(argv),
    do: argv |> Programs.targets() |> Enum.map(&Map.put(&1, :executed_by, "agent"))

  # Most commands name no network program; the lexer runs only when one
  # might be there.
  defp mentions_program?(command),
    do: :binary.match(command, programs_pattern()) != :nomatch

  defp programs_pattern do
    case :persistent_term.get({__MODULE__, :programs}, nil) do
      nil ->
        pattern = :binary.compile_pattern(Programs.programs())
        :persistent_term.put({__MODULE__, :programs}, pattern)
        pattern

      pattern ->
        pattern
    end
  end

  # A Codex code-mode program: each statically readable nested call is
  # read as the tool it calls; the targets belong to the `exec` call.
  defp program(source) do
    case CodeMode.program(source) do
      %{calls: calls} ->
        for %{name: name, input: {:ok, input}} <- calls,
            name != "exec",
            target <- tool(name, input),
            do: target

      nil ->
        []
    end
  end

  # -- constructors ----------------------------------------------------

  defp url_target(url, category, executed_by, via, confidence) do
    case Address.loose(String.trim(url), "https") do
      {:ok, address} ->
        [
          Map.merge(address, %{
            category: category,
            executed_by: executed_by,
            via: via,
            confidence: confidence
          })
        ]

      :dynamic ->
        [unnamed(category, executed_by, via, "dynamic")]

      :error ->
        []
    end
  end

  defp web_search(executed_by, via), do: unnamed("web_search", executed_by, via, "exact")

  defp unnamed(category, executed_by, via, confidence),
    do: %{
      category: category,
      host: nil,
      port: nil,
      scheme: nil,
      executed_by: executed_by,
      confidence: confidence,
      via: via
    }

  defp finish([]), do: nil
  defp finish(targets), do: targets |> Enum.uniq() |> Enum.take(@max_targets)
end
