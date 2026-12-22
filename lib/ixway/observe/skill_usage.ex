defmodule Ixway.Observe.SkillUsage do
  @moduledoc """
  The skills the organization's agents used: what each one cost, which tools
  it drove, who and which units used it, and what work it produced.

  Nothing here is new capture. Every figure is a reading of what derivation
  already stores (ADR-0289):

    * **Calls** come from `tool_calls.attributed_kind/attributed_name`, the
      per-call reading `Ixway.Observe.SessionInvocations.summary/1` rolls up
      for one session, here across every session in scope. `follow_ons` ran
      after an activation in the same turn, and `spawned` ran in a subagent
      spawned under it.
    * **Activations** are the starts of a skill: the calls that loaded it
      (Claude Code's `Skill` tool, or a read of `skills/<name>/SKILL.md` in
      Codex and other file-based harnesses), plus the typed slash commands
      that injected its text without a tool call
      (`Ixway.Observe.SkillText.slash_starts/0`). A slash start that also
      made a `Skill` call counts once, as the call; a built-in command such
      as `/clear` injects no skill text and never counts. A slash start
      adds to activations, sessions, people and units but not to tool calls
      or errors; the calls after it in its turn, and in subagents spawned
      from them, are its follow-ons and spawned calls as for any activation.
    * **Tools** are the calls under a skill other than its activations,
      classified by `Ixway.Observe.ToolSource` so an MCP call names its
      server.
    * **Tokens under the skill** are `Ixway.Observe.Composition.by_invocation/1`'s
      skill rows: the attributed tokens of tool-call blocks that ran under it,
      plus the skill's own injected text (`skill_text_tokens`).
    * **Estimated spend** prices those same tokens per request with
      `Ixway.Observe.Composition.invocation_charges/2`, the rates `spend/1`
      uses. Tokens on a request with no recorded price stay
      `unpriced_tokens`, never a dollar. **Activation spend** is the narrower
      `Ixway.Observe.Composition.invocations/1` reading: the loading call, its
      result and the injected text. A slash start has no call, so its
      activation spend is its injected text alone. Injected text is named
      as `Ixway.Observe.SkillText` names it, so a plugin skill's text lands
      on the same `plugin:skill` row as its calls.
    * **API equivalent** prices the tokens a subscription request left
      unpriced (`cost_basis` `subscription_unallocated`) at that request's
      API-catalog rates, as `Ixway.Observe.SubscriptionValue` does for the
      Cache page. An illustration of what the work would cost on the API,
      never billed spend or a saving, and never added to `usd`. A request
      unpriced for any other reason stays unknown.
    * **People and units** resolve each call's and each charge's request
      through the `Ixway.Org` mapping, the unit being the person's primary
      membership at that time, as `Ixway.Org.fold_slices/3` places spend.
    * **Outputs** are the commits, pull requests and other outputs
      (`Ixway.Observe.Output`) whose producing call ran under the skill. An
      output made elsewhere in the same session is not counted.

  ## What it does not claim

  A skill's effect on the assistant's own reasoning and replies cannot be
  separated from the rest of the conversation, so tokens and spend under a
  skill understate what it cost, and nothing here is an invoice. Rows carry
  people's ids and names; the page decides who may see them
  (`IxwayWeb.AccessPolicy`).

  ## Placement and filters

  A tool call has no timestamp of its own. It is placed by the request that
  first carried its use half (`messages.first_request_id`), falling back to
  its result, as `Ixway.Observe.MCPUsage` does, so the filter's window, key,
  model, person and unit narrow calls exactly as they narrow requests. A
  slash start is placed by the request that first carried its message. The
  token reads use the composition binding set over the same filter.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{Composition, MCPUsage, Message, Output, RequestRecord, Session, Spend}
  alias Ixway.Observe.{SkillText, SubscriptionValue, ToolCall, ToolSource}
  alias Ixway.Org
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @typedoc "One tool a skill drove, by its name on the wire."
  @type tool_row :: %{
          name: String.t(),
          tool: String.t(),
          kind: String.t(),
          server: String.t() | nil,
          server_label: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          sessions: non_neg_integer(),
          last_at: DateTime.t() | nil
        }

  @typedoc "One skill in scope."
  @type skill_row :: %{
          name: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          activations: non_neg_integer(),
          follow_ons: non_neg_integer(),
          spawned: non_neg_integer(),
          sessions: non_neg_integer(),
          people: non_neg_integer(),
          units: non_neg_integer(),
          harnesses: [String.t()],
          first_at: DateTime.t() | nil,
          last_at: DateTime.t() | nil,
          tokens: non_neg_integer(),
          skill_text_tokens: non_neg_integer(),
          usd: Decimal.t() | nil,
          unpriced_tokens: non_neg_integer(),
          api_usd: Decimal.t() | nil,
          activation_tokens: non_neg_integer(),
          activation_usd: Decimal.t() | nil,
          activation_unpriced_tokens: non_neg_integer(),
          tools: [tool_row()],
          outputs: non_neg_integer(),
          output_kinds: %{String.t() => non_neg_integer()}
        }

  @typedoc """
  One unit or person and one skill it used: every figure belongs to that
  pair. `id` nil is the remainder: calls nobody maps to, or people with no
  primary unit.
  """
  @type group_row :: %{
          id: Ecto.UUID.t() | nil,
          name: String.t() | nil,
          skill: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          activations: non_neg_integer(),
          sessions: non_neg_integer(),
          people: non_neg_integer(),
          usd: Decimal.t() | nil,
          unpriced_tokens: non_neg_integer(),
          api_usd: Decimal.t() | nil,
          last_at: DateTime.t() | nil
        }

  @typedoc "Activations per skill per UTC day, oldest first."
  @type timeline :: %{
          days: [Date.t()],
          series: [%{name: String.t(), points: [non_neg_integer()]}]
        }

  @type report :: %{
          skills: [skill_row()],
          units: [group_row()],
          people: [group_row()],
          timeline: timeline(),
          totals: %{
            skills: non_neg_integer(),
            calls: non_neg_integer(),
            activations: non_neg_integer(),
            errors: non_neg_integer(),
            sessions: non_neg_integer(),
            people: non_neg_integer(),
            units: non_neg_integer(),
            tokens: non_neg_integer(),
            skill_text_tokens: non_neg_integer(),
            attributed_tokens: non_neg_integer(),
            usd: Decimal.t() | nil,
            unpriced_tokens: non_neg_integer(),
            api_usd: Decimal.t() | nil,
            activation_usd: Decimal.t() | nil,
            activation_unpriced_tokens: non_neg_integer(),
            outputs: non_neg_integer()
          }
        }

  @typedoc "One output a call under the skill produced."
  @type output_row :: %{
          id: Ecto.UUID.t(),
          kind: String.t(),
          locator: String.t() | nil,
          title: String.t() | nil,
          repository: String.t() | nil,
          confidence: String.t() | nil,
          session_id: Ecto.UUID.t() | nil,
          observed_at: DateTime.t() | nil
        }

  @typedoc "One session that ran the skill."
  @type session_row :: %{
          id: Ecto.UUID.t(),
          harness: String.t() | nil,
          person: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          activations: non_neg_integer(),
          last_at: DateTime.t() | nil
        }

  @type detail :: %{
          skill: skill_row(),
          units: [group_row()],
          people: [group_row()],
          sessions: [session_row()],
          models: [
            %{model: String.t() | nil, calls: non_neg_integer(), sessions: non_neg_integer()}
          ],
          outputs: [output_row()],
          timeline: %{
            days: [Date.t()],
            series: [%{name: String.t(), points: [non_neg_integer()]}]
          }
        }

  # Sessions and outputs listed on a skill's page before the rest is counted.
  @listed 50

  # Skills drawn as their own series over time; the rest are summed.
  @timeline_series 5

  @doc """
  Every skill in scope, busiest first by tokens under it, then calls, with
  the units and people that used them and activations over time.

  `opts[:mapping]` supplies an `Ixway.Org` mapping (default
  `Org.global_mapping/0`). `totals.sessions`, `people` and `units` are
  distinct counts across skills, not sums of the rows.
  `totals.attributed_tokens` is every live attribution under the same filter
  (the by-invocation split conserves), so `tokens / attributed_tokens` is the
  skills' share of everything attributed.

  `opts[:by_invocation]` is `Composition.by_invocation(filter: filter)`
  already read by the caller for the same filter (`Ixway.Observe.AIBOM`
  needs it too), so the split is not read twice.
  """
  @spec report(filter :: Filter.t(), opts :: keyword()) :: report()
  def report(%Filter{} = filter, opts \\ []) do
    mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
    read = read(filter, nil, mapping, opts[:by_invocation])

    skills = Enum.sort_by(read.skills, &{-&1.tokens, -&1.calls, &1.name})

    %{
      skills: skills,
      units: read.units,
      people: read.people,
      timeline: timeline(filter, nil, Enum.map(skills, & &1.name)),
      totals: %{
        skills: length(skills),
        calls: sum(skills, :calls),
        activations: sum(skills, :activations),
        errors: sum(skills, :errors),
        sessions: read.calls |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
        people: read.calls |> Enum.map(& &1.principal) |> Enum.reject(&is_nil/1) |> distinct(),
        units: read.calls |> Enum.map(& &1.unit) |> Enum.reject(&is_nil/1) |> distinct(),
        tokens: sum(skills, :tokens),
        skill_text_tokens: sum(skills, :skill_text_tokens),
        attributed_tokens: sum(read.by_invocation, :tokens),
        usd: skills |> Enum.map(& &1.usd) |> sum_decimal(),
        unpriced_tokens: sum(skills, :unpriced_tokens),
        api_usd: skills |> Enum.map(& &1.api_usd) |> sum_decimal(),
        activation_usd: skills |> Enum.map(& &1.activation_usd) |> sum_decimal(),
        activation_unpriced_tokens: sum(skills, :activation_unpriced_tokens),
        outputs: sum(skills, :outputs)
      }
    }
  end

  @doc """
  One skill's detail under the filter: its row as `report/2` builds it, the
  units and people that used it, its sessions (latest first, at most
  #{@listed}), the models its calls rode, the outputs its calls produced
  (latest first, at most #{@listed}) and its calls per day. `nil` when
  nothing in scope names the skill.
  """
  @spec skill(Filter.t(), name :: String.t(), opts :: keyword()) :: detail() | nil
  def skill(%Filter{} = filter, name, opts \\ []) when is_binary(name) do
    mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
    read = read(filter, name, mapping, nil)

    case read.skills do
      [skill] ->
        %{
          skill: skill,
          units: read.units,
          people: read.people,
          sessions: sessions(read.calls, mapping),
          models: filter |> placed() |> where([call: t], t.attributed_name == ^name) |> models(),
          outputs: outputs(filter, name),
          timeline: day_series(filter, name)
        }

      [] ->
        nil
    end
  end

  # Everything both reads share, narrowed to one skill when `only` names one.
  # `by_invocation` is the caller's own read of the same split, or nil.
  defp read(filter, only, mapping, by_invocation) do
    scope = [filter: filter]
    by_invocation = by_invocation || Composition.by_invocation(scope)

    activations =
      for %{kind: "skill"} = row <- Composition.invocations(scope),
          keep?(row.name, only),
          into: %{},
          do: {row.name, row}

    under =
      for %{kind: "skill"} = row <- by_invocation,
          keep?(row.name, only),
          into: %{},
          do: {row.name, row}

    charges =
      scope
      |> Composition.invocation_charges("skill")
      |> Enum.filter(&keep?(&1.name, only))
      |> place_charges(mapping)

    calls =
      filter
      |> placed()
      |> narrow(only)
      |> call_rows_query()
      |> Repo.all()
      |> Enum.concat(
        filter
        |> starts()
        |> narrow_starts(only)
        |> start_rows_query()
        |> Repo.all()
      )
      |> Enum.map(&place_call(&1, mapping))

    tools = filter |> placed() |> narrow(only) |> tools_query() |> Repo.all()
    outputs = filter |> placed() |> narrow(only) |> output_kinds_query() |> Repo.all()

    names =
      [
        Enum.map(calls, & &1.name),
        Map.keys(under),
        Map.keys(activations),
        Enum.map(charges, & &1.name)
      ]
      |> Enum.concat()
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    calls_by = Enum.group_by(calls, & &1.name)
    charges_by = Enum.group_by(charges, & &1.name)
    tools_by = Enum.group_by(tools, & &1.name)
    outputs_by = Enum.group_by(outputs, & &1.name)

    skills =
      Enum.map(names, fn name ->
        row(name, %{
          calls: Map.get(calls_by, name, []),
          under: Map.get(under, name, %{}),
          activation: Map.get(activations, name, %{}),
          charges: Map.get(charges_by, name, []),
          tools: Map.get(tools_by, name, []),
          outputs: Map.get(outputs_by, name, [])
        })
      end)

    %{
      skills: skills,
      calls: calls,
      by_invocation: by_invocation,
      units: groups(calls, charges, :unit, &unit_name(mapping, &1)),
      people: groups(calls, charges, :principal, &principal_name(mapping, &1))
    }
  end

  defp keep?(_name, nil), do: true
  defp keep?(name, only), do: name == only

  defp narrow(query, nil), do: query
  defp narrow(query, name), do: where(query, [call: t], t.attributed_name == ^name)

  defp narrow_starts(query, nil), do: query
  defp narrow_starts(query, name), do: where(query, [start: s], s.name == ^name)

  defp row(name, parts) do
    %{calls: calls, under: under, activation: activation, charges: charges} = parts

    %{
      name: name,
      calls: sum(calls, :calls),
      errors: sum(calls, :errors),
      activations: sum(calls, :activations),
      follow_ons: sum(calls, :follow_ons),
      spawned: sum(calls, :spawned),
      sessions: calls |> Enum.map(& &1.session_id) |> distinct(),
      people: calls |> Enum.map(& &1.principal) |> Enum.reject(&is_nil/1) |> distinct(),
      units: calls |> Enum.map(& &1.unit) |> Enum.reject(&is_nil/1) |> distinct(),
      harnesses:
        calls |> Enum.map(& &1.harness) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort(),
      first_at: calls |> Enum.map(& &1.first_at) |> extreme(:earliest),
      last_at: calls |> Enum.map(& &1.last_at) |> extreme(:latest),
      tokens: Map.get(under, :tokens, 0),
      skill_text_tokens: Map.get(under, :skill_text_tokens, 0),
      usd: charges |> Enum.map(& &1.usd) |> sum_decimal(),
      unpriced_tokens: charges |> Enum.reject(& &1.usd) |> sum(:tokens),
      api_usd: charges |> Enum.map(& &1.api_usd) |> sum_decimal(),
      activation_tokens: Map.get(activation, :tokens, 0),
      activation_usd: Map.get(activation, :usd),
      activation_unpriced_tokens: Map.get(activation, :unpriced_tokens, 0),
      tools: tool_rows(parts.tools),
      outputs: sum(parts.outputs, :count),
      output_kinds: Map.new(parts.outputs, &{&1.kind, &1.count})
    }
  end

  # Per-tool rows for one skill, merged across the harnesses that named the
  # same tool, busiest first.
  defp tool_rows(rows) do
    rows
    |> Enum.map(fn row -> {ToolSource.classify(row.tool_name, row.harness), row} end)
    |> Enum.group_by(fn {source, row} -> {source.kind, source.server, row.tool_name} end)
    |> Enum.map(fn {{kind, _server, name}, [{source, _row} | _] = group} ->
      rows = Enum.map(group, &elem(&1, 1))

      %{
        name: name,
        tool: source.tool,
        kind: kind,
        server: if(ToolSource.mcp?(source), do: MCPUsage.server_key(source)),
        server_label: source.label,
        calls: sum(rows, :calls),
        errors: sum(rows, :errors),
        sessions: sum(rows, :sessions),
        last_at: rows |> Enum.map(& &1.last_at) |> extreme(:latest)
      }
    end)
    |> Enum.sort_by(&{-&1.calls, &1.tool})
  end

  # One row per unit or person (`by` is `:unit` or `:principal`) and skill,
  # so every figure on a row belongs to that one pair. Spend is folded from
  # the charges, which resolve their own request, so a pair's dollars and its
  # calls come from the same mapping.
  defp groups(calls, charges, by, namer) do
    key = &{Map.get(&1, by), &1.name}
    calls_by = Enum.group_by(calls, key)
    charges_by = Enum.group_by(charges, key)

    (Map.keys(calls_by) ++ Map.keys(charges_by))
    |> Enum.uniq()
    |> Enum.map(fn {id, skill} = pair ->
      rows = Map.get(calls_by, pair, [])
      priced = Map.get(charges_by, pair, [])

      %{
        id: id,
        name: id && namer.(id),
        skill: skill,
        calls: sum(rows, :calls),
        errors: sum(rows, :errors),
        activations: sum(rows, :activations),
        sessions: rows |> Enum.map(& &1.session_id) |> distinct(),
        people: rows |> Enum.map(& &1.principal) |> Enum.reject(&is_nil/1) |> distinct(),
        usd: priced |> Enum.map(& &1.usd) |> sum_decimal(),
        unpriced_tokens: priced |> Enum.reject(& &1.usd) |> sum(:tokens),
        api_usd: priced |> Enum.map(& &1.api_usd) |> sum_decimal(),
        last_at: rows |> Enum.map(& &1.last_at) |> extreme(:latest)
      }
    end)
    |> Enum.sort_by(&{is_nil(&1.id), &1.name || "", -&1.calls, &1.skill})
  end

  defp sessions(calls, mapping) do
    calls
    |> Enum.group_by(& &1.session_id)
    |> Enum.map(fn {id, [first | _] = rows} ->
      %{
        id: id,
        harness: first.harness,
        person: first.principal && principal_name(mapping, first.principal),
        calls: sum(rows, :calls),
        errors: sum(rows, :errors),
        activations: sum(rows, :activations),
        last_at: rows |> Enum.map(& &1.last_at) |> extreme(:latest)
      }
    end)
    |> Enum.sort_by(&(&1.last_at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})
    |> Enum.take(@listed)
  end

  # Calls under a skill, placed by the request that carried them.
  defp placed(filter) do
    from(t in ToolCall,
      as: :call,
      join: s in Session,
      as: :session,
      on: s.id == t.session_id,
      join: m in Message,
      on: m.id == coalesce(t.use_message_id, t.result_message_id),
      join: r in RequestRecord,
      as: :request,
      on: r.id == type(m.first_request_id, :binary_id),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      where: t.attributed_kind == "skill" and not is_nil(t.attributed_name)
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
  end

  # Slash-command starts no tool call counts, placed by the request that
  # first carried their message.
  defp starts(filter) do
    from(s in subquery(SkillText.slash_starts()),
      as: :start,
      join: ses in Session,
      as: :session,
      on: ses.id == s.session_id,
      join: r in RequestRecord,
      as: :request,
      on: r.id == type(s.first_request_id, :binary_id),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
  end

  # `call_rows_query/1`'s shape for slash starts: activations only.
  defp start_rows_query(query) do
    from([start: st, session: s, request: r] in query,
      group_by: [
        st.name,
        st.session_id,
        s.harness,
        r.project_id,
        r.virtual_key_id,
        r.account_uuid,
        r.asserted_user,
        r.application_name
      ],
      select: %{
        name: st.name,
        session_id: type(st.session_id, Ecto.UUID),
        harness: s.harness,
        project_id: type(r.project_id, Ecto.UUID),
        key_id: type(r.virtual_key_id, Ecto.UUID),
        account_uuid: r.account_uuid,
        asserted_user: r.asserted_user,
        application: r.application_name,
        calls: 0,
        errors: 0,
        activations: count(st.message_id),
        follow_ons: 0,
        spawned: 0,
        first_at: type(min(r.requested_at), :utc_datetime_usec),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
  end

  # Slash starts per skill and UTC day.
  defp start_days(filter, only) do
    from([start: st, request: r] in narrow_starts(starts(filter), only),
      group_by: [st.name, fragment("(? AT TIME ZONE 'UTC')::date", r.requested_at)],
      select: %{
        name: st.name,
        day: fragment("(? AT TIME ZONE 'UTC')::date", r.requested_at),
        count: count(st.message_id)
      }
    )
    |> Repo.all()
  end

  # One row per skill, session and requesting identity, so people and units
  # resolve once per identity rather than once per call.
  defp call_rows_query(query) do
    from([call: t, session: s, request: r] in query,
      group_by: [
        t.attributed_name,
        t.session_id,
        s.harness,
        r.project_id,
        r.virtual_key_id,
        r.account_uuid,
        r.asserted_user,
        r.application_name
      ],
      select: %{
        name: t.attributed_name,
        session_id: type(t.session_id, Ecto.UUID),
        harness: s.harness,
        project_id: type(r.project_id, Ecto.UUID),
        key_id: type(r.virtual_key_id, Ecto.UUID),
        account_uuid: r.account_uuid,
        asserted_user: r.asserted_user,
        application: r.application_name,
        calls: count(t.id),
        errors: filter(count(t.id), t.is_error == true),
        activations: filter(count(t.id), t.attributed_source == "self"),
        follow_ons: filter(count(t.id), t.attributed_source == "turn"),
        spawned: filter(count(t.id), t.attributed_source == "spawn"),
        first_at: type(min(r.requested_at), :utc_datetime_usec),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
  end

  # The tools a skill drove: every call under it except the activations.
  defp tools_query(query) do
    from([call: t, session: s, request: r] in query,
      where: is_nil(t.attributed_source) or t.attributed_source != "self",
      where: not is_nil(t.tool_name),
      group_by: [t.attributed_name, t.tool_name, s.harness],
      select: %{
        name: t.attributed_name,
        tool_name: t.tool_name,
        harness: s.harness,
        calls: count(t.id),
        errors: filter(count(t.id), t.is_error == true),
        sessions: count(t.session_id, :distinct),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
  end

  defp output_kinds_query(query) do
    from([call: t] in query,
      join: o in Output,
      on: o.tool_call_id == t.id,
      group_by: [t.attributed_name, o.kind],
      select: %{name: t.attributed_name, kind: o.kind, count: count(o.id, :distinct)}
    )
  end

  defp models(query) do
    from([call: t, request: r] in query,
      group_by: fragment("coalesce(?, ?)", r.resolved_model, r.requested_model),
      select: %{
        model: fragment("coalesce(?, ?)", r.resolved_model, r.requested_model),
        calls: count(t.id),
        sessions: count(t.session_id, :distinct)
      }
    )
    |> Repo.all()
    |> Enum.sort_by(&{-&1.calls, &1.model || ""})
  end

  defp outputs(filter, name) do
    from([call: t] in placed(filter),
      join: o in Output,
      on: o.tool_call_id == t.id,
      where: t.attributed_name == ^name,
      distinct: o.id,
      select: %{
        id: type(o.id, Ecto.UUID),
        kind: o.kind,
        locator: o.locator,
        title: o.title,
        repository: o.repository,
        confidence: o.confidence,
        session_id: type(o.session_id, Ecto.UUID),
        observed_at: o.observed_at
      }
    )
    |> Repo.all()
    |> Enum.sort_by(&(&1.observed_at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})
    |> Enum.take(@listed)
  end

  # Activations per UTC day for the busiest skills, the rest summed as
  # "Other skills". Days run from the first activation to the last, with
  # quiet days as zero. Slash starts count beside loading calls.
  defp timeline(filter, only, names) do
    rows =
      from([call: t, request: r] in narrow(placed(filter), only),
        where: t.attributed_source == "self",
        group_by: [t.attributed_name, fragment("(? AT TIME ZONE 'UTC')::date", r.requested_at)],
        select: %{
          name: t.attributed_name,
          day: fragment("(? AT TIME ZONE 'UTC')::date", r.requested_at),
          count: count(t.id)
        }
      )
      |> Repo.all()
      |> Enum.concat(start_days(filter, only))

    {shown, rest} = Enum.split(names, @timeline_series)
    shown = MapSet.new(shown)

    rows
    |> Enum.map(&%{&1 | name: if(MapSet.member?(shown, &1.name), do: &1.name, else: :other)})
    |> series(
      Enum.filter(names, &MapSet.member?(shown, &1)) ++ if(rest == [], do: [], else: [:other])
    )
  end

  # One skill's calls, activations and failed calls per UTC day. Slash
  # starts add to activations only.
  defp day_series(filter, name) do
    rows =
      from([call: t, request: r] in placed(filter),
        where: t.attributed_name == ^name,
        group_by: fragment("(? AT TIME ZONE 'UTC')::date", r.requested_at),
        select: %{
          day: fragment("(? AT TIME ZONE 'UTC')::date", r.requested_at),
          calls: count(t.id),
          activations: filter(count(t.id), t.attributed_source == "self"),
          errors: filter(count(t.id), t.is_error == true)
        }
      )
      |> Repo.all()

    starts = for row <- start_days(filter, name), do: %{row | name: "Activations"}

    rows
    |> Enum.flat_map(fn row ->
      [
        %{name: "Tool calls", day: row.day, count: row.calls},
        %{name: "Activations", day: row.day, count: row.activations},
        %{name: "Errors", day: row.day, count: row.errors}
      ]
    end)
    |> Enum.concat(starts)
    |> series(["Tool calls", "Activations", "Errors"])
  end

  defp series([], _names), do: %{days: [], series: []}

  defp series(rows, names) do
    {first, last} = rows |> Enum.map(& &1.day) |> Enum.min_max_by(&Date.to_gregorian_days/1)
    days = Enum.to_list(Date.range(first, last))

    counts =
      Enum.reduce(
        rows,
        %{},
        &Map.update(&2, {&1.name, &1.day}, &1.count, fn n -> n + &1.count end)
      )

    %{
      days: days,
      series:
        for name <- names do
          %{name: name, points: Enum.map(days, &Map.get(counts, {name, &1}, 0))}
        end
    }
  end

  defp place_call(row, mapping) do
    principal = principal(row, mapping)
    unit = principal && row.last_at && Org.unit_at(mapping, principal, row.last_at)
    row |> Map.put(:principal, principal) |> Map.put(:unit, unit && unit.id)
  end

  # Each charge's request resolved to the person and unit that sent it.
  defp place_charges([], _mapping), do: []

  defp place_charges(charges, mapping) do
    ids = charges |> Enum.map(& &1.request_id) |> Enum.uniq()

    requests =
      from(r in RequestRecord,
        where: r.id in ^ids,
        select:
          {type(r.id, Ecto.UUID),
           %{
             project_id: type(r.project_id, Ecto.UUID),
             key_id: type(r.virtual_key_id, Ecto.UUID),
             account_uuid: r.account_uuid,
             asserted_user: r.asserted_user,
             application: r.application_name,
             at: type(r.requested_at, :utc_datetime_usec),
             cost_basis: r.cost_basis
           }}
      )
      |> Repo.all()
      |> Map.new()

    equivalents = subscription_rates(charges, requests)

    Enum.map(charges, fn charge ->
      request = Map.get(requests, charge.request_id)
      principal = request && principal(request, mapping)
      unit = principal && request.at && Org.unit_at(mapping, principal, request.at)

      charge
      |> Map.put(:principal, principal)
      |> Map.put(:unit, unit && unit.id)
      |> Map.put(:api_usd, api_usd(charge, equivalents))
    end)
  end

  # The API-catalog rates of each subscription request a charge left
  # unpriced, as `Ixway.Observe.SubscriptionValue.request_estimate/1` prices
  # the whole request. Only `subscription_unallocated` requests qualify: a
  # request unpriced for any other reason stays unknown.
  defp subscription_rates(charges, requests) do
    ids =
      for %{usd: nil, request_id: id} <- charges,
          match?(%{cost_basis: "subscription_unallocated"}, requests[id]),
          uniq: true,
          do: id

    case ids do
      [] ->
        %{}

      ids ->
        from(r in RequestRecord, where: r.id in ^ids)
        |> Repo.all()
        |> Map.new(fn request ->
          {request.id, request |> SubscriptionValue.request_estimate() |> estimate_rates()}
        end)
    end
  end

  defp estimate_rates(%{unpriced: false, line_items: items}) do
    items
    |> Enum.map(fn item ->
      %{
        "usage_type" => item.usage_type,
        "tokens" => item.tokens,
        "usd" => item.usd && Decimal.to_string(item.usd)
      }
    end)
    |> Composition.line_rates()
  end

  defp estimate_rates(_unpriced), do: %{input: nil, output: nil}

  defp api_usd(%{usd: nil, request_id: id, direction: direction, tokens: tokens}, equivalents) do
    side = if direction == "input", do: :input, else: :output

    case get_in(equivalents, [id, side]) do
      nil -> nil
      rate -> Decimal.mult(rate, tokens)
    end
  end

  defp api_usd(_priced, _equivalents), do: nil

  defp principal(_row, nil), do: nil

  defp principal(row, mapping) do
    identity =
      Spend.identity_value(
        row.project_id,
        row.key_id || "",
        row.account_uuid,
        row.asserted_user,
        row.application
      )

    case Org.resolve(identity, mapping) do
      {:principal, id} -> id
      :unattributed -> nil
    end
  end

  defp principal_name(nil, _id), do: nil

  defp principal_name(%{principals: principals}, id) do
    case Map.get(principals, id) do
      %{display_name: name} when is_binary(name) -> name
      _other -> nil
    end
  end

  defp unit_name(nil, _id), do: nil

  defp unit_name(%{units: units}, id) do
    case Map.get(units, id) do
      %{name: name} -> name
      _other -> nil
    end
  end

  defp distinct(values), do: values |> Enum.uniq() |> length()

  defp extreme(values, which) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      present when which == :latest -> Enum.max(present, DateTime)
      present -> Enum.min(present, DateTime)
    end
  end

  defp sum(rows, field), do: rows |> Enum.map(&(Map.get(&1, field) || 0)) |> Enum.sum()

  # Unknown stays unknown: no priced row means no dollar figure, never $0.
  defp sum_decimal(values) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      present -> Enum.reduce(present, &Decimal.add/2)
    end
  end
end
