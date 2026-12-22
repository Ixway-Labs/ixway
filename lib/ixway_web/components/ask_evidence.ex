defmodule IxwayWeb.AskEvidence do
  @moduledoc """
  Progressive presentation of executed Ask results. Coverage describes only
  the held query, never the completeness of the underlying observation plane.
  Recorded output links use the same returned-identity map as the answer;
  locators and artifact URIs are text, never executable links.
  """
  use Phoenix.Component

  alias Ixway.Query.Presenter.Result
  alias IxwayWeb.AskAnswer

  attr :id, :string, required: true
  attr :coverage, :map, required: true

  @spec summary(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def summary(assigns) do
    ~H"""
    <section id={@id} aria-label="Work evidence coverage" class="mt-2 flex flex-col gap-2 text-xs">
      <h3 class="font-semibold">Evidence coverage</h3>
      <p>{@coverage.population}</p>
      <p :if={@coverage.partial} class="text-warning">
        Partial evidence: one or more query selections were capped or unavailable.
      </p>
      <dl class="grid grid-cols-[minmax(0,1fr)_auto] gap-x-2 gap-y-1">
        <%= for {field, title} <- [active_sessions_returned: "Active sessions returned", session_narratives_returned: "Session narratives available", turns_returned: "Turns", labeled_turns_returned: "Labeled turns available to model", work_products_returned: "Work products", outputs_returned: "Recorded outputs"] do %>
          <dt>{title}</dt><dd class="font-mono tabular-nums">
            {coverage_count(@coverage, field)}
          </dd>
        <% end %>
      </dl>
      <details :if={@coverage.request_classes != []}>
        <summary class="cursor-pointer">Request population by class</summary>
        <p :for={row <- @coverage.request_classes}>
          {row["request_class"] || "unclassified"}: {row["count"]}
        </p>
      </details>
      <p :for={limitation <- @coverage.limitations}>{limitation}</p>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :result, Result, required: true

  @spec coverage(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def coverage(assigns) do
    ~H"""
    <div id={@id} class="flex flex-col gap-1 text-xs text-base-content/70" role="note">
      <p>
        <%= cond do %>
          <% @result.truncated -> %>
            Partial result: {@result.row_count} returned rows; a cap omitted evidence.
          <% @result.more -> %>
            Limited selection: {@result.row_count} returned rows; more match this query.
          <% @result.row_count == 0 -> %>
            No matching rows returned by this query. This does not establish that no work happened.
          <% true -> %>
            Observed in this query: {@result.row_count} returned rows.
        <% end %>
      </p>
      <p :if={@result.time_bounds}>
        Query window: {window(@result.time_bounds)}
      </p>
      <p :for={note <- @result.notes}>{note}</p>
      <p>Unqueried sources and work outside this selection are not assessed.</p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :result, Result, required: true
  attr :targets, :map, default: %{}
  attr :limit, :integer, default: 12

  @spec records(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def records(assigns) do
    assigns =
      assign(
        assigns,
        :rows,
        preview_rows(assigns.result) |> Enum.filter(&record?/1) |> Enum.take(assigns.limit)
      )

    ~H"""
    <section
      :if={@result.entity in [:outputs, :artifacts] and @rows != []}
      id={@id}
      aria-label="Recorded work"
      class="min-w-0"
    >
      <h3 class="text-sm font-medium">Recorded work</h3>
      <p class="text-xs text-base-content/60">
        Commits, pull requests, merges and deployments first; newest records first within each group.
      </p>
      <ol class="mt-2 flex min-w-0 flex-col gap-2">
        <li
          :for={{row, index} <- Enum.with_index(@rows)}
          id={"#{@id}-record-#{index}"}
          class="min-w-0 rounded-box border border-base-300 p-3"
        >
          <div class="flex flex-wrap items-center gap-2">
            <span class="badge badge-ghost badge-xs">{row["kind"] || "record"}</span>
            <time
              :if={row["observed_at"]}
              class="text-xs text-base-content/60"
              datetime={row["observed_at"]}
              data-local-time="second"
            >{row["observed_at"]}</time>
          </div>
          <p class="mt-1 break-words text-sm font-medium">
            {row["title"] || row["name"] || row["locator"] || "Recorded output"}
          </p>
          <dl class="mt-1 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1 text-xs">
            <%= for field <- ["repository", "branch", "locator", "uri", "confidence", "provenance", "resolution"] do %>
              <dt :if={row[field]} class="text-base-content/60">{field}</dt>
              <dd :if={row[field]} class="break-all">{row[field]}</dd>
            <% end %>
          </dl>
          <AskAnswer.answer
            :if={row["id"]}
            id={"#{@id}-identity-#{index}"}
            text={row["id"]}
            targets={@targets}
            class="mt-2"
          />
        </li>
      </ol>
      <p :if={@result.row_count > @limit} class="mt-2 text-xs text-base-content/60">
        Showing {@limit} of {@result.row_count} returned records; full rows are below.
      </p>
    </section>
    """
  end

  @doc "Stable chronology of returned records; absent clocks sort last."
  @spec ordered_rows(result :: Result.t()) :: [map()]
  def ordered_rows(%Result{rows: rows}) do
    Enum.sort_by(rows, fn row -> {is_nil(row["observed_at"]), row["observed_at"] || ""} end)
  end

  @doc "A bounded preview prioritizes durable work and recent observations."
  @spec preview_rows(result :: Result.t()) :: [map()]
  def preview_rows(%Result{rows: rows}) do
    rows
    |> Enum.sort_by(&(&1["observed_at"] || ""), :desc)
    |> Enum.sort_by(fn row ->
      if row["kind"] in ~w(commit pull_request merge deployment release tag), do: 0, else: 1
    end)
  end

  defp coverage_count(coverage, field) do
    visible = Map.get(coverage, field, "unavailable")

    section =
      %{
        turns_returned: :turns,
        work_products_returned: :work_products,
        outputs_returned: :outputs
      }[field]

    counts = Map.get(Map.get(coverage, :section_counts, %{}), section)

    case counts do
      %{held_rows: held, model_rows: model} -> "#{held} held · #{model} model-visible"
      _ -> if section, do: "#{visible} model-visible; held count unavailable", else: visible
    end
  end

  defp record?(row) do
    case row["id"] do
      id when is_binary(id) ->
        Regex.match?(
          ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/,
          id
        )

      _ ->
        false
    end
  end

  defp window({from, to}), do: "#{clock(from)} → #{clock(to)}"
  defp clock(nil), do: "unspecified"
  defp clock(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp clock(value), do: to_string(value)
end
