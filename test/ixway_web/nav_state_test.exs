defmodule IxwayWeb.NavStateTest do
  use Ixway.DataCase, async: true

  import Ixway.AccountsFixtures
  alias IxwayWeb.{Layouts, NavState}

  setup do
    %{user: user_fixture()}
  end

  test "root mount resolves the automatic sidebar before page parameters can start a read", %{
    user: user
  } do
    {_, probes} = queries(fn -> NavState.on_mount(:default, %{}, %{}, socket(user)) end)
    assert Enum.count(probes, &(&1 == "users")) == 1
    assert Enum.count(probes, &(&1 == "projects")) == 1

    {mode, probes} = queries(fn -> Layouts.prepare_sidebar_mode(user) end)
    assert mode == :all
    assert probes == []
  end

  test "automatic default still selects the switcher for multiple accounts", %{user: user} do
    user_fixture()
    assert {:cont, _} = NavState.on_mount(:default, %{}, %{}, socket(user))
    {mode, probes} = queries(fn -> Layouts.prepare_sidebar_mode(user) end)
    assert mode == :space
    assert probes == []
  end

  test "explicit preferences need no deployment probes", %{user: user} do
    for mode <- ["all", "space"] do
      user = %{user | sidebar_mode: mode}
      {_, probes} = queries(fn -> NavState.on_mount(:default, %{}, %{}, socket(user)) end)
      assert probes == []
      assert Layouts.prepare_sidebar_mode(user) == String.to_existing_atom(mode)
    end
  end

  test "nested views do not probe or warm their own sidebar default", %{user: user} do
    {_, probes} =
      queries(fn ->
        NavState.on_mount(:default, %{}, %{}, %{socket(user) | parent_pid: self()})
      end)

    assert probes == []
    {mode, probes} = queries(fn -> Layouts.prepare_sidebar_mode(user) end)
    assert mode == :all
    assert Enum.count(probes, &(&1 == "users")) == 1
    assert Enum.count(probes, &(&1 == "projects")) == 1
  end

  defp socket(user) do
    Phoenix.Component.assign(
      %Phoenix.LiveView.Socket{
        router: IxwayWeb.Router,
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}
      },
      :current_scope,
      %{user: user}
    )
  end

  defp queries(fun) do
    owner = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == owner, do: send(owner, {:query_source, handler, metadata[:source]})
      end,
      nil
    )

    try do
      {fun.(), drain(handler, [])}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain(handler, sources) do
    receive do
      {:query_source, ^handler, source} -> drain(handler, [source | sources])
    after
      0 -> Enum.reverse(sources)
    end
  end
end
