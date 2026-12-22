defmodule Ixway.Admin.Plans do
  @moduledoc """
  Proposing, reviewing and applying control-MCP plans (ADR-0281 decision 5).

  - A harness proposes a plan with `propose/3`. The plan is bound to the
    person, the token and the token's revision, and it expires after
    `ttl_minutes/0`.
  - Every plan is applied from the approval page, by the person's assured
    browser session, through `approve/3`. Nothing applies a plan over MCP.
  - Approval rebuilds each operation's description against current state
    inside `Ixway.Commands.run_committed/5`. It refuses on digest drift, as
    ADR-0275 does, and applies every operation or none.
  - A drifted plan becomes `failed` with reason `"stale"`. `rebuild/2`
    proposes a fresh plan from the same operations, for the person to review
    again.

  ## Operations that build on earlier ones

  Every operation is described before any applies, at proposal and again at
  approval. An operation that exports `describe/3` receives the plan's
  earlier operations (`%{"kind", "params"}`, in order), so it can validate
  against the state they will leave, such as a topology with a provider
  added earlier in the plan (`Ixway.Admin.Operations.planned_topology/1`).
  Operations then apply in order in one transaction, each through its core
  writer and fenced on its own object, so a later one sees what the earlier
  ones wrote and nothing is applied unless all apply.

  ## Saved form and digest

  Operations are saved as `%{"kind", "params", "description"}`, converted to
  a JSON-safe form first (`json_safe/1`: atoms become strings, tuples lists,
  dates ISO 8601 text, decimals text). The digest (`digest/1`) is computed
  over a canonical encoding of that form, with sorted keys and numbers
  normalised, so the digest of the saved row equals the digest of a plan
  rebuilt from fresh descriptions. An operation's `fence` therefore reaches
  `apply/3` in its JSON form, as saved.

  A digest reads `v1-` followed by four groups of eight hex digits. It is
  short and grouped so the result pass in
  `Ixway.MCP.Toolsets.AdminSetup.Disclosure` does not take it for a token.

  Operation indexes in error sentences, `{:failed, index, message}` and a
  plan's outcome are 1-based; index 0 means no single operation failed.
  """

  import Ecto.Query

  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.{Operations, Plan}
  alias Ixway.Execution.Project
  alias Ixway.MCP.{Context, Grant, Tokens}
  alias Ixway.Security.Redact

  @ttl_minutes 60
  @max_operations 20
  @max_title 120
  @max_client 128
  @max_description_bytes 64 * 1024
  # A person's live proposals, and within them one token's: a runaway
  # harness on one token cannot take every slot the person has. Only
  # unexpired plans count, and a plan expires after `@ttl_minutes`, so stale
  # plans cannot pin either cap. Revisit both if the TTL ever grows.
  @max_pending 20
  @max_pending_per_token 10
  @max_message 300
  @list_limit 50
  @max_list_limit 200
  @expire_batch 500
  @rebuildable ~w(failed expired)

  @typedoc "Why a plan could not be approved."
  @type approve_error ::
          :not_found
          | :forbidden
          | :not_assured
          | :expired
          | :decided
          | :token_inactive
          | :stale
          | {:failed, index :: non_neg_integer(), message :: String.t()}

  @typedoc "One-time values an applied plan created, for the approval page only."
  @type reveal :: %{label: String.t(), value: String.t()}

  @doc "Minutes a proposed plan stays approvable."
  @spec ttl_minutes() :: pos_integer()
  def ttl_minutes, do: @ttl_minutes

  @doc "Most unexpired proposed plans one person may hold across their tokens."
  @spec max_pending() :: pos_integer()
  def max_pending, do: @max_pending

  @doc "Most unexpired proposed plans one token may hold, within `max_pending/0`."
  @spec max_pending_per_token() :: pos_integer()
  def max_pending_per_token, do: @max_pending_per_token

  @doc "Most operations one plan may carry."
  @spec max_operations() :: pos_integer()
  def max_operations, do: @max_operations

  @doc """
  Builds and saves a plan from harness operation arguments
  (`[%{"kind" => …, "args" => …}]`).

  It refuses when any operation is unknown, invalid, not permitted for the
  person or token, or cannot be described against current state. On a
  managed install it also refuses when a provider host fails `EgressGuard`.
  """
  @spec propose(context :: Context.t(), title :: String.t(), operations :: [map()]) ::
          {:ok, Plan.t()} | {:error, String.t()}
  def propose(%Context{scope: scope, grant: %Grant{} = grant} = context, title, operations) do
    with :ok <- writable(),
         {:ok, current} <- planner(scope, grant),
         {:ok, title} <- title(title),
         {:ok, requested} <- requested(operations),
         {:ok, cast} <- cast_all(requested) do
      save(current, grant, client_name(context.client), title, cast)
    end
  end

  def propose(_context, _title, _operations),
    do: {:error, "This token cannot plan changes."}

  @doc "One of the person's own plans."
  @spec get(scope :: Scope.t(), plan_id :: Ecto.UUID.t()) ::
          {:ok, Plan.t()} | {:error, :not_found}
  def get(scope, plan_id) do
    case fetch_own(scope, plan_id) do
      {:ok, plan} -> {:ok, present(plan, now())}
      error -> error
    end
  end

  @doc """
  A plan the scope may look at: its own (`:holder`), or an applied plan of
  another person (`:reader`) when the scope's role holds `operator_manage`,
  the authority that reads every configuration change the change log links
  to a plan. Only the holder may decide a plan; a reader sees it read-only.
  """
  @spec read(scope :: Scope.t(), plan_id :: Ecto.UUID.t()) ::
          {:ok, Plan.t(), :holder | :reader} | {:error, :not_found}
  def read(scope, plan_id) do
    case get(scope, plan_id) do
      {:ok, plan} -> {:ok, plan, :holder}
      {:error, :not_found} -> read_applied(scope, plan_id)
    end
  end

  defp read_applied(scope, plan_id) do
    with %Scope{actor_type: :human} = current <- Access.current(scope),
         true <- Access.permitted_for?(current, :operator_manage, nil),
         {:ok, plan_id} <- Ecto.UUID.cast(plan_id),
         %Plan{status: "applied"} = plan <- Repo.get(Plan, plan_id) do
      {:ok, plan, :reader}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  The person's plans, newest first. Options: `status` (a plan status;
  `"proposed"` lists those awaiting a decision, `"expired"` includes overdue
  ones not yet swept) and `limit` (default #{@list_limit}, at most
  #{@max_list_limit}).
  """
  @spec list(scope :: Scope.t(), opts :: keyword()) :: [Plan.t()]
  def list(scope, opts \\ []) do
    case user_id(scope) do
      nil ->
        []

      user_id ->
        now = now()
        limit = opts |> Keyword.get(:limit, @list_limit) |> min(@max_list_limit) |> max(1)

        from(p in Plan,
          where: p.user_id == ^user_id,
          order_by: [desc: p.inserted_at, desc: p.id],
          limit: ^limit
        )
        |> by_status(Keyword.get(opts, :status), now)
        |> Repo.all()
        |> Enum.map(&present(&1, now))
    end
  end

  @doc "The current holder's inbox, limited to the fields needed to link to a review."
  @spec pending_reviews(scope :: Scope.t()) :: [map()]
  def pending_reviews(scope) do
    case Access.current(scope) do
      %Scope{actor_type: :human, actor_id: id} ->
        from(p in Plan,
          where: p.user_id == ^id,
          order_by: [asc: p.expires_at, asc: p.id],
          limit: @max_pending,
          select: %{id: p.id, title: p.title, expires_at: p.expires_at}
        )
        |> by_status("proposed", now())
        |> Repo.all()

      _ ->
        []
    end
  end

  @doc "Subscribe to invalidations for the signed-in holder's MCP review inbox."
  @spec subscribe_reviews(scope :: Scope.t()) :: :ok | {:error, term()}
  def subscribe_reviews(%Scope{actor_type: :human, actor_id: id}),
    do: Phoenix.PubSub.subscribe(Ixway.PubSub, reviews_topic(id))

  defp reviews_topic(id), do: "ixway:mcp-reviews:#{id}"

  defp reviews_changed(plan) do
    Commands.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ixway.PubSub, reviews_topic(plan.user_id), :mcp_reviews_changed)
    end)
  end

  @doc "How many of the person's plans await a decision and have not expired."
  @spec pending_count(scope :: Scope.t()) :: non_neg_integer()
  def pending_count(scope) do
    case user_id(scope) do
      nil -> 0
      user_id -> pending(user_id, now())
    end
  end

  @doc """
  Re-describes a proposed plan against current state, without writing, so
  the page can warn before approval that it has drifted.
  """
  @spec check(scope :: Scope.t(), plan :: Plan.t()) :: :current | :stale | {:error, String.t()}
  def check(scope, %Plan{} = plan) do
    case redescribe(scope, plan) do
      {:ok, digest} when digest == plan.digest -> :current
      {:ok, _digest} -> :stale
      {:error, index, message} -> {:error, sentence(index, kind_at(plan, index), message)}
    end
  end

  @doc """
  Applies a proposed plan as the approving person, who must be its holder
  and freshly assured. `digest` is the digest the page showed.

  It returns the applied plan and any one-time reveals. The reveals are
  never persisted.

  A page event that already runs inside `Ixway.Commands.run/5` may call this:
  the plan is then applied by that enclosing command, which commits or rolls
  it back, so the page shows reveals only once its command committed. A
  refusal is recorded on the plan after the enclosing command finishes.

  Options:

    * `:public_url` — this gateway's public URL, supplied by the approval
      page. Operations that write it into a configuration (a harness bundle)
      read it from `Ixway.Commands.origin/0`; the harness never chooses it.
  """
  @spec approve(
          scope :: Scope.t(),
          plan_id :: Ecto.UUID.t(),
          digest :: String.t(),
          opts :: keyword()
        ) ::
          {:ok, Plan.t(), [reveal()]} | {:error, approve_error()}
  def approve(scope, plan_id, digest, opts \\ []) do
    now = now()

    with {:ok, plan} <- fetch_own(scope, plan_id),
         :ok <- proposed(plan),
         :ok <- unexpired(plan, now),
         :ok <- same_digest(plan, digest),
         :ok <- token_active(plan),
         :ok <- assured(scope) do
      apply_plan(scope, plan, Keyword.get(opts, :public_url))
    end
  end

  @doc "Rejects a proposed plan."
  @spec reject(scope :: Scope.t(), plan_id :: Ecto.UUID.t()) ::
          {:ok, Plan.t()} | {:error, :not_found | :decided}
  def reject(scope, plan_id) do
    with {:ok, plan} <- fetch_own(scope, plan_id) do
      Commands.run(
        scope,
        &holder?(&1, plan),
        fn -> reject_locked(scope, plan.id) end,
        fn -> {:error, :not_found} end,
        %{action: :mcp_plan_reject, resource: plan.id, correlation_id: plan.id}
      )
    end
  end

  @doc """
  Withdraws a proposed plan its own token made, over MCP. The plan closes as
  `rejected` with reason `"withdrawn"`, decided by its holder, and is
  audited as `mcp_plan_withdraw`. Another token's plan, or another
  person's, is not found; a decided plan stays as it is.
  """
  @spec withdraw(context :: Context.t(), plan_id :: Ecto.UUID.t()) ::
          {:ok, Plan.t()} | {:error, :not_found | :decided}
  def withdraw(%Context{scope: scope, grant: %Grant{token_id: token_id}}, plan_id) do
    case fetch_own(scope, plan_id) do
      {:ok, %Plan{token_id: ^token_id} = plan} ->
        Commands.run(
          scope,
          &holder?(&1, plan),
          fn -> withdraw_locked(scope, plan.id) end,
          fn -> {:error, :not_found} end,
          %{action: :mcp_plan_withdraw, resource: plan.id, correlation_id: plan.id}
        )

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Proposes a fresh plan from a stale or expired plan's operations, for review
  again. The source plan must be failed or expired, or proposed but drifted.
  The new plan keeps the title, client and token, which must still be active
  at the same revision.
  """
  @spec rebuild(scope :: Scope.t(), plan_id :: Ecto.UUID.t()) ::
          {:ok, Plan.t()} | {:error, String.t()}
  def rebuild(scope, plan_id) do
    now = now()

    with {:ok, plan} <- fetch_rebuild(scope, plan_id),
         :ok <- writable(),
         :ok <- rebuildable(scope, plan, now),
         {:ok, grant} <- token_grant(plan, now),
         # The token is unchanged since it proposed the source plan (same
         # revision), so its grant scopes still include admin:plan.
         {:ok, current} <- holder(scope, plan.user_id),
         {:ok, cast} <- recast(plan) do
      save(current, grant, plan.client, plan.title, cast)
    end
  end

  @doc "Marks overdue proposed plans expired, in one bounded batch. Called by the expiry worker."
  @spec expire_due(now :: DateTime.t()) :: non_neg_integer()
  def expire_due(now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    %{rows: rows} =
      Repo.query!(
        """
        WITH batch AS MATERIALIZED (
          SELECT id FROM mcp_plans WHERE status = 'proposed' AND expires_at < $1
          ORDER BY expires_at LIMIT $2 FOR UPDATE SKIP LOCKED
        )
        UPDATE mcp_plans AS plans
        SET status = 'expired', decided_at = $1, updated_at = $1, outcome = $3
        FROM batch WHERE plans.id = batch.id
        RETURNING plans.id, plans.token_id
        """,
        [now, @expire_batch, %{"reason" => "expired"}]
      )

    operator = Access.deployment_operator()

    for [id, token_id] <- rows do
      {:ok, id} = Ecto.UUID.load(id)
      {:ok, token_id} = Ecto.UUID.load(token_id)
      audit(operator, :mcp_plan_expire, id, :expired, %{token_id: token_id})
    end

    length(rows)
  end

  @doc """
  The digest of saved or rebuilt operations (`[%{"kind", "params",
  "description"}]`), over their JSON-safe canonical form.
  """
  @spec digest(operations :: [map()]) :: String.t()
  def digest(operations) when is_list(operations) do
    <<a::binary-size(4), b::binary-size(4), c::binary-size(4), d::binary-size(4), _::binary>> =
      operations
      |> json_safe()
      |> canonical()
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))

    "v1-" <> Enum.map_join([a, b, c, d], "-", &Base.encode16(&1, case: :lower))
  end

  @doc """
  The JSON-safe form a plan saves: string keys, atoms as strings, tuples as
  lists, dates as ISO 8601 and decimals as text.
  """
  @spec json_safe(term :: term()) :: term()
  def json_safe(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def json_safe(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def json_safe(%Date{} = value), do: Date.to_iso8601(value)
  def json_safe(%Time{} = value), do: Time.to_iso8601(value)
  def json_safe(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  def json_safe(%{__struct__: _} = struct), do: struct |> Map.from_struct() |> json_safe()

  def json_safe(%{} = map),
    do: Map.new(map, fn {key, value} -> {json_key(key), json_safe(value)} end)

  def json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)
  def json_safe(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> json_safe()
  def json_safe(value) when is_boolean(value) or is_nil(value) or is_number(value), do: value
  def json_safe(atom) when is_atom(atom), do: Atom.to_string(atom)
  def json_safe(text) when is_binary(text), do: json_text(text)
  def json_safe(other), do: inspect(other)

  # ── Proposing ────────────────────────────────────────────────────────────

  defp writable do
    if Commands.writable?(),
      do: :ok,
      else: {:error, "This installation is read-only; no plan can be made."}
  end

  defp planner(scope, %Grant{user_id: user_id} = grant) do
    with {:ok, current} <- holder(scope, user_id) do
      if Grant.has?(grant, :admin_plan),
        do: {:ok, current},
        else: {:error, "This token does not have the admin:plan scope."}
    end
  end

  defp holder(scope, user_id) do
    case Access.current(scope) do
      %Scope{actor_type: :human, actor_id: ^user_id} = current -> {:ok, current}
      _ -> {:error, "This token's holder can no longer plan changes."}
    end
  end

  defp title(title) when is_binary(title) do
    title = String.trim(title)

    if String.length(title) in 1..@max_title,
      do: {:ok, title},
      else: {:error, "The title must be 1 to #{@max_title} characters."}
  end

  defp title(_title), do: {:error, "The title must be 1 to #{@max_title} characters."}

  defp requested(operations) when is_list(operations) and operations != [] do
    if length(operations) <= @max_operations,
      do: {:ok, Enum.with_index(operations, 1)},
      else: {:error, "A plan carries 1 to #{@max_operations} operations."}
  end

  defp requested(_operations),
    do: {:error, "A plan carries 1 to #{@max_operations} operations."}

  defp cast_all(requested) do
    Enum.reduce_while(requested, {:ok, []}, fn {operation, index}, {:ok, acc} ->
      case cast_one(operation) do
        {:ok, module, params} -> {:cont, {:ok, [{index, module, params} | acc]}}
        {:error, kind, message} -> {:halt, {:error, sentence(index, kind, message)}}
      end
    end)
    |> case do
      {:ok, cast} -> {:ok, Enum.reverse(cast)}
      error -> error
    end
  end

  defp cast_one(%{"kind" => kind} = operation) when is_binary(kind) do
    with {:ok, args} <- args(operation),
         {:ok, module} <- module(kind),
         {:ok, params} <- module.cast(args) do
      {:ok, module, json_safe(params)}
    else
      {:error, message} -> {:error, kind, message}
    end
  end

  defp cast_one(_operation), do: {:error, nil, "each operation needs a \"kind\" and \"args\"."}

  defp args(%{"args" => args}) when is_map(args), do: {:ok, args}
  defp args(operation) when not is_map_key(operation, "args"), do: {:ok, %{}}
  defp args(_operation), do: {:error, "\"args\" must be an object."}

  defp module(kind) do
    case Operations.fetch(kind) do
      {:ok, module} -> {:ok, module}
      :error -> {:error, "unknown operation kind."}
    end
  end

  defp recast(%Plan{operations: operations}) do
    Enum.with_index(operations, 1)
    |> Enum.reduce_while({:ok, []}, fn {%{"kind" => kind, "params" => params}, index},
                                       {:ok, acc} ->
      case module(kind) do
        {:ok, module} -> {:cont, {:ok, [{index, module, params} | acc]}}
        {:error, message} -> {:halt, {:error, sentence(index, kind, message)}}
      end
    end)
    |> case do
      {:ok, cast} -> {:ok, Enum.reverse(cast)}
      error -> error
    end
  end

  defp save(current, grant, client, title, cast) do
    now = now()

    with :ok <- below_pending(current.actor_id, grant.token_id, now),
         {:ok, operations} <- describe_all(current, grant, cast),
         :ok <- within_size(operations) do
      plan =
        Repo.insert!(%Plan{
          user_id: current.actor_id,
          token_id: grant.token_id,
          token_revision: grant.revision,
          client: client,
          title: title,
          tier: cast |> Enum.map(fn {_index, module, _params} -> module.tier() end) |> Enum.max(),
          operations: operations,
          digest: digest(operations),
          status: "proposed",
          expires_at: DateTime.add(now, @ttl_minutes, :minute)
        })

      audit(current, :mcp_plan_propose, plan.id, :allowed, %{
        token_id: plan.token_id,
        client: client
      })

      reviews_changed(plan)
      {:ok, plan}
    end
  end

  # The refusal says what is pending and when room frees up, so a harness
  # can tell the person what to do instead of retrying blind.
  defp below_pending(user_id, token_id, now) do
    token_plans = pending_plans(dynamic([p], p.token_id == ^token_id), now)

    cond do
      length(token_plans) >= @max_pending_per_token ->
        {:error,
         "#{length(token_plans)} of this token's plans already await review " <>
           "(the most one token may hold). " <> pending_detail(token_plans, now)}

      pending(user_id, now) >= @max_pending ->
        plans = pending_plans(dynamic([p], p.user_id == ^user_id), now)

        {:error,
         "#{@max_pending} plans already await review across this person's tokens. " <>
           pending_detail(plans, now)}

      true ->
        :ok
    end
  end

  defp pending_plans(condition, now) do
    Repo.all(
      from p in Plan,
        where: ^condition,
        where: p.status == "proposed" and p.expires_at > ^now,
        order_by: [asc: p.expires_at, asc: p.id],
        select: %{id: p.id, token_id: p.token_id, expires_at: p.expires_at}
    )
  end

  defp pending_detail(plans, now) do
    oldest = List.first(plans)
    minutes = max(div(DateTime.diff(oldest.expires_at, now) + 59, 60), 1)

    "The oldest expires at #{Calendar.strftime(oldest.expires_at, "%H:%M")} UTC " <>
      "(in #{minutes} #{if minutes == 1, do: "minute", else: "minutes"}). Pending plan ids: " <>
      Enum.map_join(plans, ", ", & &1.id) <>
      ". Ask the person to approve or reject them in Ixway, withdraw one of this token's " <>
      "own with withdraw_plan, or wait for one to expire."
  end

  defp describe_all(scope, grant, cast) do
    Enum.reduce_while(cast, {:ok, []}, fn {index, module, params}, {:ok, acc} ->
      case describe_one(scope, grant, module, params, prior(acc)) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, message} -> {:halt, {:error, sentence(index, module.kind(), message)}}
      end
    end)
    |> case do
      {:ok, operations} -> {:ok, Enum.reverse(operations)}
      error -> error
    end
  end

  # The earlier operations of the plan, in order, as `describe/3` receives
  # them (`Ixway.Admin.Operation`). `acc` holds the described entries newest
  # first.
  defp prior(acc),
    do: acc |> Enum.reverse() |> Enum.map(&Map.take(&1, ["kind", "params"]))

  defp describe_one(scope, grant, module, params, prior) do
    with :ok <- covered(grant, params),
         :ok <- permitted(module, scope, params),
         {:ok, description} <- described(module, scope, params, prior) do
      {:ok, %{"kind" => module.kind(), "params" => params, "description" => description}}
    end
  end

  defp covered(%Grant{project_ids: :all}, _params), do: :ok

  # A token narrowed to some projects plans only inside them: an operation
  # that names no project is organization-wide.
  defp covered(%Grant{} = grant, params) do
    case project_ids(params) do
      [] ->
        {:error,
         "this token is limited to some projects; organization-wide changes need a token " <>
           "for every project."}

      ids ->
        if Grant.narrow(grant, ids) == ids,
          do: :ok,
          else: {:error, "this token does not cover that project."}
    end
  end

  # Operations name a project by `project_id`, `project_ids` or `project`
  # (a slug or an id). A `project` that names no project resolves to a
  # sentinel no grant covers, so a narrowed token is refused rather than
  # let through on a reference it could not check.
  defp project_ids(params) do
    single = if is_binary(params["project_id"]), do: [params["project_id"]], else: []
    many = if is_list(params["project_ids"]), do: params["project_ids"], else: []
    ref = if is_binary(params["project"]), do: [project_ref_id(params["project"])], else: []
    single ++ many ++ ref
  end

  defp project_ref_id(ref) do
    found =
      case Ecto.UUID.cast(ref) do
        {:ok, id} -> Repo.one(from p in Project, where: p.id == ^id, select: p.id)
        :error -> Repo.one(from p in Project, where: p.slug == ^ref, select: p.id)
      end

    found || ""
  end

  defp permitted(module, scope, params) do
    if module.permitted?(scope, params),
      do: :ok,
      else: {:error, "you may not make this change."}
  end

  defp described(module, scope, params, prior) do
    case Operations.describe(module, scope, params, prior) do
      {:ok, %{} = description} -> {:ok, json_safe(description)}
      {:error, message} -> {:error, message}
    end
  end

  defp within_size(operations) do
    bytes =
      operations |> Enum.map(& &1["description"]) |> Jason.encode!() |> byte_size()

    if bytes <= @max_description_bytes,
      do: :ok,
      else:
        {:error,
         "The plan's descriptions exceed #{div(@max_description_bytes, 1024)} KB. Split it into smaller plans."}
  end

  defp client_name(%{"name" => name}) when is_binary(name),
    do: name |> json_text() |> String.slice(0, @max_client)

  defp client_name(_client), do: nil

  # ── Reading ──────────────────────────────────────────────────────────────

  defp user_id(%Scope{user: %{id: id}}) when is_binary(id), do: id
  defp user_id(_scope), do: nil

  defp fetch_own(scope, plan_id) do
    with user_id when is_binary(user_id) <- user_id(scope),
         {:ok, plan_id} <- Ecto.UUID.cast(plan_id),
         %Plan{} = plan <- Repo.get_by(Plan, id: plan_id, user_id: user_id) do
      {:ok, plan}
    else
      _ -> {:error, :not_found}
    end
  end

  defp present(%Plan{status: "proposed"} = plan, now),
    do: if(overdue?(plan, now), do: %{plan | status: "expired"}, else: plan)

  defp present(plan, _now), do: plan

  defp overdue?(%Plan{expires_at: expires_at}, now), do: not DateTime.after?(expires_at, now)

  defp by_status(query, nil, _now), do: query

  defp by_status(query, "proposed", now),
    do: where(query, [p], p.status == "proposed" and p.expires_at > ^now)

  defp by_status(query, "expired", now),
    do:
      where(
        query,
        [p],
        p.status == "expired" or (p.status == "proposed" and p.expires_at <= ^now)
      )

  defp by_status(query, status, _now) when is_binary(status),
    do: where(query, [p], p.status == ^status)

  defp pending(user_id, now) do
    Repo.aggregate(
      from(p in Plan,
        where: p.user_id == ^user_id and p.status == "proposed" and p.expires_at > ^now
      ),
      :count
    )
  end

  # Re-describes every operation against current state as `scope`. Returns
  # the digest the plan would have now, or the first operation that can no
  # longer be described or is no longer permitted.
  defp redescribe(scope, %Plan{operations: operations}) do
    operations
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {%{"kind" => kind, "params" => params}, index},
                                       {:ok, acc} ->
      with {:ok, module} <- module(kind),
           :ok <- permitted(module, scope, params),
           {:ok, description} <- described(module, scope, params, prior(acc)) do
        {:cont,
         {:ok, [%{"kind" => kind, "params" => params, "description" => description} | acc]}}
      else
        {:error, message} -> {:halt, {:error, index, message}}
      end
    end)
    |> case do
      {:ok, rebuilt} -> {:ok, rebuilt |> Enum.reverse() |> digest()}
      error -> error
    end
  end

  defp kind_at(%Plan{operations: operations}, index) do
    case Enum.at(operations, index - 1) do
      %{"kind" => kind} -> kind
      _ -> nil
    end
  end

  # ── Approving ────────────────────────────────────────────────────────────

  defp proposed(%Plan{status: "proposed"}), do: :ok
  defp proposed(_plan), do: {:error, :decided}

  defp unexpired(plan, now) do
    if overdue?(plan, now) do
      outside(fn -> expire(plan, now) end)
      {:error, :expired}
    else
      :ok
    end
  end

  defp same_digest(%Plan{digest: digest}, digest) when is_binary(digest), do: :ok
  defp same_digest(_plan, _digest), do: {:error, :stale}

  defp token_active(plan) do
    if Tokens.scope_for(plan_grant(plan)),
      do: :ok,
      else: {:error, :token_inactive}
  end

  defp plan_grant(plan) do
    %Grant{
      token_id: plan.token_id,
      user_id: plan.user_id,
      scopes: MapSet.new(),
      project_ids: [],
      revision: plan.token_revision,
      expires_at: plan.expires_at
    }
  end

  defp assured(scope) do
    if Access.assured?(Access.current(scope)), do: :ok, else: {:error, :not_assured}
  end

  defp apply_plan(scope, plan, public_url) do
    enclosed? = Repo.in_transaction?()
    origin = %{plan_id: plan.id, token_id: plan.token_id}
    origin = if is_binary(public_url), do: Map.put(origin, :public_url, public_url), else: origin

    Commands.with_origin(origin, fn ->
      Commands.run_committed(
        scope,
        &approver?(&1, plan),
        fn -> run(scope, plan) end,
        fn -> {:error, :forbidden} end,
        %{
          action: :mcp_plan_approve,
          resource: plan.id,
          correlation_id: plan.id,
          token_id: plan.token_id
        }
      )
    end)
    |> case do
      {:ok, {:ok, applied, reveals}} ->
        {:ok, applied, reveals}

      # Inside an enclosing checked command (a page's event), the plan is not
      # yet committed: the enclosing command commits it or rolls it back.
      {:error, {:ok, applied, reveals}} when enclosed? ->
        {:ok, applied, reveals}

      {:error, {:ok, _applied, _reveals}} ->
        message = "The changes did not commit. Nothing was applied."
        outside(fn -> fail(scope, plan, %{"reason" => "rolled_back", "message" => message}) end)
        {:error, {:failed, 0, message}}

      {_status, {:error, reason}} ->
        {:error, reason}
    end
  end

  defp approver?(%Scope{actor_type: :human, actor_id: id} = current, %Plan{user_id: id}),
    do: Access.assured?(current)

  defp approver?(_current, _plan), do: false

  defp holder?(%Scope{actor_type: :human, actor_id: id}, %Plan{user_id: id}), do: true
  defp holder?(_current, _plan), do: false

  defp run(scope, %Plan{id: id}) do
    now = now()
    locked = Repo.one!(from p in Plan, where: p.id == ^id, lock: "FOR UPDATE")

    cond do
      locked.status != "proposed" ->
        abort(:decided)

      overdue?(locked, now) ->
        outside(fn -> expire(locked, now) end)
        abort(:expired)

      true ->
        apply_current(scope, locked, now)
    end
  end

  defp apply_current(scope, plan, now) do
    case redescribe(scope, plan) do
      {:ok, digest} when digest == plan.digest ->
        apply_operations(scope, plan, now)

      {:ok, _drifted} ->
        outside(fn -> fail(scope, plan, %{"reason" => "stale"}) end)
        abort(:stale)

      {:error, index, message} ->
        refuse(scope, plan, index, message)
    end
  end

  defp apply_operations(scope, plan, now) do
    plan.operations
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {operation, index}, {:ok, acc} ->
      %{"kind" => kind, "params" => params, "description" => description} = operation
      {:ok, module} = Operations.fetch(kind)

      case module.apply(scope, params, Map.get(description, "fence")) do
        {:ok, %{summary: summary} = result} when is_binary(summary) ->
          {:cont, {:ok, [result | acc]}}

        {:error, reason} ->
          {:halt, {:error, index, reason}}
      end
    end)
    |> case do
      {:ok, results} -> applied(scope, plan, Enum.reverse(results), now)
      {:error, index, reason} -> refuse(scope, plan, index, reason)
    end
  end

  defp applied(scope, plan, results, now) do
    updated =
      plan
      |> Ecto.Changeset.change(
        status: "applied",
        decided_at: now,
        decided_by_id: scope.user.id,
        outcome: %{"results" => Enum.map(results, &safe_text(&1.summary))}
      )
      |> Repo.update!()

    audit(scope, :mcp_plan_approve, plan.id, :applied, %{token_id: plan.token_id})

    reveals =
      for %{reveal: %{label: label, value: value}} <- results,
          is_binary(label) and is_binary(value),
          do: %{label: label, value: value}

    reviews_changed(updated)
    {:ok, updated, reveals}
  end

  defp refuse(scope, plan, index, reason) do
    message = message(reason)

    outside(fn ->
      fail(scope, plan, %{"reason" => "refused", "index" => index, "message" => message})
    end)

    abort({:failed, index, message})
  end

  # A nested transaction that returns an error marks the enclosing command
  # for rollback while keeping this response, so a stale or failed plan
  # writes nothing and still says why (as `Ixway.Org.Import` does).
  defp abort(reason), do: Repo.transact(fn -> {:error, reason} end)

  # Records a refusal after the checked command finishes, whether it
  # committed or rolled back. Outside any command it runs at once.
  defp outside(fun) do
    Commands.after_response(fn ->
      fun.()
      :ok
    end)
  end

  defp fail(scope, plan, outcome) do
    now = now()

    {count, _} =
      Repo.update_all(
        from(p in Plan, where: p.id == ^plan.id and p.status == "proposed"),
        set: [
          status: "failed",
          decided_at: now,
          decided_by_id: user_id(scope),
          outcome: outcome,
          updated_at: now
        ]
      )

    if count == 1 do
      audit(scope, :mcp_plan_approve, plan.id, :failed, %{
        token_id: plan.token_id,
        reason: outcome["reason"]
      })

      reviews_changed(plan)
    end

    :ok
  end

  defp expire(plan, now) do
    {count, _} =
      Repo.update_all(
        from(p in Plan, where: p.id == ^plan.id and p.status == "proposed"),
        set: [
          status: "expired",
          decided_at: now,
          outcome: %{"reason" => "expired"},
          updated_at: now
        ]
      )

    if count == 1,
      do:
        audit(Access.deployment_operator(), :mcp_plan_expire, plan.id, :expired, %{
          token_id: plan.token_id
        })

    :ok
  end

  # ── Rejecting and rebuilding ─────────────────────────────────────────────

  defp reject_locked(scope, id) do
    now = now()
    locked = Repo.one!(from p in Plan, where: p.id == ^id, lock: "FOR UPDATE")

    cond do
      locked.status != "proposed" ->
        {:error, :decided}

      overdue?(locked, now) ->
        expire(locked, now)
        {:error, :decided}

      true ->
        updated =
          locked
          |> Ecto.Changeset.change(
            status: "rejected",
            decided_at: now,
            decided_by_id: scope.user.id,
            outcome: %{"reason" => "rejected"}
          )
          |> Repo.update!()

        audit(scope, :mcp_plan_reject, id, :rejected, %{token_id: locked.token_id})
        reviews_changed(updated)
        {:ok, updated}
    end
  end

  defp withdraw_locked(scope, id) do
    now = now()
    locked = Repo.one!(from p in Plan, where: p.id == ^id, lock: "FOR UPDATE")

    cond do
      locked.status != "proposed" ->
        {:error, :decided}

      overdue?(locked, now) ->
        expire(locked, now)
        {:error, :decided}

      true ->
        updated =
          locked
          |> Ecto.Changeset.change(
            status: "rejected",
            decided_at: now,
            decided_by_id: scope.user.id,
            outcome: %{"reason" => "withdrawn"}
          )
          |> Repo.update!()

        audit(scope, :mcp_plan_withdraw, id, :rejected, %{token_id: locked.token_id})
        reviews_changed(updated)
        {:ok, updated}
    end
  end

  defp fetch_rebuild(scope, plan_id) do
    case fetch_own(scope, plan_id) do
      {:ok, plan} -> {:ok, plan}
      {:error, :not_found} -> {:error, "That plan was not found."}
    end
  end

  defp rebuildable(_scope, %Plan{status: status}, _now) when status in @rebuildable, do: :ok

  defp rebuildable(scope, %Plan{status: "proposed"} = plan, now) do
    cond do
      overdue?(plan, now) ->
        expire(plan, now)
        :ok

      check(scope, plan) == :current ->
        {:error, "This plan is still current. Review it instead of rebuilding it."}

      true ->
        # A drifted or no-longer-describable plan is closed as stale, so only
        # the rebuilt plan awaits a decision.
        fail(scope, plan, %{"reason" => "stale"})
        :ok
    end
  end

  defp rebuildable(_scope, _plan, _now),
    do: {:error, "Only a failed, expired or drifted plan can be rebuilt."}

  defp token_grant(%Plan{} = plan, now) do
    case Repo.get(Ixway.MCP.Token, plan.token_id) do
      %{
        user_id: user_id,
        status: "active",
        revision: revision,
        expires_at: %DateTime{} = expires_at
      } = row
      when user_id == plan.user_id and revision == plan.token_revision ->
        if DateTime.after?(expires_at, now),
          do: {:ok, rebuild_grant(row)},
          else: token_gone()

      _ ->
        token_gone()
    end
  end

  defp rebuild_grant(row) do
    %Grant{
      token_id: row.id,
      user_id: row.user_id,
      name: row.name,
      scopes: MapSet.new(),
      project_ids: if(row.all_projects, do: :all, else: row.project_ids),
      revision: row.revision,
      expires_at: row.expires_at
    }
  end

  defp token_gone,
    do:
      {:error,
       "The token that proposed this plan is no longer active. Ask the harness to propose it again."}

  # ── Shared ───────────────────────────────────────────────────────────────

  defp sentence(index, nil, message), do: "Operation #{index}: #{message(message)}"
  defp sentence(index, kind, message), do: "Operation #{index} (#{kind}): #{message(message)}"

  defp message(reason) when is_binary(reason), do: safe_text(reason)
  defp message(:forbidden), do: "you may not make this change now."
  defp message(:stale), do: "its target changed since the plan was made."
  defp message(:not_found), do: "its target no longer exists."

  defp message(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ") |> safe_text()

  defp message(_reason), do: "the change was refused."

  defp safe_text(text),
    do: text |> json_text() |> String.slice(0, @max_message) |> Redact.scrub()

  defp audit(scope, action, plan_id, outcome, metadata) do
    {:ok, _} =
      Access.audit(scope, action, plan_id, outcome, Map.put(metadata, :correlation_id, plan_id))

    :ok
  end

  defp json_key(key) when is_binary(key), do: json_text(key)
  defp json_key(key) when is_atom(key), do: Atom.to_string(key)
  defp json_key(key), do: key |> json_safe() |> to_string()

  # Postgres `jsonb` refuses NUL and invalid UTF-8.
  defp json_text(text), do: text |> String.replace_invalid() |> String.replace(<<0>>, "")

  # Sorted keys and normalised numbers, so a value read back from `jsonb`
  # (where 1.0e20 may return as an integer) encodes as it did when built.
  defp canonical(%{} = map),
    do: {:m, map |> Enum.map(fn {key, value} -> {key, canonical(value)} end) |> Enum.sort()}

  defp canonical(list) when is_list(list), do: {:l, Enum.map(list, &canonical/1)}
  defp canonical(number) when is_integer(number), do: {:n, number_text(Decimal.new(number))}
  defp canonical(number) when is_float(number), do: {:n, number_text(Decimal.from_float(number))}
  defp canonical(value), do: value

  defp number_text(decimal) do
    if Decimal.equal?(decimal, 0),
      do: "0",
      else: decimal |> Decimal.normalize() |> Decimal.to_string(:scientific)
  end

  defp now, do: DateTime.utc_now(:second)
end
