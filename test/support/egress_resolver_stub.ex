defmodule Ixway.EgressResolverStub do
  @moduledoc """
  A DNS answer the test controls, for `Ixway.EgressGuard`.

  `answer/2` sets what a name resolves to from now on, so a test can resolve
  a name once to a public address and once to a private one — a rebinding
  answer — without a network. A name with no answer is `:nxdomain`.
  Installed with `install/0`, which restores the real resolver on exit.
  """

  @doc "Resolves `host` to `addresses` (IPv4 and IPv6 tuples) until changed."
  def answer(host, addresses), do: :persistent_term.put({__MODULE__, host}, addresses)

  @doc "Routes `Ixway.EgressGuard`'s lookups here for the rest of the test."
  def install do
    previous = Application.get_env(:ixway, Ixway.EgressGuard)
    Application.put_env(:ixway, Ixway.EgressGuard, resolver: __MODULE__)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Ixway.EgressGuard, previous),
        else: Application.delete_env(:ixway, Ixway.EgressGuard)
    end)
  end

  @doc false
  def getaddrs(host, family) do
    size = if family == :inet, do: 4, else: 8

    case :persistent_term.get({__MODULE__, to_string(host)}, nil) do
      nil ->
        {:error, :nxdomain}

      addresses ->
        case Enum.filter(addresses, &(tuple_size(&1) == size)) do
          [] -> {:error, :nxdomain}
          matching -> {:ok, matching}
        end
    end
  end
end
