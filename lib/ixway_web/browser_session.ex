defmodule IxwayWeb.BrowserSession do
  @moduledoc "Dashboard session deadlines and account-bound return after expiry."

  import Plug.Conn, except: [assign: 3, put_private: 3]
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, put_private: 3]

  alias Ixway.Query.Filter
  alias IxwayWeb.Filters

  @warning_ms :timer.minutes(2)

  @doc false
  @spec refresh(
          socket :: Phoenix.LiveView.Socket.t(),
          deadlines :: Ixway.Accounts.browser_session_times()
        ) :: Phoenix.LiveView.Socket.t()
  def refresh(socket, %{idle_deadline: idle, hard_deadline: hard, sampled_at: sampled_at}) do
    if connected?(socket) do
      {kind, deadline} = next_deadline(idle, hard)
      remaining = DateTime.diff(deadline, sampled_at, :millisecond)
      warning = if remaining <= @warning_ms, do: kind

      check_at =
        if warning, do: deadline, else: DateTime.add(deadline, -@warning_ms, :millisecond)

      socket
      |> assign(:browser_session_warning, warning)
      |> schedule(check_at, sampled_at)
    else
      socket
    end
  end

  defp next_deadline(nil, hard), do: {:hard, hard}

  defp next_deadline(idle, hard) do
    if DateTime.before?(idle, hard), do: {:idle, idle}, else: {:hard, hard}
  end

  defp schedule(
         %{private: %{browser_session_timer: {check_at, _ref}}} = socket,
         check_at,
         _sampled_at
       ),
       do: socket

  defp schedule(socket, check_at, sampled_at) do
    case socket.private[:browser_session_timer] do
      {_at, previous} -> Process.cancel_timer(previous)
      nil -> :ok
    end

    delay = max(1_000, DateTime.diff(check_at, sampled_at, :millisecond))
    ref = :erlang.start_timer(delay, self(), :browser_session_deadline)
    put_private(socket, :browser_session_timer, {check_at, ref})
  end

  @doc false
  @spec take_timer(socket :: Phoenix.LiveView.Socket.t(), ref :: reference()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :stale
  def take_timer(%{private: %{browser_session_timer: {_at, ref}}} = socket, ref),
    do: {:ok, put_private(socket, :browser_session_timer, nil)}

  def take_timer(_socket, _ref), do: :stale

  # This encrypted return can pass through the browser session cookie during
  # sign-in, like a review that explicitly requested privileged verification.
  @max_age 1800
  @max_ticket 2400
  @salt "expired browser session return"

  @pages ~w(/ /news /workspace /users/security /users/security/passkeys /users/settings
    /me /me/sessions /me/requests /me/outputs /me/findings /me/jobs /me/keys /me/keys/connect
    /organization /gateway /requests /sessions /turns /applications /insights /efficiency
    /efficiency/library /efficiency/repetition /agents/composition /agents/skills
    /agents/mcp-servers /agents/network /agents/bill-of-materials /routing /fleet /gateway/queue
    /workload /workload/jobs /spend /spend/reconcile /cache /savings /billing /waste
    /inference-debt /explore /views /dashboards /ask /api-docs /docs /docs/ixway /workforce /outputs
    /configure/mcp-changes)

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @trace ~r/\A[0-9a-f]{32}\z/
  @slug ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,159}\z/

  @doc "Canonical local dashboard GET for an ordinary session return."
  @spec path(value :: term()) :: String.t() | nil
  def path(value) when is_binary(value) and byte_size(value) <= 4096 do
    with true <- String.valid?(value),
         %URI{scheme: nil, authority: nil, path: path, query: query} <- URI.parse(value),
         true <- is_binary(path) do
      canonical_path(path, if(query, do: URI.decode_query(query), else: %{}))
    else
      _ -> nil
    end
  end

  def path(_), do: nil

  defp canonical_path("/configure/" <> area, params) do
    cond do
      IxwayWeb.Configure.area(area) ->
        IxwayWeb.Configure.tab_path(area, params["tab"] || params["section"])

      area == "mcp-changes" ->
        "/configure/mcp-changes"

      true ->
        detail_path("/configure/" <> area, params)
    end
  end

  defp canonical_path(path, params) when path in @pages, do: with_query(path, params)
  defp canonical_path(path, params), do: detail_path(path, params)

  defp detail_path(path, params), do: detail_path(String.split(path, "/"), path, params)

  defp detail_path(["", kind, id], path, params)
       when kind in ~w(requests sessions outputs efficiency dashboards),
       do: uuid_path(id, path, params)

  defp detail_path(["", "workspace", "requests", id], path, params),
    do: uuid_path(id, path, params)

  defp detail_path(["", "configure", "mcp-changes", id], path, _params),
    do: uuid_path(id, path, %{})

  defp detail_path(["", "applications", id, "runs"], path, params),
    do: uuid_path(id, path, params)

  defp detail_path(["", "applications", id, "runs", trace], path, params) do
    if Regex.match?(@trace, trace), do: uuid_path(id, path, params)
  end

  defp detail_path(["", "agents", type, slug], path, params) when type in ~w(skills mcp-servers),
    do: slug_path(slug, path, params)

  defp detail_path(["", "agents", "network", type, slug], path, params)
       when type in ~w(hosts categories),
       do: slug_path(slug, path, params)

  defp detail_path(["", "docs", slug], path, _params), do: slug_path(slug, path, %{})
  defp detail_path(_segments, _path, _params), do: nil

  defp uuid_path(id, path, params) do
    if Regex.match?(@uuid, id), do: with_query(path, params)
  end

  defp slug_path(slug, path, params) do
    if Regex.match?(@slug, slug), do: with_query(path, params)
  end

  defp with_query(path, params) do
    params
    |> Enum.filter(fn {key, value} -> return_param?(key, value) end)
    |> Enum.sort()
    |> case do
      [] -> path
      query -> path <> "?" <> URI.encode_query(query)
    end
  end

  defp return_param?(key, value)
       when key in ~w(project batch issue call org_unit principal session),
       do: Regex.match?(@uuid, value)

  defp return_param?("view", value), do: value in ~w(tree timeline billed replay)
  defp return_param?("tab", value), do: value in ~w(response routing raw)
  defp return_param?("turn", value), do: Regex.match?(~r/\A[0-9]{1,9}\z/, value)
  defp return_param?("window", value), do: match?({:ok, _}, Filter.cast_window(value))
  defp return_param?("via", value), do: not is_nil(Filters.via(%{"via" => value}))

  defp return_param?(key, value) when key in ~w(from to),
    do: match?({:ok, _}, Filter.cast_scalar(:timestamp, value))

  defp return_param?(_key, _value), do: false

  @doc false
  @spec ticket(
          secret :: binary(),
          account_id :: Ecto.UUID.t() | nil,
          destination :: String.t() | nil
        ) :: String.t() | nil
  def ticket(secret, account_id, destination)
      when is_binary(account_id) and is_binary(destination) do
    token = Plug.Crypto.encrypt(secret, @salt, {account_id, destination}, max_age: @max_age)
    if byte_size(token) <= @max_ticket, do: token
  end

  def ticket(_secret, _account_id, _destination), do: nil

  @doc false
  @spec login_path(token :: term()) :: String.t() | nil
  def login_path(token) when is_binary(token) and byte_size(token) <= @max_ticket do
    if Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, token), do: "/users/log-in?resume=" <> token
  end

  def login_path(_token), do: nil

  @doc false
  @spec capture(conn :: Plug.Conn.t()) :: Plug.Conn.t()
  def capture(%{method: "GET", path_info: ["users", "log-in" | _]} = conn) do
    destination =
      login_path(conn.query_params["resume"]) ||
        conn.query_params["return_to"] ||
        get_session(conn, :user_return_to)

    case resume(conn.secret_key_base, destination) do
      {:ok, account_destination} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("referrer-policy", "no-referrer")
        |> Plug.Conn.assign(:browser_session_recovery_path, destination)
        |> Plug.Conn.put_private(:browser_session_recovery, account_destination)

      _ ->
        conn
    end
  end

  def capture(conn), do: conn

  @doc false
  @spec resume(secret :: binary(), destination :: String.t() | nil) ::
          {:ok, {Ecto.UUID.t(), String.t()}} | {:error, atom()} | :error
  def resume(secret, "/users/log-in?resume=" <> token) when byte_size(token) <= @max_ticket do
    Plug.Crypto.decrypt(secret, @salt, token, max_age: @max_age)
  end

  def resume(_secret, _destination), do: :error
end
