defmodule Mix.Tasks.Ixway.Gen.KeyTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Key

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  test "--privacy-mode issues a private key and says what it costs (ADR-0280)" do
    Mix.Tasks.Ixway.Gen.Key.run(["--name", "regulated", "--privacy-mode"])

    assert Repo.get_by!(Key, name: "regulated").privacy_mode
    assert_received {:mix_shell, :error, ["  WARNING: this token" <> _]}
    assert_received {:mix_shell, :error, [warning]}
    assert warning =~ "privacy mode is on"
    assert warning =~ "Lower insight quality"
  end

  test "a key without the switch is not private" do
    Mix.Tasks.Ixway.Gen.Key.run(["--name", "ordinary"])

    refute Repo.get_by!(Key, name: "ordinary").privacy_mode
  end
end
