defmodule IxwayWeb.Configure.ChangeLog do
  @moduledoc """
  The configuration change log: the append-only `SettingChange` and
  `SecretChange` rows every save writes and the `Ixway.Changes` rows for
  projects, envelopes, project profiles, keys and prices, read newest first,
  and the panels that list them.

  A change an applied MCP plan made carries its `plan_id` and reads "via MCP
  plan", linked to the plan (ADR-0281 decision 5).
  """

  use IxwayWeb, :html

  import Ecto.Query

  alias Ixway.Changes.Change
  alias Ixway.Execution.Project
  alias Ixway.Operator.{SecretChange, SettingChange, SettingPresentation, Settings}
  alias Ixway.Repo
  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.SettingRow
  alias IxwayWeb.TimeText

  @doc """
  The 30 most recent setting and configuration changes, newest first: the
  `SettingChange` and `Ixway.Changes.Change` structs, merged by time.
  """
  @spec settings() :: [struct()]
  def settings do
    settings =
      Repo.all(from c in SettingChange, order_by: [desc: c.inserted_at, desc: c.id], limit: 30)
      |> Enum.filter(&Ixway.ManagedPolicy.visible?(&1.setting_key))

    configuration =
      Repo.all(from c in Change, order_by: [desc: c.inserted_at, desc: c.id], limit: 30)

    newest(settings ++ configuration, 30)
  end

  @doc """
  The `limit` most recent changes with the writer's email (`nil` for
  automation): what Setup's recent changes list. A setting change is
  `kind: :setting` with its `key` and values; a project, envelope, profile,
  key or price change is `kind: :configuration` with its subject, action
  and display-safe `before`/`after`. Each carries `source` and `plan_id`.
  """
  @spec latest(limit :: pos_integer()) :: [map()]
  def latest(limit) do
    settings =
      Repo.all(
        from c in SettingChange,
          left_join: u in assoc(c, :changed_by),
          order_by: [desc: c.inserted_at, desc: c.id],
          limit: ^limit,
          select: %{
            kind: :setting,
            id: c.id,
            key: c.setting_key,
            inserted_at: c.inserted_at,
            email: u.email,
            old_value: c.old_value,
            new_value: c.new_value,
            source: c.source,
            plan_id: c.plan_id
          }
      )

    configuration =
      Repo.all(
        from c in configuration_rows(), order_by: [desc: c.inserted_at, desc: c.id], limit: ^limit
      )

    newest(settings ++ configuration, limit)
  end

  @doc """
  One subject's configuration changes, newest first, shaped like
  `latest/1`'s and described (`describe/1`): a project's or key's History.
  A project's history includes its envelope's and its built profiles'.
  """
  @spec history(subject_type :: String.t(), subject_id :: String.t(), limit :: pos_integer()) ::
          [map()]
  def history(subject_type, subject_id, limit \\ 10) do
    subject =
      if subject_type == "project",
        do:
          dynamic(
            [c],
            c.project_id == ^subject_id and
              c.subject_type in ["project", "project_envelope", "project_profile"]
          ),
        else:
          dynamic([c], c.subject_type == ^subject_type and c.subject_id == ^to_string(subject_id))

    Repo.all(
      from c in configuration_rows(),
        where: ^subject,
        order_by: [desc: c.inserted_at, desc: c.id],
        limit: ^limit
    )
    |> describe()
  end

  attr :id, :string, required: true
  attr :changes, :list, required: true, doc: "`history/3`'s"

  @doc "A project's or key's History: newest first, who, when and through what."
  @spec history_list(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def history_list(assigns) do
    ~H"""
    <p :if={@changes == []} id={"#{@id}-empty"} class="text-sm text-muted">
      No changes recorded yet.
    </p>
    <div :if={@changes != []} id={@id} class="ix-history">
      <ol>
        <li :for={change <- @changes} id={"#{@id}-#{change.id}"} class="ix-history-row">
          <span class="ix-history-when">{TimeText.display(change.inserted_at, :short)}</span>
          <span class="ix-history-who">
            {who(change)} · {change.source}
            <span :if={change.plan_id}>
              · <.via_plan id={"#{@id}-#{change.id}-plan"} plan_id={change.plan_id} />
            </span>
          </span>
          <span class="ix-history-values">{change.what} · {change.values}</span>
        </li>
      </ol>
    </div>
    """
  end

  defp configuration_rows do
    from c in Change,
      left_join: u in assoc(c, :changed_by),
      select: %{
        kind: :configuration,
        id: c.id,
        subject_type: c.subject_type,
        subject_id: c.subject_id,
        project_id: c.project_id,
        action: c.action,
        before: c.before,
        after: c.after,
        inserted_at: c.inserted_at,
        email: u.email,
        source: c.source,
        plan_id: c.plan_id
      }
  end

  # Both logs, newest first, the id breaking a tie as each query does.
  defp newest(rows, limit) do
    rows
    |> Enum.sort(fn a, b ->
      case DateTime.compare(a.inserted_at, b.inserted_at) do
        :eq -> a.id >= b.id
        order -> order == :gt
      end
    end)
    |> Enum.take(limit)
  end

  @doc """
  Adds `what` (the subject, named) and `values` (what changed, in words) to
  configuration changes, with one project-name read for the lot.
  """
  @spec describe(changes :: [map()]) :: [map()]
  def describe(changes) do
    ids =
      for %{kind: :configuration, project_id: id} <- changes, is_binary(id), uniq: true, do: id

    names =
      if ids == [],
        do: %{},
        else: Map.new(Repo.all(from p in Project, where: p.id in ^ids, select: {p.id, p.name}))

    Enum.map(changes, fn
      %{kind: :configuration} = change ->
        Map.merge(change, %{what: what(change, names), values: values(change)})

      change ->
        change
    end)
  end

  defp what(%{subject_type: "project", project_id: id}, names),
    do: "Project · #{names[id] || "removed"}"

  defp what(%{subject_type: "project_envelope", project_id: id}, names),
    do: "Project envelope · #{names[id] || "removed"}"

  defp what(%{subject_type: "project_profile", subject_id: subject}, _names),
    do: "Project profile · #{subject |> String.split(":", parts: 2) |> List.last()}"

  defp what(%{subject_type: "key"} = change, _names),
    do: "Key · #{name(change.after) || name(change.before) || "unnamed"}"

  defp what(%{subject_type: "price", subject_id: pattern}, _names), do: "Price · #{pattern}"
  defp what(%{subject_type: "price_seed"}, _names), do: "Prices · catalogue"
  defp what(%{subject_type: type}, _names), do: type

  defp name(%{"name" => name}), do: name
  defp name(_summary), do: nil

  defp values(%{subject_type: "price_seed", after: %{} = after_}),
    do: "seeded: #{after_["inserted"]} added, #{after_["closed"]} closed"

  defp values(%{subject_type: "price", action: "imported", after: %{} = after_}),
    do: "imported #{after_["inserted"]} rates"

  defp values(%{subject_type: "price", after: %{} = after_}),
    do:
      "#{after_["usage_type"]} #{IxwayWeb.Metric.rate(after_["usd_per_million"])}" <>
        if(after_["backend_id"], do: " on #{after_["backend_id"]}", else: "")

  defp values(%{action: action, before: %{} = before, after: %{} = after_})
       when action in ["updated", "rotated"] do
    case changed_fields(before, after_) do
      [] ->
        action

      fields ->
        Enum.map_join(
          fields,
          "; ",
          &"#{field_label(&1)}: #{plain(before[&1])} → #{plain(after_[&1])}"
        )
    end
  end

  defp values(%{action: action}), do: action

  defp changed_fields(before, after_) do
    after_
    |> Map.keys()
    |> Enum.reject(&(&1 in ["name", "credential_version"] or before[&1] == after_[&1]))
    |> Enum.sort()
  end

  defp field_label(field), do: String.replace(field, "_", " ")

  defp plain(nil), do: "none"
  defp plain([]), do: "none"
  defp plain(value) when is_list(value), do: Enum.join(value, ", ")
  defp plain(value) when is_map(value), do: "saved"
  defp plain(value), do: to_string(value)

  @doc "Who made a change, as a list reads it."
  @spec who(change :: map()) :: String.t()
  def who(%{email: email}) when is_binary(email), do: email
  def who(_change), do: "automation"

  @typedoc """
  Where a change can be seen: a Configure area's tab (scrolled to `anchor`
  when given) or the person's own keys.
  """
  @type place ::
          %{area: String.t(), tab: String.t() | nil, anchor: String.t() | nil} | :keys

  @doc """
  Every change one applied MCP plan made, oldest first: its configuration,
  setting and credential change rows, each with `id`, `inserted_at`, `what`
  and `values` in words, `what` split into `type` and `subject`, and the
  `place` that shows it (or `nil`). A credential row names the secret, never
  a value.
  """
  @spec for_plan(plan_id :: Ecto.UUID.t()) :: [map()]
  def for_plan(plan_id) do
    definitions = Map.new(Settings.definitions(), &{&1.key, &1})

    settings =
      for change <-
            Repo.all(from c in SettingChange, where: c.plan_id == ^plan_id) do
        definition = definitions[change.setting_key]

        %{
          id: change.id,
          inserted_at: change.inserted_at,
          what: "Setting · " <> ((definition && definition.label) || change.setting_key),
          values: setting_values(definition, change),
          place: definition && setting_place(change.setting_key)
        }
      end

    secrets =
      for change <- Repo.all(from c in SecretChange, where: c.plan_id == ^plan_id) do
        %{
          id: change.id,
          inserted_at: change.inserted_at,
          what: "Credential · " <> change.secret_name,
          values: change.action,
          place: %{area: "access", tab: "secrets", anchor: nil}
        }
      end

    configuration =
      Repo.all(from c in configuration_rows(), where: c.plan_id == ^plan_id)
      |> describe()
      |> Enum.map(fn change ->
        change
        |> Map.take([:id, :inserted_at, :what, :values])
        |> Map.put(:place, change_place(change))
      end)

    (configuration ++ settings ++ secrets)
    |> newest(1_000)
    |> Enum.reverse()
    |> Enum.map(&split_what/1)
  end

  defp split_what(%{what: what} = change) do
    case String.split(what, " · ", parts: 2) do
      [type, subject] -> Map.merge(change, %{type: type, subject: subject})
      [type] -> Map.merge(change, %{type: type, subject: nil})
    end
  end

  defp change_place(%{subject_type: "price"}),
    do: %{area: "pricing", tab: "prices", anchor: "pricing-overrides"}

  defp change_place(%{subject_type: "price_seed"}),
    do: %{area: "pricing", tab: "prices", anchor: nil}

  defp change_place(%{subject_type: type})
       when type in ~w(project project_envelope project_profile),
       do: %{area: "access", tab: "projects", anchor: nil}

  defp change_place(%{subject_type: "key"}), do: :keys
  defp change_place(_change), do: nil

  @doc """
  Where a setting is read: its own row, on the tab that renders it. The
  providers-and-routing document is read as Providers & Models.
  """
  @spec setting_place(key :: String.t()) :: place()
  def setting_place("gateway.topology"), do: %{area: "providers", tab: nil, anchor: nil}

  def setting_place(key) do
    key
    |> SettingPresentation.area()
    |> Map.put(:anchor, "setting-" <> SettingRow.dom_key(key))
  end

  @doc """
  The link to a `place` for `scope`: its address and the page's name, as
  "Model Pricing › Prices" reads, or `nil` when there is no place or `scope`
  cannot open it.
  """
  @spec place_link(place :: place() | nil, scope :: term()) ::
          %{path: String.t(), label: String.t()} | nil
  def place_link(nil, _scope), do: nil
  def place_link(:keys, _scope), do: %{path: "/me/keys", label: "Keys & connections"}

  def place_link(%{area: slug, tab: tab} = place, scope) do
    if place_viewable?(slug, tab, scope) do
      anchor = if place[:anchor], do: "#" <> place.anchor, else: ""
      %{path: Configure.tab_path(slug, tab) <> anchor, label: place_label(slug, tab)}
    end
  end

  defp place_viewable?(slug, nil, scope), do: Configure.viewable?(scope, slug)
  defp place_viewable?(slug, tab, scope), do: Configure.tab_viewable?(slug, tab, scope)

  defp place_label(slug, tab) do
    area = Configure.area(slug)

    case tab && Enum.find(Configure.pages(slug), &(&1.id == tab)) do
      %{label: label} -> area.label <> " › " <> label
      _none -> area.label
    end
  end

  defp setting_values(nil, change), do: if(change.new_value, do: "saved", else: "reset")

  defp setting_values(definition, change) do
    old = SettingRow.value_text(definition, change.old_value)
    new = SettingRow.value_text(definition, change.new_value)

    if old == "document",
      do: if(change.new_value, do: "saved", else: "reset"),
      else: "#{old} → #{new}"
  end

  @doc "Where the plan an MCP change came from is reviewed."
  @spec plan_path(plan_id :: Ecto.UUID.t()) :: String.t()
  def plan_path(plan_id), do: "/configure/mcp-changes/" <> plan_id

  attr :plan_id, :string, default: nil
  attr :id, :string, default: nil

  @doc ~s(Reads "via MCP plan", linked to the plan, for a change an applied plan made.)
  @spec via_plan(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def via_plan(assigns) do
    ~H"""
    <.link :if={@plan_id} id={@id} navigate={plan_path(@plan_id)} class="link">via MCP plan</.link>
    """
  end

  @doc "The 20 most recent credential changes: metadata only, never a value."
  @spec secrets() :: [struct()]
  def secrets do
    Repo.all(from c in SecretChange, order_by: [desc: c.inserted_at], limit: 20)
  end

  @doc "The 10 most recent changes to settings whose key starts with `prefix`."
  @spec settings_under(prefix :: String.t()) :: [struct()]
  def settings_under(prefix) do
    pattern = prefix <> "%"

    Repo.all(
      from c in SettingChange,
        where: like(c.setting_key, ^pattern),
        order_by: [desc: c.inserted_at],
        limit: 10
    )
  end

  @doc """
  The last `per_key` changes of every setting, newest first, keyed by
  setting: what a row's History drawer lists and its "changed by" line
  reads. Each is a map with the change's `id`, `inserted_at`, `source`, the
  applying MCP `plan_id` (or `nil`), the
  writer's `email` (`nil` for automation), `reset?` and the stored
  `old_value`/`new_value`. A whole document's values are left out (`nil`):
  a topology is large, the drawer only says it was saved, and Restore reads
  the change again by id.
  """
  @spec recent_by_key(
          per_key :: pos_integer(),
          documents :: [String.t()],
          keys :: [String.t()] | :all
        ) :: %{
          String.t() => [map()]
        }
  def recent_by_key(per_key \\ 5, documents \\ [], keys \\ :all)
  def recent_by_key(_per_key, _documents, []), do: %{}

  def recent_by_key(per_key, documents, keys) do
    changes =
      if keys == :all,
        do: SettingChange,
        else: from(c in SettingChange, where: c.setting_key in ^keys)

    ranked =
      from c in changes,
        select: %{
          id: c.id,
          rank:
            over(row_number(),
              partition_by: c.setting_key,
              order_by: [desc: c.inserted_at, desc: c.id]
            )
        }

    from(c in SettingChange,
      join: r in subquery(ranked),
      on: r.id == c.id,
      left_join: u in assoc(c, :changed_by),
      where: r.rank <= ^per_key,
      order_by: [asc: c.setting_key, desc: c.inserted_at, desc: c.id],
      select: %{
        id: c.id,
        key: c.setting_key,
        inserted_at: c.inserted_at,
        source: c.source,
        plan_id: c.plan_id,
        email: u.email,
        reset?: is_nil(c.new_value),
        old_value:
          fragment(
            "CASE WHEN ? = ANY(?) THEN NULL ELSE ? END",
            c.setting_key,
            ^documents,
            c.old_value
          ),
        new_value:
          fragment(
            "CASE WHEN ? = ANY(?) THEN NULL ELSE ? END",
            c.setting_key,
            ^documents,
            c.new_value
          )
      }
    )
    |> Repo.all()
    |> Enum.group_by(& &1.key)
  end

  attr :setting_history, :list, required: true
  attr :secret_history, :list, required: true

  @doc "Recent setting and credential changes, side by side."
  @spec activity(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def activity(assigns) do
    ~H"""
    <div class="grid gap-4 xl:grid-cols-2">
      <.panel title="Recent Configuration Changes" subtitle="Append-only operator audit history">
        <ul id="setting-history" class="ix-log py-1.5">
          <li :if={@setting_history == []} class="p-4 text-sm text-muted">
            No setting changes recorded.
          </li>
          <li :for={change <- @setting_history} class="ix-log-row">
            <span class="ix-log-time">{format_at(change.inserted_at)}</span>
            <span class="ix-log-rail"><i></i></span>
            <div class="ix-log-body">
              <b class="font-mono">{subject(change)}</b>
              {action(change)}
              <div class="ix-log-meta">
                {change.source} · {if(change.changed_by_id,
                  do: "user #{change.changed_by_id}",
                  else: "automation"
                )}
                <span :if={change.plan_id}>
                  · <.via_plan id={"setting-history-plan-#{change.id}"} plan_id={change.plan_id} />
                </span>
              </div>
            </div>
          </li>
        </ul>
      </.panel>

      <.panel title="Credential Changes" subtitle="Metadata only — values are never audited">
        <ul id="secret-history" class="ix-log py-1.5">
          <li :if={@secret_history == []} class="p-4 text-sm text-muted">
            No credential changes recorded.
          </li>
          <li
            :for={change <- @secret_history}
            class={[
              "ix-log-row",
              if(change.action == "deleted", do: "is-revoke", else: "is-credential")
            ]}
          >
            <span class="ix-log-time">{format_at(change.inserted_at)}</span>
            <span class="ix-log-rail"><i></i></span>
            <div class="ix-log-body">
              <b class="font-mono">{change.secret_name}</b>
              {change.action}
              <div class="ix-log-meta">
                {change.purpose} · {change.source}
                <span :if={change.plan_id}>
                  · <.via_plan id={"secret-history-plan-#{change.id}"} plan_id={change.plan_id} />
                </span>
              </div>
            </div>
          </li>
        </ul>
      </.panel>
    </div>
    """
  end

  defp subject(%SettingChange{setting_key: key}), do: key
  defp subject(%Change{subject_type: type, subject_id: id}), do: "#{type} #{id}"

  defp action(%SettingChange{new_value: nil}), do: "reset"
  defp action(%SettingChange{}), do: "updated"
  defp action(%Change{action: action}), do: action

  defp format_at(nil), do: nil
  defp format_at(%DateTime{} = at), do: TimeText.display(at, :minute)
end
