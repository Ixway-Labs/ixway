defmodule Ixway.Access.AuditLog do
  alias Ixway.Access.{AuditCatalogue, AuditEvents}
  alias Ixway.Automation.Identity
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Key
  alias Ixway.Operator.{SecretChange, SettingChange, Settings}
  alias Ixway.Org.Unit

  @moduledoc """
  Reader for `account_access_audits` (ADR-0214 decision 6).

  Only an owner or a security administrator may read it. Rows are secret-free
  by construction; this module adds the actor's and target's email where the
  id names an account, and nothing else.
  """
  import Ecto.Query
  alias Ixway.Access
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Invitation, UnitGrant, User}
  alias Ixway.Repo

  @default_limit 50
  @max_limit 200

  @type entry :: %{
          id: Ecto.UUID.t(),
          at: DateTime.t(),
          actor: %{
            type: String.t(),
            id: Ecto.UUID.t() | nil,
            email: String.t() | nil,
            name: String.t() | nil
          },
          action: String.t(),
          target: %{
            id: String.t() | nil,
            type: String.t() | nil,
            email: String.t() | nil,
            name: String.t() | nil
          },
          project: String.t() | nil,
          unit: String.t() | nil,
          result: String.t(),
          access_version: integer() | nil,
          metadata: map()
        }

  @doc """
  One page, newest first.

  Options: `:limit` (default #{@default_limit}, at most #{@max_limit}), `:after` (the
  `next` cursor of the previous page), and exact filters `:id`, `:action`,
  `:result`, `:actor_id`, `:actor_role` (the human actor’s current account role), `:resource_id`, `:correlation_id` and
  `:target_type` (an `Ixway.Access.AuditCatalogue.target_types/0` slug).
  `:range` (`"24h"`, `"7d"`, `"30d"`) and the UTC dates `:from` and `:to`
  bound the time. Returns `next: nil` on the last page.

  `:q` searches: an action whose code or catalogued label contains it, an
  actor or target account whose email contains it, a key, project or unit
  whose name contains it, or a resource id that contains it. The account,
  key, project and unit names are matched first, in their own small tables;
  the audit rows are then filtered as the `(inserted_at, id)` index is
  walked newest first, so a search that matches nothing reads every row in
  the time range. Bound it with `:range` on a large log.
  """
  @spec page(scope :: Ixway.Accounts.Scope.t() | nil, opts :: keyword()) ::
          {:ok, %{entries: [entry()], next: {DateTime.t(), Ecto.UUID.t()} | nil}}
          | {:error, :forbidden}
  def page(scope, opts \\ []) do
    if Access.org_access_manager?(scope) do
      result = read(opts)
      if Access.org_access_manager?(scope), do: {:ok, result}, else: {:error, :forbidden}
    else
      {:error, :forbidden}
    end
  end

  @doc """
  The accounts an audit reader may pick as an actor, `{email, id}` by
  email. Refused to anyone `page/2` refuses.
  """
  @spec accounts(scope :: Ixway.Accounts.Scope.t() | nil) ::
          {:ok, [{String.t(), Ecto.UUID.t()}]} | {:error, :forbidden}
  def accounts(scope) do
    if Access.org_access_manager?(scope),
      do: {:ok, Repo.all(from u in User, order_by: u.email, select: {u.email, u.id})},
      else: {:error, :forbidden}
  end

  defp read(opts) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> clamp()

    rows =
      AccessAudit
      |> filter(opts)
      |> cursor(Keyword.get(opts, :after))
      |> order_by([a], desc: a.inserted_at, desc: a.id)
      |> limit(^(limit + 1))
      |> Repo.all()

    {page, rest} = Enum.split(rows, limit)
    emails = emails(page)
    names = names(page)
    # One entry read by id is a detail view: its setting changes carry their
    # values. A page or an export lists only which settings changed.
    changes = related_changes(page, Keyword.has_key?(opts, :id))

    %{
      entries: Enum.map(page, &entry(&1, emails, names, changes)),
      next: if(rest == [], do: nil, else: next_cursor(List.last(page)))
    }
  end

  defp clamp(limit) when is_integer(limit), do: limit |> max(1) |> min(@max_limit)
  defp clamp(_), do: @default_limit

  defp filter(query, opts) do
    Enum.reduce(opts, query, fn
      {:actor_id, raw}, q when is_binary(raw) or is_list(raw) ->
        ids = for value <- List.wrap(raw), {:ok, id} <- [Ecto.UUID.cast(value)], do: id
        where(q, [a], a.actor_id in ^ids)

      {:resource_id, v}, q when is_binary(v) ->
        where(q, [a], a.resource_id == ^v)

      {:correlation_id, v}, q when is_binary(v) ->
        case Ecto.UUID.cast(v) do
          {:ok, id} -> where(q, [a], a.correlation_id == ^id)
          :error -> where(q, [a], false)
        end

      {:from, v}, q when is_binary(v) ->
        date_filter(q, v, :from)

      {:to, v}, q when is_binary(v) ->
        date_filter(q, v, :to)

      option, q ->
        filter_more(q, option)
    end)
  end

  defp filter_more(query, {key, raw}) when key in [:action, :result] and not is_nil(raw) do
    column = if key == :action, do: :action, else: :outcome
    values = for value <- List.wrap(raw), is_binary(value) or is_atom(value), do: to_string(value)
    where(query, [a], field(a, ^column) in ^values)
  end

  defp filter_more(query, {:actor_role, role}) when is_binary(role) or is_list(role) do
    accounts = from u in User, where: u.role in ^List.wrap(role), select: u.id
    where(query, [a], a.actor_type == "human" and a.actor_id in subquery(accounts))
  end

  defp filter_more(query, {:id, value}) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> where(query, [a], a.id == ^id)
      :error -> where(query, [a], false)
    end
  end

  defp filter_more(query, {:target_type, values}) when is_list(values) or is_binary(values) do
    types = Enum.flat_map(List.wrap(values), &AuditCatalogue.target_type_values/1)
    where(query, [a], a.resource_type in ^types)
  end

  defp filter_more(query, {:range, value}) when is_binary(value), do: range_filter(query, value)

  defp filter_more(query, {:q, value}) when is_binary(value),
    do: search(query, String.trim(value))

  defp filter_more(query, _option), do: query

  defp date_filter(query, value, bound) do
    case Date.from_iso8601(value) do
      {:ok, date} ->
        date = if bound == :to, do: Date.add(date, 1), else: date
        at = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

        if bound == :from,
          do: where(query, [a], a.inserted_at >= ^at),
          else: where(query, [a], a.inserted_at < ^at)

      _ ->
        where(query, [a], false)
    end
  end

  @ranges %{"24h" => 86_400, "7d" => 7 * 86_400, "30d" => 30 * 86_400}

  defp range_filter(query, value) do
    case @ranges do
      %{^value => seconds} ->
        since = DateTime.add(DateTime.utc_now(:second), -seconds, :second)
        where(query, [a], a.inserted_at >= ^since)

      _ ->
        where(query, [a], false)
    end
  end

  defp search(query, ""), do: query

  defp search(query, text) do
    pattern = "%" <> String.replace(text, ~r/[\\%_]/, "\\\\\\0") <> "%"
    actions = AuditCatalogue.matching(text)
    users = Repo.all(from u in User, where: ilike(u.email, ^pattern), select: u.id)
    keys = Repo.all(from k in Key, where: ilike(k.name, ^pattern), select: k.id)
    projects = Repo.all(from p in Project, where: ilike(p.name, ^pattern), select: p.id)
    units = Repo.all(from u in Unit, where: ilike(u.name, ^pattern), select: u.id)
    targets = Enum.map(users ++ keys ++ projects ++ units, &to_string/1)

    where(
      query,
      [a],
      a.action in ^actions or ilike(a.action, ^pattern) or ilike(a.resource_id, ^pattern) or
        a.actor_id in ^users or a.resource_id in ^targets
    )
  end

  @doc "Bounded age pruning. The indefinite default preserves all existing security history."
  @spec prune() :: non_neg_integer()
  def prune do
    case Settings.current_values(["audit.retention_days"])["audit.retention_days"] do
      nil ->
        0

      days ->
        # A value stored before the floor existed is clamped, never rejected.
        days = max(days, Settings.audit_retention_floor_days())
        cutoff = DateTime.add(DateTime.utc_now(:second), -days * 86_400, :second)

        batch =
          from a in AccessAudit,
            where: a.inserted_at < ^cutoff and a.action != "owner.bootstrap",
            order_by: [asc: a.inserted_at, asc: a.id],
            limit: 1000,
            select: a.id

        {count, _} = Repo.delete_all(from a in AccessAudit, where: a.id in subquery(batch))
        count
    end
  end

  defp cursor(query, {%DateTime{} = at, id}) when is_binary(id),
    do: where(query, [a], a.inserted_at < ^at or (a.inserted_at == ^at and a.id < ^id))

  defp cursor(query, _), do: query

  defp next_cursor(%AccessAudit{inserted_at: at, id: id}), do: {at, id}

  defp emails(rows) do
    ids =
      rows
      |> Enum.flat_map(&[&1.actor_id, &1.resource_id, &1.metadata["user_id"]])
      |> Enum.flat_map(fn id ->
        case id && Ecto.UUID.cast(id) do
          {:ok, uuid} -> [uuid]
          _ -> []
        end
      end)
      |> Enum.uniq()

    Repo.all(from u in User, where: u.id in ^ids, select: {u.id, u.email}) |> Map.new()
  end

  # Names for the ids a row carries that are not accounts: a key, project,
  # unit, platform key or invitation as target, a platform key as actor, and
  # the project or unit a row's metadata names. A grant reads as its
  # account and its project or unit.
  defp names(rows) do
    ids =
      rows
      |> Enum.flat_map(
        &[&1.resource_id, &1.actor_id, &1.metadata["project_id"], &1.metadata["unit_id"]]
      )
      |> Enum.flat_map(&uuid_list/1)
      |> Enum.uniq()

    named = fn schema, field ->
      Repo.all(from r in schema, where: r.id in ^ids, select: {r.id, field(r, ^field)})
    end

    grants =
      Repo.all(
        from g in AccessGrant,
          join: u in User,
          on: u.id == g.user_id,
          join: p in Project,
          on: p.id == g.project_id,
          where: g.id in ^ids,
          select: {g.id, fragment("? || ' · ' || ?", u.email, p.name)}
      )

    unit_grants =
      Repo.all(
        from g in UnitGrant,
          join: u in User,
          on: u.id == g.user_id,
          join: n in Unit,
          on: n.id == g.org_unit_id,
          where: g.id in ^ids,
          select: {g.id, fragment("? || ' · ' || ?", u.email, n.name)}
      )

    [
      named.(Key, :name),
      named.(Project, :name),
      named.(Unit, :name),
      named.(Identity, :name),
      named.(Invitation, :email),
      grants,
      unit_grants
    ]
    |> Enum.concat()
    |> Map.new()
  end

  defp uuid_list(value) do
    case is_binary(value) && Ecto.UUID.cast(value) do
      {:ok, uuid} -> [uuid]
      _ -> []
    end
  end

  defp related_changes(rows, values?) do
    ids = rows |> Enum.map(& &1.correlation_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    settings =
      Repo.all(
        from c in SettingChange,
          where: c.correlation_id in ^ids,
          order_by: [asc: c.inserted_at, asc: c.id],
          select: %{
            id: c.id,
            correlation_id: c.correlation_id,
            kind: "setting",
            name: c.setting_key,
            before: c.old_value,
            after: c.new_value,
            plan_id: c.plan_id
          }
      )

    settings =
      if values?, do: settings, else: Enum.map(settings, &Map.drop(&1, [:before, :after]))

    secrets =
      Repo.all(
        from c in SecretChange,
          where: c.correlation_id in ^ids,
          order_by: [asc: c.inserted_at, asc: c.id],
          select: %{
            id: c.id,
            correlation_id: c.correlation_id,
            kind: "credential",
            name: c.secret_name,
            change: c.action,
            plan_id: c.plan_id
          }
      )

    # Projects, envelopes, profiles, keys and prices (`Ixway.Changes`): the
    # subject and action only, like a credential change.
    configuration =
      Repo.all(
        from c in Ixway.Changes.Change,
          where: c.correlation_id in ^ids,
          order_by: [asc: c.inserted_at, asc: c.id],
          select: %{
            id: c.id,
            correlation_id: c.correlation_id,
            kind: "configuration",
            subject_type: c.subject_type,
            name:
              fragment(
                "COALESCE(?->>'name', ?->>'name', ?)",
                c.after,
                c.before,
                c.subject_id
              ),
            change: c.action,
            plan_id: c.plan_id
          }
      )

    Enum.group_by(settings ++ secrets ++ configuration, & &1.correlation_id)
  end

  defp entry(row, emails, names, changes) do
    metadata = AuditEvents.metadata(row.metadata)

    %{
      id: row.id,
      at: row.inserted_at,
      occurred_at: row.occurred_at,
      event_version: row.event_version,
      resource_type: row.resource_type,
      correlation_id: row.correlation_id,
      related_changes: Map.get(changes, row.correlation_id, []),
      actor: %{
        type: row.actor_type,
        id: row.actor_id,
        email: emails[row.actor_id],
        name: names[row.actor_id]
      },
      action: row.action,
      target: %{
        id: row.resource_id,
        type: AuditCatalogue.target_type_label(row.resource_type),
        email: emails[row.resource_id] || emails[row.metadata["user_id"]],
        name: names[row.resource_id]
      },
      project: metadata["project_id"] && names[metadata["project_id"]],
      unit: metadata["unit_id"] && names[metadata["unit_id"]],
      result: row.outcome,
      access_version: row.access_version,
      metadata: metadata
    }
  end
end
