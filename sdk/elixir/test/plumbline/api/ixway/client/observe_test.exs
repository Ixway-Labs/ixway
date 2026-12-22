defmodule Plumbline.Api.Ixway.Client.ObserveTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Observe do
    @type span_kind() ::
            :workflow | :agent | :model | :tool | :retrieval | :guardrail | :approval | :custom
    @spec current_trace_id() :: {:ok, String.t()} | {:error, :no_active_span}
    @spec flush() :: :ok | {:error, term()} | :timeout
    @function model_headers: 1
    @spec model_headers(String.t(), keyword()) :: %{required(String.t()) => String.t()}
    @spec record_gateway_response(Req.Response.t() | map() | [{term(), term()}]) :: :ok | :missing
    @function with_span: 3
    @spec with_span(span_kind(), String.t(), (-> result), keyword()) :: result when result: term()
    @function workflow: 3
    @spec workflow(String.t(), String.t(), (-> result), keyword()) :: result when result: term()
  end
end
