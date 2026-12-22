defmodule Ixway.Gateway.Routing.External.Client.Stub do
  @moduledoc """
  The in-process double the test suite drives — mirrors
  `Ixway.IntelStubSidecar`'s shape exactly: parks every call it received in
  the calling process, and its answer is entirely `Process.put/2`-controlled.
  Never configured outside a test.
  """

  @behaviour Ixway.Gateway.Routing.External.Client

  @impl true
  def decide(input_format, request, opts) do
    Process.put(:routing_external_stub_seen, seen() ++ [{input_format, request, opts}])

    case Process.get(:routing_external_stub_result, {:error, :not_stubbed}) do
      :raise -> raise "external router exploded"
      other -> other
    end
  end

  @doc "Every call this process made, in order, as `{input_format, request, opts}`."
  @spec seen() :: [{atom(), map(), keyword()}]
  def seen, do: Process.get(:routing_external_stub_seen, [])

  @doc "Clears the per-process record."
  @spec reset() :: :ok
  def reset do
    Process.delete(:routing_external_stub_seen)
    Process.delete(:routing_external_stub_result)
    :ok
  end
end
