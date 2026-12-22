defmodule Ixway.Routing.Tariffs do
  @moduledoc """
  Automatic, bounded HTTPS tariff ingestion. `windows` consumes a version-1
  document with explicit UTC `effective_from`/`effective_to` intervals and USD
  per-million input/output rates. `weekly` expands explicitly disambiguated IANA calendars via
  `Ixway.Routing.TariffCalendar`; `litellm` reads published per-token list rates. `openrouter` converts the models endpoint's per-token prices;
  these are current list prices, never forecasts or native Batch discounts.

  Every configured model must have both rates, and intervals must not overlap.
  A failed fetch/validation preserves the previous finite facts. Successful
  imports replace only this source's present/future catalog facts, never past
  rates or operator overrides. Each replacement retains a normalized snapshot.
  Freshness bounds cap even a provider's open-ended promises. Credentials are
  environment references and never persisted in snapshots or logged in errors.
  """
  import Ecto.Query
  alias Ixway.Operator.Settings
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Repo
  alias Ixway.Routing.{Config, ControlState, TariffCalendar, TariffImport}
  alias Ixway.Security.CredentialEnv

  @doc "Fetches the configured tariff sources and reports a separate result for each source."
  @spec refresh(keyword()) :: [{String.t(), term()}]
  def refresh(opts \\ []) do
    sources = Settings.value!("routing.tariff_sources")

    for {id, source} <- Enum.sort(sources) do
      result = with {:ok, body} <- fetch(source, opts), do: ingest(id, source, body)

      :telemetry.execute([:ixway, :routing, :tariff_import], %{count: 1}, %{
        source: id,
        status: if(match?({:ok, _}, result), do: :ok, else: :error)
      })

      {id, result}
    end
  end

  @doc "Publishes normalized rates only if the source configuration is still current."
  @spec ingest(String.t(), map(), map(), DateTime.t()) :: {:ok, term()} | {:error, term()}
  def ingest(id, source, body, now \\ DateTime.utc_now(:second)) do
    with {:ok, _} <- Config.validate(%{id => source}, :tariffs),
         {:ok, rows} <- normalize(source, body, now) do
      result =
        ControlState.transact("tariff:" <> id, fn previous ->
          # Changed source configuration during the fetch may not publish its old answer.
          assert_source!(id, source)
          replace(previous, rows, id, source, now)
        end)

      if match?({:ok, _}, result) do
        Table.refresh()
        Table.broadcast_refresh()
      end

      result
    end
  end

  @doc "Checks coverage and returns sorted price rows bounded by the source freshness window."
  @spec normalize(map(), map(), DateTime.t()) :: {:ok, [map()]} | {:error, atom()}
  def normalize(source, body, now) do
    stop = DateTime.add(now, Map.get(source, "freshness_seconds", 3600))

    with {:ok, windows} <- windows(source, body, now, stop),
         true <- length(windows) in 1..2048,
         {:ok, rows} <- parse_windows(windows, source, now, stop),
         true <- complete?(rows, source, now) do
      {:ok, Enum.sort_by(rows, &{&1.pattern, &1.usage_type, &1.effective_from})}
    else
      _ -> {:error, :invalid_tariff_document}
    end
  rescue
    _ in [
      ArgumentError,
      Decimal.Error,
      KeyError,
      Protocol.UndefinedError,
      FunctionClauseError,
      BadMapError
    ] ->
      {:error, :invalid_tariff_document}
  end

  defp assert_source!(id, source) do
    configured = Settings.current_values(["routing.tariff_sources"])["routing.tariff_sources"][id]
    if configured != source, do: Repo.rollback(:source_changed)
  end

  defp windows(%{"adapter" => "windows"}, %{"version" => 1, "windows" => windows}, _, _)
       when is_list(windows), do: {:ok, windows}

  defp windows(%{"adapter" => "openrouter"} = source, %{"data" => models}, now, stop)
       when is_list(models) do
    wanted = Map.values(source["models"])

    rows =
      for model <- models, model["id"] in wanted do
        pricing = model["pricing"] || %{}

        %{
          "model" => model["id"],
          "effective_from" => DateTime.to_iso8601(now),
          "effective_to" => DateTime.to_iso8601(stop),
          "input" => per_million(pricing["prompt"]),
          "output" => per_million(pricing["completion"])
        }
      end

    {:ok, rows}
  end

  defp windows(%{"adapter" => "weekly"}, body, now, stop),
    do: TariffCalendar.expand(body, now, stop)

  defp windows(%{"adapter" => "litellm"} = source, body, now, stop) when is_map(body) do
    rows =
      for remote <- source["models"] |> Map.values() |> Enum.uniq() do
        pricing = Map.get(body, remote, %{})

        %{
          "model" => remote,
          "effective_from" => DateTime.to_iso8601(now),
          "effective_to" => DateTime.to_iso8601(stop),
          "input" => numeric_per_million(pricing["input_cost_per_token"]),
          "output" => numeric_per_million(pricing["output_cost_per_token"])
        }
      end

    {:ok, rows}
  end

  defp windows(_, _, _, _), do: {:error, :invalid_document}

  defp numeric_per_million(value) when is_float(value),
    do: value |> Decimal.from_float() |> Decimal.mult(1_000_000) |> Decimal.to_string()

  defp numeric_per_million(value) when is_integer(value),
    do: value |> Decimal.new() |> Decimal.mult(1_000_000) |> Decimal.to_string()

  defp numeric_per_million(value), do: per_million(value)

  defp per_million(value) when is_binary(value),
    do: value |> Decimal.new() |> Decimal.mult(1_000_000) |> Decimal.to_string()

  defp per_million(_), do: nil

  defp parse_windows(windows, source, now, stop) do
    Enum.reduce_while(windows, {:ok, []}, fn window, {:ok, acc} ->
      case parse_window(window, source, now, stop) do
        {:ok, rows} when length(rows) + length(acc) <= 4096 -> {:cont, {:ok, rows ++ acc}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp parse_window(window, source, now, stop) when is_map(window) do
    with {:ok, %DateTime{microsecond: {0, _}} = left, 0} <-
           DateTime.from_iso8601(window["effective_from"] || ""),
         {:ok, %DateTime{microsecond: {0, _}} = right, 0} <-
           DateTime.from_iso8601(window["effective_to"] || ""),
         true <- DateTime.compare(left, right) == :lt,
         {:ok, input} <- rate(window["input"]),
         {:ok, output} <- rate(window["output"]) do
      left = Enum.max_by([left, now], &DateTime.to_unix/1) |> DateTime.truncate(:second)
      right = Enum.min_by([right, stop], &DateTime.to_unix/1) |> DateTime.truncate(:second)

      rows =
        for {local, remote} <- source["models"],
            remote == window["model"],
            DateTime.compare(left, right) == :lt,
            {type, price} <- [{"input", input}, {"output", output}] do
          %{
            pattern: local,
            backend_id: source["backend"],
            usage_type: type,
            usd_per_million: price,
            effective_from: left,
            effective_to: right
          }
        end

      {:ok, rows}
    else
      _ -> :error
    end
  end

  defp parse_window(_, _, _, _), do: :error

  defp rate(value) when is_binary(value) and byte_size(value) <= 40 do
    case Decimal.parse(value) do
      {%Decimal{coef: coefficient, exp: exponent} = rate, ""}
      when is_integer(coefficient) and exponent in -18..6 ->
        if Decimal.compare(rate, 0) != :lt and Decimal.compare(rate, 1_000_000) != :gt,
          do: {:ok, rate},
          else: :error

      _ ->
        :error
    end
  end

  defp rate(_), do: :error

  defp complete?(rows, source, now) do
    groups = Enum.group_by(rows, &{&1.pattern, &1.usage_type})

    Enum.all?(Map.keys(source["models"]), fn model ->
      Enum.all?(["input", "output"], fn type ->
        valid_intervals?(groups[{model, type}] || [], now)
      end)
    end)
  end

  defp replace(previous, rows, source_id, source, now) do
    document = %{
      "url" => source["url"],
      "adapter" => source["adapter"],
      "iana_version" => if(source["adapter"] == "weekly", do: Tz.iana_version()),
      "rows" => Jason.decode!(Jason.encode!(rows))
    }

    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary(document, [:deterministic]))
      |> Base.encode16(case: :lower)

    cond do
      previous["digest"] == digest -> {previous, previous["import_id"]}
      (previous["observed_at"] || 0) >= DateTime.to_unix(now) -> Repo.rollback(:stale_snapshot)
      true -> persist(previous["row_ids"] || [], rows, source_id, document, digest, now)
    end
  end

  defp valid_intervals?(rows, now) do
    intervals = Enum.sort_by(rows, &DateTime.to_unix(&1.effective_from))

    intervals != [] and hd(intervals).effective_from == now and
      Enum.all?(Enum.chunk_every(intervals, 2, 1, :discard), fn [a, b] ->
        DateTime.compare(a.effective_to, b.effective_from) != :gt
      end)
  end

  defp persist(ids, rows, source_id, document, digest, now) do
    # Keep past truth, truncate a currently effective fact at this transaction's
    # boundary, and discard only not-yet-effective forecasts owned by this feed.
    {discarded, _} =
      Repo.delete_all(from p in PriceRow, where: p.id in ^ids and p.effective_from >= ^now)

    {closed, _} =
      Repo.update_all(
        from(p in PriceRow,
          where: p.id in ^ids and p.effective_from < ^now and p.effective_to > ^now
        ),
        set: [effective_to: now, updated_at: now]
      )

    snapshot = Repo.insert!(%TariffImport{source: source_id, digest: digest, document: document})

    inserted =
      Enum.map(rows, fn row ->
        %PriceRow{}
        |> PriceRow.changeset(
          Map.merge(row, %{
            provenance: "catalog",
            source_ref: "tariff:" <> source_id <> ":" <> snapshot.id
          })
        )
        |> Repo.insert!()
      end)

    # One change-log row per import (ADR-0281 decision 5): the counts, not
    # the rows. The feed's URL may carry a token reference; it is left out.
    Ixway.Changes.record!(
      %{
        subject_type: "price",
        subject_id: "tariff:" <> source_id,
        action: "imported",
        after: %{
          "import_id" => snapshot.id,
          "inserted" => length(inserted),
          "closed" => closed,
          "discarded" => discarded
        },
        source: "tariff_import"
      },
      nil
    )

    {%{
       "row_ids" => Enum.map(inserted, & &1.id),
       "import_id" => snapshot.id,
       "digest" => digest,
       "observed_at" => DateTime.to_unix(now)
     }, snapshot.id}
  end

  defp fetch(source, opts) do
    # A reference stored before the deny-list existed must not resolve to one
    # of Ixway's own secrets (`Ixway.Security.CredentialEnv`).
    token =
      case source["token_env"] do
        name when is_binary(name) ->
          case CredentialEnv.fetch(name) do
            {:ok, value} -> value
            :error -> nil
          end

        _none ->
          nil
      end

    if source["token_env"] && is_nil(token) do
      {:error, :credential_unavailable}
    else
      headers = if token, do: [{"authorization", "Bearer " <> token}], else: []

      options = [
        url: source["url"],
        headers: headers,
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: 10_000,
        request_timeout: 15_000,
        into: &collect/2
      ]

      options |> Keyword.merge(opts) |> Req.get() |> decode_fetch()
    end
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :tariff_bytes, 0) + byte_size(bytes)

    if size > 4_194_304 do
      {:halt, {request, Req.Response.put_private(response, :tariff_overflow, true)}}
    else
      response =
        response
        |> Req.Response.put_private(:tariff_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])

      {:cont, {request, response}}
    end
  end

  defp decode_fetch({:ok, %{private: %{tariff_overflow: true}}}),
    do: {:error, :response_too_large}

  defp decode_fetch({:ok, %{status: 200, body: bytes}}),
    do: Jason.decode(IO.iodata_to_binary(bytes))

  defp decode_fetch(_), do: {:error, :fetch_failed}
end
