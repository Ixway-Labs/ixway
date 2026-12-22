defmodule Plumbline.Api.Ixway.Client.AnnotationsTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Annotations do
    @struct [
      batch_size: :optional,
      credential: :optional,
      endpoint: :optional,
      error: :optional,
      flush_interval: :optional,
      inflight: :optional,
      max_queue: :optional,
      queue: :optional,
      queue_size: :optional,
      timer: :optional,
      transport: :optional,
      waiters: :optional
    ]
    @opaque t: 0
    @type payload_error() ::
            {atom(), :invalid | :required | :too_large | :unknown} | :no_active_span
    @type server() :: GenServer.server()
    @spec artifact_payload(keyword()) :: {:ok, map()} | {:error, payload_error()}
    @function child_spec: 1
    @function close: 1
    @spec close(server(), timeout()) :: :ok | {:error, term()}
    @spec feedback_payload(keyword()) :: {:ok, map()} | {:error, payload_error()}
    @function flush: 1
    @spec flush(server(), timeout()) :: :ok | {:error, term()}
    @spec outcome_payload(keyword()) :: {:ok, map()} | {:error, payload_error()}
    @spec record_artifact(server(), keyword()) :: :ok | {:error, term()}
    @spec record_feedback(server(), keyword()) :: :ok | {:error, term()}
    @spec record_outcome(server(), keyword()) :: :ok | {:error, term()}
    @spec start_link(keyword()) :: GenServer.on_start()
  end
end
