defmodule IxwayWeb.ProdForceSSLTest do
  @moduledoc """
  The production `force_ssl` options must let an orchestrator's health probe
  through.

  Kubernetes probes the pod over plain HTTP at its own address, which no host
  exclusion can name. Redirected to `https://`, a kubelet probe does not
  follow and reports success, so `/readyz` is never actually read
  (`Probe terminated redirects`). `force_ssl` is compile-time and prod-only,
  so this reads the shipped `config/prod.exs` and runs its options through
  `Plug.SSL`.
  """

  use ExUnit.Case, async: true

  import Plug.Test

  @force_ssl "config/prod.exs"
             |> Config.Reader.read!(env: :prod, target: :host)
             |> get_in([:ixway, IxwayWeb.Endpoint, :force_ssl])

  defp probe(path) do
    :get
    |> conn("http://10.42.7.98:4000" <> path)
    |> Plug.SSL.call(Plug.SSL.init(@force_ssl))
  end

  test "health probes at a pod address are answered, not redirected" do
    for path <- ["/healthz", "/readyz"] do
      conn = probe(path)
      refute conn.halted, "#{path} was redirected to #{inspect(conn.resp_headers)}"
    end
  end

  test "everything else on plain HTTP is still sent to https" do
    for path <- ["/", "/v1/messages", "/users/log-in"] do
      conn = probe(path)
      assert conn.halted
      assert conn.status in [301, 307]
    end
  end
end
