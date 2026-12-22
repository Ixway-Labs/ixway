defmodule IxwayWeb.ComponentAccessTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Commands}
  alias Ixway.Accounts.{Scope, UserToken}
  alias IxwayWeb.{ComponentAccess, SystemOneComponent}

  test "external effects start only after the privileged command commits" do
    caller = user_fixture(%{role: "owner"}) |> Scope.for_user()
    owner = self()

    assert {:noreply, _} =
             ComponentAccess.event(
               SystemOneComponent,
               "probe_judge",
               socket(caller),
               fn current ->
                 assert Repo.in_transaction?()

                 ComponentAccess.after_commit(current, fn committed ->
                   send(owner, {:external_effect, Repo.in_transaction?()})
                   {:noreply, committed}
                 end)
               end
             )

    assert_receive {:external_effect, false}
  end

  test "rollback discards an external task launch" do
    caller = user_fixture(%{role: "owner"}) |> Scope.for_user()

    assert {:noreply, result} =
             ComponentAccess.event(
               SystemOneComponent,
               "probe_judge",
               socket(caller),
               fn current ->
                 assert {:error, :forced} = Repo.transact(fn -> {:error, :forced} end)

                 ComponentAccess.after_commit(current, fn _ ->
                   flunk("external task started before a durable command")
                 end)
               end
             )

    assert result.assigns.flash["error"] =~ "current permissions"
  end

  test "rollback cannot run a success reload that starts external work in another command" do
    caller = user_fixture(%{role: "owner"}) |> Scope.for_user()
    owner = self()

    assert {:noreply, result} =
             ComponentAccess.event(
               SystemOneComponent,
               "probe_judge",
               socket(caller),
               fn current ->
                 assert {:error, :forced} = Repo.transact(fn -> {:error, :forced} end)

                 ComponentAccess.after_command(current, fn reloaded ->
                   send(owner, :rolled_back_success_reload)

                   ComponentAccess.after_commit(reloaded, fn committed ->
                     send(owner, :rolled_back_external_effect)
                     {:noreply, committed}
                   end)
                 end)
               end
             )

    assert result.assigns.flash["error"] =~ "current permissions"
    refute_receive :rolled_back_success_reload
    refute_receive :rolled_back_external_effect
  end

  test "revocation published at commit prevents external work from launching" do
    user = user_fixture(%{role: "owner"})
    caller = Scope.for_user(user)

    assert {:noreply, result} =
             ComponentAccess.event(
               SystemOneComponent,
               "probe_judge",
               socket(caller),
               fn current ->
                 Commands.after_commit(fn ->
                   Repo.update!(Ecto.Changeset.change(user, status: "suspended"))
                 end)

                 ComponentAccess.after_commit(current, fn _ ->
                   flunk("revoked task was launched")
                 end)
               end
             )

    assert result.assigns.flash["error"] =~ "current permissions"
  end

  for marker <- [:after_commit, :after_command] do
    @marker marker
    test "rollback validation reload cannot return a #{@marker} chain" do
      caller = user_fixture(%{role: "owner"}) |> Scope.for_user()
      owner = self()

      assert {:noreply, result} =
               ComponentAccess.event(
                 SystemOneComponent,
                 "probe_judge",
                 socket(caller),
                 fn current ->
                   assert {:error, :forced} = Repo.transact(fn -> {:error, :forced} end)

                   ComponentAccess.after_validation(current, fn reloaded ->
                     send(owner, :validation_reload)

                     apply(ComponentAccess, @marker, [
                       reloaded,
                       fn committed ->
                         send(owner, :validation_external_effect)
                         {:noreply, committed}
                       end
                     ])
                   end)
                 end
               )

      assert_receive :validation_reload
      assert result.assigns.flash["error"] =~ "current permissions"
      refute_receive :validation_external_effect
    end
  end

  test "a validation reload rechecks current authority after rollback" do
    user = user_fixture(%{role: "owner"})
    caller = Scope.for_user(user)

    assert {:noreply, result} =
             ComponentAccess.event(
               SystemOneComponent,
               "probe_judge",
               socket(caller),
               fn current ->
                 Commands.after_response(fn ->
                   Repo.update!(Ecto.Changeset.change(user, status: "suspended"))
                 end)

                 assert {:error, :forced} = Repo.transact(fn -> {:error, :forced} end)

                 ComponentAccess.after_validation(current, fn _ ->
                   flunk("revoked validation callback reloaded sensitive state")
                 end)
               end
             )

    assert result.assigns.flash["error"] =~ "current permissions"
  end

  for change <- [:suspended, :logout, :expired, :expired_mfa] do
    @change change
    test "delayed task rechecks its initiating session after #{change}" do
      user = user_fixture(%{role: "owner"})
      actor = Commands.actor(Scope.for_user(user))
      revoke(user, @change)

      assert {:error, :authority_revoked} =
               ComponentAccess.run_async(actor, :operator_manage, fn ->
                 flunk("stale task performed external I/O")
               end)

      refute Access.allowed?(Commands.actor_scope(actor), :operator_manage)
    end
  end

  defp revoke(user, :suspended),
    do: Repo.update!(Ecto.Changeset.change(user, status: "suspended"))

  defp revoke(user, :logout), do: Repo.delete!(Repo.get!(UserToken, user.auth_session_id))

  defp revoke(user, :expired),
    do:
      Repo.update!(
        Ecto.Changeset.change(Repo.get!(UserToken, user.auth_session_id),
          expires_at: DateTime.add(DateTime.utc_now(:second), -1, :second)
        )
      )

  defp revoke(user, :expired_mfa),
    do:
      Repo.update!(
        Ecto.Changeset.change(Repo.get!(UserToken, user.auth_session_id),
          mfa_verified_at: DateTime.add(DateTime.utc_now(:second), -7201)
        )
      )

  defp socket(caller),
    do: %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, current_scope: caller, flash: %{}},
      private: %{live_temp: %{}}
    }
end
