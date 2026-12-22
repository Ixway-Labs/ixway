defmodule Ixway.Observe.Extract.ManualAuthorityTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts, Automation, Commands, ExtractStubBackend, TreeSnapshot}
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    Digest,
    Eligibility,
    LabeledCall,
    LabeledSession,
    LabeledTurn,
    Labeler,
    Worker
  }

  alias Ixway.Observe.{Session, Sessions}
  alias Ixway.Operator.{Operation, Operations}

  defmodule RevokingBackend do
    @behaviour Ixway.Observe.Extract.Backend
    @impl true
    def id, do: Ixway.ExtractStubBackend.id()

    for kind <- [:turn, :call, :session] do
      @impl true
      def unquote(:"label_#{kind}")(digest) do
        Process.get(:revoke_extract_authority).()
        apply(Ixway.ExtractStubBackend, unquote(:"label_#{kind}"), [digest])
      end
    end
  end

  defmodule RevokingEmbedder do
    @behaviour Ixway.Intel.Embedder
    @impl true
    def embed(texts) do
      Process.get(:revoke_extract_authority).()
      Ixway.IntelStubEmbedder.embed(texts)
    end

    @impl true
    def model_id, do: Ixway.IntelStubEmbedder.model_id()
    @impl true
    def model_revision, do: Ixway.IntelStubEmbedder.model_revision()
  end

  defmodule UndispatchedProvider do
    @behaviour Lemieux.Provider
    @impl true
    def run(state, _request, _emit) do
      send(state.owner, :unexpected_model_dispatch)
      {:error, :unexpected_model_dispatch}
    end
  end

  setup_all do
    %{snapshot: TreeSnapshot.build(store_content: true)}
  end

  setup %{snapshot: snapshot} do
    session_id = TreeSnapshot.restore(snapshot)
    original = Application.get_env(:ixway, Extract)

    Application.put_env(:ixway, Extract,
      backend: ExtractStubBackend,
      session_tier: true,
      call_policy: "all",
      call_min_bytes: 0
    )

    Repo.update_all(from(s in Session, where: s.id == ^session_id),
      set: [
        last_seen_at: DateTime.add(DateTime.utc_now(), -(Sessions.settle_after_seconds() + 60))
      ]
    )

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    %{session_id: session_id}
  end

  for actor <- [:human, :automation], kind <- [:turn, :call, :session] do
    @actor actor
    @kind kind
    test "persisted manual #{@kind} child refuses revoked #{@actor} authority" do
      {scope, revoke} = initiator(@actor)
      child = manual_child(scope, @kind)
      assert child.args["authority"] == Commands.actor(scope)
      assert ExtractStubBackend.calls() == 0
      revoke.()
      refute Access.allowed?(scope, :maintenance_run)
      assert {:cancel, :authority_revoked} = Worker.perform(child)
      assert ExtractStubBackend.calls() == 0
    end

    test "persisted manual #{@kind} child permits current #{@actor} authority" do
      {scope, _revoke} = initiator(@actor)
      child = manual_child(scope, @kind)
      assert :ok = Worker.perform(child)
      assert ExtractStubBackend.calls() == 1
      assert_anchored(child, @kind)
    end

    test "manual #{@kind} retry retains #{@actor} authority rather than becoming automatic" do
      {scope, revoke} = initiator(@actor)
      child = manual_child(scope, @kind)
      Process.put(response_key(@kind), {:error, {:rate_limited, 17}})
      assert {:snooze, 17} = Worker.perform(child)
      assert ExtractStubBackend.calls() == 1
      revoke.()
      Process.delete(response_key(@kind))
      assert {:cancel, :authority_revoked} = Worker.perform(%{child | attempt: child.attempt + 1})
      assert ExtractStubBackend.calls() == 1
    end
  end

  for actor <- [:human, :automation] do
    @actor actor
    test "manual session-call ranking propagates #{@actor} identity to persisted call children",
         %{session_id: id} do
      {scope, revoke} = initiator(@actor)
      authority = Commands.actor(scope)
      assert 1 = Extract.enqueue_all([%{"session_calls_id" => id}], authority)
      [ranking] = children("session_calls_id")
      assert :ok = Worker.perform(ranking)
      calls = children("tool_call_id")
      assert calls != []
      assert Enum.all?(calls, &(&1.args["authority"] == authority))
      [first | _] = calls
      assert :ok = Worker.perform(first)
      assert ExtractStubBackend.calls() == 1
      revoke.()
      assert Enum.all?(calls, &(Worker.perform(&1) == {:cancel, :authority_revoked}))
      assert ExtractStubBackend.calls() == 1
    end
  end

  for kind <- [:turn, :call, :session] do
    @kind kind
    test "accepted manual #{@kind} call settles after its initiating session is revoked" do
      {scope, revoke} = initiator(:human)
      child = manual_child(scope, @kind)
      Process.put(:revoke_extract_authority, revoke)

      Application.put_env(:ixway, Extract,
        backend: RevokingBackend,
        session_tier: true,
        call_policy: "all",
        call_min_bytes: 0
      )

      assert :ok = Worker.perform(child)
      assert ExtractStubBackend.calls() == 1
      refute Access.allowed?(scope, :maintenance_run)
      assert_anchored(child, @kind)
      assert {:cancel, :authority_revoked} = Worker.perform(child)
      assert ExtractStubBackend.calls() == 1
    end
  end

  test "automatic opted-in extraction retains deployment authority after unrelated logout" do
    {scope, revoke} = initiator(:human)
    assert Access.allowed?(scope, :maintenance_run)
    assert Extract.backfill(1) == 1
    [child] = children("turn_id")
    assert child.args["authority"] == %{"authority_actor_type" => "system"}
    revoke.()
    assert :ok = Worker.perform(child)
    assert ExtractStubBackend.calls() == 1
  end

  test "an explicit system maintenance caller remains bound and can dispatch" do
    child = manual_child(Access.deployment_operator(), :turn)
    assert child.args["authority"]["authority_actor_type"] == "system"
    assert :ok = Worker.perform(child)
    assert ExtractStubBackend.calls() == 1
  end

  test "malformed manual binding cannot fall through to automatic deployment authority" do
    [turn | _] = Eligibility.eligible_turn_ids()

    assert {:cancel, :authority_revoked} =
             Worker.perform(%Oban.Job{args: %{"turn_id" => turn, "authority" => %{}}})

    assert {:cancel, :authority_revoked} =
             Worker.perform(%Oban.Job{args: %{"turn_id" => turn, "authority" => nil}})

    assert {:cancel, :authority_revoked} =
             Worker.perform(%Oban.Job{args: %{"turn_id" => turn}})

    assert ExtractStubBackend.calls() == 0
  end

  test "ladder rechecks manual authority after local embedding and before escalation" do
    {scope, revoke} = initiator(:human)
    child = manual_child(scope, :turn)
    original_intel = Application.get_env(:ixway, Ixway.Intel)

    on_exit(fn ->
      if original_intel,
        do: Application.put_env(:ixway, Ixway.Intel, original_intel),
        else: Application.delete_env(:ixway, Ixway.Intel)
    end)

    Application.put_env(:ixway, Ixway.Intel, embedder: RevokingEmbedder)
    Application.put_env(:ixway, Extract, backend: :ladder, escalation: ExtractStubBackend)
    Process.put(:revoke_extract_authority, revoke)
    assert {:cancel, :authority_revoked} = Worker.perform(child)
    refute Access.allowed?(scope, :maintenance_run)
    assert ExtractStubBackend.calls() == 0
  end

  for backend <- [:openai, :anthropic] do
    @backend backend
    test "#{backend} rechecks manual authority at the actual delayed provider dispatch" do
      {scope, revoke} = initiator(:human)
      child = manual_child(scope, :turn)

      backend =
        if @backend == :openai,
          do: Ixway.Observe.Extract.Backend.OpenAI,
          else: Ixway.Observe.Extract.Backend.Anthropic

      Application.put_env(:ixway, Extract,
        backend: @backend,
        base_url: "https://must-not-call.example.test",
        model: "gpt-5",
        provider: {UndispatchedProvider, %{owner: self()}}
      )

      owner = self()
      {:ok, checks} = Agent.start_link(fn -> 0 end)

      authorize = fn ->
        count = Agent.get_and_update(checks, fn count -> {count + 1, count + 1} end)
        # The backend-entry check precedes the provider task. Withdraw the
        # real persisted initiating session when that later task checks again.
        if count > 1 do
          revoke.()
          send(owner, {:model_preflight_revoked_authority, self()})
        end

        case Access.authorize(Commands.actor_scope(child.args["authority"]), :maintenance_run) do
          :ok -> :ok
          _ -> {:error, :authority_revoked}
        end
      end

      {:ok, messages} = Digest.load_turn(child.args["turn_id"])

      assert {:error, :authority_revoked} =
               Labeler.label_turn(backend, %{
                 digest: Digest.build(messages),
                 turn_id: child.args["turn_id"],
                 authorize: authorize
               })

      assert_receive {:model_preflight_revoked_authority, dispatcher}
      refute dispatcher == owner
      refute_receive :unexpected_model_dispatch
      assert ExtractStubBackend.calls() == 0
      Agent.stop(checks)
    end
  end

  defp initiator(:human) do
    scope = Accounts.Scope.for_user(user_fixture())

    {scope,
     fn ->
       Repo.delete_all(from t in Accounts.UserToken, where: t.id == ^scope.auth_session_id)
     end}
  end

  defp initiator(:automation) do
    {:ok, identity, token} =
      Automation.provision(
        "manual-extraction-#{System.unique_integer([:positive])}",
        [:maintenance_run],
        [],
        DateTime.add(DateTime.utc_now(:second), 300),
        global: true
      )

    {Automation.authenticate(token), fn -> Automation.revoke(identity.id, identity.revision) end}
  end

  defp manual_child(scope, kind) do
    if kind == :session do
      for turn <- Eligibility.eligible_turn_ids(),
          do: :ok = Worker.perform(%Oban.Job{args: Extract.automatic_args(%{"turn_id" => turn})})

      # Labeling the turns schedules the session automatically; the child
      # under test is the manual one the operation enqueues.
      assert [%{args: %{"authority" => %{"authority_actor_type" => "system"}}}] =
               children("session_id")

      Repo.delete_all(from j in Oban.Job, where: j.queue == "extract")
    end

    Process.put(:extract_stub_calls, 0)

    {:ok, operation} =
      Operations.request(
        scope,
        "extract",
        %{
          "confirmation" => "extract",
          "limit" => 1,
          "sessions" => kind == :session
        },
        "manual-authority-test"
      )

    assert :ok = Operations.perform(operation.id)
    persisted = Repo.get!(Operation, operation.id)
    assert persisted.status == "succeeded"
    assert persisted.result[count_key(kind)] == 1
    [child] = children(job_key(kind))
    child
  end

  defp children(key),
    do:
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == "Ixway.Observe.Extract.Worker" and
              fragment("jsonb_exists(?, ?)", j.args, ^key)
      )

  defp job_key(:turn), do: "turn_id"
  defp job_key(:call), do: "tool_call_id"
  defp job_key(:session), do: "session_id"
  defp count_key(:turn), do: "turns_enqueued"
  defp count_key(:call), do: "calls_enqueued"
  defp count_key(:session), do: "sessions_enqueued"
  defp response_key(:turn), do: :extract_stub_response
  defp response_key(:call), do: :extract_stub_call_response
  defp response_key(:session), do: :extract_stub_session_response

  defp assert_anchored(child, :turn),
    do: assert(Repo.get_by(LabeledTurn, turn_id: child.args["turn_id"]))

  defp assert_anchored(child, :call),
    do: assert(Repo.get_by(LabeledCall, tool_call_id: child.args["tool_call_id"]))

  defp assert_anchored(child, :session),
    do: assert(Repo.get_by(LabeledSession, session_id: child.args["session_id"]))
end
