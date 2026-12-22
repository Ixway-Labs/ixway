defmodule Ixway.Observe.NetworkTargets.Address do
  @moduledoc """
  Destinations read from URLs, `[user@]host[:port]` specs and bare host
  words, reduced to what may be stored: a lowercase host, an explicit
  non-default port and the scheme.

  Everything else in a URL — userinfo, path, query, fragment — is dropped
  here, before anything is kept, so a token in a query string or a
  password in `https://user:pass@host` never reaches storage. A host that
  is not a valid DNS name or IP literal is no host: a word built from
  shell variables (`$HOST`, `${API}`) reads as `:dynamic`, anything else
  as `:error`.

  `scope/1` places a stored host at read time, so a corrected rule
  reclassifies history.
  """

  @typedoc "A destination: host, explicit port (nil for the scheme's default) and scheme."
  @type t :: %{host: String.t(), port: pos_integer() | nil, scheme: String.t() | nil}

  @default_ports %{
    "http" => 80,
    "https" => 443,
    "ws" => 80,
    "wss" => 443,
    "ssh" => 22,
    "sftp" => 22,
    "scp" => 22,
    "git" => 9418,
    "ftp" => 21,
    "rsync" => 873,
    "postgres" => 5432,
    "postgresql" => 5432,
    "mysql" => 3306,
    "redis" => 6379,
    "rediss" => 6379,
    "mongodb" => 27_017
  }

  @scheme ~r/\A[a-z][a-z0-9+.-]{0,15}\z/
  @label ~r/\A[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?\z/
  @dynamic ["$", "`", "{", "}", "%", "<", ">", "*"]
  @host_bytes 253

  @doc """
  The destination of an absolute URL (`scheme://authority/...`), or
  `:dynamic` / `:error`.
  """
  @spec url(word :: String.t()) :: {:ok, t()} | :dynamic | :error
  def url(word) when is_binary(word) do
    case String.split(word, "://", parts: 2) do
      [scheme, rest] -> url(String.downcase(scheme), rest)
      [_no_scheme] -> :error
    end
  end

  defp url(scheme, rest) do
    if Regex.match?(@scheme, scheme),
      do: rest |> authority() |> host_port(scheme),
      else: :error
  end

  @origin_schemes ~w(http https)
  @origin_bytes 255

  @doc """
  The origin of an `http`/`https` URL as one string: scheme, lowercase host,
  a port only when it is not the scheme's default, and an IPv6 literal in
  brackets (`https://mcp.example.com`, `http://[::1]:8080`). Path, query and
  fragment never ride along, and an origin longer than 255 bytes is no origin.

  Userinfo is dropped by default (`userinfo: :strip`), so a redacted
  `https://[REDACTED:fp:…]@host/` still names its host. `userinfo: :reject`
  refuses a URL that carries any, for a source that never sends one (Codex's
  `Url::origin()`), where it means the value is not what it claims.

  The one origin rule for every reader that keeps a server's URL: Codex's
  MCP telemetry (`Ixway.Execution.OTLPLogs`) and the MCP servers a request
  declares to its provider (`Ixway.Observe.MCPDeclarations`).
  """
  @spec origin(url :: term(), opts :: [userinfo: :strip | :reject]) :: String.t() | nil
  def origin(url, opts \\ [])

  def origin(url, opts) when is_binary(url) and byte_size(url) <= 8_192 do
    with true <- String.valid?(url),
         false <- opts[:userinfo] == :reject and userinfo?(url),
         {:ok, %{scheme: scheme, host: host, port: port}} when scheme in @origin_schemes <-
           url(url) do
      host = if String.contains?(host, ":"), do: "[" <> host <> "]", else: host
      origin = scheme <> "://" <> host <> if(port, do: ":#{port}", else: "")
      if byte_size(origin) <= @origin_bytes, do: origin
    else
      _not_an_origin -> nil
    end
  end

  def origin(_url, _opts), do: nil

  defp userinfo?(url) do
    case String.split(url, "://", parts: 2) do
      [_scheme, rest] ->
        rest |> String.split(["/", "?", "#"], parts: 2) |> hd() |> String.contains?("@")

      [_no_scheme] ->
        false
    end
  end

  @doc """
  The destination of a URL, or of a bare `host[:port][/path]` word read
  with `default_scheme` (curl's `localhost:4000/api`). A bare word must
  look like a network name — a dot, `localhost` or an IP literal — so a
  file name is never a host.
  """
  @spec loose(word :: String.t(), default_scheme :: String.t()) :: {:ok, t()} | :dynamic | :error
  def loose(word, default_scheme) when is_binary(word) do
    cond do
      String.contains?(word, "://") -> url(word)
      bare_host?(word) -> word |> authority() |> host_port(default_scheme)
      dynamic?(word) -> :dynamic
      true -> :error
    end
  end

  # `example.com`, `api.example.com:8443/x`, `localhost:3000`, `127.0.0.1`,
  # `[::1]:8080`. Not `./x`, `-o`, `@file`, `README.md:3` (no port digits).
  defp bare_host?(word) do
    case String.valid?(word) and word |> authority() |> split_port() do
      {host, _port} -> bare_name?(String.downcase(host))
      _not_host -> false
    end
  end

  defp bare_name?("localhost"), do: true

  defp bare_name?(host) do
    (String.valid?(host) and ip?(host)) or
      (String.contains?(host, ".") and valid_name?(host) and
         not String.match?(
           host,
           ~r/\.(?:md|txt|json|ya?ml|toml|exs?|js|ts|py|rb|go|rs|lock|sh|log|html?|css|csv)\z/
         ))
  end

  @doc """
  `[user@]host[:port]` as ssh, scp and git's scp-like syntax state it. The
  user is dropped; `port` is the one an option stated (`-p 2222`).
  """
  @spec user_host(spec :: String.t(), scheme :: String.t(), port :: pos_integer() | nil) ::
          {:ok, t()} | :dynamic | :error
  def user_host(spec, scheme, port \\ nil) do
    case spec |> authority() |> host_port(scheme) do
      {:ok, %{port: nil} = address} -> {:ok, %{address | port: explicit(port, scheme)}}
      other -> other
    end
  end

  @doc "A host alone (an option's value: `psql -h db.internal`)."
  @spec host(word :: String.t(), scheme :: String.t() | nil, port :: pos_integer() | nil) ::
          {:ok, t()} | :dynamic | :error
  def host(word, scheme, port \\ nil) do
    case normalize(word) do
      {:ok, host} -> {:ok, %{host: host, port: explicit(port, scheme), scheme: scheme}}
      other -> other
    end
  end

  @doc "A port word, or nil when it is not a literal port."
  @spec port(word :: String.t() | nil) :: pos_integer() | nil
  def port(word) when is_binary(word) do
    case Integer.parse(word) do
      {port, ""} when port in 1..65_535 -> port
      _other -> nil
    end
  end

  def port(_word), do: nil

  @doc "True when a word is built at run time, so its destination is not on the wire."
  @spec dynamic?(word :: String.t()) :: boolean()
  def dynamic?(word), do: String.contains?(word, @dynamic)

  # The authority: after any scheme, before the path, query or fragment,
  # with userinfo dropped.
  defp authority(rest) do
    rest
    |> String.split(["/", "?", "#"], parts: 2)
    |> hd()
    |> String.split("@")
    |> List.last()
  end

  defp host_port(authority, scheme) do
    with {host, port} <- split_port(authority),
         {:ok, host} <- normalize(host) do
      {:ok, %{host: host, port: explicit(port(port), scheme), scheme: scheme}}
    else
      :error -> if dynamic?(authority), do: :dynamic, else: :error
      :dynamic -> :dynamic
    end
  end

  defp split_port("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [host, ""] -> {host, nil}
      [host, ":" <> port] -> {host, port}
      _other -> :error
    end
  end

  defp split_port(authority) do
    case String.split(authority, ":") do
      [host] -> {host, nil}
      [host, port] -> if port(port) || dynamic?(port), do: {host, port}, else: :error
      # An unbracketed IPv6 literal.
      _many -> {authority, nil}
    end
  end

  defp explicit(nil, _scheme), do: nil

  defp explicit(port, scheme),
    do: if(Map.get(@default_ports, scheme) == port, do: nil, else: port)

  defp normalize(word) do
    host =
      if String.valid?(word), do: word |> String.downcase() |> String.trim_trailing("."), else: ""

    cond do
      host == "" or byte_size(host) > @host_bytes -> :error
      ip?(host) or valid_name?(host) -> {:ok, host}
      dynamic?(host) -> :dynamic
      true -> :error
    end
  end

  defp valid_name?(host) do
    String.valid?(host) and host |> String.split(".") |> Enum.all?(&Regex.match?(@label, &1))
  end

  defp ip?(host), do: match?({:ok, _ip}, :inet.parse_strict_address(String.to_charlist(host)))

  @doc """
  Where a stored host sits: `"loopback"` (this machine), `"private"`
  (RFC 1918, link-local, CGNAT, unique-local, `.local`/`.internal`-style
  and single-label names), `"public"`, or `"unknown"` for no host.
  """
  @spec scope(host :: String.t() | nil) :: String.t()
  def scope(nil), do: "unknown"

  def scope(host) when is_binary(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, ip} -> ip_scope(ip)
      {:error, _not_ip} -> name_scope(host)
    end
  end

  @private_suffixes ~w(.local .internal .lan .home .home.arpa .corp .intranet .localdomain .test)

  defp name_scope(host) do
    cond do
      host == "localhost" or String.ends_with?(host, ".localhost") -> "loopback"
      not String.contains?(host, ".") -> "private"
      String.ends_with?(host, @private_suffixes) -> "private"
      true -> "public"
    end
  end

  defp ip_scope({127, _, _, _}), do: "loopback"
  defp ip_scope({0, 0, 0, 0}), do: "loopback"
  defp ip_scope({0, 0, 0, 0, 0, 0, 0, 1}), do: "loopback"
  defp ip_scope({10, _, _, _}), do: "private"
  defp ip_scope({172, b, _, _}) when b in 16..31, do: "private"
  defp ip_scope({192, 168, _, _}), do: "private"
  defp ip_scope({169, 254, _, _}), do: "private"
  defp ip_scope({100, b, _, _}) when b in 64..127, do: "private"
  defp ip_scope({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF, do: "private"
  defp ip_scope({a, _, _, _, _, _, _, _}) when a in 0xFE80..0xFEBF, do: "private"
  defp ip_scope(_ip), do: "public"
end
