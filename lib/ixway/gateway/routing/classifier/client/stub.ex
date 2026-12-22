defmodule Ixway.Gateway.Routing.Classifier.Client.Stub do
  @moduledoc """
  A judge that answers a fixed number after a fixed sleep. Never configured
  outside a test or the bench rig.

  Configured through the **application environment**, not the process
  dictionary — unlike `Ixway.Gateway.Routing.External.Client.Stub`, which only
  ever has to answer an inline call in the caller's own process. This one is
  also called from `Ixway.Observe.Routing.Classifier.Advisory`, an Oban worker
  in a process the test never touches, and from
  `Ixway.Bench.Rig`, which measures a blocking judge's latency across a
  request the harness drives:

      Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier.Client.Stub,
        p_solve: 0.9,
        sleep_ms: 700,
        notify: self()
      )

  `sleep_ms` is what makes `call: :blocking` measurable without a judge:
  ADR-0089 §Context puts LangChain's independent read of an escalation judge
  at roughly 700ms per turn, and a bench lane that stubbed that at zero would
  be pricing the ixway side of a call whose cost is the model.

  Keys:

    * `p_solve` — the number to forecast. Default `0.5`.
    * `crux` — the sentence to return beside it. Default `nil`.
    * `result` — a whole `{:ok, forecast}` or `{:error, reason}` to return
      instead, for the error and timeout paths. Overrides `p_solve`.
    * `sleep_ms` — how long to take. Default `0`.
    * `notify` — a pid sent `{:classifier_stub, ask, opts}` per call, which is
      how a test asserts a call happened *and* what it carried, across
      processes.
  """

  @behaviour Ixway.Gateway.Routing.Classifier.Client

  alias Ixway.Gateway.Routing.Classifier.Ask

  @impl true
  @spec forecast(ask :: Ask.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def forecast(%Ask{} = ask, opts) do
    config = config()

    notify(Keyword.get(config, :notify), ask, opts)
    sleep(Keyword.get(config, :sleep_ms, 0))

    case Keyword.fetch(config, :result) do
      {:ok, result} ->
        result

      :error ->
        {:ok,
         %{p_solve: Keyword.get(config, :p_solve, 0.5) * 1.0, crux: Keyword.get(config, :crux)}}
    end
  end

  @doc "This stub's configuration, `[]` when unset."
  @spec config() :: keyword()
  def config, do: Application.get_env(:ixway, __MODULE__, [])

  @doc "Replaces this stub's configuration wholesale."
  @spec configure(keyword()) :: :ok
  def configure(opts) when is_list(opts), do: Application.put_env(:ixway, __MODULE__, opts)

  @doc "Forgets it, so the next test starts from the defaults."
  @spec reset() :: :ok
  def reset, do: Application.delete_env(:ixway, __MODULE__)

  defp notify(pid, ask, opts) when is_pid(pid), do: send(pid, {:classifier_stub, ask, opts})
  defp notify(_none, _ask, _opts), do: :ok

  defp sleep(ms) when is_integer(ms) and ms > 0, do: Process.sleep(ms)
  defp sleep(_none), do: :ok
end
