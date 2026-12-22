defmodule Ixway.ExternalAdvisoryStubClient do
  @moduledoc """
  An `Ixway.Gateway.Routing.External.Client`-shaped test double (`decide/3`)
  for `Ixway.Observe.Routing.External.Advisory` tests. It stands in for the
  real `Ixway.Gateway.Routing.External.Client` and its HTTP implementation
  (ADR-0082).

  `Process.put/2`/`Process.get/2` under the calling process, mirroring
  `Ixway.IntelStubSidecar`. `Advisory` reaches this module by name through
  the injected intent's own strategy opts (`client: __MODULE__`), never
  hardcoded.
  """

  @doc "Seeds decide/3's next return value."
  @spec seed_result(result :: term()) :: :ok
  def seed_result(result) do
    Process.put(:external_advisory_stub_client_result, result)
    :ok
  end

  def decide(input_format, request, opts) do
    Process.put(
      :external_advisory_stub_client_calls,
      calls() ++ [{input_format, request, opts}]
    )

    Process.get(:external_advisory_stub_client_result, {:error, :not_stubbed})
  end

  @doc "Every decide/3 call recorded so far, in order."
  @spec calls() :: [tuple()]
  def calls, do: Process.get(:external_advisory_stub_client_calls, [])
end
