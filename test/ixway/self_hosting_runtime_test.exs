defmodule Ixway.SelfHostingRuntimeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @runtime Path.expand("../../priv/runtime.exs", __DIR__)

  setup %{tmp_dir: directory} do
    previous = System.get_env() |> Map.filter(fn {key, _} -> runtime_variable?(key) end)
    previous_repo = Application.get_env(:ixway, Ixway.Repo)
    clear_environment()
    System.put_env("DATABASE_URL", "ecto://user:synthetic@primary.example.test/ixway")
    System.put_env("SECRET_KEY_BASE", String.duplicate("s", 64))

    root = :public_key.pkix_test_root_cert(~c"Ixway runtime test CA", [])
    ca = Path.join(directory, "ca.pem")
    File.write!(ca, :public_key.pem_encode([{:Certificate, root.cert, :not_encrypted}]))

    on_exit(fn ->
      clear_environment()
      System.put_env(previous)
      Application.put_env(:ixway, Ixway.Repo, previous_repo)
    end)

    %{ca: ca}
  end

  @tag :tmp_dir
  test "private bundled database stays compatible and pool arithmetic includes query connections" do
    config = config()
    assert get_in(config, [:ixway, Ixway.Repo, :ssl]) == false
    assert get_in(config, [:ixway, Ixway.Repo, :pool_size]) == 56
    assert Enum.sum(Keyword.values(get_in(config, [:ixway, Oban, :queues]))) == 40
  end

  @tag :tmp_dir
  test "the feedback relay keeps its default, turns off when empty, and refuses a malformed URL" do
    assert get_in(config(), [:ixway, Ixway.Feedback]) == nil

    System.put_env("IXWAY_FEEDBACK_URL", "")
    assert get_in(config(), [:ixway, Ixway.Feedback, :url]) == nil

    System.put_env("IXWAY_FEEDBACK_URL", "https://relay.example.test/feedback")

    assert get_in(config(), [:ixway, Ixway.Feedback, :url]) ==
             "https://relay.example.test/feedback"

    for url <-
          ~w(ftp://relay.example.test https://user:pass@relay.example.test https://relay.example.test/?k=v relay) do
      System.put_env("IXWAY_FEEDBACK_URL", url)
      assert_raise RuntimeError, ~r/IXWAY_FEEDBACK_URL/, fn -> config() end
    end
  end

  @tag :tmp_dir
  test "a fork's Source link override is an http(s) URL without credentials" do
    assert get_in(config(), [:ixway, Ixway.SourceCode]) == nil

    System.put_env("IXWAY_SOURCE_URL", "")
    assert get_in(config(), [:ixway, Ixway.SourceCode]) == nil

    url = "https://git.example.test/acme/ixway/src/commit/abc123?view=tree"
    System.put_env("IXWAY_SOURCE_URL", url)
    assert get_in(config(), [:ixway, Ixway.SourceCode, :url]) == url

    for bad <- ~w(ftp://git.example.test https://user:pass@git.example.test/x git.example.test/x) do
      System.put_env("IXWAY_SOURCE_URL", bad)
      assert_raise RuntimeError, ~r/IXWAY_SOURCE_URL/, fn -> config() end
    end
  end

  @tag :tmp_dir
  test "unset and legacy log mail select the private operator mailbox" do
    for adapter <- [nil, "log"] do
      if adapter,
        do: System.put_env("MAILER_ADAPTER", adapter),
        else: System.delete_env("MAILER_ADAPTER")

      mailer = get_in(config(), [:ixway, Ixway.Mailer])
      assert mailer[:adapter] == Ixway.Mailer.OperatorMailbox
      refute mailer[:log_full_email]
    end
  end

  @tag :tmp_dir
  test "verified TLS is inherited by QueryRepo without pinning the primary hostname", %{ca: ca} do
    System.put_env("IXWAY_DATABASE_SSL", "true")
    System.put_env("IXWAY_DATABASE_CA_FILE", ca)
    System.put_env("QUERY_DATABASE_URL", "ecto://reader:synthetic@replica.example.test/ixway")
    primary = get_in(config(), [:ixway, Ixway.Repo])
    Application.put_env(:ixway, Ixway.Repo, primary)
    assert primary[:ssl][:verify] == :verify_peer
    assert primary[:ssl][:cacertfile] == String.to_charlist(ca)
    assert is_function(primary[:ssl][:customize_hostname_check][:match_fun], 2)
    refute Keyword.has_key?(primary[:ssl], :server_name_indication)
    assert {:ok, query} = Ixway.QueryRepo.init(:runtime, [])
    assert query[:ssl] == primary[:ssl]
    assert query[:url] =~ "replica.example.test"
    assert query[:pool_size] == 3
    refute Keyword.has_key?(query, :hostname)
  end

  @tag :tmp_dir
  test "transaction pooling takes only tracked startup parameters and requires a query URL" do
    query_url = "ecto://reader:synthetic@pooler.example.test:6432/ixway"
    System.put_env("QUERY_POOL_MODE", "transaction")

    assert_raise ArgumentError, ~r/requires QUERY_DATABASE_URL/, fn ->
      Ixway.QueryRepo.init(:runtime, [])
    end

    System.put_env("QUERY_DATABASE_URL", query_url)
    assert {:ok, pooled} = Ixway.QueryRepo.init(:runtime, [])
    assert pooled[:url] == query_url
    assert pooled[:parameters] == [application_name: "ixway_query"]
    refute Keyword.has_key?(pooled, :port)

    System.put_env("QUERY_POOL_MODE", "direct")
    assert {:ok, direct} = Ixway.QueryRepo.init(:runtime, [])
    assert direct[:parameters][:default_transaction_read_only] == "on"
    assert direct[:parameters][:jit] == "off"

    System.put_env("QUERY_POOL_MODE", "statement")

    assert_raise ArgumentError, ~r/must be direct or transaction/, fn ->
      Ixway.QueryRepo.init(:runtime, [])
    end
  end

  @tag :tmp_dir
  test "TLS refuses missing or invalid CA, ambiguous URL options and malformed switches", %{
    ca: ca
  } do
    System.put_env("IXWAY_DATABASE_SSL", "true")
    assert_raise RuntimeError, ~r/CA_FILE is required/, &config/0
    System.put_env("IXWAY_DATABASE_CA_FILE", ca <> ".missing")
    assert_raise RuntimeError, ~r/readable PEM CA bundle/, &config/0
    File.write!(ca, "not a certificate")
    System.put_env("IXWAY_DATABASE_CA_FILE", ca)
    assert_raise RuntimeError, ~r/readable PEM CA bundle/, &config/0
    System.put_env("IXWAY_DATABASE_SSL", "yes")
    assert_raise RuntimeError, ~r/must be true or false/, &config/0

    System.put_env("IXWAY_DATABASE_SSL", "true")

    for variable <- ["DATABASE_URL", "QUERY_DATABASE_URL"] do
      System.put_env(variable, "ecto://user:synthetic@db.example.test/ixway?ssl=false")
      assert_raise RuntimeError, ~r/hostname and no URL query options/, &config/0
      System.delete_env(variable)
      System.put_env("DATABASE_URL", "ecto://user:synthetic@primary.example.test/ixway")
    end

    System.put_env("DATABASE_URL", "ecto:///ixway")
    assert_raise RuntimeError, ~r/hostname and no URL query options/, &config/0
  end

  @tag :tmp_dir
  test "backend activation retains enabled analysis defaults with independent explicit opt-outs" do
    assert get_in(config(), [:ixway, Ixway.Observe.Extract]) == nil
    System.put_env("IXWAY_EXTRACT_BACKEND", "openai")
    assert analysis()[:session_tier]
    assert analysis()[:ephemeral]
    System.put_env("IXWAY_EXTRACT_SESSIONS", "false")
    refute analysis()[:session_tier]
    assert analysis()[:ephemeral]
    System.delete_env("IXWAY_EXTRACT_SESSIONS")
    System.put_env("IXWAY_EXTRACT_EPHEMERAL", "false")
    assert analysis()[:session_tier]
    refute analysis()[:ephemeral]
    System.put_env("IXWAY_EXTRACT_SESSIONS", "false")
    refute analysis()[:session_tier]
    refute analysis()[:ephemeral]
  end

  describe "public origin" do
    @tag :tmp_dir
    test "IXWAY_PUBLIC_URL sets the scheme, host and port of every generated link" do
      System.put_env("PHX_HOST", "ignored.example.com")
      System.put_env("IXWAY_PUBLIC_URL", "https://ixway.example.com")
      assert endpoint_url() == [host: "ixway.example.com", port: 443, scheme: "https"]

      System.put_env("IXWAY_PUBLIC_URL", "https://ixway.example.com:8443/")
      assert endpoint_url() == [host: "ixway.example.com", port: 8443, scheme: "https"]
    end

    @tag :tmp_dir
    test "unset, PHX_HOST is served as HTTPS on 443 and draws no warning" do
      System.put_env("PHX_HOST", "ixway.example.com")
      url = endpoint_url()
      assert url == [host: "ixway.example.com", port: 443, scheme: "https"]
      assert capture_log(fn -> Ixway.PublicOrigin.warn_if_insecure(url) end) == ""

      System.put_env("IXWAY_PUBLIC_URL", "")
      assert endpoint_url() == url
    end

    @tag :tmp_dir
    test "plain HTTP on loopback keeps its port and draws no warning" do
      for origin <- ["http://localhost:4000", "http://127.0.0.1:4000"] do
        System.put_env("IXWAY_PUBLIC_URL", origin)
        url = endpoint_url()
        assert url == [host: URI.parse(origin).host, port: 4000, scheme: "http"]
        assert Ixway.PublicOrigin.secure?(url)
        assert capture_log(fn -> Ixway.PublicOrigin.warn_if_insecure(url) end) == ""
      end
    end

    @tag :tmp_dir
    test "plain HTTP on any other host is accepted with a boot warning" do
      System.put_env("IXWAY_PUBLIC_URL", "http://192.168.1.20:4000")
      url = endpoint_url()
      assert url == [host: "192.168.1.20", port: 4000, scheme: "http"]
      refute Ixway.PublicOrigin.secure?(url)

      log = capture_log(fn -> Ixway.PublicOrigin.warn_if_insecure(url) end)
      assert log =~ "IXWAY_PUBLIC_URL (http://192.168.1.20:4000) is neither HTTPS nor loopback"
    end

    @tag :tmp_dir
    test "anything but a bare http(s) origin is refused" do
      for origin <- [
            "ixway.example.com",
            "ftp://ixway.example.com",
            "https://ixway.example.com/ixway",
            "https://ixway.example.com/?a=b",
            "https://user:pass@ixway.example.com"
          ] do
        System.put_env("IXWAY_PUBLIC_URL", origin)
        assert_raise RuntimeError, ~r/must be an http:\/\/ or https:\/\/ origin/, &config/0
      end
    end
  end

  defp endpoint_url, do: get_in(config(), [:ixway, IxwayWeb.Endpoint, :url])

  defp analysis, do: get_in(config(), [:ixway, Ixway.Observe.Extract])
  defp config, do: Config.Reader.read!(@runtime, env: :prod, target: :host)

  defp clear_environment do
    System.get_env()
    |> Map.keys()
    |> Enum.filter(&runtime_variable?/1)
    |> Enum.each(&System.delete_env/1)
  end

  defp runtime_variable?(key),
    do:
      String.starts_with?(key, "IXWAY_") or
        key in ~w(DATABASE_URL QUERY_DATABASE_URL QUERY_POOL_MODE QUERY_POOL_SIZE POOL_SIZE SECRET_KEY_BASE MAILER_ADAPTER MAILER_API_KEY PHX_HOST PHX_SERVER PORT DERIVE_CONCURRENCY)
end
