defmodule Ixway.Org do
  @moduledoc """
  Who spent it: principals, the org tree, and the identities that bind a
  ledger row to a person.

  ## The model

  A **principal** is a person (`human`), a harness or orchestrator with its
  own key (`agent`), or an ixway-owned / application identity (`service`).
  A **unit** is a node of an arbitrary-depth tree; a **membership** places a
  principal in a unit for an interval; a **principal identity** binds one
  wire-level claim — a virtual key id, Claude Code's `account_uuid`, an
  asserted user id, an application name, a device id — to a principal.

  Nothing here is written at request time and nothing here is read at
  request time: `.reach.exs` forbids every request-path module from reaching
  `Ixway.Org`, and the spend rollup records the raw *identity* (key,
  account, asserted user) rather than a principal, so a corrected claim
  re-attributes history without a rewrite.

  ## Resolution

  `resolve/2` is the one precedence function, pure over a `Mapping`:
  asserted user → `account_uuid` → the key's principal → the application's
  principal → `:unattributed`. Asserted identity beats the key so a shared
  team key still attributes to the person who used it; the key's principal
  is the fallback that makes a personal or harness key attribute with no
  client cooperation at all; the application (ADR-0049's `application_name`,
  bound to a `service` principal) comes **after** the key because a key is
  the stronger signal — it authenticated — so an application reaches its
  own principal only through a key nobody claims. To attribute an
  application over its key, release the key's binding or claim both to the
  same principal. Every key gets a principal automatically
  (`ensure_key_principals/0`, at boot and on mint) and so does every
  application name the ledger has seen (`ensure_application_principals/0`,
  at boot and in the backfill), so on day one the tree is flat and complete.

  The asserted user is the client's own claim — OpenAI's `user` or an
  `x-ixway-user` header, recorded with its provenance by the gateway plug —
  and is read here for attribution only, never for authorization or budget
  (ADR-0065 D2).

  ## Conservation

  `spend/2` folds `Ixway.Observe.Spend`'s `identity` dimension through
  `resolve/2`, so its principals plus its `unattributed` bucket sum to the
  window's ledger total by construction, and each bucket is placed in the
  unit its principal was in **at that hour** (`unit_at/3`). The
  `/workforce` page reads the same shape with a `%Ixway.Query.Filter{}`;
  `mix ixway.audit` re-checks the sum against raw rows
  (`Ixway.Org.Audit`).
  """

  import Ecto.Query

  alias Ixway.{Access, Changes}
  alias Ixway.Accounts.Scope
  alias Ixway.Execution.{App, Project}
  alias Ixway.Gateway.Key

  alias Ixway.Observe.{RequestRecord, Waste}

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Operator.Settings
  alias Ixway.Org.{Mapping, Membership, Principal, PrincipalIdentity, RoutingPolicy, Unit}
  alias Ixway.Query.Filter
  alias Ixway.Repo

  alias Ixway.Org.{Attribution, Workforce}

  @topic "ixway:org"

  @typedoc "What a change touched, for a subscriber deciding whether to care."
  @type change_kind :: :principal | :unit | :membership | :identity

  @doc """
  The PubSub topic every org mutation announces itself on (ADR-0086).

  Messages are `{Ixway.Org, node(), {:changed, kind, id}}`, broadcast after
  the write commits and never from inside the transaction. They carry the
  kind and the row id and nothing else: a subscriber re-reads the model
  itself, because the model is the truth and a projection of it is not.
  """
  @spec topic() :: String.t()
  def topic, do: @topic

  @type identity :: Attribution.identity()

  @type resolution :: Attribution.resolution()

  @doc "Resolves a ledger identity within its project, using the supplied mapping."
  @spec resolve(identity() | String.t() | nil, Mapping.t()) :: resolution()
  defdelegate resolve(identity, mapping), to: Attribution

  @doc "Reads a frozen identity snapshot or a legacy four-part ledger value."
  @spec parse_identity(String.t() | nil) :: identity()
  defdelegate parse_identity(composite), to: Attribution

  @doc "Looks up the reporting unit of a principal at the given instant."
  @spec unit_at(Mapping.t(), Ecto.UUID.t(), DateTime.t()) :: Unit.t() | nil
  defdelegate unit_at(mapping, principal_id, at), to: Attribution

  @doc "The filter value for requests that resolve to no principal."
  @spec unattributed_value() :: String.t()
  defdelegate unattributed_value(), to: Attribution

  @doc "Builds a principal or unit query predicate using current reporting placement."
  @spec identity_clause(
          binding :: atom(),
          field :: :principal | :org_unit,
          op :: Ixway.Query.Filter.op(),
          value :: term()
        ) :: Ecto.Query.dynamic_expr()
  defdelegate identity_clause(binding, field, op, value), to: Attribution

  @doc "Builds the same predicate against a preloaded reporting directory."
  @spec identity_clause(
          binding :: atom(),
          field :: :principal | :org_unit,
          op :: atom(),
          value :: term(),
          mapping :: Mapping.t()
        ) ::
          Ecto.Query.dynamic_expr()
  defdelegate identity_clause(binding, field, op, value, mapping), to: Attribution

  @doc "Loads one project’s identity claims, principals, memberships and units for attribution."
  @spec mapping(opts :: [project_id: Ecto.UUID.t()]) :: Mapping.t()
  defdelegate mapping(opts \\ []), to: Attribution

  @doc "Loads a trusted deployment-wide mapping that keeps project namespaces separate."
  @spec global_mapping() :: Mapping.t()
  defdelegate global_mapping(), to: Attribution

  @type totals :: Workforce.totals()

  @type principal_row :: Workforce.principal_row()

  @type unit_node :: Workforce.unit_node()

  @type level :: Workforce.level()

  @type spend :: Workforce.spend()

  @type sessions :: Workforce.sessions()

  @type products :: Workforce.products()

  @type adoption :: Workforce.adoption()

  @type debt :: Workforce.debt()

  @type delta :: Workforce.delta()

  @type deltas :: Workforce.deltas()

  @doc "Returns the reporting tree with direct member counts as of now."
  @spec tree(project_id :: Ecto.UUID.t()) :: [map()]
  defdelegate tree(project_id \\ Project.default_id()), to: Workforce

  @doc "Places hourly spend under the reporting membership in force at each bucket."
  @spec spend(DateTime.t() | Filter.t(), opts :: [mapping: Mapping.t(), buckets: [map()]]) ::
          spend() | level()
  defdelegate spend(from_or_filter, opts \\ []), to: Workforce

  @doc "Reads the identity buckets in a filter’s time window."
  @spec window_buckets(Filter.t()) :: [map()]
  defdelegate window_buckets(filter), to: Workforce

  @doc "Identifies the principal, unit, unattributed group or organization selected by a filter."
  @spec scope_of(Filter.t()) :: :org | :unattributed | {:unit | :principal, String.t()}
  defdelegate scope_of(filter), to: Workforce

  @doc "Restricts the organization level to the supplied reporting units."
  @spec restrict_level(level(), unit_ids :: [Ecto.UUID.t()]) :: level()
  defdelegate restrict_level(level, unit_ids), to: Workforce

  @doc "Attributes identity slices at the given time, preserving unpriced requests."
  @spec fold_slices(slices :: [map()], Mapping.t(), at :: DateTime.t()) :: spend()
  defdelegate fold_slices(slices, mapping, at \\ DateTime.utc_now()), to: Workforce

  @doc "Groups the selected population’s spend by activity."
  @spec activity(Filter.t(), opts :: keyword()) :: [Insights.purpose_spend()]
  defdelegate activity(filter, opts \\ []), to: Workforce

  @doc "Reports waste signals in the selected workforce population."
  @spec waste(Filter.t(), opts :: keyword()) :: Waste.report()
  defdelegate waste(filter, opts \\ []), to: Workforce

  @doc "Returns session archetypes and recent sessions for the selected population."
  @spec sessions(
          Filter.t(),
          opts :: [limit: pos_integer(), offset: non_neg_integer(), recent: boolean()]
        ) ::
          sessions()
  defdelegate sessions(filter, opts \\ []), to: Workforce

  @doc "Reports work products and their costs within the selection."
  @spec products(
          Filter.t(),
          opts :: [limit: pos_integer(), offset: non_neg_integer(), recent: boolean()]
        ) ::
          products()
  defdelegate products(filter, opts \\ []), to: Workforce

  @doc "Compares observed activity with the reporting roster."
  @spec adoption(Filter.t(), opts :: [mapping: Mapping.t(), buckets: [map()]]) ::
          adoption() | nil
  defdelegate adoption(filter, opts \\ []), to: Workforce

  @doc "Reports the share of the selected population covered by extraction."
  @spec coverage(Filter.t(), opts :: keyword()) :: Insights.org_coverage()
  defdelegate coverage(filter, opts \\ []), to: Workforce

  @doc "Reports inference debt for the selection."
  @spec debt(Filter.t(), opts :: keyword()) :: debt()
  defdelegate debt(filter, opts \\ []), to: Workforce

  @doc "Moves a bounded selection to the preceding window, retaining its other filters."
  @spec previous_window(Filter.t(), now :: DateTime.t()) :: Filter.t() | nil
  defdelegate previous_window(filter, now \\ DateTime.utc_now()), to: Workforce

  @doc "Compares current measures with the preceding window when one exists."
  @spec deltas(
          Filter.t(),
          current :: %{
            optional(:saved) => Decimal.t() | nil,
            optional(:unpriced) => non_neg_integer() | nil,
            spend: Decimal.t() | nil,
            requests: non_neg_integer() | nil,
            sessions: non_neg_integer(),
            outputs: non_neg_integer(),
            waste: Decimal.t() | nil
          },
          opts :: [mapping: Mapping.t(), now: DateTime.t()]
        ) :: deltas() | nil
  defdelegate deltas(filter, current, opts \\ []), to: Workforce

  @doc "Pairs a current measure with its previous value and change."
  @spec delta(current :: term(), previous :: term()) :: delta()
  defdelegate delta(current, previous), to: Workforce

  @doc "Lists a project’s principals with their current reporting units."
  @spec roster(project_id :: Ecto.UUID.t()) :: [
          %{principal: Principal.t(), unit: Unit.t() | nil, identities: [PrincipalIdentity.t()]}
        ]
  defdelegate roster(project_id \\ Project.default_id()), to: Workforce

  @doc "Lists identities in the supplied slices without a matching principal."
  @spec unclaimed(slices :: [map()], Mapping.t()) :: [identity()]
  defdelegate unclaimed(slices, mapping), to: Workforce

  @doc "Ranks unclaimed identity values by spend, keeping unpriced rows visible."
  @spec unclaimed_identities(opts :: keyword()) :: [map()]
  defdelegate unclaimed_identities(opts \\ []), to: Workforce

  ## Principals

  @doc "Lists the project’s principals by display name for a trusted caller."
  @spec list_principals(project_id :: Ecto.UUID.t()) :: [Principal.t()]
  def list_principals(project_id \\ Project.default_id()) do
    Repo.all(from p in Principal, where: p.project_id == ^project_id, order_by: p.display_name)
  end

  @doc "Fetches a principal by ID without applying a reader scope."
  @spec get_principal(Ecto.UUID.t()) :: {:ok, Principal.t()} | {:error, :not_found}
  def get_principal(id), do: fetch(Principal, id)

  @doc "Creates a principal and announces the committed directory change."
  @spec create_principal(attrs :: map()) :: {:ok, Principal.t()} | {:error, Ecto.Changeset.t()}
  def create_principal(attrs), do: attrs |> insert_principal() |> announce(:principal)

  # The seeds run inside a transaction and announce after it commits, so the
  # insert is separated from the broadcast rather than nested inside it.
  defp insert_principal(attrs) do
    %Principal{}
    |> Principal.changeset(attrs)
    |> validate_principal_owner()
    |> Repo.insert()
  end

  @doc "Updates a principal in its original project and announces the committed change."
  @spec update_principal(Ecto.UUID.t(), attrs :: map()) ::
          {:ok, Principal.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_principal(id, attrs) do
    with {:ok, principal} <- get_principal(id) do
      principal
      |> Principal.changeset(attrs)
      |> validate_principal_owner()
      |> Repo.update()
      |> announce(:principal)
    end
  end

  ## Units

  @doc "Lists the reporting units in a project for a trusted caller."
  @spec list_units(project_id :: Ecto.UUID.t()) :: [Unit.t()]
  def list_units(project_id \\ Project.default_id()) do
    Repo.all(from u in Unit, where: u.project_id == ^project_id, order_by: u.path)
  end

  @doc "Fetches a reporting unit by ID without applying a reader scope."
  @spec get_unit(Ecto.UUID.t()) :: {:ok, Unit.t()} | {:error, :not_found}
  def get_unit(id), do: fetch(Unit, id)

  @doc "Creates a reporting unit under a valid parent in the same project."
  @spec create_unit(attrs :: map()) :: {:ok, Unit.t()} | {:error, Ecto.Changeset.t()}
  def create_unit(attrs) do
    case parent_path(attrs) do
      {:ok, parent_path} ->
        %Unit{} |> Unit.changeset(attrs, parent_path) |> Repo.insert() |> announce(:unit)

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Renames, relabels, re-parents or retires a unit. A rename or a move changes
  the unit's path and every descendant's with it, in one transaction.
  Memberships and history name the unit by id, so they follow it.

  `parent_id` moves the unit (`""` or `nil` makes it a root). A parent in
  another project, the unit itself, or one of its own sub-units is refused:
  the tree stays acyclic by construction (`Ixway.Org.RoutingPolicy` walks it).
  """
  @spec update_unit(Ecto.UUID.t(), attrs :: map()) ::
          {:ok, Unit.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_unit(id, attrs) do
    with {:ok, unit} <- get_unit(id) do
      attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
      move_unit(unit, attrs, new_parent_path(unit, attrs))
    end
  end

  defp move_unit(unit, _attrs, {:ok, parent_path, attrs}) do
    changeset = Unit.changeset(unit, attrs, parent_path)

    Repo.transaction(fn -> update_and_move(changeset, unit.path) end)
    |> announce(:unit)
  end

  defp move_unit(unit, attrs, {:error, reason}) do
    {:error,
     unit
     |> Unit.changeset(Map.delete(attrs, "parent_id"))
     |> Ecto.Changeset.add_error(:parent_id, reason)
     |> Map.put(:action, :update)}
  end

  # The parent path the unit's new path hangs from, and the attrs with
  # `parent_id` normalized. Without a `parent_id` the unit stays where it is.
  defp new_parent_path(unit, %{"parent_id" => parent_id} = attrs) do
    case blank_to_nil(parent_id) do
      nil -> {:ok, nil, Map.put(attrs, "parent_id", nil)}
      parent_id -> parent_for(unit, get_unit(parent_id), attrs)
    end
  end

  defp new_parent_path(unit, attrs) do
    parent_path = unit.path |> String.split("/") |> Enum.drop(-1) |> Enum.join("/")
    {:ok, blank_to_nil(parent_path), attrs}
  end

  defp parent_for(_unit, {:error, :not_found}, _attrs), do: {:error, "does not exist"}

  defp parent_for(unit, {:ok, parent}, _attrs) when parent.project_id != unit.project_id,
    do: {:error, "must belong to the same project"}

  defp parent_for(unit, {:ok, parent}, attrs) do
    if parent.id == unit.id or String.starts_with?(parent.path, unit.path <> "/"),
      do: {:error, "cannot be the unit itself or one of its sub-units"},
      else: {:ok, parent.path, Map.put(attrs, "parent_id", parent.id)}
  end

  defp update_and_move(changeset, old_path) do
    case Repo.update(changeset) do
      {:ok, updated} ->
        if updated.path != old_path,
          do: move_descendants(updated.project_id, old_path, updated.path)

        updated

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp move_descendants(project_id, old_path, new_path) do
    prefix = old_path |> escape_like() |> Kernel.<>("/")

    Repo.update_all(
      from(u in Unit,
        where: u.project_id == ^project_id and like(u.path, ^(prefix <> "%")),
        update: [
          set: [
            path:
              fragment("? || substr(?, ?)", ^new_path, u.path, ^(String.length(old_path) + 1)),
            updated_at: ^DateTime.utc_now()
          ]
        ]
      ),
      []
    )
  end

  defp escape_like(path) do
    path
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp parent_path(attrs) do
    case attrs[:parent_id] || attrs["parent_id"] do
      blank when blank in [nil, ""] ->
        {:ok, nil}

      parent_id ->
        parent_project_path(get_unit(parent_id), attrs)
    end
  end

  defp parent_project_path({:ok, parent}, attrs) do
    if parent.project_id == attrs_project(attrs),
      do: {:ok, parent.path},
      else: invalid_parent(attrs, "must belong to the same project")
  end

  defp parent_project_path({:error, :not_found}, attrs),
    do: invalid_parent(attrs, "does not exist")

  defp invalid_parent(attrs, reason) do
    {:error, %Unit{} |> Unit.changeset(attrs) |> Ecto.Changeset.add_error(:parent_id, reason)}
  end

  ## Memberships

  @doc "Lists the placement history of a principal."
  @spec list_memberships(principal_id :: Ecto.UUID.t()) :: [Membership.t()]
  def list_memberships(principal_id) do
    Repo.all(
      from m in Membership,
        where: m.principal_id == ^principal_id,
        order_by: [desc: m.valid_from]
    )
  end

  @doc """
  Places a principal in a unit from `valid_from` (default now), closing the
  primary membership in force at that instant so the move reads as a move
  rather than an overlap. A membership that starts *before* an existing
  one is refused by the exclusion constraint.
  """
  @spec create_membership(attrs :: map()) :: {:ok, Membership.t()} | {:error, Ecto.Changeset.t()}
  def create_membership(attrs) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end)
    attrs = Map.put_new(attrs, "valid_from", DateTime.utc_now())
    changeset = membership_changeset(attrs)

    if changeset.valid? do
      Repo.transaction(fn -> close_then_insert(changeset) end) |> announce(:membership)
    else
      {:error, %{changeset | action: :insert}}
    end
  end

  defp membership_changeset(attrs) do
    case get_principal(attrs["principal_id"]) do
      {:ok, principal} ->
        changeset =
          %Membership{}
          |> Membership.changeset(Map.put_new(attrs, "project_id", principal.project_id))

        changeset =
          if Ecto.Changeset.get_field(changeset, :project_id) == principal.project_id,
            do: changeset,
            else:
              Ecto.Changeset.add_error(
                changeset,
                :principal_id,
                "must belong to the same project"
              )

        case get_unit(attrs["org_unit_id"]) do
          {:ok, unit} when unit.project_id == principal.project_id ->
            changeset

          {:ok, _unit} ->
            Ecto.Changeset.add_error(changeset, :org_unit_id, "must belong to the same project")

          {:error, :not_found} ->
            Ecto.Changeset.add_error(changeset, :org_unit_id, "does not exist")
        end

      {:error, :not_found} ->
        %Membership{}
        |> Membership.changeset(attrs)
        |> Ecto.Changeset.add_error(:principal_id, "does not exist")
    end
  end

  defp validate_principal_owner(changeset) do
    changeset =
      case Ecto.Changeset.get_field(changeset, :owner_principal_id) do
        nil -> changeset
        owner_id -> validate_owner(changeset, owner_id)
      end

    if Ecto.Changeset.get_field(changeset, :kind) != "human" && changeset.data.id &&
         Repo.exists?(from p in Principal, where: p.owner_principal_id == ^changeset.data.id) do
      Ecto.Changeset.add_error(
        changeset,
        :kind,
        "must remain human while it owns an agent or service"
      )
    else
      changeset
    end
  end

  defp validate_owner(changeset, owner_id) do
    case get_principal(owner_id) do
      {:ok, owner} ->
        cond do
          owner_id == changeset.data.id ->
            Ecto.Changeset.add_error(changeset, :owner_principal_id, "cannot own itself")

          owner.kind != "human" ->
            Ecto.Changeset.add_error(
              changeset,
              :owner_principal_id,
              "must name a human principal"
            )

          owner.project_id != Ecto.Changeset.get_field(changeset, :project_id) ->
            Ecto.Changeset.add_error(
              changeset,
              :owner_principal_id,
              "must belong to the same project"
            )

          true ->
            changeset
        end

      {:error, :not_found} ->
        Ecto.Changeset.add_error(changeset, :owner_principal_id, "does not exist")
    end
  end

  defp attrs_project(attrs), do: attrs[:project_id] || attrs["project_id"] || Project.default_id()

  defp close_then_insert(changeset) do
    if Ecto.Changeset.get_field(changeset, :primary) do
      close_primary_memberships(
        Ecto.Changeset.get_field(changeset, :principal_id),
        Ecto.Changeset.get_field(changeset, :valid_from)
      )
    end

    case Repo.insert(changeset) do
      {:ok, membership} -> membership
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp close_primary_memberships(principal_id, at) do
    Repo.update_all(
      from(m in Membership,
        where: m.principal_id == ^principal_id and m.primary,
        where: m.valid_from < ^at and is_nil(m.valid_until)
      ),
      set: [valid_until: at, updated_at: DateTime.utc_now()]
    )
  end

  @doc "Ends a placement at the specified instant or now. A supplied scope checks project authority."
  @spec end_membership(Ecto.UUID.t(), at :: DateTime.t()) ::
          {:ok, Membership.t()} | {:error, :not_found | Ecto.Changeset.t()}
  @spec end_membership(scope :: Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, Membership.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def end_membership(id, at \\ DateTime.utc_now())
  def end_membership(%Scope{} = scope, id), do: end_membership(scope, id, DateTime.utc_now())

  def end_membership(id, at) do
    with {:ok, membership} <- fetch(Membership, id) do
      membership
      |> Membership.changeset(%{valid_until: at})
      |> Repo.update()
      |> announce(:membership)
    end
  end

  ## Identities

  @doc "Lists active identity claims, optionally restricted to one principal."
  @spec list_identities(opts :: [principal_id: Ecto.UUID.t()]) :: [PrincipalIdentity.t()]
  def list_identities(opts \\ []) do
    PrincipalIdentity
    |> where([i], is_nil(i.valid_until))
    |> maybe_principal(opts[:principal_id])
    |> order_by([i], [i.kind, i.value])
    |> Repo.all()
  end

  defp maybe_principal(query, nil), do: query
  defp maybe_principal(query, id), do: where(query, [i], i.principal_id == ^id)

  @doc "Binds a `(kind, value)` claim to a principal from `valid_from` (default now)."
  @spec claim_identity(attrs :: map()) ::
          {:ok, PrincipalIdentity.t()} | {:error, Ecto.Changeset.t()}
  def claim_identity(attrs), do: attrs |> insert_identity() |> announce(:identity)

  defp insert_identity(attrs) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end)
    attrs = Map.put_new(attrs, "valid_from", DateTime.utc_now())

    case fetch(Principal, attrs["principal_id"]) do
      {:ok, principal} ->
        attrs = Map.put(attrs, "project_id", principal.project_id)
        %PrincipalIdentity{} |> PrincipalIdentity.changeset(attrs) |> Repo.insert()

      _ ->
        {:error,
         PrincipalIdentity.changeset(%PrincipalIdentity{}, attrs)
         |> Ecto.Changeset.add_error(:principal_id, "does not exist")}
    end
  end

  @doc "Ends a binding at `at` (default now); the row stays for history."
  @spec release_identity(Ecto.UUID.t(), at :: DateTime.t()) ::
          {:ok, PrincipalIdentity.t()} | {:error, :not_found | Ecto.Changeset.t()}
  @spec release_identity(scope :: Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, PrincipalIdentity.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def release_identity(id, at \\ DateTime.utc_now())
  def release_identity(%Scope{} = scope, id), do: release_identity(scope, id, DateTime.utc_now())

  def release_identity(id, at) do
    with {:ok, identity} <- fetch(PrincipalIdentity, id) do
      identity
      |> PrincipalIdentity.changeset(%{valid_until: at})
      |> Repo.update()
      |> announce(:identity)
    end
  end

  ## Account links (ADR-0215)

  @doc """
  Links a signed-in account to the human principal it is. A principal links
  to at most one account and an account to at most one principal; a
  non-human principal is refused. Re-linking a principal replaces its account.
  """
  @spec link_account(principal_id :: Ecto.UUID.t(), user_id :: Ecto.UUID.t()) ::
          {:ok, Principal.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def link_account(principal_id, user_id) do
    with {:ok, user_id} <- Ecto.UUID.cast(user_id) |> or_not_found(),
         {:ok, principal} <- fetch(Principal, principal_id) do
      principal |> Principal.link_changeset(user_id) |> Repo.update() |> announce(:principal)
    end
  end

  @doc "Ends a principal's account link; the principal and its history stay."
  @spec unlink_account(principal_id :: Ecto.UUID.t()) ::
          {:ok, Principal.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def unlink_account(principal_id) do
    with {:ok, principal} <- fetch(Principal, principal_id) do
      principal |> Principal.link_changeset(nil) |> Repo.update() |> announce(:principal)
    end
  end

  defp or_not_found({:ok, _} = ok), do: ok
  defp or_not_found(:error), do: {:error, :not_found}

  @doc "The principal a signed-in account is linked to, or nil."
  @spec principal_for_user(user_id :: Ecto.UUID.t()) :: Principal.t() | nil
  def principal_for_user(user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, id} -> Repo.one(from p in Principal, where: p.user_id == ^id)
      :error -> nil
    end
  end

  @doc """
  The units a signed-in account's linked principal is a primary member of at
  `opts[:at]` (default now), nearest first. Empty when unlinked or unplaced.
  A pure membership read: it grants no access (ADR-0065).
  """
  @spec units_for_user(user_id :: Ecto.UUID.t(), opts :: [at: DateTime.t()]) :: [Unit.t()]
  def units_for_user(user_id, opts \\ []) do
    at = Keyword.get(opts, :at, DateTime.utc_now())

    case Ecto.UUID.cast(user_id) do
      {:ok, id} ->
        Repo.all(
          from u in Unit,
            join: m in Membership,
            on: m.org_unit_id == u.id,
            join: p in Principal,
            on: p.id == m.principal_id,
            where: p.user_id == ^id and m.primary,
            where: m.valid_from <= ^at and (is_nil(m.valid_until) or m.valid_until > ^at),
            order_by: [desc: fragment("length(?)", u.path), asc: u.name]
        )

      :error ->
        []
    end
  end

  @doc """
  The person each of these accounts is linked to, with that person's current
  primary unit (nil when unplaced), keyed by account id. An unlinked account
  has no entry. One query for a page of accounts, as `principal_for_user/1`
  and `units_for_user/1` answer for one. A membership read: it grants no
  access (ADR-0065).
  """
  @spec people_for_users(user_ids :: [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => %{
            principal_id: Ecto.UUID.t(),
            name: String.t(),
            unit: String.t() | nil
          }
        }
  def people_for_users([]), do: %{}

  def people_for_users(user_ids) when is_list(user_ids) do
    at = DateTime.utc_now()
    ids = for id <- user_ids, {:ok, cast} <- [Ecto.UUID.cast(id)], do: cast

    Repo.all(
      from p in Principal,
        left_join: m in Membership,
        on:
          m.principal_id == p.id and m.primary and m.valid_from <= ^at and
            (is_nil(m.valid_until) or m.valid_until > ^at),
        left_join: u in Unit,
        on: u.id == m.org_unit_id,
        where: p.user_id in ^ids,
        select: {p.user_id, %{principal_id: p.id, name: p.display_name, unit: u.name}}
    )
    |> Map.new()
  end

  ## Principal-per-key seed

  @doc """
  Gives every virtual key without a valid `virtual_key` identity its own
  principal — `service` for a key with an ixway role (the labeler), `agent`
  otherwise — bound with source `key_default`. Idempotent; runs at boot
  (the application supervisor, off the request path) and after every mint.
  """
  @spec ensure_key_principals() :: :ok
  def ensure_key_principals do
    Repo.all(
      from k in Key,
        left_join: i in PrincipalIdentity,
        on:
          i.project_id == k.project_id and i.kind == "virtual_key" and
            i.value == fragment("?::text", k.id) and is_nil(i.source_key_id) and
            is_nil(i.valid_until),
        where: is_nil(i.id)
    )
    |> Enum.each(&ensure_key_principal/1)
  end

  @doc "The per-key seed for one key. Safe to call for a key that already has one."
  @spec ensure_key_principal(Key.t()) :: :ok
  def ensure_key_principal(%Key{} = key) do
    project_id = key.project_id || Project.default_id()

    bound? =
      Repo.exists?(
        from i in PrincipalIdentity,
          where:
            i.project_id == ^project_id and i.kind == "virtual_key" and i.value == ^key.id and
              is_nil(i.source_key_id) and is_nil(i.valid_until)
      )

    # Announced only when it actually seeds, and only after the transaction
    # commits: a binding is what makes a key resolve to a policy at all
    # (ADR-0086), so the projector has to hear about it, but a broadcast from
    # inside the transaction would name a row a subscriber cannot yet read.
    unless bound?, do: key |> seed_transaction() |> publish_changed(:principal)

    :ok
  end

  defp seed_transaction(%Key{} = key), do: Repo.transaction(fn -> seed_key_principal(key) end)

  defp seed_key_principal(%Key{} = key) do
    {:ok, principal} =
      insert_principal(%{
        project_id: key.project_id || Project.default_id(),
        kind: if(key.role, do: "service", else: "agent"),
        display_name: key.name,
        external_ref: key.name
      })

    # A concurrent seed (two nodes booting) loses on the partial unique
    # index; rolling back is the right outcome, not an error.
    case insert_identity(%{
           principal_id: principal.id,
           kind: "virtual_key",
           value: key.id,
           source: "key_default"
         }) do
      {:ok, _identity} -> principal
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  ## Principal-per-application seed

  @doc """
  Gives every application name the ledger has seen — a request's
  `application_name` (ADR-0049's `x-ixway-application`), or a row of the
  execution plane's `applications` — without a valid `application` identity
  its own `service` principal, bound with source `application_default`.
  Idempotent; runs at boot beside the key seed and in
  `mix ixway.org.backfill`. An application first seen after boot resolves
  to nobody until the next boot or backfill, or until an operator claims
  it from the Spend page's unclaimed list — and it resolves at all only
  through a key nobody claims (see the module doc's precedence).
  """
  @spec ensure_application_principals() :: :ok
  def ensure_application_principals do
    bound =
      Repo.all(
        from i in PrincipalIdentity,
          where: i.kind == "application" and is_nil(i.valid_until) and is_nil(i.source_key_id),
          select: {i.project_id, i.value}
      )

    seen =
      Repo.all(
        from r in RequestRecord,
          where: not is_nil(r.application_name),
          distinct: true,
          select: {r.project_id, r.application_name}
      )

    declared = Repo.all(from a in App, select: {a.project_id, a.name})

    (seen ++ declared)
    |> Enum.map(fn {project_id, name} -> {project_id || Project.default_id(), name} end)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in bound))
    |> Enum.each(fn {project_id, name} -> ensure_application_principal(name, project_id) end)
  end

  @doc "The per-application seed for one name. Safe to call for one that already has a principal."
  @spec ensure_application_principal(name :: String.t()) :: :ok
  @spec ensure_application_principal(name :: String.t(), project_id :: Ecto.UUID.t()) :: :ok
  def ensure_application_principal(name, project_id \\ Project.default_id())
      when is_binary(name) do
    bound? =
      Repo.exists?(
        from i in PrincipalIdentity,
          where:
            i.kind == "application" and i.value == ^name and i.project_id == ^project_id and
              is_nil(i.source_key_id) and is_nil(i.valid_until)
      )

    unless bound?, do: Repo.transaction(fn -> seed_application_principal(name, project_id) end)

    :ok
  end

  defp seed_application_principal(name, project_id) do
    {:ok, principal} =
      insert_principal(%{
        project_id: project_id,
        kind: "service",
        display_name: name,
        external_ref: name
      })

    case insert_identity(%{
           principal_id: principal.id,
           kind: "application",
           value: name,
           source: "application_default"
         }) do
      {:ok, _identity} -> :ok
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  @doc "Both boot-time seeds: a principal per key, then one per application name."
  @spec seed_default_principals() :: :ok
  def seed_default_principals do
    :ok = ensure_key_principals()
    ensure_application_principals()
  end

  ## Privacy posture

  @insights_keys ~w(insights.individual_level insights.min_group_size insights.individual_narratives)

  @doc "The privacy gate's settings keys, the ones the enterprise preset moves."
  @spec insights_keys() :: [String.t()]
  def insights_keys, do: @insights_keys

  @doc """
  The documented "enterprise posture": an aggregation floor of ten and no
  per-person narratives. It leaves `insights.individual_level` as it is, but
  a floor above one already hides person rows and pages
  (`Ixway.Org.Gate.person_refusal/1`), so under the preset no person is shown
  on their own.

  Applied as two setting writes through `Settings.put_checked/5`, so each
  passes the same authority, assurance, environment, managed and revision
  checks as any other setting write. It is a preset, applied over whatever is
  current, so each write is fenced on the revision read just before it. Pages
  and the admin API both apply it here.
  """
  @spec enterprise_posture_checked(scope :: Scope.t(), source :: String.t()) ::
          :ok | {:error, String.t(), term()}
  def enterprise_posture_checked(%Scope{} = scope, source) do
    Enum.reduce_while(
      [{"insights.min_group_size", 10}, {"insights.individual_narratives", false}],
      :ok,
      fn {key, value}, :ok ->
        case Settings.put_checked(scope, key, value, Settings.revision(key), source) do
          {:ok, _resolved} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, key, reason}}
        end
      end
    )
  end

  ## Checked directory boundaries

  @doc "Project-local principals visible to the current caller."
  @spec list_principals(scope :: Scope.t(), project_id :: Ecto.UUID.t()) :: [Principal.t()]
  def list_principals(%Scope{} = scope, project_id) do
    if Access.allowed?(scope, :people_read, project_id), do: list_principals(project_id), else: []
  end

  @doc "One visible principal; inaccessible IDs read as missing."
  @spec get_principal(scope :: Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, Principal.t()} | {:error, :not_found}
  def get_principal(%Scope{} = scope, id), do: visible_record(scope, Principal, id)

  @doc "Project-local reporting units visible to the current caller."
  @spec list_units(scope :: Scope.t(), project_id :: Ecto.UUID.t()) :: [Unit.t()]
  def list_units(%Scope{} = scope, project_id) do
    if Access.allowed?(scope, :people_read, project_id), do: list_units(project_id), else: []
  end

  @doc "One visible reporting unit; inaccessible IDs read as missing."
  @spec get_unit(scope :: Scope.t(), id :: Ecto.UUID.t()) ::
          {:ok, Unit.t()} | {:error, :not_found}
  def get_unit(%Scope{} = scope, id), do: visible_record(scope, Unit, id)

  @doc "A checked reporting mapping; reporting placement never supplies access grants."
  @spec mapping(scope :: Scope.t(), opts :: [project_id: Ecto.UUID.t()]) :: Mapping.t()
  def mapping(%Scope{} = scope, opts) do
    project_id = Keyword.get(opts, :project_id, Project.default_id())

    if Access.allowed?(scope, :people_read, project_id),
      do: mapping(opts),
      else: Mapping.new([], [], [], [])
  end

  @doc "A checked reporting tree for a project."
  @spec tree(scope :: Scope.t(), project_id :: Ecto.UUID.t()) :: [map()]
  def tree(%Scope{} = scope, project_id) do
    if Access.allowed?(scope, :people_read, project_id), do: tree(project_id), else: []
  end

  @doc "The permitted project's reporting roster."
  @spec roster(scope :: Scope.t(), project_id :: Ecto.UUID.t()) :: [map()]
  def roster(%Scope{} = scope, project_id) do
    if Access.allowed?(scope, :people_read, project_id), do: roster(project_id), else: []
  end

  @doc "A visible principal's reporting memberships."
  @spec list_memberships(scope :: Scope.t(), principal_id :: Ecto.UUID.t()) :: [Membership.t()]
  def list_memberships(%Scope{} = scope, principal_id) do
    case get_principal(scope, principal_id) do
      {:ok, principal} -> list_memberships(principal.id)
      _ -> []
    end
  end

  @doc "Attribution claims within the caller's permitted projects."
  @spec list_identities(scope :: Scope.t(), opts :: [principal_id: Ecto.UUID.t()]) :: [
          PrincipalIdentity.t()
        ]
  def list_identities(%Scope{} = scope, opts) do
    projects = Access.projects(scope, :people_read)

    Repo.all(
      from i in PrincipalIdentity,
        join: p in Principal,
        on: p.id == i.principal_id,
        where: p.project_id in ^projects and is_nil(i.valid_until),
        order_by: [i.kind, i.value]
    )
    |> then(fn rows ->
      if opts[:principal_id],
        do: Enum.filter(rows, &(&1.principal_id == opts[:principal_id])),
        else: rows
    end)
  end

  @doc "Creates an attribution principal after project administration is authorized."
  @spec create_principal(scope :: Scope.t(), attrs :: map()) ::
          {:ok, Principal.t()} | {:error, :forbidden | Ecto.Changeset.t()}
  def create_principal(%Scope{} = scope, attrs) do
    checked_write(scope, attrs_project(attrs), :principal, fn -> create_principal(attrs) end)
  end

  @doc """
  Updates a principal under its immutable project authority. A change to its
  routing default or lock is logged as a `"routing_policy"` change
  (`Ixway.Changes`) in the same transaction.
  """
  @spec update_principal(scope :: Scope.t(), id :: Ecto.UUID.t(), attrs :: map()) ::
          {:ok, Principal.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def update_principal(%Scope{} = scope, id, attrs) do
    with {:ok, principal} <- fetch(Principal, id) do
      update = fn -> update_principal(id, attrs) end
      checked_write(scope, principal.project_id, :principal, logged(scope, Principal, id, update))
    end
  end

  @doc "Creates a reporting unit after checking its project authority."
  @spec create_unit(scope :: Scope.t(), attrs :: map()) ::
          {:ok, Unit.t()} | {:error, :forbidden | Ecto.Changeset.t()}
  def create_unit(%Scope{} = scope, attrs) do
    checked_write(scope, attrs_project(attrs), :unit, fn -> create_unit(attrs) end)
  end

  @doc """
  Updates a reporting unit under its immutable project authority. A change
  to its routing default or lock is logged as a `"routing_policy"` change
  (`Ixway.Changes`) in the same transaction.
  """
  @spec update_unit(scope :: Scope.t(), id :: Ecto.UUID.t(), attrs :: map()) ::
          {:ok, Unit.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def update_unit(%Scope{} = scope, id, attrs) do
    with {:ok, unit} <- fetch(Unit, id) do
      update = fn -> update_unit(id, attrs) end
      checked_write(scope, unit.project_id, :unit, logged(scope, Unit, id, update))
    end
  end

  @routing_default_fields [:default_intent, :default_intent_override]

  # Pages, the admin API and applied plans all reach a unit's or a person's
  # routing default through the scoped updates above, so the log row is
  # written here, read under the directory lock the write holds.
  defp logged(scope, schema, id, update), do: fn -> logged_default(scope, schema, id, update) end

  defp logged_default(scope, schema, id, update) do
    before = Repo.get(schema, id)

    with {:ok, updated} <- update.() do
      log_default(scope, Changes.diff(before, updated, @routing_default_fields), updated)
      {:ok, updated}
    end
  end

  defp log_default(_scope, :unchanged, _updated), do: :ok

  defp log_default(scope, {old, new}, updated) do
    level = routing_level(updated)

    Changes.record!(
      %{
        subject_type: "routing_policy",
        subject_id: updated.id,
        project_id: updated.project_id,
        action: "updated",
        before: Map.put(old, "level", level),
        after: Map.put(new, "level", level),
        source: "browser"
      },
      Changes.actor_id(scope)
    )
  end

  defp routing_level(%Principal{}), do: "person"

  defp routing_level(%Unit{} = unit) do
    case RoutingPolicy.organization_unit() do
      %Unit{id: id} when id == unit.id -> "organization"
      _team -> "team"
    end
  end

  @doc "Changes reporting placement without granting login access."
  @spec create_membership(scope :: Scope.t(), attrs :: map()) ::
          {:ok, Membership.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def create_membership(%Scope{} = scope, attrs) do
    with {:ok, principal} <- get_principal(attrs[:principal_id] || attrs["principal_id"]),
         do:
           checked_write(scope, principal.project_id, :membership, fn ->
             create_membership(attrs)
           end)
  end

  @doc "Ends a membership under its recorded project authority."
  @spec end_membership(scope :: Scope.t(), id :: Ecto.UUID.t(), at :: DateTime.t()) ::
          {:ok, Membership.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def end_membership(%Scope{} = scope, id, at) do
    with {:ok, membership} <- fetch(Membership, id),
         do:
           checked_write(scope, membership.project_id, :membership, fn ->
             end_membership(id, at)
           end)
  end

  @doc "Binds attribution evidence under the principal's project authority."
  @spec claim_identity(scope :: Scope.t(), attrs :: map()) ::
          {:ok, PrincipalIdentity.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def claim_identity(%Scope{} = scope, attrs) do
    with {:ok, principal} <- get_principal(attrs[:principal_id] || attrs["principal_id"]),
         do:
           checked_write(scope, principal.project_id, :identity, fn -> claim_identity(attrs) end)
  end

  @doc "Releases attribution evidence under the principal's project authority."
  @spec release_identity(scope :: Scope.t(), id :: Ecto.UUID.t(), at :: DateTime.t()) ::
          {:ok, PrincipalIdentity.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def release_identity(%Scope{} = scope, id, at) do
    with {:ok, identity} <- fetch(PrincipalIdentity, id),
         {:ok, principal} <- get_principal(identity.principal_id),
         do:
           checked_write(scope, principal.project_id, :identity, fn ->
             release_identity(id, at)
           end)
  end

  @doc "Links an account to a human principal under the principal's project authority."
  @spec link_account(scope :: Scope.t(), principal_id :: Ecto.UUID.t(), user_id :: Ecto.UUID.t()) ::
          {:ok, Principal.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def link_account(%Scope{} = scope, principal_id, user_id) do
    with {:ok, principal} <- fetch(Principal, principal_id),
         do:
           checked_write(scope, principal.project_id, :principal, fn ->
             link_account(principal.id, user_id)
           end)
  end

  @doc """
  The signed-in accounts a caller may link to a person in `project_id`, by
  email, each with the principal it is linked to now (`nil` when free).

  Empty unless the caller holds both the authority `link_account/3` asks
  (`project_configure` on the project) and organization-wide
  `configure_organization`. The list names every sign-in account in the
  installation, which a project administrator has no need to enumerate; the
  directory page that offers it is itself an organization-admin area.
  """
  @spec linkable_accounts(Scope.t(), project_id :: Ecto.UUID.t()) :: [
          %{id: Ecto.UUID.t(), email: String.t(), principal_id: Ecto.UUID.t() | nil}
        ]
  def linkable_accounts(%Scope{} = scope, project_id) do
    if Access.allowed?(scope, :project_configure, project_id) and
         Access.allowed?(scope, :configure_organization) do
      Repo.all(
        from u in Ixway.Accounts.User,
          left_join: p in Principal,
          on: p.user_id == u.id,
          where: u.status != "closed",
          order_by: u.email,
          select: %{id: u.id, email: u.email, principal_id: p.id}
      )
    else
      []
    end
  end

  @doc "Ends an account link under the principal's project authority."
  @spec unlink_account(scope :: Scope.t(), principal_id :: Ecto.UUID.t()) ::
          {:ok, Principal.t()} | {:error, :forbidden | :not_found | Ecto.Changeset.t()}
  def unlink_account(%Scope{} = scope, principal_id) do
    with {:ok, principal} <- fetch(Principal, principal_id),
         do:
           checked_write(scope, principal.project_id, :principal, fn ->
             unlink_account(principal.id)
           end)
  end

  defp checked_write(scope, project_id, kind, fun) do
    result =
      Repo.transact(fn -> authorized_directory_write(scope, project_id, fun) end)

    audit_project =
      case Ecto.UUID.cast(project_id) do
        {:ok, id} -> id
        _ -> nil
      end

    audit = fn ->
      Access.audit(
        scope,
        :directory_write,
        audit_project,
        if(match?({:ok, _}, result), do: :allowed, else: :denied),
        %{project_id: audit_project}
      )
    end

    if match?({:ok, _}, result),
      do: Ixway.Commands.after_commit(audit),
      else: Ixway.Commands.after_response(audit)

    publish_changed(result, kind)
  end

  defp authorized_directory_write(scope, project_id, fun) do
    Access.lock!()

    with :ok <- Access.authorize(scope, :project_configure, project_id),
         do: suppress_inner_announcement(fun)
  end

  defp suppress_inner_announcement(fun) do
    previous = Process.put({__MODULE__, :checked_write}, true)

    try do
      fun.()
    after
      if previous,
        do: Process.put({__MODULE__, :checked_write}, previous),
        else: Process.delete({__MODULE__, :checked_write})
    end
  end

  defp visible_record(scope, schema, id) do
    with {:ok, row} <- fetch(schema, id),
         true <- Access.allowed?(scope, :people_read, row.project_id) do
      {:ok, row}
    else
      _ -> {:error, :not_found}
    end
  end

  ## Plumbing

  # Announces a committed change on `topic/0`, passing the result through
  # unchanged. A failed write says nothing: there is nothing to re-read.
  defp announce({:ok, %{id: _id}} = result, kind) do
    unless Process.get({__MODULE__, :checked_write}, false) do
      publish_changed(result, kind)
    end

    result
  end

  defp announce(result, _kind), do: result

  defp publish_changed({:ok, %{id: id}} = result, kind) do
    Ixway.Commands.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {__MODULE__, node(), {:changed, kind, id}})
    end)

    result
  end

  defp publish_changed(result, _kind), do: result

  defp fetch(schema, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        case Repo.get(schema, id) do
          nil -> {:error, :not_found}
          row -> {:ok, row}
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
