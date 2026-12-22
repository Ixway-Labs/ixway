defmodule Ixway.Batches.Native.Adapter do
  @moduledoc """
  Native provider lifecycle. Submission may checkpoint non-secret upload IDs
  before creating billable work. An ambiguous create must never be retried by
  the worker; polls and cancellation address only an already persisted ID.
  Submission uses the supplied fenced dispatch callback for
  every remote create, including file upload and the subsequent paid batch.
  A refused callback means that request was never dispatched.
  Results carry custom_id, state, HTTP status and native response body.
  """
  @type create_result :: {:ok, map()} | {:error, atom()}
  @callback submit(map(), [map()], ((-> create_result()) -> create_result())) ::
              {:ok, map()} | {:error, atom()}
  @callback poll(map(), map()) :: {:done, [map()]} | {:pending, map()} | {:error, term()}
  @callback cancel(map(), map()) :: {:ok, term()} | {:error, term()}
end
