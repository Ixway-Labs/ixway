defmodule Ixway.Execution.Ingest.Pipeline do
  @moduledoc "The separate bounded Broadway lane for application telemetry."

  use Broadway

  require Logger

  alias Broadway.Message
  alias Ixway.Execution.Ingest.{Producer, Progress}
  alias Ixway.Execution.Store
  alias Ixway.Operator.Settings

  @doc "Starts the Broadway pipeline for application telemetry."
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) do
    Broadway.start_link(__MODULE__,
      name: __MODULE__,
      producer: [
        module: {Producer, opts},
        transformer: {Producer, :transform, []},
        concurrency: 1
      ],
      processors: [default: [concurrency: processor_concurrency()]],
      batchers: [default: [concurrency: 1, batch_size: batch_size(), batch_timeout: 100]]
    )
  end

  @impl true
  def handle_message(:default, %Message{} = message, _context),
    do: Message.put_batcher(message, :default)

  @impl true
  def handle_batch(:default, messages, _batch_info, _context) do
    result = persist(messages)
    notify(messages, result)
    Progress.settle(length(messages))

    messages
  end

  @impl true
  def handle_failed(messages, _context) do
    notify(messages, {:error, :persistence_failed})
    Progress.settle(length(messages))
    messages
  end

  defp persist(messages) do
    Store.persist_batch(Enum.map(messages, & &1.data))
    :ok
  rescue
    exception ->
      Logger.error("execution ingest batch failed: #{Exception.message(exception)}")

      :telemetry.execute([:ixway, :execution, :batch], %{count: length(messages)}, %{
        event: :failed
      })

      {:error, :persistence_failed}
  end

  defp notify(messages, result) do
    Enum.each(messages, fn message ->
      {pid, reference} = message.data.reply_to
      send(pid, {:ixway_execution_ingest, reference, result})
    end)
  end

  defp processor_concurrency,
    do: Settings.value!("execution.processor_concurrency")

  defp batch_size, do: Settings.value!("execution.batch_size")
end
