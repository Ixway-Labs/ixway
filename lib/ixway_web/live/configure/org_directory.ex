defmodule IxwayWeb.Configure.OrgDirectory do
  @moduledoc """
  What Settings › Organization shows, read once per load: the unit tree with
  member counts and thirty days of spend, the people with their unit, sign-in
  account, identities and spend, and the identities no one is assigned.

  One identity-bucket read and one mapping serve all three tabs, as on
  `/workforce` (`IxwayWeb.WorkforceLive`'s `read_plane/3`): spend is folded
  once and each row looks its figure up, never queries for it. Spend is placed
  as `Ixway.Org.spend/2` places it, by the unit a person was in at each hour,
  so a unit's figure is its share of the organization's and includes its
  sub-units.

  Also the words the page uses for the model's values, so the three tabs and
  their dialogs say the same thing.
  """

  alias Ixway.Execution.Project
  alias Ixway.Observe.Spend
  alias Ixway.Org

  @window_days 30

  @unit_kinds [
    {"org", "Organization"},
    {"department", "Department"},
    {"team", "Team"},
    {"custom", "Other"}
  ]

  @principal_kinds [{"human", "Person"}, {"agent", "Agent"}, {"service", "Service"}]

  @identity_kinds [
    {"asserted_user", "Client user id"},
    {"account_uuid", "Claude account"},
    {"device", "Device"},
    {"virtual_key", "Inference key"},
    {"application", "Application"}
  ]

  @sources %{
    "manual" => "Added manually",
    "key_default" => "Automatic from key",
    "application_default" => "Automatic from application",
    "scim" => "Imported",
    "naming_rule" => "Naming rule"
  }

  @doc "The window every figure on the page covers, in days."
  @spec window_days() :: pos_integer()
  def window_days, do: @window_days

  @doc "`{value, word}` for each unit kind, in display order."
  @spec unit_kinds() :: [{String.t(), String.t()}]
  def unit_kinds, do: @unit_kinds

  @doc "`{value, word}` for each principal kind, in display order."
  @spec principal_kinds() :: [{String.t(), String.t()}]
  def principal_kinds, do: @principal_kinds

  @doc "`{value, word}` for each identity kind, in display order."
  @spec identity_kinds() :: [{String.t(), String.t()}]
  def identity_kinds, do: @identity_kinds

  @doc "The word for a unit kind."
  @spec unit_kind(kind :: String.t()) :: String.t()
  def unit_kind(kind), do: word(@unit_kinds, kind)

  @doc "The word for a principal kind."
  @spec principal_kind(kind :: String.t()) :: String.t()
  def principal_kind(kind), do: word(@principal_kinds, kind)

  @doc "The word for an identity kind."
  @spec identity_kind(kind :: String.t()) :: String.t()
  def identity_kind(kind), do: word(@identity_kinds, kind)

  @doc "A row's spend amount for `<.money>`: its cost, or `nil` when none was priced."
  @spec spend_amount(totals :: map() | nil) :: Decimal.t() | nil
  def spend_amount(%{cost_usd: %Decimal{} = cost}), do: cost
  def spend_amount(_none), do: nil

  @doc "Whether a row had requests but none was priced: the `UNPRICED` state of `<.money>`."
  @spec spend_unpriced?(totals :: map() | nil) :: boolean()
  def spend_unpriced?(%{cost_usd: %Decimal{}}), do: false
  def spend_unpriced?(%{requests: requests}) when requests > 0, do: true
  def spend_unpriced?(_none), do: false

  @doc "A row's request count, or `—` for none."
  @spec requests_text(totals :: map() | nil) :: String.t()
  def requests_text(%{requests: requests}) when requests > 0,
    do: IxwayWeb.DashboardMetrics.delimit(requests)

  def requests_text(_none), do: "—"

  @doc "Who bound an identity, in words."
  @spec source(source :: String.t()) :: String.t()
  def source(source), do: Map.get(@sources, source, source)

  defp word(pairs, value) do
    case List.keyfind(pairs, value, 0) do
      {_value, word} -> word
      nil -> value
    end
  end

  @doc """
  Everything the page shows, with spend since thirty days ago. The area's
  own admission (`configure_organization`) is the read authority, as it was
  for the directory before; the sign-in accounts listed are the caller's to
  link (`Ixway.Org.linkable_accounts/2`).
  """
  @spec read(scope :: Ixway.Accounts.Scope.t()) :: map()
  def read(scope) do
    project_id = Project.default_id()
    from = DateTime.add(DateTime.utc_now(), -@window_days, :day)
    mapping = Org.global_mapping()
    buckets = Spend.buckets(:identity, from)
    spend = Org.spend(from, mapping: mapping, buckets: buckets)

    units = Org.list_units(project_id)
    roster = Org.roster(project_id)
    accounts = Org.linkable_accounts(scope, project_id)
    labels = unit_labels(units)

    %{
      units: unit_rows(units, roster, spend, labels),
      people: people_rows(roster, spend, accounts, labels),
      unassigned:
        [from: from, mapping: mapping, buckets: buckets]
        |> Org.unclaimed_identities()
        |> Enum.filter(&(&1.project_id == project_id)),
      accounts: accounts,
      unit_labels: labels,
      spend_total: spend.total.cost_usd
    }
  end

  @doc "An empty page, before the area is opened."
  @spec empty() :: map()
  def empty,
    do: %{
      units: [],
      people: [],
      unassigned: [],
      accounts: [],
      unit_labels: %{},
      spend_total: nil
    }

  @doc """
  A row's share of the organization's priced spend in the window, as a
  percentage, or nil when either side has no priced spend.
  """
  @spec spend_share(totals :: map() | nil, total :: Decimal.t() | nil) :: float() | nil
  def spend_share(%{cost_usd: %Decimal{} = cost}, %Decimal{} = total) do
    if Decimal.gt?(total, 0),
      do: cost |> Decimal.div(total) |> Decimal.mult(100) |> Decimal.to_float() |> min(100.0)
  end

  def spend_share(_totals, _total), do: nil

  @doc "A share in words, to one decimal: `42.3% of spend`, `<0.1% of spend` for a sliver."
  @spec share_text(percent :: float()) :: String.t()
  def share_text(percent) when percent > 0 and percent < 0.1, do: "<0.1% of spend"

  def share_text(percent),
    do: IxwayWeb.DashboardMetrics.percent(percent / 100) <> " of spend"

  # "Engineering › Platform" for every unit, by walking `parent_id`.
  defp unit_labels(units) do
    by_id = Map.new(units, &{&1.id, &1})

    Map.new(units, fn unit -> {unit.id, Enum.join(ancestry(unit, by_id, []), " › ")} end)
  end

  defp ancestry(nil, _by_id, names), do: names

  defp ancestry(unit, by_id, names),
    do: ancestry(Map.get(by_id, unit.parent_id), by_id, [unit.name | names])

  # The tree in display order (each unit followed by its children), each row
  # with its depth, its direct and whole-subtree member counts, and its
  # rolled-up spend.
  defp unit_rows(units, roster, spend, labels) do
    by_parent = Enum.group_by(units, & &1.parent_id)
    ids = MapSet.new(units, & &1.id)
    roots = Enum.filter(units, &(is_nil(&1.parent_id) or not MapSet.member?(ids, &1.parent_id)))
    nodes = flatten_nodes(spend.units)
    totals = Map.new(nodes, &{&1.unit.id, &1.totals})
    # Adoption's numerator, as Workforce counts it: distinct people whose
    # requests landed in the unit or a sub-unit during the window.
    active = Map.new(nodes, &{&1.unit.id, &1.active})

    direct =
      roster
      |> Enum.filter(&(&1.unit && &1.principal.status == "active"))
      |> Enum.frequencies_by(& &1.unit.id)

    walk = fn walk, unit, depth ->
      children = by_parent |> Map.get(unit.id, []) |> Enum.sort_by(&String.downcase(&1.name))
      rows = Enum.flat_map(children, &walk.(walk, &1, depth + 1))

      row = %{
        unit: unit,
        label: labels[unit.id],
        depth: depth,
        child_ids: Enum.map(children, & &1.id),
        members: Map.get(direct, unit.id, 0),
        members_incl:
          Map.get(direct, unit.id, 0) +
            (rows
             |> Enum.filter(&(&1.depth == depth + 1))
             |> Enum.map(& &1.members_incl)
             |> Enum.sum()),
        totals: Map.get(totals, unit.id),
        active: Map.get(active, unit.id, 0)
      }

      [row | rows]
    end

    roots
    |> Enum.sort_by(&String.downcase(&1.name))
    |> Enum.flat_map(&walk.(walk, &1, 0))
  end

  defp flatten_nodes(nodes), do: Enum.flat_map(nodes, &[&1 | flatten_nodes(&1.children)])

  defp people_rows(roster, spend, accounts, labels) do
    emails = Map.new(accounts, &{&1.id, &1.email})

    totals =
      spend.principals
      |> Enum.group_by(& &1.principal.id, & &1.totals)
      |> Map.new(fn {id, list} -> {id, sum(list)} end)

    Enum.map(roster, fn row ->
      %{
        principal: row.principal,
        unit: row.unit,
        unit_label: row.unit && labels[row.unit.id],
        unit_parent_label: row.unit && row.unit.parent_id && labels[row.unit.parent_id],
        identities: row.identities,
        account: row.principal.user_id && Map.get(emails, row.principal.user_id, :hidden),
        totals: Map.get(totals, row.principal.id)
      }
    end)
  end

  # Requests add; a cost is nil only when every part of it was unpriced.
  defp sum(list) do
    Enum.reduce(list, %{requests: 0, cost_usd: nil}, fn totals, acc ->
      %{
        requests: acc.requests + totals.requests,
        cost_usd: add(acc.cost_usd, totals.cost_usd)
      }
    end)
  end

  defp add(nil, value), do: value
  defp add(value, nil), do: value
  defp add(a, b), do: Decimal.add(a, b)
end
