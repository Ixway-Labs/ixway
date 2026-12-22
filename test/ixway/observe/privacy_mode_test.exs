defmodule Ixway.Observe.PrivacyModeTest do
  @moduledoc """
  Privacy mode (ADR-0280): a key, or every key in a project, stores no
  bodies and is never labeled, while what holds no prompt text is still
  recorded.

  Async false: the extraction config is application env, and the key cache
  is global.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Execution
  alias Ixway.Gateway.{Key, KeyCache, Keys}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Progress, RequestRecord, Settlement, Writer}
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Eligibility, Ephemeral, LabeledCall, LabeledRequest, Worker}
  alias Ixway.SessionFixture
  alias Ixway.TreeCorpus

  setup do
    on_exit(&Observe.sync/0)

    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    extract = Application.get_env(:ixway, Extract)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, gateway)

      if extract,
        do: Application.put_env(:ixway, Extract, extract),
        else: Application.delete_env(:ixway, Extract)
    end)

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, true))
    Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
    :ok
  end

  describe "which traffic is private" do
    test "a key's own switch, or its project's, and a project toggle reaches its keys" do
      {:ok, _key, own} = Keys.create_key(%{name: "own-private", privacy_mode: true})
      assert {:ok, key} = Keys.authenticate(own)
      assert Key.private?(key)

      owner = Scope.for_user(user_fixture(%{role: "owner"}))
      slug = "private-#{System.unique_integer([:positive])}"
      {:ok, project} = Execution.create_project(%{slug: slug, name: slug})
      {:ok, _key, member} = Keys.create_key(%{name: "member", project_id: project.id})

      assert {:ok, key} = Keys.authenticate(member)
      refute Key.private?(key)

      {:ok, _} =
        Execution.update_envelope(owner, project.id, %{"privacy_mode" => true}, project.revision)

      KeyCache.await_idle()
      assert {:ok, key} = Keys.authenticate(member)
      assert Key.private?(key)
    end
  end

  describe "storage and in-memory labeling" do
    test "a private key stores no body and offers nothing to label, even with capture on" do
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend, ephemeral: true)

      {:ok, private, _} =
        Keys.create_key(%{name: "private-capture", raw_capture: true, privacy_mode: true})

      {:ok, open, _} = Keys.create_key(%{name: "open-capture", raw_capture: true})

      quiet = Settlement.prepare(envelope("private", 1, private))
      loud = Settlement.prepare(envelope("open", 2, open))

      assert is_nil(quiet.ephemeral_turn)
      # The same exchange shape on an ordinary key is offered, so the nil
      # above is privacy mode's doing.
      assert loud.ephemeral_turn

      for _settlement <- [quiet, loud], do: Progress.accept()
      assert :ok = Writer.commit([quiet, loud])

      captured =
        Repo.all(
          from c in "raw_captures",
            join: r in "gateway_requests",
            on: r.id == c.gateway_request_id,
            select: r.virtual_key_id
        )
        |> Enum.map(&Ecto.UUID.load!/1)

      assert open.id in captured
      refute private.id in captured

      # The ledger row is still written: privacy mode stops content, not
      # accounting.
      assert Repo.exists?(
               from r in "gateway_requests",
                 where: r.virtual_key_id == type(^private.id, :binary_id)
             )
    end
  end

  describe "stored-tier labeling" do
    test "a pending session summary rechecks project privacy" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)

      for turn_id <- Eligibility.eligible_turn_ids() do
        assert :ok =
                 Worker.perform(%Oban.Job{
                   args: Extract.automatic_args(%{"turn_id" => turn_id})
                 })
      end

      job = %Oban.Job{args: Extract.automatic_args(%{"session_id" => session_id})}
      Repo.update_all("projects", set: [privacy_mode: true])
      assert {:cancel, :private} = Worker.perform(job)

      Repo.update_all("projects", set: [privacy_mode: false])
      assert :ok = Worker.perform(job)
    end

    test "pinning a memoized call label rechecks current privacy" do
      TreeCorpus.seed_and_derive()
      {request_id, calls} = corpus_calls()
      assert :ok = Ephemeral.label_calls(Ixway.ExtractStubBackend, calls, request_id)
      assert Repo.exists?(LabeledCall)

      Repo.delete_all(LabeledCall)
      Repo.update_all("virtual_keys", set: [privacy_mode: true])

      assert :ok = Ephemeral.pin_request_calls(request_id)
      refute Repo.exists?(LabeledCall)
    end

    test "an in-memory offer does not label after its key becomes private" do
      TreeCorpus.seed_and_derive()
      {request_id, _calls} = corpus_calls()
      {:ok, turn} = Ephemeral.closed_turn(two_turns())
      before = Ixway.ExtractStubBackend.calls()

      Repo.update_all("virtual_keys", set: [privacy_mode: true])
      assert {:ok, task} = Ephemeral.dispatch(turn, request_id)
      monitor = Process.monitor(task)
      assert_receive {:DOWN, ^monitor, :process, ^task, :normal}

      assert Ixway.ExtractStubBackend.calls() == before
      refute Repo.get_by(LabeledRequest, gateway_request_id: request_id)
    end

    test "a private key's turns leave eligibility, and a queued job cancels" do
      TreeCorpus.seed_and_derive(store_content: true)
      [turn_id | _] = turns = Enum.sort(Eligibility.eligible_turn_ids())

      Repo.update_all("virtual_keys", set: [privacy_mode: true])

      assert Eligibility.eligible_turn_ids() == []
      assert Eligibility.private_turn?(turn_id)

      assert {:cancel, :private} =
               Worker.perform(%Oban.Job{args: Extract.automatic_args(%{"turn_id" => turn_id})})

      Repo.update_all("virtual_keys", set: [privacy_mode: false])
      assert Enum.sort(Eligibility.eligible_turn_ids()) == turns
    end
  end

  defp corpus_calls do
    Enum.find_value(SessionFixture.load(TreeCorpus.name()), fn exchange ->
      case Ephemeral.offered_calls(exchange.request) do
        [] ->
          nil

        calls ->
          request_id =
            Repo.one!(from r in RequestRecord, where: r.chain_seq == ^exchange.seq, select: r.id)

          {request_id, calls}
      end
    end)
  end

  # Two boundaries, so the request closes its first turn and the ephemeral
  # tier has something to offer.
  defp two_turns do
    %{
      "model" => "privacy-model",
      "max_tokens" => 64,
      "system" => "You are a coding agent working in a repository.",
      "tools" => [
        %{
          "name" => "Bash",
          "description" => "Run a shell command.",
          "input_schema" => %{"type" => "object"}
        }
      ],
      "messages" => [
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "fix the login test"}]},
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "Fixed it."}]},
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "now ship it"}]}
      ]
    }
  end

  defp envelope(session_id, n, key) do
    %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.add(DateTime.utc_now(), -n, :second),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      key: key,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: Jason.encode!(two_turns()),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "privacy-model",
      resolved_model: "privacy-model",
      backend_id: "b",
      egress_path: :passthrough
    }
  end
end
