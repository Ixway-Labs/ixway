defmodule Ixway.Ask.WorkSummary do
  @moduledoc """
  A bounded evidence packet for work questions. Every section is a published
  query under the caller's scope. Requests establish activity in the window;
  session start dates and label creation dates never stand in for work dates.
  Empty extracted evidence cannot establish that no work occurred.
  """
  alias Ixway.Query
  alias Ixway.Query.{Filter, Spec}

  @eligible ~w(main subagent)
  @columns %{
    request_classes: ~w(request_class count),
    active_sessions: ~w(session count),
    sessions: ~w(id project purpose narrative outcome labeled started_at last_seen_at),
    turns: ~w(id session requested_at activity domain summary labeled),
    work_products: ~w(id session turn kind title detail output work_at),
    outputs: ~w(id session kind title locator repository observed_at)
  }
  @row_budgets %{
    request_classes: 1024,
    active_sessions: 3072,
    sessions: 8192,
    turns: 8192,
    work_products: 8192,
    outputs: 10_240
  }
  @delivery_kinds ~w(commit pull_request deployment merge release tag)

  @doc "Collects bounded work metrics and their query evidence for the requested time range."
  @spec read(map(), Ixway.Ask.Tools.opts()) ::
          {:ok, map(), %{String.t() => Ixway.Query.Presenter.Result.t()}} | {:error, String.t()}
  def read(args, opts) do
    with {:ok, spec} <- parse_time_range(args["time_range"]) do
      {from, to} = Filter.time_bounds(spec.filter, opts.now)
      range = %{"from" => DateTime.to_iso8601(from), "to" => DateTime.to_iso8601(to || opts.now)}
      read_range(args, range, opts)
    end
  end

  @doc "Validates an explicit bounded work-report window without query defaults."
  @spec parse_time_range(term()) :: {:ok, Spec.t()} | {:error, String.t()}
  def parse_time_range(range) when is_map(range) do
    with true <- valid_range_shape?(range),
         {:ok, %{filter: %{time_range: time}} = spec} when not is_nil(time) <-
           Spec.parse(%{"from" => "requests", "time_range" => range}),
         true <- bounded_range?(time) do
      {:ok, spec}
    else
      _ -> {:error, range_error()}
    end
  end

  def parse_time_range(_), do: {:error, range_error()}

  defp bounded_range?(%{window: window}) when not is_nil(window), do: window != :all

  defp bounded_range?(%{from: %DateTime{} = from, to: %DateTime{} = to}),
    do: DateTime.compare(from, to) == :lt

  defp bounded_range?(_), do: false

  defp valid_range_shape?(%{"window" => window} = range),
    do: map_size(range) == 1 and window in Enum.map(Filter.windows() -- [:all], &Atom.to_string/1)

  defp valid_range_shape?(%{"last" => last} = range),
    do: map_size(range) == 1 and last in Spec.last_presets()

  defp valid_range_shape?(%{"from" => from, "to" => to} = range),
    do: map_size(range) == 2 and is_binary(from) and is_binary(to)

  defp valid_range_shape?(_), do: false

  defp range_error,
    do:
      "get_work_summary requires an explicit time_range, for example {\"window\":\"this_week\"}, {\"last\":\"7d\"}, or ISO-8601 from/to bounds"

  defp read_range(args, range, opts) do
    limit = min(min(args["limit"] || 20, 50), opts.row_cap)

    classes =
      run(
        %{
          "from" => "requests",
          "time_range" => range,
          "group_by" => ["request_class"],
          "aggregate" => [%{"count" => true}],
          "limit" => 100
        },
        opts
      )

    active =
      run(
        %{
          "from" => "requests",
          "time_range" => range,
          "where" => %{
            "and" => [
              %{"request_class" => %{"in" => @eligible}},
              %{"session" => %{"exists" => true}}
            ]
          },
          "group_by" => ["session"],
          "aggregate" => [%{"count" => true}],
          "order_by" => [%{"count" => "desc"}, %{"session" => "asc"}],
          "limit" => limit
        },
        opts
      )

    ids = Enum.map(active.rows, & &1["session"])

    full_range = %{
      "from" =>
        DateTime.to_iso8601(DateTime.add(opts.now, -Ixway.AskContent.window_days(), :day)),
      "to" => DateTime.to_iso8601(DateTime.add(opts.now, 1, :minute))
    }

    sections = %{
      request_classes: classes,
      active_sessions: active,
      sessions: related("sessions", "id", ids, full_range, limit, opts, "last_seen_at"),
      turns: related("turns", "session", ids, range, opts.row_cap, opts, "requested_at"),
      work_products:
        related("work_products", "session", ids, range, opts.row_cap, opts, "work_at"),
      outputs: related("outputs", "session", ids, range, opts.row_cap, opts, "observed_at")
    }

    sections =
      Map.new(sections, fn {name, section} ->
        {name, compact_section(name, section)}
      end)

    coverage = coverage(sections)

    payload = %{
      source: "work_summary",
      time_range: range,
      time_semantics:
        "active means a main/subagent request in the window; turns use request time, products work_at, outputs observed_at",
      sections: Map.new(sections, fn {name, section} -> {name, Map.delete(section, :result)} end),
      coverage: coverage,
      guidance:
        "Cite each section result_id. model_rows counts rows you read; held_rows counts rows available to charts. Preserve output kind; mixed outputs are not files-only. If active_session_list_is_total is false, call them selected active sessions.",
      queries: for({_, section} <- sections, section.spec, do: section.spec)
    }

    if active.error || classes.error,
      do: {:error, active.error || classes.error},
      else:
        {:ok, payload,
         Map.new(
           for {_, %{result: result}} <- sections,
               not is_nil(result),
               do: {result.result_id, result}
         )}
  end

  defp coverage(sections) do
    failures = for {name, %{error: error}} <- sections, error, do: "#{name}: #{error}"

    %{
      population:
        "client main/subagent requests with a reconstructed session; internal, utility and compaction traffic is disclosed separately",
      request_classes: sections.request_classes.rows,
      active_sessions_returned: length(sections.active_sessions.rows),
      active_session_list_is_total: not incomplete?(sections.active_sessions),
      active_session_selection:
        "most active sessions by main/subagent request count, up to the requested limit; not all active sessions when more/truncated",
      section_counts:
        Map.new(sections, fn {name, section} ->
          {name,
           Map.take(section, [
             :result_id,
             :model_rows,
             :held_rows,
             :omitted_from_model,
             :more,
             :truncated
           ])}
        end),
      output_kinds_in_held_rows: kind_counts(sections.outputs),
      work_product_kinds_in_held_rows: kind_counts(sections.work_products),
      session_narratives_returned:
        Enum.count(
          sections.sessions.rows,
          &(is_binary(&1["narrative"]) and &1["narrative"] != "")
        ),
      labeled_turns_returned: Enum.count(sections.turns.rows, &(&1["labeled"] == true)),
      turns_returned: length(sections.turns.rows),
      work_products_returned: length(sections.work_products.rows),
      outputs_returned: length(sections.outputs.rows),
      partial: Enum.any?(sections, fn {_, section} -> incomplete?(section) end),
      limitations:
        failures ++
          [
            "Counts describe returned evidence, not all work. Empty outputs or missing labels do not prove no work occurred.",
            "The model sees a bounded selection of returned records; counts are not totals when evidence is capped.",
            "Session narratives describe the whole session; only the returned turns/products/outputs are dated inside this window.",
            "Products with unknown producing timestamps are excluded from work-time evidence. Label recording time remains selectable as inserted_at.",
            "Unlabeled internal and utility sessions are not missing client-work labels.",
            "Outputs are dated by initial observation and filtered by originating session; later amendments, pushes or merges of an older output are not included as new outputs."
          ]
    }
  end

  defp related(_entity, _field, [], _range, _limit, _opts, _time),
    do: %{rows: [], truncated: false, more: false, error: nil, spec: nil, result: nil}

  defp related(entity, field, ids, range, limit, opts, time) do
    run(
      %{
        "from" => entity,
        "time_range" => range,
        "time_field" => time,
        "where" => %{field => %{"in" => ids}},
        "limit" => limit,
        "order_by" => [%{time => "desc"}, %{"id" => "asc"}]
      },
      opts
    )
  end

  defp compact_section(name, section) do
    rows = Enum.map(section.rows, &Map.take(&1, Map.fetch!(@columns, name)))
    rows = prioritize(name, rows)

    {reversed, _bytes} =
      Enum.reduce_while(rows, {[], 2}, fn row, {kept, bytes} ->
        row_bytes = byte_size(Jason.encode!(row)) + 1

        if bytes + row_bytes <= Map.fetch!(@row_budgets, name),
          do: {:cont, {[row | kept], bytes + row_bytes}},
          else: {:halt, {kept, bytes}}
      end)

    kept = Enum.reverse(reversed)

    Map.merge(section, %{
      rows: kept,
      truncated: section.truncated or length(kept) < length(section.rows),
      model_rows: length(kept),
      held_rows: held_count(section),
      omitted_from_model: max(held_count(section) - length(kept), 0),
      model_byte_cap: Map.fetch!(@row_budgets, name)
    })
  end

  defp prioritize(:outputs, rows),
    do: Enum.sort_by(rows, &delivery_priority(&1["kind"]))

  defp prioritize(_name, rows), do: rows

  defp delivery_priority(kind),
    do: Enum.find_index(@delivery_kinds, &(&1 == kind)) || length(@delivery_kinds)

  defp held_count(%{result: nil}), do: 0
  defp held_count(%{result: result}), do: length(result.rows)
  defp held_rows(%{result: nil}), do: []
  defp held_rows(%{result: result}), do: result.rows
  defp kind_counts(section), do: section |> held_rows() |> Enum.frequencies_by(& &1["kind"])
  defp incomplete?(section), do: section.truncated or section.more or section.error != nil

  defp prose_chars(%{"from" => "sessions"}), do: 1000
  defp prose_chars(_spec), do: 250

  defp run(spec, opts) do
    case Query.run(spec, opts.scope, now: opts.now, prose_chars: prose_chars(spec)) do
      {:ok, result} ->
        %{
          rows: Enum.take(result.rows, opts.row_cap),
          truncated: result.truncated or length(result.rows) > opts.row_cap,
          more: result.more,
          error: nil,
          spec: Spec.to_map(result.spec),
          result_id: result.result_id,
          result: result
        }

      {:error, reason} ->
        %{
          rows: [],
          truncated: false,
          more: false,
          error: inspect(reason),
          spec: spec,
          result: nil
        }
    end
  end
end
