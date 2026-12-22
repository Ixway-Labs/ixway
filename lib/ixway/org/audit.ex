defmodule Ixway.Org.Audit do
  @moduledoc """
  The org model's invariants, checked against recorded traffic
  (`mix ixway.audit`, ADR-0015).

  Two findings and one note:

  * **org spend conservation** — the resolved tree (units + unplaced
    principals + unattributed) sums to the window's ledger total. A gap
    means a bucket resolved twice or not at all, which is a defect in
    `Ixway.Org.spend/2` or a rollup lost to a side-effect failure
    (`mix ixway.rollups.rebuild` repairs the second).
  * **org activity conservation** — the Workforce page's two reads of one
    scope agree: the activity partition (`Ixway.Org.activity/2`, the
    identity clause over raw rows) sums to the spend the tree fold gives
    that scope (`Ixway.Org.spend/2`, `resolve/2` over the identity
    rollup), for the whole window, for every principal with spend in it,
    and for the unattributed remainder. A gap is a bucket the rollup lost
    or a request the clause and the resolver attribute differently — the
    number in the "Who" table and the number in "What it was for" would
    disagree on the same page.
  * **identity integrity** — no two valid bindings of one
    `(project_id, source_key_id, kind, value)`;
    no overlapping primary memberships; no current membership in a retired
    unit; every active key has a principal. The database constrains the
    first two, and an audit that re-checks a constraint is what tells you
    the constraint is still there.
  * **identity coverage** (a note, ADR-0035) — the share of requests that
    resolve to a principal, by ingress dialect, so an OpenAI-dialect fleet
    that asserts nothing reads as unattributed by construction rather than
    as a bug.
  * **routing policy integrity** (ADR-0086 decision 6, ADR-0090 decision 4) —
    the one thing the org tree feeds the request path. A `default_intent`
    naming no configured intent (projects' included, ADR-0250), a project
    default naming another project's built profile, a recorded policy the
    tree did not hold at `requested_at`, a project-level decision naming a
    project other than the key's, and three notes: built profiles the
    envelope has narrowed, the share of policy-routed requests that
    attribute at read time to somebody else (ADR-0086 decision 2 permits it),
    and how many requests an org override displaced a key's own default on,
    per level and subject.
  """

  import Ecto.Query

  alias Ixway.Execution.{Project, ProjectProfile, ProjectProfiles}
  alias Ixway.Gateway.{Key, Registry}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Org
  alias Ixway.Org.{Membership, Principal, PrincipalIdentity, Unit}
  alias Ixway.Query.Filter
  alias Ixway.Repo

  # `Ixway.Org.RoutingPolicy.Projector`'s per-node sweep interval. A row
  # inside it of the org change it disagrees with is the staleness bound
  # working (ADR-0086 decision 4), not a projection that is wrong.
  @sweep_seconds 60

  @doc "Compares attributed request totals and spend with the underlying ledger."
  @spec conservation_findings(since :: DateTime.t() | nil) :: [String.t()]
  def conservation_findings(since) do
    case since || earliest_request() do
      nil ->
        []

      from ->
        spend = Org.spend(from)
        expected = raw_totals(from)

        tree_requests =
          Enum.sum(Enum.map(spend.units, & &1.totals.requests)) +
            spend.unplaced.totals.requests + spend.unattributed.totals.requests

        tree_cost =
          sum_decimals(
            Enum.map(spend.units, & &1.totals.cost_usd) ++
              [spend.unplaced.totals.cost_usd, spend.unattributed.totals.cost_usd]
          )

        List.flatten([
          compare_requests("the org tree", tree_requests, expected.requests),
          compare_requests("spend by principal", spend.total.requests, expected.requests),
          compare_cost("the org tree", tree_cost, expected.cost_usd),
          compare_cost("spend by principal", spend.total.cost_usd, expected.cost_usd)
        ])
    end
  end

  defp compare_requests(_what, actual, expected) when actual == expected, do: []

  defp compare_requests(what, actual, expected),
    do: ["#{what} sums to #{actual} request(s), but the ledger holds #{expected}"]

  defp compare_cost(what, actual, expected) do
    if decimals_equal?(actual, expected),
      do: [],
      else: ["#{what} sums to #{money(actual)}, but the ledger sums to #{money(expected)}"]
  end

  @doc "Checks that scoped activity totals agree with the reporting population."
  @spec activity_findings(since :: DateTime.t() | nil) :: [String.t() | {:note, String.t()}]
  def activity_findings(since) do
    case since || earliest_request() do
      nil ->
        []

      from ->
        base = %Filter{entity: :requests, time_range: %{window: nil, from: from, to: nil}}
        spend = Org.spend(from)

        {scopes, notes} = activity_scopes(base, spend)

        # A principal placed in two units over the window has two rows; the
        # activity read is placement-free, so its rows are summed first.
        findings =
          scopes
          |> Enum.group_by(fn {what, filter, _totals} -> {what, filter} end, &elem(&1, 2))
          |> Enum.flat_map(fn {{what, filter}, totals} ->
            activity = Org.activity(filter)
            requests = Enum.sum(Enum.map(activity, & &1.requests))
            cost = sum_decimals(Enum.map(activity, & &1.cost_usd))

            expected_requests = Enum.sum(Enum.map(totals, & &1.requests))
            expected_cost = sum_decimals(Enum.map(totals, & &1.cost_usd))

            List.flatten([
              compare_requests("activity for #{what}", requests, expected_requests),
              compare_cost("activity for #{what}", cost, expected_cost)
            ])
          end)

        notes ++ findings
    end
  end

  defp activity_scopes(base, spend) do
    whole = [{"the whole window", base, spend.total}]
    ambiguous = Enum.any?(spend.unattributed.identities, &unknown_project_identity?/1)

    if ambiguous do
      {whole,
       [
         {:note,
          "Per-principal activity reconciliation is unqualified because legacy identity buckets lack complete project custody; whole-window financial conservation is still checked"}
       ]}
    else
      principals =
        Enum.map(spend.principals, fn row ->
          {"principal #{row.principal.display_name}",
           Filter.put(base, {:principal, :eq, row.principal.id}), row.totals}
        end)

      unattributed =
        {"the unattributed remainder",
         Filter.put(base, {:principal, :eq, Org.unattributed_value()}), spend.unattributed.totals}

      {whole ++ principals ++ [unattributed], []}
    end
  end

  defp unknown_project_identity?("v2:unknown|" <> _), do: true
  defp unknown_project_identity?("v2:" <> _), do: false
  defp unknown_project_identity?("|||"), do: false
  defp unknown_project_identity?(_legacy), do: true

  @doc "Flags conflicting claims, overlapping placements, retired units and coverage gaps."
  @spec integrity_findings(since :: DateTime.t() | nil) :: [String.t() | {:note, String.t()}]
  def integrity_findings(since) do
    List.flatten([
      duplicate_bindings(),
      overlapping_primaries(),
      retired_unit_memberships(),
      unbound_keys(),
      coverage_note(since)
    ])
  end

  defp duplicate_bindings do
    Repo.all(
      from i in PrincipalIdentity,
        where: is_nil(i.valid_until),
        group_by: [i.project_id, i.source_key_id, i.kind, i.value],
        having: count(i.id) > 1,
        select: {i.project_id, i.source_key_id, i.kind, i.value, count(i.id)}
    )
    |> Enum.map(fn {project, source, kind, value, count} ->
      "#{kind} #{value} is bound to #{count} principals at once " <>
        "in project #{project}, source #{source || "project-wide"}"
    end)
  end

  defp overlapping_primaries do
    Repo.all(
      from a in Membership,
        join: b in Membership,
        on:
          a.principal_id == b.principal_id and a.id < b.id and a.primary and b.primary and
            a.valid_from < coalesce(b.valid_until, ^far_future()) and
            b.valid_from < coalesce(a.valid_until, ^far_future()),
        select: type(a.principal_id, Ecto.UUID),
        distinct: true
    )
    |> Enum.map(&"principal #{&1} has overlapping primary memberships")
  end

  defp retired_unit_memberships do
    Repo.all(
      from m in Membership,
        join: u in Unit,
        on: u.id == m.org_unit_id,
        where: is_nil(m.valid_until) and u.status == "retired",
        group_by: u.path,
        select: {u.path, count(m.id)}
    )
    |> Enum.map(fn {path, count} ->
      "#{count} current membership(s) point at retired unit #{path}"
    end)
  end

  defp unbound_keys do
    Repo.all(
      from k in Key,
        left_join: i in PrincipalIdentity,
        on:
          i.project_id == k.project_id and i.kind == "virtual_key" and
            i.value == fragment("?::text", k.id) and is_nil(i.source_key_id) and
            is_nil(i.valid_until),
        where: k.status == "active" and is_nil(i.id),
        select: k.name
    )
    |> Enum.map(&"active key #{&1} has no principal — `mix ixway.org.backfill` seeds one")
  end

  # Grouped by (project, dialect, key, account, asserted user, application) rather
  # than resolved per request: the distinct set is the deployment's roster,
  # not its traffic.
  defp coverage_note(since) do
    groups =
      Repo.all(
        from r in scoped(since),
          group_by: [
            r.project_id,
            r.ingress_dialect,
            r.virtual_key_id,
            r.account_uuid,
            r.asserted_user,
            r.application_name
          ],
          select: %{
            project_id: type(r.project_id, Ecto.UUID),
            dialect: r.ingress_dialect,
            key_id: type(r.virtual_key_id, Ecto.UUID),
            account_uuid: r.account_uuid,
            asserted_user: r.asserted_user,
            application: r.application_name,
            count: count(r.id)
          }
      )

    mappings =
      groups
      |> Enum.map(& &1.project_id)
      |> Enum.uniq()
      |> Map.new(&{&1, Org.mapping(project_id: &1 || Project.default_id())})

    by_dialect =
      groups
      |> Enum.group_by(&(&1.dialect || "unknown"))
      |> Enum.map(fn {dialect, rows} ->
        total = Enum.sum(Enum.map(rows, & &1.count))

        resolved =
          rows
          |> Enum.filter(fn row ->
            match?({:principal, _id}, Org.resolve(row, Map.fetch!(mappings, row.project_id)))
          end)
          |> Enum.map(& &1.count)
          |> Enum.sum()

        "#{dialect}: #{resolved}/#{total} resolve to a principal"
      end)
      |> Enum.sort()

    case by_dialect do
      [] -> []
      lines -> [{:note, "identity coverage by dialect — " <> Enum.join(lines, "; ")}]
    end
  end

  @doc """
  ADR-0086 decision 6: the routing policy the org tree feeds the request path,
  read back against what the tree actually held when each decision was made.
  """
  @spec routing_policy_findings(since :: DateTime.t() | nil) :: [String.t() | {:note, String.t()}]
  def routing_policy_findings(since) do
    List.flatten([
      dangling_defaults(),
      provenance_disagreements(since),
      project_provenance(since),
      invalid_profiles_note(),
      divergence_note(since),
      displacement_note(since)
    ])
  end

  # A stock question, not a flow one, so it ignores the window: a default
  # naming no configured intent is wrong whether or not it routed anything
  # today. The hot path warns once per node per name and a restart erases
  # that; this is the durable signal. It does not read as a downgrade either,
  # because a dangling default fails open to the client's own model and never
  # reaches `resolved_via` at all (decision 1).
  defp dangling_defaults do
    keys =
      Repo.all(
        from k in Key,
          where: k.status == "active" and not is_nil(k.default_intent) and k.default_intent != "",
          select: {"key", k.name, k.default_intent, false}
      )

    principals =
      Repo.all(
        from p in Principal,
          where: p.status == "active" and not is_nil(p.default_intent) and p.default_intent != "",
          select: {"principal", p.display_name, p.default_intent, p.default_intent_override}
      )

    units =
      Repo.all(
        from u in Unit,
          where: u.status == "active" and not is_nil(u.default_intent) and u.default_intent != "",
          select: {"unit", u.path, u.default_intent, u.default_intent_override}
      )

    {project_levels, foreign} = project_defaults()

    (keys ++ principals ++ units ++ project_levels)
    |> Enum.filter(fn {_level, _subject, intent, _override} ->
      Registry.intent(intent) == :error
    end)
    |> Enum.sort()
    |> Enum.map(fn {level, subject, intent, override} ->
      "#{level} #{subject} carries default_intent #{intent}, which names no configured " <>
        "intent — its requests fail open to the client's own model and do not descend to " <>
        "the next level (ADR-0086 decision 1)" <> override_caveat(override)
    end)
    |> Kernel.++(Enum.sort(foreign))
  end

  # ADR-0250 decision 4: the project level, and the one way a project's
  # default can name a profile that exists and still not route — another
  # project's built profile, which `ProfileAccess` refuses to its keys.
  defp project_defaults do
    projects =
      Repo.all(
        from p in Project,
          where: p.status == "active" and not is_nil(p.default_intent) and p.default_intent != "",
          select: {p.id, p.slug, p.default_intent}
      )

    foreign =
      for {id, slug, intent} <- projects,
          Registry.intent(intent) != :error,
          Registry.intent_owner(intent) not in [nil, id] do
        "project #{slug} carries default_intent #{intent}, which another project built — " <>
          "its keys are refused that profile (403 profile_forbidden) rather than routed " <>
          "(ADR-0250 decision 3)"
      end

    {for({_id, slug, intent} <- projects, do: {"project", slug, intent, false}), foreign}
  end

  # A project-level decision names its project, and a key's project never
  # changes, so the recorded project must be the request's own. The decision
  # may name no principal at all: an unbound key reaches only this level.
  defp project_provenance(since) do
    Repo.all(
      from r in scoped(since),
        where:
          fragment("?->'constraints'->'policy'->>'level'", r.routing_decision) == "project" and
            (is_nil(r.project_id) or
               fragment("?->'constraints'->'policy'->>'project_id'", r.routing_decision) !=
                 type(r.project_id, :string)),
        group_by: [
          r.virtual_key_id,
          fragment("?->'constraints'->'policy'->>'project_id'", r.routing_decision)
        ],
        select: %{
          key: r.virtual_key_id,
          project: fragment("?->'constraints'->'policy'->>'project_id'", r.routing_decision),
          requests: count(r.id)
        }
    )
    |> Enum.map(fn row ->
      "key #{row.key} routed #{row.requests} request(s) through the default of project " <>
        "#{row.project || "unrecorded"}, which is not the key's project (ADR-0250 decision 4)"
    end)
  end

  # A built profile the envelope has narrowed out from under: it routes only
  # to the targets still allowed, or not at all (ADR-0250 consequences). A
  # note, because narrowing the envelope is an organization admin's decision
  # and this is it taking effect; the project's admins fix the profile.
  defp invalid_profiles_note do
    rows =
      Repo.all(
        from r in ProjectProfile,
          join: p in Project,
          on: p.id == r.project_id,
          order_by: r.name,
          select: {p, r}
      )

    invalid =
      for {project, row} <- rows,
          %{state: :invalid, reasons: reasons} <- [
            ProjectProfiles.status(project, row)
          ],
          do: "#{row.name}: #{Enum.join(reasons, " ")}"

    case invalid do
      [] ->
        []

      lines ->
        [
          {:note,
           "built routing profiles the envelope no longer fully allows — " <>
             Enum.join(lines, "; ")}
        ]
    end
  end

  # An overriding dangling default is worse than a plain one, and is listed
  # the same way rather than separately (ADR-0090 decision 4): it reaches
  # every key beneath the level, including the keys that carry a working
  # default of their own and would otherwise have been unaffected.
  defp override_caveat(true),
    do:
      ". It is an override, so it claims every key beneath it — including keys " <>
        "carrying a default of their own, which it displaces before failing open " <>
        "(ADR-0090 decision 2)"

  defp override_caveat(_override), do: ""

  # Memberships and identities are effective-dated, so "could this key have
  # resolved to that subject *then*" is an exact question rather than an "as
  # of now" one — which is the whole reason the decision records ids and a
  # path instead of a name. Aggregated in Postgres: the corpus is every
  # policy-routed request in the window and the answer is a handful of rows.
  defp provenance_disagreements(since) do
    Repo.all(
      from p in subquery(policy_rows(since)),
        where: not p.bound or (p.level == "unit" and not p.member),
        group_by: [p.level, p.principal, p.unit_path, p.key, p.bound, p.member],
        order_by: [desc: count(p.id), asc: p.level, asc: p.principal],
        select: %{
          level: p.level,
          principal: p.principal,
          unit_path: p.unit_path,
          key: p.key,
          bound: p.bound,
          member: p.member,
          requests: count(p.id),
          first_at: type(min(p.requested_at), :utc_datetime_usec),
          last_at: type(max(p.requested_at), :utc_datetime_usec),
          # The earliest request, not the smallest id — a uuid orders by
          # nothing an operator cares about.
          first:
            type(
              fragment("(array_agg(? ORDER BY ?, ?))[1]", p.id, p.requested_at, p.id),
              Ecto.UUID
            )
        }
    )
    |> Enum.map(&describe_disagreement/1)
  end

  # Every policy-routed request with the two effective-dated tests already
  # evaluated in SQL, so no decision map crosses into memory. `level` reads
  # from the recorded `policy` rather than from `resolved_via`, because a
  # `fail_open` decision records `explicit` and still carries the policy that
  # declined to apply (decision 5).
  defp policy_rows(since) do
    from r in scoped(since),
      where:
        not is_nil(fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision)),
      select: %{
        id: r.id,
        key: r.virtual_key_id,
        requested_at: r.requested_at,
        level:
          fragment(
            "coalesce(?->'constraints'->'policy'->>'level', 'principal')",
            r.routing_decision
          ),
        principal: fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision),
        unit_path: fragment("?->'constraints'->'policy'->>'unit_path'", r.routing_decision),
        bound:
          fragment(
            """
            EXISTS (
              SELECT 1 FROM principal_identities pi
              WHERE pi.kind = 'virtual_key'
                AND pi.value = ?::text
                AND pi.principal_id::text = ?->'constraints'->'policy'->>'principal_id'
                AND pi.valid_from <= ?
                AND (pi.valid_until IS NULL OR ? < pi.valid_until)
            )
            """,
            r.virtual_key_id,
            r.routing_decision,
            r.requested_at,
            r.requested_at
          ),
        member:
          fragment(
            """
            EXISTS (
              SELECT 1 FROM memberships m
              JOIN org_units u ON u.id = m.org_unit_id
              WHERE m.principal_id::text = ?->'constraints'->'policy'->>'principal_id'
                AND m."primary"
                AND m.valid_from <= ?
                AND (m.valid_until IS NULL OR ? < m.valid_until)
                AND (u.path = ?->'constraints'->'policy'->>'unit_path'
                     OR u.path LIKE (?->'constraints'->'policy'->>'unit_path') || '/%')
            )
            """,
            r.routing_decision,
            r.requested_at,
            r.requested_at,
            r.routing_decision,
            r.routing_decision
          )
      }
  end

  defp describe_disagreement(row) do
    "#{disagreement_subject(row)} routed #{row.requests} request(s) through a policy the org " <>
      "model did not hold then — #{disagreement_reason(row)}; " <>
      "#{DateTime.to_iso8601(row.first_at)} to #{DateTime.to_iso8601(row.last_at)}; " <>
      "first request #{row.first}. A row within #{@sweep_seconds}s of the org change it " <>
      "disagrees with is the projection's sweep bound working, not a defect " <>
      "(ADR-0086 decision 4)"
  end

  defp disagreement_subject(%{level: "unit"} = row),
    do: "unit #{row.unit_path || "unrecorded"} (principal #{row.principal}, key #{row.key})"

  defp disagreement_subject(row), do: "principal #{row.principal} (key #{row.key})"

  defp disagreement_reason(%{bound: false}),
    do: "the recorded principal was not bound to that key at the time"

  defp disagreement_reason(_row),
    do: "the principal held no primary membership in that unit's subtree at the time"

  # Decision 2 states this consequence rather than hiding it: policy follows
  # the *key's* principal and attribution follows the asserted identity, so
  # the two are meant to be able to disagree. A note, never a finding — the
  # number is what tells an operator whether claiming the key is worth it.
  # Grouped by the roster's shape, not per request, the way `coverage_note/1`
  # is: the distinct set is small and one `mapping/0` resolves all of it.
  defp divergence_note(since) do
    groups =
      Repo.all(
        from r in scoped(since),
          where:
            not is_nil(
              fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision)
            ),
          group_by: [
            fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision),
            r.project_id,
            r.virtual_key_id,
            r.account_uuid,
            r.asserted_user,
            r.application_name
          ],
          select: %{
            project_id: type(r.project_id, Ecto.UUID),
            policy_principal:
              fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision),
            key_id: type(r.virtual_key_id, Ecto.UUID),
            account_uuid: r.account_uuid,
            asserted_user: r.asserted_user,
            application: r.application_name,
            count: count(r.id)
          }
      )

    case Enum.sum(Enum.map(groups, & &1.count)) do
      0 ->
        []

      total ->
        mapping = Org.global_mapping()

        diverged =
          groups
          |> Enum.filter(&diverged?(&1, mapping))
          |> Enum.map(& &1.count)
          |> Enum.sum()

        [
          {:note,
           "#{diverged} of #{total} policy-routed requests attribute at read time to a " <>
             "different principal than the one whose policy routed them (shared keys used " <>
             "by someone else — permitted by ADR-0065 D2; claim the key to align them)"}
        ]
    end
  end

  # ADR-0090 decision 4: how often an operator's cascade actually overrode a
  # key, per level and subject. A note, never a finding — an override doing
  # what it was set to do is the feature working, and the number is what
  # tells an operator how many credentials their one edit reached. Only a
  # displacement counts: an override on a key that carried no default of its
  # own changed nothing about which policy applied.
  defp displacement_note(since) do
    rows =
      Repo.all(
        from r in scoped(since),
          where:
            not is_nil(fragment("?->'constraints'->'policy'->>'displaced'", r.routing_decision)),
          group_by: [
            fragment("?->'constraints'->'policy'->>'level'", r.routing_decision),
            fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision),
            fragment("?->'constraints'->'policy'->>'unit_path'", r.routing_decision)
          ],
          order_by: [desc: count(r.id)],
          select: %{
            level: fragment("?->'constraints'->'policy'->>'level'", r.routing_decision),
            principal:
              fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision),
            unit_path: fragment("?->'constraints'->'policy'->>'unit_path'", r.routing_decision),
            requests: count(r.id)
          }
      )

    case rows do
      [] ->
        []

      rows ->
        total = Enum.sum(Enum.map(rows, & &1.requests))

        [
          {:note,
           "an org default overrode the key's own on #{total} request(s) — " <>
             Enum.map_join(rows, "; ", &"#{displacement_subject(&1)}: #{&1.requests}") <>
             " (ADR-0090 decision 1)"}
        ]
    end
  end

  defp displacement_subject(%{level: "unit"} = row),
    do: "unit #{row.unit_path || "unrecorded"}"

  defp displacement_subject(row), do: "principal #{row.principal}"

  # Unattributed is not "a different principal": nobody is claiming those
  # requests, so there is nothing for an operator to align.
  defp diverged?(group, mapping) do
    case Org.resolve(group, mapping) do
      {:principal, id} -> id != group.policy_principal
      :unattributed -> false
    end
  end

  ## Plumbing

  defp raw_totals(from) do
    Repo.one(
      from r in RequestRecord,
        where: r.requested_at >= ^from,
        select: %{requests: count(r.id), cost_usd: sum(r.cost_usd)}
    )
  end

  defp earliest_request, do: Repo.one(from r in RequestRecord, select: min(r.requested_at))

  defp scoped(nil), do: from(r in RequestRecord)
  defp scoped(since), do: from(r in RequestRecord, where: r.requested_at >= ^since)

  defp far_future, do: ~U[9999-12-31 23:59:59Z]

  defp sum_decimals(values) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      present -> Enum.reduce(present, Decimal.new(0), &Decimal.add/2)
    end
  end

  defp decimals_equal?(nil, nil), do: true
  defp decimals_equal?(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b) == :eq
  defp decimals_equal?(_a, _b), do: false

  defp money(nil), do: "nothing priced"
  defp money(%Decimal{} = value), do: "$" <> Decimal.to_string(value, :normal)
end
