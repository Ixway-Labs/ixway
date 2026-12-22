defmodule Ixway.Observe.ToolAsked do
  @moduledoc """
  What a web search or fetch asked for, read from bytes in hand during the
  block walk and stored beside the block's identity
  (`content_blocks.tool_asked`), so a deployment that keeps no bodies can
  still say what its agents searched for and fetched.

  Two tiers, with different consent:

    * **Facts** — hostnames and counts, the same kind of thing
      `Ixway.Observe.NetworkTargets` keeps: a search's allowed and blocked
      domain filters, and the hosts and number of a provider search's
      results. Always stored.
    * **Text** — the search query, the URL as `display_url/1` shows it
      (credentials and fragment dropped, every query value masked) and the
      question asked of a fetched page, each capped. These are the agent's
      own words, so they are stored only where a body could be (capture
      allowed) or where ephemeral analysis may read the bytes and write
      down what it found (`extract.ephemeral`, never for a private key or
      project). `Ixway.Observe.Retention.forget_content/2` blanks them on
      the content window, so text outlives nothing capture would have kept.

  A spawn call (`Ixway.Observe.ToolCalls.spawn_tools/0`) keeps its
  `subagent_type` as a fact and, as text, the `description` that titles the
  child, the opening of its brief and each task's objective, so
  `Ixway.Observe.SessionAgents` can name and explain a subagent without the
  stored use block. Codex's `spawn_agent` states no description, so its
  `task_name` titles the child; its `message` reaches the gateway encrypted
  and is never kept as a goal (`opaque?/1`).

  A shell command is never read here: its headers and flags can carry
  credentials.
  """

  alias Ixway.Observe.ToolCalls

  @version 3
  @text_chars 512
  @url_chars 2048
  @domains 20
  @title_chars 90
  @goal_chars 600
  @tasks 3
  @result_hosts 10

  @use_block_types ~w(tool_use server_tool_use web_search_call)
  @result_block_types ~w(web_search_tool_result)

  @search_tools ~w(WebSearch web_search google_web_search brave_web_search
                   brave-search__brave_web_search)
  # Where a spawn call states its brief, as `Ixway.Observe.SessionAgents`
  # reads it.
  @goal_fields ~w(prompt message task instructions)

  @fetch_tools ~w(WebFetch web_fetch webfetch fetch fetch_url fetch_html fetch_markdown
                  fetch_txt fetch_json fetch_webpage)

  @typedoc "The stored column: a version, facts, and text when allowed."
  @type column :: %{String.t() => term()}

  @doc "The reader version stored with each block's reading."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The block types read."
  @spec block_types() :: [String.t()]
  def block_types, do: @use_block_types ++ @result_block_types

  @doc """
  The `content_blocks.tool_asked` value for one block: a reading under the
  current version for every block type read (empty when it asked for
  nothing, so a re-sent block is not read again), and `nil` for any other.
  `text?` says whether the text tier may be kept; a block that may not
  records `"withheld" => true`, so a later send that may reads it again.
  """
  @spec column(block_type :: String.t(), canonical :: map(), text? :: boolean()) ::
          column() | nil
  def column(block_type, canonical, text?)
      when block_type in @use_block_types or block_type in @result_block_types do
    {facts, text} = if is_map(canonical), do: read(block_type, canonical), else: {%{}, %{}}
    base = %{"v" => @version, "facts" => facts}

    cond do
      text == %{} -> base
      text? -> Map.put(base, "text", text)
      true -> Map.put(base, "withheld", true)
    end
  end

  def column(_block_type, _canonical, _text?), do: nil

  @nothing {%{}, %{}}

  # -- reading ---------------------------------------------------------

  defp read("web_search_call", %{"action" => %{} = action}) do
    {%{}, compact(%{"query" => text(action["query"]), "url" => url(action["url"])})}
  end

  defp read(type, %{"name" => name} = raw)
       when type in ~w(tool_use server_tool_use) and is_binary(name) do
    input = if is_map(raw["input"]), do: raw["input"], else: %{}
    tool = short_name(name)

    cond do
      tool in @search_tools or name in @search_tools -> search(input)
      tool in @fetch_tools or name in @fetch_tools -> fetch(input)
      name in ToolCalls.spawn_tools() -> spawned(input)
      true -> @nothing
    end
  end

  defp read("web_search_tool_result", %{"content" => results}) when is_list(results) do
    hosts =
      for %{"url" => url} <- results, is_binary(url), host = host(url), uniq: true, do: host

    {compact(%{
       "result_count" => length(results),
       "result_hosts" => Enum.take(hosts, @result_hosts)
     }), %{}}
  end

  defp read(_type, _raw), do: @nothing

  defp search(input) do
    {compact(%{
       "allowed_domains" => domains(input["allowed_domains"]),
       "blocked_domains" => domains(input["blocked_domains"])
     }), compact(%{"query" => text(input["query"])})}
  end

  defp spawned(input) do
    {compact(%{"subagent_type" => capped(input["subagent_type"], @title_chars)}),
     compact(%{
       "description" => capped(input["description"] || input["task_name"], @title_chars),
       "goal" => Enum.find_value(@goal_fields, &readable(input[&1])),
       "tasks" => tasks(input["tasks"])
     })}
  end

  # Each task's objective, and its digest so the child whose opening is that
  # objective is still matched once the objective is cut.
  defp tasks(tasks) when is_list(tasks) do
    for %{"objective" => objective} = task <- Enum.take(tasks, @tasks),
        is_binary(objective) and String.trim(objective) != "" do
      compact(%{
        "objective" => capped(objective, @goal_chars),
        "objective_sha256" => :crypto.hash(:sha256, objective) |> Base.encode16(case: :lower),
        "definition_id" => capped(task["definition_id"], @title_chars)
      })
    end
  end

  defp tasks(_tasks), do: nil

  defp readable(value) do
    if opaque?(value), do: nil, else: capped(value, @goal_chars)
  end

  @doc """
  Whether a brief is ciphertext rather than words: one unbroken run of
  base64/token characters, long enough not to be a short label. Codex encrypts
  `spawn_agent`'s `message` for the provider, so the gateway sees only this.
  """
  @spec opaque?(value :: term()) :: boolean()
  def opaque?(value) when is_binary(value) do
    trimmed = String.trim(value)
    byte_size(trimmed) >= 64 and Regex.match?(~r{\A[A-Za-z0-9+/=_.:-]+\z}, trimmed)
  end

  def opaque?(_value), do: false

  defp capped(value, max) when is_binary(value) do
    case value |> String.split() |> Enum.join(" ") do
      "" -> nil
      text -> String.slice(text, 0, max)
    end
  end

  defp capped(_value, _max), do: nil

  # A tool named like a fetch that names no absolute URL is some other
  # fetch (a record, a file) and says nothing here.
  defp fetch(input) do
    case url(input["url"]) do
      nil -> @nothing
      shown -> {%{}, compact(%{"url" => shown, "prompt" => text(input["prompt"])})}
    end
  end

  # `mcp__fetch__fetch` → `fetch`; a plain name stays itself.
  defp short_name(name), do: name |> String.split("__") |> List.last()

  defp compact(map), do: map |> Enum.reject(fn {_k, v} -> v in [nil, [], ""] end) |> Map.new()

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, @text_chars)
    end
  end

  defp text(_value), do: nil

  defp url(value) when is_binary(value) do
    case value |> String.slice(0, @url_chars) |> display_url() do
      nil -> nil
      shown -> String.slice(shown, 0, @url_chars)
    end
  end

  defp url(_value), do: nil

  defp domains(list) when is_list(list) do
    case list |> Enum.filter(&is_binary/1) |> Enum.map(&String.slice(&1, 0, 253)) do
      [] -> nil
      kept -> Enum.take(kept, @domains)
    end
  end

  defp domains(_value), do: nil

  defp host(url) do
    case URI.new(String.trim(url)) do
      {:ok, %URI{host: host}} when is_binary(host) and host != "" -> String.downcase(host)
      _other -> nil
    end
  end

  @doc """
  A URL as it is kept and shown: no credentials, no fragment, every query
  value masked. Text that does not parse as an absolute URL is `nil` (built
  at run time, or not a URL at all).
  """
  @spec display_url(String.t()) :: String.t() | nil
  def display_url(url) do
    case URI.new(String.trim(url)) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        %URI{uri | userinfo: nil, fragment: nil, query: mask_query(uri.query)}
        |> URI.to_string()

      _other ->
        nil
    end
  end

  defp mask_query(nil), do: nil

  defp mask_query(query) do
    query
    |> String.split("&", trim: true)
    |> Enum.map_join("&", fn pair ->
      case String.split(pair, "=", parts: 2) do
        [key, _value] -> key <> "=…"
        [key] -> key
      end
    end)
  end
end
