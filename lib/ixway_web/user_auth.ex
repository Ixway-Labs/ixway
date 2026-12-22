defmodule IxwayWeb.UserAuth do
  @moduledoc """
  Session handling and route protection for authenticated users.

  Provides the router plugs (`fetch_current_scope_for_user`,
  `require_authenticated_user`) and the matching LiveView `on_mount` hooks.
  Both assign `@current_scope`. (The magic-link variant of `phx.gen.auth`
  ships no `redirect_if_user_is_authenticated` plug — registration and login
  simply work for an already-authenticated user.)
  """

  use IxwayWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  alias Ixway.Accounts
  alias Ixway.Accounts.{Assurance, Scope}
  alias IxwayWeb.{BrowserSession, Configure}
  alias IxwayWeb.Configure.{ProjectsTab, Review}

  @remember_me_cookie "_ixway_web_user_remember_me"
  @remember_me_options [sign: true, same_site: "Lax"]
  @expired_message "Your session expired. Sign in again to continue."

  @settings_return_paths Enum.map(
                           ~w(gateway routing access privacy insights integrations system operations activity security),
                           &("/settings?" <> URI.encode_query(%{section: &1}))
                         )

  # Configure's addresses (`IxwayWeb.Configure`): every area, and every tab of
  # an area that is not its first, plus the `section=` spellings of the Instance
  # area that predate its tabs. Spelled out here, not read from that module, so
  # this one — compiled by the router — stays independent of it;
  # `configure_return_paths_test.exs` holds the two to each other.
  @configure_tabs %{
    "providers" => ~w(subscriptions pools local cloud),
    "routing" => ~w(policy judges experiments advanced),
    # Sign-in is the retired name of Security, still accepted like Tariffs.
    "access" => ~w(permissions projects credentials secrets security signin audit),
    # Tariffs and Feeds are retired Pricing tabs: their addresses open
    # Prices, and stay accepted like the other retired addresses.
    "pricing" => ~w(prices baseline tariffs feeds),
    "optimization" => ~w(caching prompt_cache semantic_cache),
    # `claims` is Unassigned Activity's retired address, still accepted.
    "organization" => ~w(people unassigned claims),
    # `extraction` is a retired Intelligence tab; its address opens Features.
    "intelligence" => ~w(overview extraction connections labeling categories ask local advanced),
    "instance" => ~w(system operations integrations topology)
  }
  # `backends` is Providers & Models' address before ADR-0248; it redirects.
  @configure_return_paths ~w(setup mcp-changes providers backends routing pricing optimization organization access data intelligence instance)
                          |> Enum.map(&("/configure/" <> &1))
                          |> Kernel.++(
                            for {area, tabs} <- @configure_tabs,
                                tab <- tabs,
                                do: "/configure/#{area}?" <> URI.encode_query(%{tab: tab})
                          )
                          |> Kernel.++(
                            Enum.map(
                              ~w(security integrations operations activity),
                              &("/configure/instance?" <> URI.encode_query(%{section: &1}))
                            )
                          )

  @provider_setup_paths ~w(/configure/providers?new=backend /configure/providers?new=backend&tab=local /configure/providers?new=backend&tab=cloud /configure/providers?new=backend&tab=subscriptions /configure/providers?new=provider&tab=cloud /configure/providers?new=chatgpt)

  # The retired addresses stay accepted for one release: a link minted before
  # the move still signs in, and the redirect then carries it to the area.
  @login_return_paths ~w(/settings /users/settings /access /keys /keys?type=platform /connect /me/keys /me/keys?type=platform /me/keys?type=mcp /me/keys/connect /users/security /workspace /gateway /fleet /fleet/traffic /routing /me/jobs /workload/jobs /gateway/queue) ++
                        @settings_return_paths ++ @configure_return_paths ++ @provider_setup_paths
  @privileged_return_paths ~w(/workspace /settings /access /keys /keys?type=platform /connect /me/keys /me/keys?type=platform /me/keys?type=mcp /me/keys/connect /gateway /fleet /fleet/traffic /routing /me/jobs /workload/jobs /gateway/queue) ++
                             @settings_return_paths ++
                             @configure_return_paths ++ @provider_setup_paths
  @oidc_browse_paths ~w(/workspace /gateway /fleet /fleet/traffic /routing /me/jobs /workload/jobs /gateway/queue)
  @codex_return_prefixes [
    "/settings?section=access&codex_account=",
    "/settings?section=gateway&codex_account=",
    "/configure/organization?codex_account=",
    "/configure/providers?codex_account=",
    "/configure/backends?codex_account=",
    "/configure/pricing?codex_account="
  ]
  @account_return_paths Enum.map(
                          @privileged_return_paths,
                          &("/users/settings?" <> URI.encode_query(%{return_to: &1}))
                        )
  @security_return_paths Enum.map(
                           @login_return_paths -- ["/users/security"],
                           &("/users/security?" <> URI.encode_query(%{return_to: &1}))
                         )

  @doc """
  Validates an optional login destination supplied by a client.

  Only exact application paths and a canonical Codex reconnect destination are
  accepted. This does not restrict the
  existing server-owned `:user_return_to` session value used by route protection.
  """
  @spec safe_return_to(value :: term()) :: String.t() | nil
  def safe_return_to(value) when value in @login_return_paths, do: value
  def safe_return_to(value) when value in @security_return_paths, do: value
  def safe_return_to(value) when value in @account_return_paths, do: value
  def safe_return_to("/users/mcp/consent" = path), do: path

  # The encrypted continuation is transport for ordinary login. It resolves
  # to a dashboard destination only after it matches the authenticated account.
  def safe_return_to("/users/log-in?resume=" <> token), do: BrowserSession.login_path(token)

  @batch_return_prefixes Enum.map(~w(/me/jobs /workload/jobs /gateway/queue), &(&1 <> "?batch="))

  for prefix <- @codex_return_prefixes ++ @batch_return_prefixes do
    def safe_return_to(unquote(prefix) <> id = path) do
      if Regex.match?(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/, id),
        do: path
    end
  end

  # A control-MCP plan or credential page (ADR-0281): sign-in and step-up
  # come back to the plan or entry the person was deciding. Only a
  # well-formed plan id or entry token rides in.
  def safe_return_to("/configure/mcp-changes/credential/" <> raw = path) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, raw), do: path
  end

  def safe_return_to("/configure/mcp-changes/" <> id = path) do
    if Regex.match?(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/, id),
      do: path
  end

  # A Configure page with a review draft carried through sign-in
  # (`IxwayWeb.Configure.Review.return_path/1`). Only the page's own canonical
  # address with a well-formed token is accepted, so nothing else can ride in.
  def safe_return_to("/configure/" <> _rest = path) do
    with %URI{path: "/configure/" <> slug, query: query} when is_binary(query) <- URI.parse(path),
         %{"draft" => token} = params <- URI.decode_query(query),
         true <- Map.keys(params) -- ["draft", "tab"] == [],
         true <- Review.token?(token),
         %{} <- Configure.area(slug),
         ^path <- Configure.tab_path(slug, params["tab"], draft: token) do
      path
    else
      _ -> nil
    end
  end

  def safe_return_to("/users/security?return_to=" <> encoded = path),
    do: nested_return_to(path, encoded, &security_path/1)

  def safe_return_to("/users/settings?return_to=" <> encoded = path),
    do: nested_return_to(path, encoded, &account_settings_path/1)

  def safe_return_to(_value), do: nil

  defp nested_return_to(path, encoded, path_fun) do
    destination = URI.decode_www_form(encoded)
    if privileged_return_to?(destination) and path_fun.(destination) == path, do: path
  end

  @doc "Opaque session reference for refreshing other tabs; never an authentication credential."
  @spec browser_session_id(Scope.t() | nil) :: String.t()
  def browser_session_id(%Scope{auth_session_id: id}) when is_binary(id),
    do: :crypto.hash(:sha256, id) |> Base.url_encode64(padding: false)

  def browser_session_id(_scope), do: "anonymous"

  @doc "Whether a login destination requests fresh privileged authentication."
  @spec privileged_return_to?(term()) :: boolean()
  def privileged_return_to?("/users/mcp/consent"), do: true

  def privileged_return_to?("/configure/" <> _rest = value)
      when value not in @configure_return_paths,
      do: safe_return_to(value) == value

  def privileged_return_to?(value),
    do:
      value in @privileged_return_paths or
        (is_binary(value) and
           Enum.any?(
             @codex_return_prefixes ++ @batch_return_prefixes,
             &String.starts_with?(value, &1)
           ) and
           safe_return_to(value) == value)

  @doc "Whether the OIDC request needs verification for the return destination."
  @spec oidc_privileged_return_to?(term()) :: boolean()
  def oidc_privileged_return_to?(destination) do
    privileged_return_to?(destination) and URI.parse(destination).path not in @oidc_browse_paths
  end

  @doc "Returns the login URL with an optional validated return destination."
  @spec login_path(destination :: term()) :: String.t()
  def login_path(destination \\ nil) do
    case safe_return_to(destination) do
      nil -> ~p"/users/log-in"
      "/users/log-in?resume=" <> _ = path -> path
      path -> ~p"/users/log-in?#{%{return_to: path}}"
    end
  end

  @doc "Returns the enrollment URL while retaining an exact application destination."
  @spec security_path(destination :: term()) :: String.t()
  def security_path(destination \\ nil) do
    if (destination in @login_return_paths or privileged_return_to?(destination)) and
         destination != "/users/security",
       do: ~p"/users/security?#{%{return_to: destination}}",
       else: ~p"/users/security"
  end

  @doc "Returns password settings while retaining a privileged setup destination."
  @spec account_settings_path(term()) :: String.t()
  def account_settings_path(destination \\ nil) do
    if privileged_return_to?(destination),
      do: ~p"/users/settings?#{%{return_to: destination}}",
      else: ~p"/users/settings"
  end

  @doc """
  Logs the user in.

  Redirects to the session's `:user_return_to` path. An initial visit to `/` opens the account’s available home section.
  Without a requested destination, the account uses its post-login landing page.
  """
  @spec log_in_user(conn :: Plug.Conn.t(), user :: Accounts.User.t(), params :: map()) ::
          Plug.Conn.t()
  def log_in_user(conn, user, params \\ %{}) do
    user_return_to = get_session(conn, :user_return_to)

    conn = create_session(conn, user, params)

    if is_binary(get_session(conn, :user_token)) do
      {destination, verify_destination?} = post_login_path(conn, user, user_return_to)
      {conn, destination} = login_destination(conn, destination, verify_destination?)

      conn
      |> IxwayWeb.DeviceCookie.put(user.id)
      |> delete_session(:user_return_to)
      |> redirect(to: destination)
    else
      conn
      |> put_flash(:error, "Authentication could not be completed. Please log in again.")
      |> redirect(to: ~p"/users/log-in")
    end
  end

  defp post_login_path(conn, user, "/users/log-in?resume=" <> _ = ticket) do
    user_id = user.id

    case BrowserSession.resume(conn.secret_key_base, ticket) do
      {:ok, {^user_id, destination}} -> {destination, false}
      _ -> {landing_path(conn, user), false}
    end
  end

  defp post_login_path(conn, user, destination),
    do: {destination || landing_path(conn, user), true}

  # A primary login can succeed without the assurance needed at its destination.
  # Resolve the issued session, then take the remaining setup/verification step
  # rather than returning to a page that still offers the same sign-in action.
  defp login_destination(conn, destination, verify_destination?) do
    case Accounts.get_user_by_session_token(get_session(conn, :user_token)) do
      {user, _} ->
        home =
          if destination == "/",
            do: IxwayWeb.AccessPolicy.home_path(Scope.for_user(user)),
            else: destination

        if verify_destination?, do: assured_destination(conn, home, user), else: {conn, home}

      nil ->
        {conn
         |> renew_session(nil)
         |> assign(:current_scope, nil)
         |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
         |> clear_flash()
         |> put_flash(:error, "Authentication could not be completed. Please log in again."),
         login_path(if(verify_destination?, do: destination))}
    end
  end

  defp assured_destination(conn, destination, user) do
    scope = Scope.for_user(user)

    if destination_requires_assurance?(user, destination) and not Ixway.Access.assured?(scope) do
      remaining_verification(conn, destination, scope, user)
    else
      {conn, destination}
    end
  end

  defp destination_requires_assurance?(%{identity_source: "external"}, destination),
    do: oidc_privileged_return_to?(destination)

  defp destination_requires_assurance?(_user, destination), do: privileged_return_to?(destination)

  defp remaining_verification(conn, destination, scope, user) do
    cond do
      user.identity_source == "external" ->
        {conn
         |> put_flash(
           :info,
           "You are signed in. Protected changes require recent multi-factor verification from your identity provider."
         ), login_path(destination)}

      user.authenticated_method == "passkey" ->
        {put_flash(
           conn,
           :info,
           "Passkey verified. Sign in with your existing credentials to set up or refresh protected access."
         ), login_path(destination)}

      is_nil(user.hashed_password) ->
        {put_flash(
           conn,
           :info,
           "Email sign-in confirmed. Set a password to continue to the protected page."
         ), account_settings_path(destination)}

      Assurance.needs_enrollment?(scope) and
          user.authenticated_method == "password" ->
        {put_flash(
           conn,
           :info,
           "Password verified. Set up your authenticator to continue to the protected page."
         ), security_path(destination)}

      Assurance.needs_enrollment?(scope) ->
        {put_flash(
           conn,
           :info,
           "Email sign-in confirmed. Use your password next, then set up your authenticator to continue."
         ), login_path(destination)}

      true ->
        {conn
         |> clear_flash()
         |> put_flash(
           :error,
           if(is_nil(user.totp_secret),
             do:
               "Protected changes require a recent password sign-in. Authenticator setup is optional. Email sign-in lets you keep browsing.",
             else:
               "Protected changes require a recent password sign-in and a new authenticator code. Email sign-in lets you keep browsing."
           )
         ), login_path(destination)}
    end
  end

  @doc """
  Logs the user out.

  It clears all session data for safety. See renew_session.
  """
  @spec log_out_user(conn :: Plug.Conn.t(), redirect_to :: String.t()) :: Plug.Conn.t()
  def log_out_user(conn, redirect_to \\ ~p"/") do
    user_token = get_session(conn, :user_token) || conn.private[:logout_session_token]

    # Every session descended from this sign-in by reissue ends with it, and
    # each one's open sockets are disconnected.
    ended = if user_token, do: Accounts.delete_user_session_family(user_token), else: []
    disconnect_sessions(Enum.map(ended, &%{token: &1}))

    if live_socket_id = get_session(conn, :live_socket_id) do
      IxwayWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> renew_session(nil)
    |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
    |> redirect(to: redirect_to)
  end

  @doc "Loads the browser session from the session cookie or remembered credential."
  @spec fetch_current_scope_for_user(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def fetch_current_scope_for_user(conn, _opts) do
    conn = BrowserSession.capture(conn)

    case ensure_user_token(conn) do
      {token, conn} ->
        case Accounts.browser_session(token) do
          {:ok, user, deadlines} ->
            scope = Scope.for_user(user)

            conn
            |> assign(:current_scope, scope)
            |> assign(:http_browser_session, {token, scope, deadlines})
            |> maybe_resume_in_current_account(scope)

          {:error, reason} ->
            conn
            |> delete_session(:user_token)
            |> delete_session(:live_socket_id)
            |> delete_session(:user_remember_me)
            |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
            |> assign(:current_scope, nil)
            |> assign(:browser_auth_error, reason)
            |> handle_browser_auth_error(reason, token)
        end

      nil ->
        assign(conn, :current_scope, nil)
    end
  end

  defp maybe_resume_in_current_account(
         %{
           path_info: ["users", "log-in"],
           private: %{browser_session_recovery: {id, destination}}
         } = conn,
         %Scope{user: %{id: id}} = scope
       ) do
    destination =
      if destination == "/", do: IxwayWeb.AccessPolicy.home_path(scope), else: destination

    conn
    |> clear_flash()
    |> delete_session(:user_return_to)
    |> redirect(to: destination)
    |> halt()
  end

  defp maybe_resume_in_current_account(conn, _scope), do: conn

  defp handle_browser_auth_error(%{method: "GET"} = conn, :expired, token) do
    assign(conn, :expired_account_id, Accounts.expired_browser_session_account_id(token))
  end

  # The browser pipeline has checked CSRF and verified the cookie. Keep only
  # this request's revocation handle after clearing its authentication session.
  defp handle_browser_auth_error(
         %{method: "DELETE", path_info: ["users", "log-out"]} = conn,
         reason,
         token
       )
       when reason in [:expired, :invalid],
       do: put_private(conn, :logout_session_token, token)

  defp handle_browser_auth_error(conn, _reason, _token), do: conn

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, conn |> put_token_in_session(token) |> put_session(:user_remember_me, true)}
      else
        nil
      end
    end
  end

  defp create_session(conn, user, params) do
    session = Accounts.issue_browser_session(user, welcome: true)
    remember_me = get_session(conn, :user_remember_me)

    case session do
      {:ok, {token, first_login?}} ->
        conn
        |> renew_session(user)
        |> maybe_welcome(first_login?)
        |> put_token_in_session(token)
        |> maybe_write_remember_me_cookie(token, params, remember_me)

      {:error, :inactive_account} ->
        conn
        |> renew_session(nil)
        |> assign(:current_scope, nil)
        |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
    end
  end

  defp maybe_welcome(conn, true), do: put_flash(conn, :first_login, "welcome")
  defp maybe_welcome(conn, false), do: conn

  # Do not renew session if the user is already logged in
  # to prevent CSRF errors or data being lost in tabs that are still open
  defp renew_session(conn, user) when conn.assigns.current_scope.user.id == user.id do
    conn
  end

  # This function renews the session ID and erases the whole
  # session to avoid fixation attacks. If there is any data
  # in the session you may want to preserve after log in/log out,
  # you must explicitly fetch the session data before clearing
  # and then immediately set it after clearing, for example:
  #
  #     defp renew_session(conn, _user) do
  #       delete_csrf_token()
  #       preferred_locale = get_session(conn, :preferred_locale)
  #
  #       conn
  #       |> configure_session(renew: true)
  #       |> clear_session()
  #       |> put_session(:preferred_locale, preferred_locale)
  #     end
  #
  defp renew_session(conn, _user) do
    delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}, _),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, token, _params, true),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, _token, _params, _), do: conn

  defp write_remember_me_cookie(conn, token) do
    with {:ok, _user, %{hard_deadline: deadline, sampled_at: sampled_at}} <-
           Accounts.browser_session(token),
         max_age when max_age > 0 <- DateTime.diff(deadline, sampled_at) do
      conn
      |> put_session(:user_remember_me, true)
      |> put_resp_cookie(@remember_me_cookie, token, [max_age: max_age] ++ @remember_me_options)
    else
      _ -> delete_resp_cookie(conn, @remember_me_cookie, @remember_me_options)
    end
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, user_session_topic(token))
  end

  @doc """
  Disconnects existing sockets for the given tokens.
  """
  @spec disconnect_sessions(tokens :: [%{token: binary()}]) :: :ok
  def disconnect_sessions(tokens) do
    Enum.each(tokens, fn %{token: token} ->
      IxwayWeb.Endpoint.broadcast(user_session_topic(token), "disconnect", %{})
    end)
  end

  defp user_session_topic(token), do: "users_sessions:#{Base.url_encode64(token)}"

  @doc """
  Handles mounting and authenticating the current_scope in LiveViews.

  ## `on_mount` arguments

    * `:mount_current_scope` - Assigns current_scope
      to socket assigns based on user_token, or nil if
      there's no user_token or no matching user.

    * `:require_authenticated` - Authenticates the user from the session,
      and assigns the current_scope to socket assigns based
      on user_token.
      Redirects to login page if there's no logged user.

  ## Examples

  Use the `on_mount` lifecycle macro in LiveViews to mount or authenticate
  the `current_scope`:

      defmodule IxwayWeb.PageLive do
        use IxwayWeb, :live_view

        on_mount {IxwayWeb.UserAuth, :mount_current_scope}
        ...
      end

  Or use the `live_session` of your router to invoke the on_mount callback:

      live_session :authenticated, on_mount: [{IxwayWeb.UserAuth, :require_authenticated}] do
        live "/profile", ProfileLive, :index
      end
  """
  @spec on_mount(
          stage :: :mount_current_scope | :require_authenticated,
          params :: map() | :not_mounted_at_router,
          session :: map(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:cont | :halt, Phoenix.LiveView.Socket.t()}
  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont,
     mount_current_scope(socket, fn -> Accounts.browser_session(session["user_token"]) end)}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    {socket, result} = mount_browser_session(socket, session)

    socket =
      Phoenix.Component.assign(socket, :auth_source, IxwayWeb.AuthSource.for_socket(socket))

    case result do
      {:ok, %Scope{} = scope, deadlines} ->
        admit_authenticated_mount(socket, session, scope, deadlines)

      error ->
        {path, message} = mount_login_destination(socket, session, error)
        deny_mount(Phoenix.Component.assign(socket, :current_scope, nil), path, message)
    end
  end

  defp admit_authenticated_mount(socket, session, scope, deadlines) do
    socket = Phoenix.Component.assign(socket, :current_scope, scope)

    if IxwayWeb.AccessPolicy.mountable?(socket.view, scope) do
      static_deadlines = if not Phoenix.LiveView.connected?(socket), do: deadlines

      {:cont,
       socket
       |> IxwayWeb.PlatformUsagePolicy.attach()
       |> IxwayWeb.AccessPolicy.attach(session, static_deadlines)}
    else
      {path, message} = IxwayWeb.AccessPolicy.denial_response(socket.view, scope)
      deny_mount(socket, path, message)
    end
  end

  defp deny_mount(socket, path, message) do
    {:halt,
     socket
     |> Phoenix.LiveView.put_flash(:error, message)
     |> Phoenix.LiveView.redirect(to: path)}
  end

  @doc false
  @spec mount_browser_session(socket :: Phoenix.LiveView.Socket.t(), session :: map()) ::
          {Phoenix.LiveView.Socket.t(),
           {:ok, Scope.t(), Accounts.browser_session_times()} | {:error, :expired | :invalid}}
  def mount_browser_session(socket, session) do
    token = session["user_token"]

    if Phoenix.LiveView.connected?(socket) do
      {socket, read_browser_scope(token)}
    else
      # assign_new receives the same HTTP assigns on the disconnected render
      # and its children. Match the credential explicitly for nested mounts.
      socket = Phoenix.Component.assign_new(socket, :http_browser_session, fn -> nil end)

      case socket.assigns.http_browser_session do
        {^token, %Scope{} = scope, deadlines} -> {socket, {:ok, scope, deadlines}}
        _ -> {socket, read_browser_scope(token)}
      end
    end
  end

  defp read_browser_scope(token) do
    case Accounts.browser_session(token) do
      {:ok, user, deadlines} -> {:ok, Scope.for_user(user), deadlines}
      error -> error
    end
  end

  defp mount_login_destination(socket, session, {:error, :expired}) do
    account_id = Accounts.expired_browser_session_account_id(session["user_token"])

    path =
      expired_login_path(
        socket.endpoint.config(:secret_key_base),
        account_id,
        reconnect_path(socket) || session["browser_session_path"]
      )

    {path, @expired_message}
  end

  defp mount_login_destination(_socket, _session, _result),
    do: {~p"/users/log-in", "You must log in to access this page."}

  defp reconnect_path(socket) do
    if Phoenix.LiveView.connected?(socket) do
      params = Phoenix.LiveView.get_connect_params(socket) || %{}
      BrowserSession.path(params["browser_path"])
    end
  end

  @doc false
  @spec dashboard_session(conn :: Plug.Conn.t()) :: %{String.t() => String.t() | nil}
  def dashboard_session(conn),
    do: %{"browser_session_path" => BrowserSession.path(current_path(conn))}

  @doc false
  @spec expired_live_session(socket :: Phoenix.LiveView.Socket.t()) :: {String.t(), String.t()}
  def expired_live_session(socket) do
    {draft_path, lost_draft?} =
      case timeout_draft(socket) do
        {:ok, path, partial?} -> {path, partial?}
        {:error, :unavailable} -> {nil, true}
        :none -> {nil, false}
      end

    account_id = socket.assigns.current_scope.user.id
    secret = socket.endpoint.config(:secret_key_base)

    path =
      expired_login_path(
        secret,
        account_id,
        draft_path || socket.assigns[:browser_session_return_to]
      )

    message =
      if lost_draft?,
        do: @expired_message <> " Some unsaved changes could not be carried through sign-in.",
        else: @expired_message

    {path, message}
  end

  defp timeout_draft(%{view: IxwayWeb.AccessLive, assigns: %{tab: "projects"}} = socket) do
    flag_other_drafts(ProjectsTab.timeout_path(socket), map_size(socket.assigns.drafts) > 0)
  end

  defp timeout_draft(socket) do
    projects = socket.assigns[:projects_tab]
    flag_other_drafts(Review.timeout_path(socket), projects && map_size(projects.draft) > 0)
  end

  defp flag_other_drafts(result, flag) when flag in [nil, false], do: result
  defp flag_other_drafts({:ok, path, _partial?}, true), do: {:ok, path, true}
  defp flag_other_drafts(_result, true), do: {:error, :unavailable}

  defp expired_login_path(secret, account_id, destination) do
    ticket = BrowserSession.ticket(secret, account_id, destination || "/")
    BrowserSession.login_path(ticket) || ~p"/users/log-in"
  end

  defp mount_current_scope(socket, session) do
    socket =
      Phoenix.Component.assign(socket, :auth_source, IxwayWeb.AuthSource.for_socket(socket))

    Phoenix.Component.assign_new(socket, :current_scope, fn -> scope_from_session(session.()) end)
  end

  defp scope_from_session({:ok, user, _deadlines}), do: Scope.for_user(user)
  defp scope_from_session({:error, _reason}), do: nil

  @doc "Returns the path to redirect to after log in."
  # the user was already logged in, redirect to settings
  @spec signed_in_path(context :: Plug.Conn.t() | Phoenix.LiveView.Socket.t() | nil) :: String.t()
  def signed_in_path(%Plug.Conn{
        assigns: %{current_scope: %Scope{user: %Accounts.User{}} = scope}
      }) do
    IxwayWeb.AccessPolicy.landing_path(scope)
  end

  def signed_in_path(%Phoenix.LiveView.Socket{
        assigns: %{current_scope: %Scope{user: %Accounts.User{}} = scope}
      }),
      do: IxwayWeb.AccessPolicy.landing_path(scope)

  def signed_in_path(_), do: "/me"

  # The session being created is not yet on the conn; resolve the account itself.
  defp landing_path(conn, user) do
    case Ixway.Access.scope(user) do
      nil -> signed_in_path(conn)
      scope -> IxwayWeb.AccessPolicy.landing_path(scope)
    end
  end

  @doc """
  Plug for routes that require the user to be authenticated.
  """
  @spec require_authenticated_user(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def require_authenticated_user(conn, _opts) do
    cond do
      conn.assigns.current_scope && conn.assigns.current_scope.user ->
        conn

      conn.assigns[:browser_auth_error] == :expired ->
        path = if conn.method == "GET", do: BrowserSession.path(current_path(conn))
        login = expired_login_path(conn.secret_key_base, conn.assigns[:expired_account_id], path)

        conn
        |> delete_session(:user_return_to)
        |> put_flash(:error, @expired_message)
        |> redirect(to: login)
        |> halt()

      true ->
        conn
        |> put_flash(:error, "You must log in to access this page.")
        |> maybe_store_return_to()
        |> redirect(to: ~p"/users/log-in")
        |> halt()
    end
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn
end
