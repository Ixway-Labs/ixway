defmodule Ixway.IntelStubSidecar do
  @moduledoc """
  A stub `Ixway.Intel.Sidecar` consumer: exercises the sidecar seam in tests
  while proving the repo runs fully without one (nothing configures this
  module outside the tests that ask for it).

  Parks received payloads in the calling process; `Process.put/2` under
  `:intel_stub_sidecar_result` makes `contribute/1` fail or raise on demand.
  """

  @behaviour Ixway.Intel.Sidecar

  @impl Ixway.Intel.Sidecar
  def contribute(payloads) do
    Process.put(:intel_stub_sidecar_seen, seen() ++ payloads)

    case Process.get(:intel_stub_sidecar_result, :ok) do
      :raise -> raise "sidecar exploded"
      other -> other
    end
  end

  @impl Ixway.Intel.Sidecar
  def efficacy(_payload) do
    Process.get(:intel_stub_sidecar_efficacy, {:ok, 0.5})
  end

  @doc "Every payload contributed from the calling process, in order."
  @spec seen() :: [Ixway.Intel.Sidecar.payload()]
  def seen, do: Process.get(:intel_stub_sidecar_seen, [])

  @doc "Clears the per-process record."
  @spec reset() :: :ok
  def reset do
    Process.delete(:intel_stub_sidecar_seen)
    Process.delete(:intel_stub_sidecar_result)
    Process.delete(:intel_stub_sidecar_efficacy)
    :ok
  end
end
