defmodule IxwayWeb.DisplayAuthorityInvalidationTest do
  use Ixway.DataCase, async: false

  import Ixway.AuthorityFixtures
  import Ixway.OIDCFixtures

  alias Ixway.{Access, ManagedAuthority}
  alias Ixway.Accounts.{IdentityPolicy, UserToken}
  alias Ixway.Query.Scope
  alias IxwayWeb.AccessPolicy

  setup do
    {fixture, user, binding} = external_user_fixture()
    Repo.update!(Ecto.Changeset.change(user, people_read: true, content_read: true))
    {token, user} = external_session_fixture(binding)
    caller = Access.scope(user)

    # Exercise the event boundary directly: a PubSub notification or periodic
    # LiveView refresh must not be what makes a later display event safe.
    sockets =
      for {view, event} <- [
            {IxwayWeb.InsightsLive, "measure"},
            {IxwayWeb.OutputLive.Index, "hide_files"}
          ] do
        socket = %Phoenix.LiveView.Socket{
          view: view,
          assigns: %{
            __changed__: %{},
            current_scope: caller,
            authorization_session: token,
            authorization_read_scope: Scope.for_caller(caller),
            display_events: 0,
            flash: %{}
          }
        }

        assert {:noreply, current} = display_event(socket, event)
        assert current.assigns.display_events == 1
        assert is_nil(current.redirected)
        {current, event}
      end

    %{fixture: fixture, user: user, binding: binding, token: token, sockets: sockets}
  end

  test "display events recheck an expired managed lease", context do
    now = System.system_time(:millisecond)

    publish_fixture(context.fixture, [context.binding], %{
      "revision" => 2,
      "issued_at_ms" => now,
      "expires_at_ms" => now + 6_200
    })

    Process.sleep(1_250)
    refute ManagedAuthority.user?(context.user.id)
    assert_display_denied(context.sockets)
  end

  test "display events recheck managed identity revocation", context do
    ManagedAuthority.revoke(context.user.id)
    assert_display_denied(context.sockets)
  end

  test "display events reject old OIDC policy even if its session row is restored", context do
    stored = Repo.get_by!(UserToken, token: context.token)

    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "expected_revision" => 0,
      "mode" => "required",
      "connection" => "company-a"
    }

    assert {:ok, _} =
             IdentityPolicy.configure(
               directory_assertion(context.fixture, "directory.policy", payload),
               payload
             )

    Repo.insert!(stored)
    assert ManagedAuthority.user?(context.user.id)
    assert_display_denied(context.sockets)
  end

  defp display_event(socket, event) do
    AccessPolicy.event(socket.view, event, %{}, socket, fn _, current ->
      {:noreply,
       Phoenix.Component.assign(current, :display_events, current.assigns.display_events + 1)}
    end)
  end

  defp assert_display_denied(sockets) do
    for {socket, event} <- sockets do
      refute AccessPolicy.event_allowed?(socket.view, event, socket.assigns.current_scope)
      assert {:noreply, refused} = display_event(socket, event)
      assert refused.redirected == {:redirect, %{status: 302, to: "/users/log-in"}}
      assert refused.assigns.display_events == 1
    end
  end
end
