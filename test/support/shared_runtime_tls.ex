defmodule Ixway.SharedRuntime.TestTLS do
  @moduledoc false
  def certificates(dir, host \\ "localhost") do
    certificate = [key: {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}}, digest: :sha256]
    chain = %{root: certificate, intermediates: [], peer: certificate}

    names =
      {:Extension, {2, 5, 29, 17}, false,
       [{:dNSName, String.to_charlist(host)}, {:iPAddress, <<127, 0, 0, 1>>}]}

    config = %{
      server_chain: %{chain | peer: Keyword.put(certificate, :extensions, [names])},
      client_chain: chain
    }

    %{server_config: server, client_config: a} = :public_key.pkix_test_data(config)
    %{server_config: other, client_config: b} = :public_key.pkix_test_data(config)
    %{server_config: management_ca, client_config: manager} = :public_key.pkix_test_data(config)
    b = Keyword.put(b, :cacerts, a[:cacerts])
    manager = Keyword.put(manager, :cacerts, a[:cacerts])
    {kind, der} = server[:key]

    authorities =
      Enum.uniq(server[:cacerts] ++ other[:cacerts] ++ management_ca[:cacerts] ++ a[:cacerts])

    ca = Path.join(dir, "ca.pem")

    File.write!(
      ca,
      :public_key.pem_encode(for der <- authorities, do: {:Certificate, der, :not_encrypted})
    )

    listener = [
      ip: {127, 0, 0, 1},
      port: 0,
      cacertfile: ca,
      certfile: pem(dir, "server", :Certificate, server[:cert]),
      keyfile: pem(dir, "key", kind, der)
    ]

    {listener, %{a: a, b: b, manager: manager}, server[:cert]}
  end

  defp pem(dir, name, kind, bytes) do
    path = Path.join(dir, name <> ".pem")
    File.write!(path, :public_key.pem_encode([{kind, bytes, :not_encrypted}]))
    path
  end
end
