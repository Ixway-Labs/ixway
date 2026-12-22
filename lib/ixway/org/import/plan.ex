defmodule Ixway.Org.Import.Plan do
  @moduledoc """
  The difference between an import document and one project's organization
  (ADR-0275). Pure: the snapshot and the effective time are arguments.

  Entries, in the order apply runs them:

  - `:create_unit` (parents before children; an undeclared ancestor is a
    `custom` unit);
  - `:mark_full_list` (an existing unit whose roster the file calls complete);
  - `:create_person`;
  - `:move` (a primary placement from the effective time; `from` is nil for a
    first placement);
  - `:link_account` (a human and the one active, unlinked account whose email
    the row names);
  - `:retire` (only with `retire_missing`);
  - `:unchanged` (a unit or person the file names that needs nothing).

  A person not yet created is referred to as `{:new, at}`, where `at` is the
  row that creates it. A plan with `errors` cannot be applied. `digest`
  covers everything apply would do, so apply can refuse a plan that changed
  after it was previewed.
  """

  alias Ixway.Org.Import.Document

  @type entry :: map()
  @type t :: %__MODULE__{
          project_id: Ecto.UUID.t(),
          effective_from: DateTime.t(),
          retire_missing: boolean(),
          document: Document.t(),
          entries: [entry()],
          errors: [Document.row_error()],
          missing: [map()],
          digest: String.t()
        }

  defstruct [
    :project_id,
    :effective_from,
    :document,
    :digest,
    retire_missing: false,
    entries: [],
    errors: [],
    missing: []
  ]

  @order [
    :create_unit,
    :mark_full_list,
    :create_person,
    :move,
    :link_account,
    :retire,
    :unchanged
  ]

  @doc """
  Builds the plan. Options: `:effective_from` (required), `:retire_missing`
  (default false).
  """
  @spec build(Document.t(), snapshot :: map(), opts :: keyword()) :: t()
  def build(%Document{} = document, snapshot, opts) do
    effective_from = Keyword.fetch!(opts, :effective_from)
    retire_missing = Keyword.get(opts, :retire_missing, false)

    {unit_entries, unit_errors} = units(document, snapshot)
    {people, person_errors} = people(document, snapshot, effective_from)
    missing = missing(document, snapshot, people)

    entries =
      (unit_entries ++
         Enum.flat_map(people, & &1.entries) ++
         if(retire_missing, do: Enum.map(missing, &Map.put(&1, :op, :retire)), else: []))
      |> Enum.with_index()
      |> Enum.sort_by(fn {entry, index} -> {rank(entry.op), index} end)
      |> Enum.map(&elem(&1, 0))

    errors = document.errors ++ unit_errors ++ person_errors

    plan = %__MODULE__{
      project_id: snapshot.project_id,
      effective_from: effective_from,
      retire_missing: retire_missing,
      document: document,
      entries: entries,
      errors: errors,
      missing: missing
    }

    %{plan | digest: digest(plan)}
  end

  @doc "Whether the plan has no errors."
  @spec applicable?(t()) :: boolean()
  def applicable?(%__MODULE__{errors: errors}), do: errors == []

  @doc "Entry counts by operation."
  @spec summary(t()) :: %{atom() => non_neg_integer()}
  def summary(%__MODULE__{entries: entries}) do
    Map.merge(Map.new(@order, &{&1, 0}), Enum.frequencies_by(entries, & &1.op))
  end

  @doc "Whether the plan would change nothing."
  @spec unchanged?(t()) :: boolean()
  def unchanged?(%__MODULE__{entries: entries}), do: Enum.all?(entries, &(&1.op == :unchanged))

  defp rank(op), do: Enum.find_index(@order, &(&1 == op))

  ## Units

  defp units(document, snapshot) do
    declared = Map.new(document.units, &{&1.path, &1})

    document.units
    |> Enum.flat_map(&with_ancestors/1)
    |> Enum.uniq_by(& &1.path)
    |> Enum.sort_by(&{length(&1.names), &1.path})
    |> Enum.map(&Map.merge(&1, Map.get(declared, &1.path, %{})))
    |> Enum.reduce({[], []}, fn decl, {entries, errors} ->
      case unit_entry(decl, snapshot.units[decl.path]) do
        {:error, reason} -> {entries, [%{at: decl.at, reason: reason} | errors]}
        entry -> {[entry | entries], errors}
      end
    end)
    |> then(fn {entries, errors} -> {Enum.reverse(entries), Enum.reverse(errors)} end)
  end

  # Every prefix of a declared path, each carrying the declaring row, so an
  # undeclared ancestor is created (as `custom`) and reported against the row
  # that implied it.
  defp with_ancestors(decl) do
    for n <- 1..length(decl.names) do
      names = Enum.take(decl.names, n)

      path =
        decl.path |> String.split("/", trim: true) |> Enum.take(n) |> Enum.map_join(&("/" <> &1))

      %{at: decl.at, path: path, names: names, kind: nil, full_list: nil}
    end
  end

  defp unit_entry(decl, nil) do
    %{
      op: :create_unit,
      at: decl.at,
      path: decl.path,
      name: List.last(decl.names),
      parent: parent(decl.path),
      kind: decl.kind || "custom",
      full_list: decl.full_list == true
    }
  end

  defp unit_entry(decl, %{status: "retired"}),
    do: {:error, "unit #{decl.path} is retired; reactivate it or use another name"}

  defp unit_entry(%{full_list: true} = decl, %{roster_complete: false} = unit),
    do: %{op: :mark_full_list, at: decl.at, path: decl.path, unit_id: unit.id}

  defp unit_entry(decl, unit) do
    note =
      if decl.kind && decl.kind != unit.kind,
        do: "kept as #{unit.kind}; an import does not change a unit's kind"

    %{op: :unchanged, at: decl.at, subject: :unit, path: decl.path, unit_id: unit.id, note: note}
  end

  defp parent(path) do
    case path |> String.split("/", trim: true) |> Enum.drop(-1) do
      [] -> nil
      names -> Enum.map_join(names, &("/" <> &1))
    end
  end

  ## People

  # Each row resolves to an existing principal or a new one, then gets its
  # placement and account link. The accumulator carries who earlier rows
  # resolved to, so one person on two rows and one account claimed twice are
  # errors rather than two writes.
  defp people(document, snapshot, effective_from) do
    initial = %{people: [], errors: [], seen: %{}, accounts: MapSet.new()}

    acc = Enum.reduce(document.people, initial, &person(&1, &2, snapshot, effective_from))
    {Enum.reverse(acc.people), Enum.reverse(acc.errors)}
  end

  defp person(row, acc, snapshot, effective_from) do
    with {:ok, match} <- match(row, snapshot),
         :ok <- not_seen(acc.seen, identity(row, match)),
         :ok <- matchable(row, match),
         {:ok, placement} <- placement(row, match, snapshot, effective_from),
         link = link(row, match, snapshot, acc.accounts),
         :ok <- rematchable(row, match, link) do
      creates = if match, do: [], else: [create_person(row)]
      entries = creates ++ placement ++ List.wrap(link)
      entries = if entries == [], do: [unchanged_person(row, match)], else: entries
      person = %{row: row, principal_id: match && match.id, entries: entries}

      %{
        acc
        | people: [person | acc.people],
          seen: Map.put(acc.seen, identity(row, match), row.at),
          accounts: if(link, do: MapSet.put(acc.accounts, link.user_id), else: acc.accounts)
      }
    else
      {:error, reason} -> %{acc | errors: [%{at: row.at, reason: reason} | acc.errors]}
    end
  end

  defp identity(_row, %{id: id}), do: {:principal, id}

  defp identity(row, nil),
    do: {:new, row.external_ref || downcase(row.email) || row.handle}

  defp not_seen(seen, key) do
    case Map.fetch(seen, key) do
      {:ok, at} -> {:error, "the same person as #{at}"}
      :error -> :ok
    end
  end

  defp match(row, snapshot) do
    by_ref = by_external_ref(row.external_ref, snapshot)
    by_email = by_account_email(row.email, snapshot)
    by_claim = by_claim(row.email || row.handle, snapshot)

    with {:ok, by_ref} <- single(by_ref, "external_ref #{inspect(row.external_ref)}"),
         {:ok, by_email} <- single(by_email, "email #{inspect(row.email)}"),
         {:ok, by_claim} <- single(by_claim, "handle #{inspect(row.email || row.handle)}"),
         {:ok, match} <- consistent([by_ref, by_email, by_claim], row) do
      {:ok, match && snapshot.principals[match]}
    end
  end

  defp by_external_ref(nil, _snapshot), do: []

  defp by_external_ref(ref, snapshot) do
    for {id, p} <- snapshot.principals, p.external_ref == ref, do: id
  end

  defp by_account_email(nil, _snapshot), do: []

  defp by_account_email(email, snapshot) do
    users = snapshot.accounts |> Map.get(String.downcase(email), []) |> MapSet.new(& &1.id)
    for {id, p} <- snapshot.principals, p.user_id && p.user_id in users, do: id
  end

  defp by_claim(nil, _snapshot), do: []
  defp by_claim(value, snapshot), do: Enum.uniq(Map.get(snapshot.handles, value, []))

  defp single([], _label), do: {:ok, nil}
  defp single([id], _label), do: {:ok, id}
  defp single(ids, label), do: {:error, "#{label} matches #{length(ids)} people"}

  defp consistent(ids, row) do
    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> {:ok, nil}
      [id] -> {:ok, id}
      _ -> {:error, "#{row.name}'s identifiers match different people"}
    end
  end

  defp matchable(_row, nil), do: :ok

  defp matchable(row, match) do
    cond do
      match.status == "retired" ->
        {:error, "matches #{match.display_name}, who is retired"}

      match.kind != row.kind ->
        {:error, "matches #{match.display_name}, who is #{article(match.kind)} here"}

      match.external_ref && row.external_ref && match.external_ref != row.external_ref ->
        {:error,
         "matches #{match.display_name}, whose external_ref is #{inspect(match.external_ref)}"}

      true ->
        :ok
    end
  end

  defp placement(row, nil, _snapshot, _effective_from),
    do: {:ok, [move(row, {:new, row.at}, nil)]}

  defp placement(row, match, snapshot, effective_from) do
    current = snapshot.placements[match.id]

    cond do
      current && current.path == row.unit ->
        {:ok, []}

      current && DateTime.compare(current.valid_from, effective_from) != :lt ->
        {:error,
         "#{match.display_name} has been in #{current.path} since " <>
           "#{DateTime.to_iso8601(current.valid_from)}, after the effective time"}

      true ->
        {:ok, [move(row, match.id, current && current.path)]}
    end
  end

  defp move(row, person, from),
    do: %{op: :move, at: row.at, person: person, name: row.name, from: from, to: row.unit}

  defp create_person(row) do
    %{
      op: :create_person,
      at: row.at,
      person: {:new, row.at},
      name: row.name,
      kind: row.kind,
      external_ref: row.external_ref
    }
  end

  defp unchanged_person(row, match) do
    %{
      op: :unchanged,
      at: row.at,
      subject: :person,
      person: match.id,
      name: match.display_name,
      path: row.unit,
      note: if(match.display_name != row.name, do: "an import does not rename people")
    }
  end

  # A new person must be found again by the next import of the same file, or
  # re-importing would create them twice. Names never match, and a handle or
  # an unlinked email is not stored anywhere a later plan reads, so a new
  # person needs an external_ref or an email that links an account.
  defp rematchable(_row, %{}, _link), do: :ok
  defp rematchable(%{external_ref: ref}, nil, _link) when is_binary(ref), do: :ok
  defp rematchable(_row, nil, %{op: :link_account}), do: :ok

  defp rematchable(_row, nil, _link),
    do:
      {:error,
       "matches no one; a new person needs an external_ref, or an email of an unlinked " <>
         "account, to be matched again by the next import"}

  # A link needs a human with no account, an email that names exactly one
  # active account, and that account linked to nobody (here or in another
  # project) and not taken by an earlier row.
  defp link(%{kind: "human", email: email} = row, match, snapshot, taken)
       when is_binary(email) do
    person = if match, do: match.id, else: {:new, row.at}

    active =
      snapshot.accounts
      |> Map.get(String.downcase(email), [])
      |> Enum.filter(&(&1.status == "active"))

    with nil <- match && match.user_id,
         [account] <- active,
         false <- MapSet.member?(snapshot.linked_accounts, account.id),
         false <- MapSet.member?(taken, account.id) do
      %{
        op: :link_account,
        at: row.at,
        person: person,
        name: row.name,
        email: email,
        user_id: account.id
      }
    else
      _ -> nil
    end
  end

  defp link(_row, _match, _snapshot, _taken), do: nil

  ## Missing people

  # Active humans placed in a unit the file calls complete, whom no row
  # matched. Listed always; retired only with `retire_missing`.
  defp missing(document, snapshot, people) do
    complete = for u <- document.units, u.full_list == true, into: MapSet.new(), do: u.path
    matched = for p <- people, p.principal_id, into: MapSet.new(), do: p.principal_id

    for {id, placement} <- snapshot.placements,
        MapSet.member?(complete, placement.path),
        not MapSet.member?(matched, id),
        principal = snapshot.principals[id],
        principal && principal.kind == "human" && principal.status == "active" do
      %{at: placement.path, person: id, name: principal.display_name, path: placement.path}
    end
    |> Enum.sort_by(&{&1.path, &1.name})
  end

  defp article(kind) when kind in ~w(agent), do: "an #{kind}"
  defp article(kind), do: "a #{kind}"

  defp downcase(nil), do: nil
  defp downcase(value), do: String.downcase(value)

  defp digest(plan) do
    {plan.project_id, plan.effective_from, plan.retire_missing, plan.entries, plan.errors}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
