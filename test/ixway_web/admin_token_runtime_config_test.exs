defmodule IxwayWeb.AdminTokenRuntimeConfigTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias IxwayWeb.Plugs.AdminAuth

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  setup do
    previous = System.get_env("IXWAY_ADMIN_TOKEN")
    previous_config = Application.fetch_env(:ixway, :admin_api_token)

    on_exit(fn ->
      if previous,
        do: System.put_env("IXWAY_ADMIN_TOKEN", previous),
        else: System.delete_env("IXWAY_ADMIN_TOKEN")

      case previous_config do
        {:ok, value} -> Application.put_env(:ixway, :admin_api_token, value)
        :error -> Application.delete_env(:ixway, :admin_api_token)
      end
    end)
  end

  defp token_config(value) do
    if is_nil(value),
      do: System.delete_env("IXWAY_ADMIN_TOKEN"),
      else: System.put_env("IXWAY_ADMIN_TOKEN", value)

    @runtime
    |> Config.Reader.read!(env: :qualify, target: :host)
    |> Keyword.fetch!(:ixway)
    |> Keyword.fetch!(:admin_api_token)
  end

  test "the placeholder shipped in deploy/ixway.env.example refuses boot" do
    assert_raise RuntimeError, ~r/IXWAY_ADMIN_TOKEN is still the placeholder/, fn ->
      token_config("replace-with-a-long-random-admin-token")
    end
  end

  test "absent, short and real tokens still configure" do
    assert token_config(nil) == nil
    assert token_config("short") == "short"
    real = Base.encode64(:crypto.strong_rand_bytes(32))
    assert token_config(real) == real
  end

  test "a short token warns at boot, a long one does not" do
    Application.put_env(:ixway, :admin_api_token, "short")
    assert capture_log(fn -> AdminAuth.warn_if_weak_token() end) =~ "shorter than 32 bytes"

    Application.put_env(:ixway, :admin_api_token, String.duplicate("a", 32))
    refute capture_log(fn -> AdminAuth.warn_if_weak_token() end) =~ "shorter"

    Application.delete_env(:ixway, :admin_api_token)
    refute capture_log(fn -> AdminAuth.warn_if_weak_token() end) =~ "shorter"
  end
end
