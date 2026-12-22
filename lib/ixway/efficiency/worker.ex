defmodule Ixway.Efficiency.Worker do
  @moduledoc """
  One bounded analysis page on the dedicated efficiency queue. Resumable jobs
  name a durable scan/checkpoint revision; Scans resolves its current manual
  session or opted-in recurring custodian and commits progress with evidence.

  Legacy one-snapshot jobs retain their initiating session/service revision.
  Oban uniqueness coalesces identical arguments across nodes; database locks
  and checkpoint revisions remain the correctness boundary.
  """
  use Oban.Worker,
    queue: :efficiency,
    max_attempts: 2,
    unique: [
      period: 120,
      fields: [:worker, :args],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ixway.{Commands, Efficiency}
  alias Ixway.Efficiency.{Method, Scans}

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"scan_id" => id, "page_revision" => revision}}),
    do: Scans.perform(id, revision)

  def perform(%Oban.Job{args: args}) do
    with caller when not is_nil(caller) <- Commands.actor_scope(args),
         {:ok, opts} <- options(args),
         {:ok, _run} <- Efficiency.analyze(caller, args["project_id"], opts) do
      :ok
    else
      nil -> {:discard, :forbidden}
      {:error, :forbidden} -> {:discard, :forbidden}
      {:error, reason} -> {:error, reason}
    end
  end

  defp options(args) do
    scalar =
      for key <-
            [:type_id, :request_limit, :position_limit, :metadata_byte_limit, :source] ++
              Enum.flat_map(Method.all(), & &1.option_keys()),
          value = args[Atom.to_string(key)],
          not is_nil(value),
          do: {key, value}

    Enum.reduce_while([:since, :until], {:ok, scalar}, fn key, {:ok, opts} ->
      case timestamp(args[Atom.to_string(key)]) do
        {:ok, nil} ->
          {:cont, {:ok, opts}}

        {:ok, at} ->
          {:cont, {:ok, [{key, at} | opts]}}

        _ ->
          {:halt, {:error, :invalid_detector_config}}
      end
    end)
  end

  defp timestamp(nil), do: {:ok, nil}

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, :invalid_detector_config}
    end
  end

  defp timestamp(_), do: {:error, :invalid_detector_config}
end
