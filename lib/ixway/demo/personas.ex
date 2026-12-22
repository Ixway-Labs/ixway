defmodule Ixway.Demo.Personas do
  @moduledoc """
  Local showcase accounts and immutable personal fixture custody.

  Admission uses the normal invitation and magic-link verification path, with
  locally generated capabilities consumed immediately, through the local mailbox only.
  Fixture keys are issued already revoked and their plaintext is discarded.
  Existing keys are verified, never relabeled. Initial passwords live only in a
  database-, anchor- and specification-bound local 0600 credential file, never receipts or fixtures; `set_password/3` accepts a local secret
  for the ordinary password sign-in flow after preparation.

  The engineering leader combines the shipped unit-scoped leader preset with
  explicit analyst access to the default project for team queries and personal custody.
  Organizational reads still resolve only the Engineering unit and descendants.
  Other personas use their presets without this additional membership.
  Older unpublished credential files without the anchor and specification are
  incompatible; use a fresh owned database and credential file for this revision.
  """
  import Bitwise
  import Ecto.Query
  alias Ixway.{Access, Accounts, Org, Repo}
  alias Ixway.Access.Presets
  alias Ixway.Accounts.{Admission, UserToken}
  alias Ixway.Demo.{Catalog, Safety}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Keys}

  alias IxwayWeb.{Endpoint, UserSessionController}
  alias Phoenix.Controller
  alias Plug.{Conn, Test}

  @personas %{
    owner: "e27",
    individual: "e07",
    engineering_leader: "e01",
    finance: "e29",
    platform_operator: "e02"
  }

  @doc "Maps fictional employee IDs to account presets, email addresses and personal key names."
  @spec specs() :: map()
  def specs do
    Map.new(Catalog.employees(), fn employee ->
      preset =
        case employee.id do
          "e27" -> :owner
          "e01" -> {:leader, unit_scoped: true}
          "e29" -> :finance
          "e02" -> :platform_operator
          _ -> :builder
        end

      {employee.id,
       %{
         email: employee.slug <> "@larkspur.example",
         preset: preset,
         key_name: Catalog.namespace() <> ":showcase:" <> employee.slug
       }}
    end)
  end

  @doc "Lists the personal credential names reserved by the showcase."
  @spec key_names() :: [String.t()]
  def key_names, do: specs() |> Map.values() |> Enum.map(& &1.key_name)

  @doc "Lists the account addresses belonging to the fictional workforce."
  @spec emails() :: [String.t()]
  def emails, do: specs() |> Map.values() |> Enum.map(& &1.email)

  @doc "Maps each selectable role to its authored employee ID."
  @spec personas() :: map()
  def personas, do: @personas

  @doc "Prepares every employee before replay; roster contains people and units by catalog id."
  @spec run(map(), map()) :: {:ok, map()} | {:error, term()}
  def run(context, roster) do
    with :ok <- Safety.validate_context(context, phase: :showcase) do
      prepare(context, roster)
    end
  end

  defp prepare(context, roster) do
    credentials(context)
    scope = ensure_owner() |> signed_scope(context)

    try do
      users = Map.new(specs(), &prepare_user(&1, scope, context, roster))
      keys = Map.new(users, fn {id, user} -> {id, ensure_key(scope, user, specs()[id])} end)
      {:ok, %{users: users, keys: keys, personas: @personas, employees: map_size(users)}}
    after
      delete_session(scope)
    end
  catch
    {:demo_personas_error, reason} -> {:error, reason}
  end

  defp prepare_user({id, spec}, scope, context, roster) do
    user = if id == @personas.owner, do: scope.user, else: ensure_user(scope, spec)
    ensure_password(user, context)
    user = prepare_custody(scope, user, id, spec)
    user = configure(scope, user, spec)
    link_account(scope, roster.people[id], user)
    ensure_unit(scope, id, user, roster)
    {id, Accounts.get_user!(user.id)}
  end

  defp prepare_custody(scope, user, id, spec) do
    user =
      if is_nil(Repo.get_by(Key, name: spec.key_name)) and id != @personas.owner,
        do: configure(scope, user, %{preset: :builder}),
        else: user

    ensure_key(scope, user, spec)
    user
  end

  defp link_account(scope, person, user) do
    if person.user_id && person.user_id != user.id, do: fail(:foreign_account_link)
    if person.user_id != user.id, do: unwrap(Org.link_account(scope, person.id, user.id))
  end

  defp ensure_unit(scope, id, user, roster) when id == @personas.engineering_leader do
    unit = Map.fetch!(roster.units, "engineering")
    {:ok, grants} = Access.unit_grants(scope, user.id)

    unless Enum.any?(grants, &(&1.org_unit_id == unit.id)),
      do: unwrap(Access.put_unit_grant(scope, user.id, unit.id))
  end

  defp ensure_unit(_scope, _id, _user, _roster), do: :ok

  defp ensure_owner do
    email = specs()[@personas.owner].email

    case Accounts.get_user_by_email(email) do
      nil -> email |> Admission.bootstrap_owner() |> unwrap()
      %{role: "owner", status: "active"} = user -> user
      _ -> fail(:invalid_demo_owner)
    end
  end

  defp ensure_user(scope, spec) do
    case Accounts.get_user_by_email(spec.email) do
      nil ->
        {_invitation, token} =
          unwrap(Admission.invite(scope, %{email: spec.email, role: "member"}))

        Admission.register(%{email: spec.email, invitation_token: token})
        |> unwrap()
        |> verify(:accept)

      %{status: "active"} = user ->
        user

      %{status: "pending"} = user ->
        verify(user, :accept)

      _ ->
        fail(:invalid_demo_account)
    end
  end

  defp verify(user, decision) do
    ref = make_ref()

    try do
      unwrap(
        Accounts.deliver_login_instructions(user, fn token ->
          Process.put(ref, token)
          "http://127.0.0.1/users/log-in/" <> token
        end)
      )

      token = Process.get(ref) || fail(:local_login_delivery_failed)
      {verified, _expired} = unwrap(Accounts.login_user_by_magic_link(token, decision))
      verified
    after
      Process.delete(ref)
    end
  end

  defp configure(_scope, user, %{preset: :owner}), do: user

  defp configure(scope, user, spec) do
    {:ok, settings} = Presets.resolve(spec.preset)
    grants = Access.scope(user).project_grants

    if is_nil(settings.grant) and settings.role != "leader" do
      Enum.each(grants, fn grant ->
        unwrap(Access.revoke_grant(scope, grant.id, grant.lock_version))
      end)
    end

    user = Accounts.get_user!(user.id)
    grants = Access.scope(user).project_grants

    user =
      if account_matches?(user, settings),
        do: user,
        else: unwrap(Presets.apply(scope, user, spec.preset))

    grant_settings =
      if settings.role == "leader",
        do: %{
          role: "analyst",
          bits: %{
            people_read: true,
            content_read: false,
            export_aggregate: true,
            export_content: false
          }
        },
        else: settings.grant

    existing = Enum.find(grants, &(&1.project_id == Project.default_id()))

    if grant_settings && not grant_matches?(existing, grant_settings) do
      unwrap(
        Access.put_grant(
          scope,
          user.id,
          Map.merge(
            grant_settings.bits,
            %{project_id: Project.default_id(), role: grant_settings.role}
          ),
          existing && existing.lock_version
        )
      )
    end

    Accounts.get_user!(user.id)
  end

  defp account_matches?(user, settings) do
    user.role == settings.role and user.self_content == settings.self_content and
      user.unit_scoped == settings.unit_scoped and
      Enum.all?(settings.user_bits, fn {field, value} -> Map.get(user, field) == value end)
  end

  defp grant_matches?(nil, _settings), do: false

  defp grant_matches?(grant, settings),
    do:
      grant.role == settings.role and
        Enum.all?(settings.bits, fn {field, value} -> Map.get(grant, field) == value end)

  defp ensure_key(scope, user, spec) do
    case Repo.get_by(Key, name: spec.key_name) do
      nil ->
        case Keys.create_key(scope, %{
               name: spec.key_name,
               project_id: Project.default_id(),
               owner_user_id: user.id,
               status: "revoked",
               raw_capture: true
             }) do
          {:ok, key, _discarded} -> key
          {:error, reason} -> fail(reason)
        end

      %{custody_kind: "personal", owner_user_id: id, status: "revoked"} = key
      when id == user.id ->
        key

      _ ->
        fail(:invalid_demo_key_custody)
    end
  end

  @doc "Runs a local callback under a normally authenticated persona, then revokes its session."
  @spec with_session(map(), atom(), (term() -> term())) :: term()
  def with_session(context, persona, fun) do
    with :ok <- Safety.validate_context(context, phase: :showcase),
         employee_id when is_binary(employee_id) <- Map.get(@personas, persona),
         %{} = spec <- Map.get(specs(), employee_id),
         %{} = user <- Accounts.get_user_by_email(spec.email) do
      scope = signed_scope(user, context)

      try do
        fun.(scope)
      after
        delete_session(scope)
      end
    else
      nil -> {:error, :unknown_persona}
      error -> error
    end
  catch
    {:demo_personas_error, reason} -> {:error, reason}
  end

  defp delete_session(scope) do
    Repo.delete_all(from t in UserToken, where: t.id == ^scope.auth_session_id)
  end

  defp signed_scope(user, context) do
    password = ensure_password(user, context)

    conn =
      Test.conn(:post, "/users/log-in", %{
        "user" => %{"email" => user.email, "password" => password}
      })
      |> Test.init_test_session(%{})
      |> Conn.put_private(:phoenix_endpoint, Endpoint)
      |> Controller.fetch_flash()
      |> Conn.assign(:current_scope, nil)
      |> UserSessionController.call(UserSessionController.init(:create))

    token = Conn.get_session(conn, :user_token) || fail(:local_credentials_invalid)
    {signed_in, _at} = Accounts.get_user_by_session_token(token)
    Access.scope(signed_in)
  end

  defp ensure_password(user, context) do
    user = Accounts.get_user!(user.id)
    {path, credentials} = credentials(context)

    case credentials["passwords"][user.email] do
      password when is_binary(password) ->
        if is_nil(user.hashed_password), do: initialize_password(user, password)
        password

      nil ->
        if user.hashed_password, do: fail(:local_credentials_missing)
        password = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        persist_password(path, credentials, user.email, password)
        initialize_password(user, password)
        password

      _ ->
        fail(:local_credentials_invalid)
    end
  end

  defp initialize_password(user, password), do: unwrap(update_local_password(user, password))

  defp update_local_password(user, password) do
    verified = verify(user, :sign_in)
    token = Accounts.generate_user_session_token(verified) || fail(:local_session_failed)

    try do
      {authenticated, _at} = Accounts.get_user_by_session_token(token)
      Accounts.update_user_password(authenticated, %{password: password})
    after
      Accounts.delete_user_session_token(token)
    end
  end

  # `path` comes only from credentials/1, never an HTTP or LiveView parameter.
  # Replace that local operator-selected file atomically: the sibling name is
  # random, exclusive creation refuses existing entries, and mode 0600 is set
  # before writing password bytes. Rename replaces an entry, not its target.
  # sobelow_skip ["Traversal.FileModule"]
  defp persist_password(path, credentials, email, password) do
    updated = put_in(credentials, ["passwords", email], password)
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    {:ok, io} = File.open(temporary, [:write, :exclusive])
    :ok = File.chmod(temporary, 0o600)
    :ok = IO.binwrite(io, Jason.encode!(updated))
    :ok = File.close(io)
    :ok = File.rename(temporary, path)
  end

  # The path is the local operator's --credentials/config value, or a default
  # built from the Safety-validated database name. No endpoint accepts a path.
  # Existing entries must be regular private files with matching dataset/clock/
  # specification binding; creation is exclusive and made 0600 before writing.
  # This operator filesystem seam matches the offline source importers' boundary.
  # sobelow_skip ["Traversal.FileModule"]
  defp credentials(context) do
    path =
      Application.get_env(:ixway, :demo_credentials_path) ||
        Path.join(System.tmp_dir!(), "ixway-demo-" <> context.database <> "-credentials.json")

    binding = %{
      "database" => context.database,
      "dataset_id" => context.dataset_id,
      "anchored_at" => DateTime.to_iso8601(context.anchored_at),
      "specification" => context.specification
    }

    case File.lstat(path) do
      {:error, :enoent} ->
        data = Map.put(binding, "passwords", %{})

        case File.open(path, [:write, :exclusive]) do
          {:ok, io} ->
            :ok = File.chmod(path, 0o600)
            IO.binwrite(io, Jason.encode!(data))
            File.close(io)
            {path, data}

          {:error, _} ->
            fail(:local_credentials_create_failed)
        end

      {:ok, %{type: :regular, mode: mode}} when band(mode, 0o077) == 0 ->
        with {:ok, bytes} <- File.read(path),
             {:ok, data} <- Jason.decode(bytes),
             true <- is_map(data),
             true <- Map.take(data, Map.keys(binding)) == binding,
             true <- is_map(data["passwords"]) do
          {path, data}
        else
          _ -> fail(:local_credentials_binding_mismatch)
        end

      _ ->
        fail(:local_credentials_unsafe_file)
    end
  end

  @doc "Sets a supplied local password through the ordinary account command; never returns the secret."
  @spec set_password(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def set_password(context, employee_id, password) do
    with :ok <- Safety.validate_context(context, phase: :showcase),
         %{email: email} <- Map.get(specs(), employee_id),
         %{} = user <- Accounts.get_user_by_email(email) do
      {path, credentials} = credentials(context)

      with {:ok, {updated, _tokens}} <- update_local_password(user, password) do
        persist_password(path, credentials, updated.email, password)
        {:ok, %{employee_id: employee_id, email: updated.email}}
      end
    else
      nil -> {:error, :unknown_employee}
      error -> error
    end
  catch
    {:demo_personas_error, reason} -> {:error, reason}
  end

  defp fail(reason), do: throw({:demo_personas_error, reason})

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: fail(reason)
end
