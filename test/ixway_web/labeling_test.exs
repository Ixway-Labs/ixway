defmodule IxwayWeb.LabelingTest do
  @moduledoc """
  `IxwayWeb.Labeling`: the one answer every page gives when a label or an
  analysis is missing.

  Two properties are the point. A notice never hands the reader a shell
  command or an environment variable as its step — the step is a link to the
  control in Settings that changes the state. And the links land: an anchor
  that no longer exists on the settings page would send every "turn labeling
  on" click to the top of the wrong section, so the anchors are asserted
  against the rendered page rather than trusted.

  Async false: labeling resolves its backend and call policy from
  application config.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias Ixway.AccountsFixtures
  alias Ixway.Observe.Extract
  alias IxwayWeb.{AccessPolicy, Labeling}

  setup do
    original = Application.get_env(:ixway, Extract)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  @topics [
    :turns_pending,
    :calls_pending,
    :outputs_pending,
    :analysis_pending,
    {:session, :live},
    {:session, :pending},
    {:session, :off},
    {:session, :no_labeled_turns}
  ]

  describe "state/0" do
    test "is off without a backend and on with one" do
      Application.delete_env(:ixway, Extract)
      assert Labeling.state() == :off

      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
      assert Labeling.state() == :on
    end
  end

  describe "message/2" do
    test "labeling off outranks every labeling topic, and steps to the backend setting" do
      for topic <- @topics -- [:analysis_pending] do
        message = Labeling.message(topic, :off)

        assert message.text =~ "Labeling is off", "#{inspect(topic)} did not say labeling is off"
        assert message.step.href == Labeling.setting_path(:backend)
      end
    end

    test "analysis is not labeling, so its step does not depend on the switch" do
      assert Labeling.message(:analysis_pending, :off) == Labeling.message(:analysis_pending, :on)

      assert Labeling.message(:analysis_pending, :on).step.href ==
               Labeling.operation_path(:reingest)
    end

    test "no primary text or step names a command, an env var, or a citation" do
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)

      for topic <- @topics, state <- [:on, :off] do
        %{text: text, step: step} = Labeling.message(topic, state)
        primary = Enum.join([text, step && step.label], " ")

        refute primary =~ "mix ", "#{inspect({topic, state})}: #{primary}"
        refute primary =~ "IXWAY_", "#{inspect({topic, state})}: #{primary}"
        refute primary =~ "`", "#{inspect({topic, state})}: #{primary}"
        refute primary =~ ~r/ADR|§/, "#{inspect({topic, state})}: #{primary}"
      end
    end

    test "a session with its tier off steps to the session-summary permission" do
      message = Labeling.message({:session, :off}, :on)

      assert message.text =~ "separate permission"
      assert message.step.href == Labeling.setting_path(:session_tier)
    end

    test "tool-call coverage reads the configured policy rather than assuming one" do
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
      all = Labeling.message(:calls_pending, :on)
      assert all.text =~ "Every eligible call"
      assert all.step.href == Labeling.operation_path(:extract)

      Application.put_env(:ixway, Extract,
        backend: Ixway.ExtractStubBackend,
        call_policy: "sampled"
      )

      sampled = Labeling.message(:calls_pending, :on)
      assert sampled.text =~ "set to sample"
      assert sampled.step.href == Labeling.setting_path(:call_policy)
    end

    test "a repair with no control yet is an operator note, never the step" do
      message = Labeling.message(:outputs_pending, :on)

      assert message.step == nil
      assert message.operator.command =~ "relink-outputs"
      refute message.text =~ "mix "
    end
  end

  describe "notice/1" do
    test "renders the sentence, the step as a link, and the operator note collapsed" do
      html =
        render_component(&Labeling.notice/1,
          reader: nil,
          id: "note",
          topic: :outputs_pending,
          state: :on,
          lead: "Nothing here."
        )

      document = LazyHTML.from_fragment(html)

      assert document |> LazyHTML.query("#note-lead") |> LazyHTML.text() =~ "Nothing here."
      assert document |> LazyHTML.query("#note-text") |> LazyHTML.text() =~ "No work product"
      assert document |> LazyHTML.query("details#note-operator code") |> LazyHTML.text() =~ "mix"
      assert LazyHTML.query(document, "#note-step") |> Enum.count() == 0

      off =
        render_component(&Labeling.notice/1,
          reader: nil,
          id: "off",
          topic: :turns_pending,
          state: :off
        )

      assert off
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s(a#off-step[href="#{Labeling.setting_path(:backend)}"]))
             |> Enum.count() == 1
    end

    test "is a status chip with the explanation behind an (i), not an alert" do
      off =
        render_component(&Labeling.notice/1,
          reader: nil,
          id: "off",
          topic: :turns_pending,
          state: :off
        )
        |> LazyHTML.from_fragment()

      assert off |> LazyHTML.query("#off-chip") |> LazyHTML.text() == "Labeling off"
      # The next step is something to act on, so it stays beside the chip.
      assert off |> LazyHTML.query("a#off-step") |> Enum.count() == 1
      assert off |> LazyHTML.query(".ix-info #off-step") |> Enum.count() == 0
      assert LazyHTML.query(off, ".alert") |> Enum.count() == 0
      assert off |> LazyHTML.query(".ix-info #off-text") |> Enum.count() == 1

      pct =
        render_component(&Labeling.notice/1,
          reader: nil,
          id: "pct",
          topic: :turns_pending,
          state: :on,
          coverage: 0.62
        )
        |> LazyHTML.from_fragment()

      assert pct |> LazyHTML.query("#pct-chip") |> LazyHTML.text() == "Labeling 62.0%"
    end
  end

  # The next step links only where its Configure page opens for the
  # reader; otherwise it is plain text, so no one is sent to a refusal.
  describe "notice/1 for a reader" do
    defp step(reader) do
      render_component(&Labeling.notice/1,
        reader: reader,
        id: "off",
        topic: :turns_pending,
        state: :off
      )
      |> LazyHTML.from_fragment()
    end

    test "a member Configure refuses gets the step as text, not a link" do
      member = AccountsFixtures.user_fixture(%{role: "member"})
      reader = AccessPolicy.link_admission(Scope.for_user(member))
      html = step(reader)

      assert html |> LazyHTML.query("a#off-step") |> Enum.count() == 0
      assert html |> LazyHTML.query("span#off-step") |> LazyHTML.text() =~ "Turn on labeling"
    end

    test "a reader who may change Intelligence settings gets the link" do
      owner = AccountsFixtures.user_fixture(%{role: "owner"})
      reader = AccessPolicy.link_admission(Scope.for_user(owner))

      assert step(reader)
             |> LazyHTML.query(~s(a#off-step[href="#{Labeling.setting_path(:backend)}"]))
             |> Enum.count() == 1
    end
  end

  describe "the links land" do
    setup :register_and_log_in_user

    test "every setting a notice links to is on the Intelligence tab the link opens", %{
      conn: conn
    } do
      for setting <- [:backend, :session_tier, :call_policy] do
        [path, anchor] = setting |> Labeling.setting_path() |> String.split("#")
        assert String.starts_with?(path, "/configure/intelligence")
        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, "##{anchor}"), "no ##{anchor} on #{path}"
      end
    end

    test "every operation a notice links to is a card on the operations section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=operations")

      for operation <- [:extract, :reingest] do
        "/configure/instance?tab=operations#" <> anchor = Labeling.operation_path(operation)

        assert has_element?(view, "##{anchor}"),
               "no ##{anchor} on /configure/instance?tab=operations"
      end
    end
  end
end
