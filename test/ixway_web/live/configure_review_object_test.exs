defmodule IxwayWeb.ConfigureReviewObjectTest do
  # `IxwayWeb.Configure.Review`'s object changes and typed values: an editor
  # of its own stages through the one save convention, and a refusal is
  # reported exactly as a setting's is. Driven on a socket with a real signed-in
  # scope, through the same checked event the review bar's Save sends.
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts
  alias Ixway.Accounts.Scope
  alias Ixway.Operator.{Setting, Settings, SettingsCache}
  alias Ixway.Repo
  alias IxwayWeb.Configure.{CodexKeyChange, Review}
  alias IxwayWeb.ReviewObjectFixture, as: Fixture

  setup do
    on_exit(fn ->
      SettingsCache.delete("gateway.raw_capture")
      SettingsCache.delete("retention.raw_capture_days")
    end)

    :ok
  end

  defp scope(role) do
    user = user_fixture(%{role: role})
    token = Accounts.generate_user_session_token(user)
    {user, _} = Accounts.get_user_by_session_token(token)
    Scope.for_user(user)
  end

  defp socket(scope, area \\ "data", tab \\ nil) do
    %Phoenix.LiveView.Socket{
      endpoint: IxwayWeb.Endpoint,
      assigns: %{__changed__: %{}, flash: %{}}
    }
    |> Phoenix.Component.assign(area: area, tab: tab, current_scope: scope)
    |> Review.init()
  end

  defp object(name, revision \\ 0, order \\ 10) do
    %{
      key: "test:" <> name,
      object: Fixture,
      payload: %{name: name},
      revision: revision,
      order: order
    }
  end

  # The review bar's Save, as the frame sends it: inside the checked event.
  defp save(socket) do
    {:noreply, socket} =
      IxwayWeb.AccessPolicy.event(IxwayWeb.SettingsLive, "save_draft", %{}, socket, fn _, s ->
        {:noreply, Review.save(s)}
      end)

    socket
  end

  test "an object change is staged, counted and listed in the review" do
    socket = scope("owner") |> socket() |> Review.stage_object(object("alpha"))

    assert Review.staged_count(socket.assigns.drafts, "data", nil) == 1
    refute Repo.get(Setting, Fixture.row_key("alpha"))

    assert [entry] = Review.entries(Review.draft(socket.assigns))
    assert entry.key == "test:alpha"
    assert entry.dom == "test-alpha"
    assert entry.label == "Object alpha"
    assert entry.after == "alpha"
    assert entry.consequences == ["Writes one test row."]

    socket = Review.unstage(socket, "test:alpha")
    assert Review.draft(socket.assigns) == %{}
  end

  test "Save commits object changes with the page's settings, in order" do
    socket =
      scope("owner")
      |> socket()
      |> Review.stage_object(object("alpha"))

    {:ok, socket} = Review.stage_value(socket, "gateway.raw_capture", false, nil)
    socket = save(socket)

    assert Repo.get(Setting, Fixture.row_key("alpha"))
    assert Settings.value!("gateway.raw_capture") == false
    assert Review.draft(socket.assigns) == %{}
    assert socket.assigns.flash["info"] =~ "2 changes saved"
  end

  test "a refused object change is named, saves nothing and keeps the draft" do
    Fixture.put_revision("beta", 1)

    socket =
      scope("owner")
      |> socket()
      |> Review.stage_object(object("alpha", 0, 1))
      |> Review.stage_object(object("beta", 0, 2))

    {:ok, socket} = Review.stage_value(socket, "retention.raw_capture_days", 7, nil)
    socket = save(socket)

    assert {"test:beta", reason} = socket.assigns.review_refusal
    assert reason =~ "changed after you staged it"
    assert socket.assigns.review == :review
    refute Repo.get(Setting, Fixture.row_key("alpha"))
    refute Repo.get(Setting, "retention.raw_capture_days")
    assert map_size(Review.draft(socket.assigns)) == 3
  end

  test "commit re-checks authority: a role that may open the page but not make the change" do
    # Finance opens Pricing, and the fixture's change needs privacy authority.
    socket =
      scope("finance") |> socket("pricing", "prices") |> Review.stage_object(object("gamma"))

    socket = save(socket)

    assert {"test:gamma", reason} = socket.assigns.review_refusal
    assert reason =~ "does not allow"
    refute Repo.get(Setting, Fixture.row_key("gamma"))
  end

  test "a forged ChatGPT key draft rechecks credential authority at Save" do
    change = CodexKeyChange.change("forged-codex-key")

    socket =
      scope("finance") |> socket("pricing", "prices") |> Review.stage_object(change) |> save()

    assert {"codex:new-key", _reason} = socket.assigns.review_refusal
    refute Repo.get_by(Ixway.Gateway.Key, name: "forged-codex-key")
    refute_received {:codex_key_minted, _, _}
  end

  test "a later refused change rolls back key issuance and withholds its token" do
    Fixture.put_revision("codex-refused", 1)

    change =
      CodexKeyChange.change("rolled-back-codex-key") |> Map.put(:order, 1)

    socket =
      scope("owner")
      |> socket()
      |> Review.stage_object(change)
      |> Review.stage_object(object("codex-refused", 0, 2))
      |> save()

    assert {"test:codex-refused", _reason} = socket.assigns.review_refusal
    refute Repo.get_by(Ixway.Gateway.Key, name: "rolled-back-codex-key")
    refute_received {:codex_key_minted, _, _}
  end

  test "stage_value checks the value and the page as a row does" do
    socket = scope("owner") |> socket()

    assert {:error, "That setting is not on this page."} =
             Review.stage_value(socket, "tail.max_events", 300, nil)

    assert {:error, "Not staged: " <> _} =
             Review.stage_value(socket, "retention.raw_capture_days", "soon", nil)

    # The value in force is no change.
    {:ok, socket} =
      Review.stage_value(
        socket,
        "gateway.raw_capture",
        Settings.value!("gateway.raw_capture"),
        nil
      )

    assert Review.draft(socket.assigns) == %{}
  end

  test "an object change is carried through sign-in and restored only for its module" do
    scope = scope("owner")
    socket = scope |> socket() |> Review.stage_object(object("delta"))

    {:ok, path} = Review.return_path(socket)
    token = path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("draft")

    restored = scope |> socket() |> Review.restore(token)

    assert %{"test:delta" => %{object: Fixture, payload: %{name: "delta"}}} =
             Review.draft(restored.assigns)

    # A module that does not declare the behaviour is never restored.
    forged =
      socket
      |> Review.stage_object(%{object("epsilon") | object: Ixway.Repo})

    {:ok, path} = Review.return_path(forged)
    token = path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("draft")
    restored = scope |> socket() |> Review.restore(token)

    assert Map.keys(Review.draft(restored.assigns)) == ["test:delta"]
  end
end
