defmodule Ixway.Operator.TestEnvironmentTest do
  use ExUnit.Case, async: false

  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.Backend.HTTP

  @runtime Path.expand("../../../config/runtime.exs", __DIR__)
  @bootstrap ~w(MIX_TEST_PARTITION PGPORT PORT PHX_SERVER)

  setup do
    previous = System.get_env() |> Map.filter(fn {key, _} -> managed?(key) end)
    extraction = Application.fetch_env(:ixway, Extract)

    on_exit(fn ->
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&managed?/1)
      |> Enum.each(&System.delete_env/1)

      System.put_env(previous)

      case extraction do
        {:ok, value} -> Application.put_env(:ixway, Extract, value)
        :error -> Application.delete_env(:ixway, Extract)
      end
    end)

    :ok
  end

  test "test runtime removes ambient feature settings before resolving the extraction seam" do
    System.put_env(%{
      "IXWAY_EXTRACT_BACKEND" => "self",
      "IXWAY_EXTRACT_MODEL" => "gemma4:31b",
      "IXWAY_EXTRACT_SESSIONS" => "true",
      "IXWAY_SHAPING" => "malformed",
      "IXWAY_FUTURE_FEATURE" => "also-ambient"
    })

    Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)

    assert HTTP.config(:backend) == :self
    Config.Reader.read!(@runtime, env: :test, target: :host)

    assert Enum.filter(Map.keys(System.get_env()), &String.starts_with?(&1, "IXWAY_")) == []
    assert HTTP.config(:backend) == Ixway.ExtractStubBackend
  end

  test "test runtime preserves database partition and server bootstrap variables" do
    bootstrap = %{
      "MIX_TEST_PARTITION" => "runtime-regression",
      "PGPORT" => "5432",
      "PORT" => "4002",
      "PHX_SERVER" => "true"
    }

    System.put_env(bootstrap)
    System.put_env("IXWAY_EXTRACT_BACKEND", "self")
    Config.Reader.read!(@runtime, env: :test, target: :host)

    assert Map.take(System.get_env(), @bootstrap) == bootstrap
    assert System.get_env("IXWAY_EXTRACT_BACKEND") == nil
  end

  defp managed?(key), do: String.starts_with?(key, "IXWAY_") or key in @bootstrap
end
