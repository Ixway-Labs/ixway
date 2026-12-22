defmodule Ixway.EgressGuardTest do
  @moduledoc """
  The egress check a customer-supplied URL passes on a managed installation
  (ADR-0252 decision 4): HTTPS to a public address only, every refused range
  named, and the name resolved again when a connection opens.
  """

  # Installs a resolver in application env.
  use ExUnit.Case, async: false

  alias Ixway.EgressGuard
  alias Ixway.EgressResolverStub

  setup do
    EgressResolverStub.install()
    :ok
  end

  describe "public_address?/1" do
    test "refuses every private, loopback, link-local, metadata and reserved range" do
      refused = [
        # IPv4: this network, private, carrier-grade NAT (Alibaba's metadata
        # address sits in it), loopback, link-local (every cloud's metadata
        # address), IETF protocol assignments (Oracle's metadata), the
        # documentation and benchmark ranges, multicast, reserved, broadcast.
        {0, 0, 0, 0},
        {0, 1, 2, 3},
        {10, 0, 0, 1},
        {10, 255, 255, 255},
        {100, 64, 0, 1},
        {100, 100, 100, 200},
        {100, 127, 255, 255},
        {127, 0, 0, 1},
        {127, 1, 2, 3},
        {169, 254, 169, 254},
        {169, 254, 0, 1},
        {172, 16, 0, 1},
        {172, 31, 255, 255},
        {192, 0, 0, 192},
        {192, 0, 2, 1},
        {192, 88, 99, 1},
        {192, 168, 1, 1},
        {198, 18, 0, 1},
        {198, 19, 255, 255},
        {198, 51, 100, 1},
        {203, 0, 113, 1},
        {224, 0, 0, 1},
        {239, 255, 255, 255},
        {240, 0, 0, 1},
        {255, 255, 255, 255},
        # IPv6: unspecified, loopback, IPv4-mapped and NAT64 forms of a
        # private address, discard, IETF assignments, documentation, 6to4 of
        # a private address, unique local (AWS's IPv6 metadata address sits
        # in it), link-local, site-local, multicast.
        {0, 0, 0, 0, 0, 0, 0, 0},
        {0, 0, 0, 0, 0, 0, 0, 1},
        {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
        {0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE},
        {0x64, 0xFF9B, 0, 0, 0, 0, 0x0A00, 1},
        {0x64, 0xFF9B, 1, 0, 0, 0, 0, 1},
        {0x100, 0, 0, 0, 0, 0, 0, 1},
        {0x2001, 0, 0, 0, 0, 0, 0, 1},
        {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
        {0x2002, 0x0A00, 0x0001, 0, 0, 0, 0, 1},
        {0xFC00, 0, 0, 0, 0, 0, 0, 1},
        {0xFD00, 0xEC2, 0, 0, 0, 0, 0, 0x254},
        {0xFE80, 0, 0, 0, 0, 0, 0, 1},
        {0xFEC0, 0, 0, 0, 0, 0, 0, 1},
        {0xFF02, 0, 0, 0, 0, 0, 0, 1}
      ]

      for address <- refused do
        refute EgressGuard.public_address?(address), "#{:inet.ntoa(address)} passed"
      end
    end

    test "accepts public addresses, including the mapped form of one" do
      for address <- [
            {1, 1, 1, 1},
            {8, 8, 8, 8},
            {100, 63, 255, 255},
            {100, 128, 0, 1},
            {172, 15, 255, 255},
            {172, 32, 0, 1},
            {192, 169, 0, 1},
            {223, 255, 255, 255},
            {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111},
            {0, 0, 0, 0, 0, 0xFFFF, 0x0808, 0x0808},
            {0x2002, 0x0808, 0x0808, 0, 0, 0, 0, 1}
          ] do
        assert EgressGuard.public_address?(address), "#{:inet.ntoa(address)} refused"
      end
    end
  end

  describe "check_url/1, at save time" do
    test "accepts HTTPS to a name that resolves only to public addresses" do
      EgressResolverStub.answer("models.example.com", [
        {8, 8, 4, 4},
        {0x2606, 0x4700, 0, 0, 0, 0, 0, 1}
      ])

      assert :ok = EgressGuard.check_url("https://models.example.com/v1")
      assert :ok = EgressGuard.check_url("https://8.8.8.8:8443")
    end

    test "refuses plain HTTP, other schemes, credentials in the URL and a missing host" do
      EgressResolverStub.answer("models.example.com", [{8, 8, 4, 4}])

      for url <- [
            "http://models.example.com",
            "ftp://models.example.com",
            "file:///etc/passwd",
            "https://user:secret@models.example.com",
            "https:///v1",
            "models.example.com",
            "",
            nil
          ] do
        assert {:error, reason} = EgressGuard.check_url(url), "#{inspect(url)} passed"
        assert is_binary(reason)
      end
    end

    test "refuses a literal address in each refused range" do
      for url <- [
            "https://127.0.0.1",
            "https://10.0.0.8",
            "https://172.20.0.1",
            "https://192.168.0.10",
            "https://169.254.169.254/latest/meta-data",
            "https://100.100.100.200",
            "https://[::1]",
            "https://[fd00:ec2::254]",
            "https://[fe80::1]",
            "https://[::ffff:127.0.0.1]"
          ] do
        assert {:error, _} = EgressGuard.check_url(url), "#{url} passed"
      end
    end

    test "refuses a name that resolves to any private address, or that does not resolve" do
      EgressResolverStub.answer("mixed.example.com", [{8, 8, 8, 8}, {10, 0, 0, 5}])
      EgressResolverStub.answer("metadata.example.com", [{169, 254, 169, 254}])
      EgressResolverStub.answer("v6-local.example.com", [{0xFC00, 0, 0, 0, 0, 0, 0, 1}])

      assert {:error, _} = EgressGuard.check_url("https://mixed.example.com")
      assert {:error, _} = EgressGuard.check_url("https://metadata.example.com")
      assert {:error, _} = EgressGuard.check_url("https://v6-local.example.com")
      assert {:error, _} = EgressGuard.check_url("https://unresolvable.example.com")
    end

    test "refuses localhost names without asking a resolver" do
      EgressResolverStub.answer("localhost", [{8, 8, 8, 8}])
      EgressResolverStub.answer("app.localhost", [{8, 8, 8, 8}])

      assert {:error, _} = EgressGuard.check_url("https://localhost")
      assert {:error, _} = EgressGuard.check_url("https://app.localhost")
    end
  end

  describe "check_url_static/1, with no resolver" do
    test "applies every rule that needs no lookup" do
      assert :ok = EgressGuard.check_url_static("https://never-resolved.example.com")
      assert {:error, _} = EgressGuard.check_url_static("http://never-resolved.example.com")
      assert {:error, _} = EgressGuard.check_url_static("https://10.1.2.3")
      assert {:error, _} = EgressGuard.check_url_static("https://localhost")
    end
  end

  describe "connection_addresses/1, at connection time" do
    test "a name that rebinds after it was saved cannot reach the private address" do
      EgressResolverStub.answer("rebind.example.com", [{8, 8, 8, 8}])
      assert :ok = EgressGuard.check_url("https://rebind.example.com")

      EgressResolverStub.answer("rebind.example.com", [{127, 0, 0, 1}])
      assert {:error, _} = EgressGuard.connection_addresses(~c"rebind.example.com")

      EgressResolverStub.answer("rebind.example.com", [{8, 8, 8, 8}, {169, 254, 169, 254}])
      assert {:error, _} = EgressGuard.connection_addresses(~c"rebind.example.com")
    end

    test "returns the checked IPv4 answers the connection then uses" do
      EgressResolverStub.answer("models.example.com", [{8, 8, 4, 4}, {1, 1, 1, 1}])

      assert {:ok, [{8, 8, 4, 4}, {1, 1, 1, 1}]} =
               EgressGuard.connection_addresses(~c"models.example.com")

      assert {:ok, [{8, 8, 4, 4}]} = EgressGuard.connection_addresses({8, 8, 4, 4})
      assert {:error, _} = EgressGuard.connection_addresses({10, 0, 0, 1})
      assert {:error, _} = EgressGuard.connection_addresses(~c"10.0.0.1")
    end
  end
end
