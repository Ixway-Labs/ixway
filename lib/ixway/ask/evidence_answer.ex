defmodule Ixway.Ask.EvidenceAnswer do
  @moduledoc """
  A deterministic, explicitly partial answer when the model never writes
  visible text. It names only held, scoped query rows and preserves their
  result citations. It makes no inference about what missing evidence means.
  """
  alias Ecto.UUID
  alias Ixway.Observe.Output
  alias Ixway.Query.Presenter.Result

  @delivery ~w(commit pull_request deployment merge release tag)
  @record_limit 8

  @doc "Renders a partial answer from available query results, or nil when there is no evidence."
  @spec render(%{String.t() => Result.t()}) :: String.t() | nil
  def render(results) when map_size(results) == 0, do: nil

  def render(results) do
    results = results |> Map.values() |> Enum.sort_by(& &1.result_id)
    records = output_records(results) ++ session_records(results)
    lines = records |> Enum.take(@record_limit) |> Enum.map_join("\n", & &1)
    counts = Enum.map_join(results, "\n", &result_count/1)

    "The model did not finish an answer. This is an ixway summary of recorded evidence, not a completed model answer.\n\n" <>
      lines <>
      "\n\n" <>
      counts <>
      "\n\nThese records are evidence, not a complete inventory of work. Missing outputs or labels do not mean no work occurred."
  end

  defp output_records(results) do
    results
    |> Enum.filter(&(&1.spec.from == :outputs))
    |> Enum.flat_map(fn result -> Enum.map(result.rows, &{&1, result.result_id}) end)
    |> Enum.filter(fn {row, _id} -> valid_uuid?(row["id"]) and row["kind"] in Output.kinds() end)
    |> Enum.uniq_by(fn {row, _id} -> row["id"] end)
    |> Enum.sort_by(fn {row, _id} ->
      Enum.find_index(@delivery, &(&1 == row["kind"])) || length(@delivery)
    end)
    |> Enum.map(fn {row, result_id} ->
      label = row["title"] || row["locator"] || "recorded output"
      "- #{row["kind"]}: #{clip(label)} (#{row["id"]}; result `#{result_id}`)."
    end)
  end

  defp session_records(results) do
    results
    |> Enum.filter(&(&1.spec.from == :sessions))
    |> Enum.flat_map(fn result -> Enum.map(result.rows, &{&1, result.result_id}) end)
    |> Enum.filter(fn {row, _id} -> valid_uuid?(row["id"]) end)
    |> Enum.uniq_by(fn {row, _id} -> row["id"] end)
    |> Enum.filter(fn {row, _id} -> is_binary(row["purpose"]) or is_binary(row["narrative"]) end)
    |> Enum.map(fn {row, result_id} ->
      "- Session #{row["id"]}: #{clip(row["purpose"] || row["narrative"])} (result `#{result_id}`)."
    end)
  end

  defp result_count(result) do
    partial = if result.more or result.truncated, do: "; partial selection", else: ""

    "- Result `#{result.result_id}`: #{length(result.rows)} result rows from the #{result.spec.from} query#{partial}."
  end

  defp valid_uuid?(id) when is_binary(id), do: match?({:ok, _}, UUID.cast(id))
  defp valid_uuid?(_id), do: false

  # This renderer's Markdown grammar recognizes inline code before strong
  # spans and UUID links. Put labels inside it and neutralize its delimiter
  # so stored prose cannot create formatting, links or another record.
  defp clip(text) do
    label =
      text |> String.replace(~r/[\r\n]+/, " ") |> String.replace("`", "ˋ") |> String.slice(0, 240)

    "`" <> label <> "`"
  end
end
