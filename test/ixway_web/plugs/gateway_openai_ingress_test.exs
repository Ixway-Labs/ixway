defmodule IxwayWeb.Plugs.GatewayOpenAIIngressTest do
  @moduledoc """
  OpenAI Chat Completions as a *second ingress dialect*, added after the
  Claude Code path precisely so the dialect seam would be proven by a second
  real client rather than asserted.

  What it has to prove: the same routing, auth, budget, settlement and
  counterfactual machinery runs unchanged, while everything the client
  actually sees is OpenAI-shaped — the path, the error envelope, and the
  cache discriminator, which flips because OpenAI's `prompt_tokens`
  *includes* cached tokens where Anthropic's `input_tokens` excludes them.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, RequestRecord, Session}
  alias Ixway.OpenAIStubProvider
  alias IxwayWeb.Plugs.Gateway

  @model "llama-openai-ingress"

  setup do
    on_exit(fn -> Observe.sync() end)

    openai = OpenAIStubProvider.start([])
    anthropic = StubProvider.start(always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "openai-backend",
          dialect: :openai_chat,
          engine: :vllm,
          base_url: openai,
          auth: :none,
          models: [@model],
          priority: 10
        },
        %{
          id: "anthropic-backend",
          dialect: :anthropic,
          engine: :cloud,
          base_url: anthropic,
          auth: :none,
          models: ["claude-only-model"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "oai-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp completions(token, model, opts \\ []) do
    body =
      %{
        "model" => model,
        "messages" => [%{"role" => "user", "content" => "hi"}],
        "stream" => Keyword.get(opts, :stream, false)
      }
      |> Map.merge(Keyword.get(opts, :body, %{}))
      |> Jason.encode!()

    conn =
      Enum.reduce(
        Keyword.get(opts, :headers, []),
        conn(:post, Keyword.get(opts, :path, "/v1/chat/completions"), body),
        fn {name, value}, conn -> put_req_header(conn, name, value) end
      )

    conn =
      case Keyword.get(opts, :session) do
        nil -> conn
        session -> put_req_header(conn, "x-ixway-session-id", session)
      end

    conn
    |> put_req_header("content-type", "application/json")
    |> then(fn c ->
      if token, do: put_req_header(c, "authorization", "Bearer " <> token), else: c
    end)
    |> Gateway.call([])
  end

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  describe "routing" do
    test "serves /v1/chat/completions and the bare form", %{token: token} do
      for path <- ["/chat/completions", "/v1/chat/completions", "/v1/v1/chat/completions"] do
        conn = completions(token, @model, path: path)
        assert conn.status == 200, "expected 200 for #{path}"
        assert Jason.decode!(conn.resp_body)["object"] == "chat.completion"
      end
    end

    test "relays a dialect-matched response byte-exact", %{token: token} do
      # Same iron rule as the Anthropic path: matched dialect means the bytes
      # are the upstream's, not a re-serialization of our parse of them.
      conn = completions(token, @model)

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["id"] == "chatcmpl-stub"
      assert body["choices"] |> hd() |> get_in(["message", "content"]) == "Hello"
    end

    test "streams a dialect-matched response", %{token: token} do
      session = "oai-stream-#{System.unique_integer([:positive])}"
      conn = completions(token, @model, stream: true, session: session)

      assert conn.status == 200
      assert conn.resp_body =~ "chat.completion.chunk"
      assert conn.resp_body =~ "data: [DONE]"

      # The interruption check is keyed on the ingress dialect's terminator.
      # Before it was, every successful OpenAI stream — which ends with
      # `data: [DONE]`, never Anthropic's `message_stop` — settled as
      # interrupted and was priced as waste.
      record = settled(session)
      refute record.interrupted
    end
  end

  describe "errors speak the ingress dialect, not Anthropic" do
    test "an unauthenticated request gets an OpenAI error envelope" do
      conn = completions(nil, @model)

      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)

      # OpenAI nests under "error" with param/code; Anthropic uses a top-level
      # "type":"error". A client of one dialect cannot parse the other.
      assert %{"error" => %{"message" => _, "type" => _, "param" => nil, "code" => nil}} = body
      refute Map.has_key?(body, "type")
    end

    test "a model no backend serves at all is a 404 in the OpenAI envelope", %{token: token} do
      conn = completions(token, "no-such-model-anywhere")

      assert conn.status == 404
      assert %{"error" => %{"type" => "not_found_error"}} = Jason.decode!(conn.resp_body)
      # Not the Anthropic envelope, which has a top-level "type" => "error".
      refute Map.has_key?(Jason.decode!(conn.resp_body), "type")
    end
  end

  # Legacy text completions: same machinery, different
  # wire — the body is a pre-templated `prompt`, so this path is
  # passthrough-only and cross-dialect candidates must be refused, never
  # handed to translation (which would apply a chat template on top of a
  # templated prompt).
  describe "legacy /v1/completions passthrough" do
    defp legacy_completion(token, model, opts \\ []) do
      body =
        Jason.encode!(%{
          "model" => model,
          "prompt" => "<|im_start|>user\nhi<|im_end|>",
          "max_tokens" => 16,
          "stream" => Keyword.get(opts, :stream, false)
        })

      conn = conn(:post, Keyword.get(opts, :path, "/v1/completions"), body)

      conn =
        case Keyword.get(opts, :session) do
          nil -> conn
          session -> put_req_header(conn, "x-ixway-session-id", session)
        end

      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])
    end

    test "serves /v1/completions, the bare form, and the doubled form", %{token: token} do
      for path <- ["/completions", "/v1/completions", "/v1/v1/completions"] do
        conn = legacy_completion(token, @model, path: path)
        assert conn.status == 200, "expected 200 for #{path}"

        body = Jason.decode!(conn.resp_body)
        assert body["object"] == "text_completion"
        # Byte-faithful relay of the upstream's own response.
        assert body["id"] == "cmpl-stub"
        assert body["choices"] |> hd() |> Map.fetch!("text") == "Hello"
      end
    end

    test "settles with usage, dialect, and the passthrough egress path", %{token: token} do
      session = "oai-legacy-#{System.unique_integer([:positive])}"
      assert legacy_completion(token, @model, session: session).status == 200

      row = settled(session)
      # Its own ingress label (ADR-0036): the body states `prompt`, not
      # `messages`, and calling that `openai_chat` made every reader
      # downstream re-derive the distinction from the path string. The egress
      # path is still passthrough — an `openai_chat` backend serves these
      # bytes verbatim — which is the pair the split had to keep true.
      assert row.ingress_dialect == "openai_completions"
      assert row.egress_path == "passthrough"
      assert row.backend_id == "openai-backend"
      assert row.usage["input_tokens"] == 100
      assert row.usage["output_tokens"] == 9
    end

    test "a streamed completion settles complete, not interrupted", %{token: token} do
      # The trap ADR-0036's label split opens: the interruption check is keyed
      # on the ingress dialect, and a new label falling through to the default
      # looks for Anthropic's `message_stop` in an OpenAI stream. Every
      # completed streamed turn would settle `interrupted` and price as waste.
      session = "oai-legacy-stream-#{System.unique_integer([:positive])}"
      assert legacy_completion(token, @model, stream: true, session: session).status == 200

      row = settled(session)
      assert row.ingress_dialect == "openai_completions"
      refute row.interrupted
      assert row.usage["output_tokens"] == 9
    end

    test "refuses translation candidates loudly instead of double-templating", %{token: token} do
      # claude-only-model routes solely to the Anthropic-dialect backend —
      # a chat request would translate; a completions request must not.
      conn = legacy_completion(token, "claude-only-model")

      assert conn.status == 404
      message = Jason.decode!(conn.resp_body)["error"]["message"]
      assert message =~ "passthrough-only"
      assert message =~ "/v1/completions"
    end
  end

  describe "settlement" do
    test "records the ingress dialect and flips the cache discriminator", %{token: token} do
      session = "oai-ingress-#{System.unique_integer([:positive])}"
      assert completions(token, @model, session: session).status == 200

      row = settled(session)

      assert row.ingress_dialect == "openai_chat"
      assert row.egress_path == "passthrough"
      assert row.backend_id == "openai-backend"

      # The whole reason this discriminator exists. OpenAI's
      # prompt_tokens includes the 60 cached tokens; Anthropic's would not.
      assert row.input_includes_cached == true
      assert row.usage["input_tokens"] == 100
      assert row.usage["output_tokens"] == 9
      assert row.usage["cache_read_tokens"] == 60
    end
  end

  describe "harness attribution" do
    # Request headers GitHub Copilot CLI 1.0.117 sent to an OpenAI-compatible
    # providers.json entry (wireApi: completions) when Ixway Connect added
    # `headers: {"x-ixway-harness": "copilot-cli"}`. Its user agent is the
    # generic OpenAI SDK's, so the declaration is the only Copilot signal.
    @copilot_cli_headers [
      {"user-agent", "OpenAI/JS 5.20.1"},
      {"x-stainless-lang", "js"},
      {"x-stainless-package-version", "5.20.1"},
      {"x-interaction-type", "conversation-user"},
      {"x-initiator", "user"}
    ]

    test "a Copilot CLI request is stored as a client-reported copilot_cli session", %{
      token: token
    } do
      session = "copilot-cli-#{System.unique_integer([:positive])}"

      conn =
        completions(token, @model,
          session: session,
          headers: [{"x-ixway-harness", "copilot-cli"} | @copilot_cli_headers]
        )

      assert conn.status == 200
      row = settled(session)

      assert row.capture_provenance["harness"] == %{
               "name" => "copilot_cli",
               "source" => "client_header"
             }

      refute Map.has_key?(row.capture_provenance, "harness_hint")
      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})
      derived = Repo.get!(RequestRecord, row.id)
      stored = Repo.get!(Session, derived.derived_session_id)
      assert {stored.harness, stored.harness_source} == {"copilot_cli", "client_reported"}
    end

    test "without the declaration its generic user agent stays unattributed", %{token: token} do
      session = "copilot-cli-bare-#{System.unique_integer([:positive])}"

      assert completions(token, @model, session: session, headers: @copilot_cli_headers).status ==
               200

      row = settled(session)
      refute Map.has_key?(row.capture_provenance, "harness")
      refute Map.has_key?(row.capture_provenance, "harness_hint")
      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})
      derived = Repo.get!(RequestRecord, row.id)
      stored = Repo.get!(Session, derived.derived_session_id)
      assert {stored.harness, stored.harness_source} == {"other", "unknown"}
    end
  end

  describe "Cline, Roo Code and oh-my-pi attribution" do
    # The user agents each client's pinned OpenAI-compatible SDK sent to a
    # local capture: Roo Code 3.54.0's bundled openai 5.12.2 with its default
    # headers, and Cline 4.1.28's @ai-sdk/openai-compatible 3.0.67.
    @roo_code_headers [
      {"user-agent", "RooCode/3.54.0"},
      {"http-referer", "https://github.com/RooVetGit/Roo-Cline"},
      {"x-title", "Roo Code"}
    ]
    @cline_headers [
      {"user-agent", "ai-sdk-openai-compatible/3.0.67 ai-sdk-provider-utils/5.0.58 node.js/22"}
    ]

    for {client, headers, declared, bare} <- [
          {"Roo Code", @roo_code_headers, "roo-code", {"roo_code", "inferred"}},
          {"Cline", @cline_headers, "cline", {"other", "unknown"}}
        ] do
      @client_headers headers
      @declared declared
      @bare bare

      test "#{client} with its Custom Headers entry is stored as client-reported", %{
        token: token
      } do
        expected = String.replace(@declared, "-", "_")
        stored = derived(token, "declared", [{"x-ixway-harness", @declared} | @client_headers])
        assert {stored.harness, stored.harness_source} == {expected, "client_reported"}
      end

      test "#{client} without the header falls back to its user agent", %{token: token} do
        stored = derived(token, "bare", @client_headers)
        assert {stored.harness, stored.harness_source} == @bare
      end
    end

    # oh-my-pi's transport sets `omp/<version>` on any inference request
    # without an agent of its own (v19.4.0 source; not a local capture).
    @oh_my_pi_headers [{"user-agent", "omp/19.4.0"}]

    test "oh-my-pi with its provider header is stored as client-reported", %{token: token} do
      stored =
        derived(token, "omp-declared", [{"x-ixway-harness", "oh-my-pi"} | @oh_my_pi_headers])

      assert {stored.harness, stored.harness_source} == {"oh_my_pi", "client_reported"}
    end

    test "oh-my-pi without the header falls back to its user agent", %{token: token} do
      stored = derived(token, "omp-bare", @oh_my_pi_headers)
      assert {stored.harness, stored.harness_source} == {"oh_my_pi", "inferred"}
      assert stored.client_version == "19.4.0"
    end

    test "oh-my-pi with a rejected header value is still inferred from its user agent", %{
      token: token
    } do
      # `omp` is the binary's name, not an accepted declaration. The rejected
      # value is recorded as invalid and must not suppress the user agent.
      session = "omp-invalid-#{System.unique_integer([:positive])}"
      headers = [{"x-ixway-harness", "omp"} | @oh_my_pi_headers]
      assert completions(token, @model, session: session, headers: headers).status == 200

      row = settled(session)
      assert row.capture_provenance["harness"] == %{"source" => "invalid_client_header"}

      # The hint carries the release the agent names; a session that derives
      # to oh-my-pi records it as its client version.
      assert row.capture_provenance["harness_hint"] == %{
               "name" => "oh_my_pi",
               "source" => "user_agent",
               "version" => "19.4.0"
             }

      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})
      derived = Repo.get!(RequestRecord, row.id)
      stored = Repo.get!(Session, derived.derived_session_id)
      assert {stored.harness, stored.harness_source} == {"oh_my_pi", "inferred"}
    end

    defp derived(token, label, headers) do
      session = "#{label}-#{System.unique_integer([:positive])}"
      assert completions(token, @model, session: session, headers: headers).status == 200
      row = settled(session)
      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})
      derived = Repo.get!(RequestRecord, row.id)
      Repo.get!(Session, derived.derived_session_id)
    end
  end

  describe "the asserted user (ADR-0065 D2)" do
    # OpenAI's `user` is the only way an OpenAI-dialect client can name a
    # person today, and `x-ixway-user` is the deliberate channel for a proxy
    # or harness in front of us. Both are recorded as *assertions* with
    # their provenance beside them; the header wins when both are present.
    test "the body's top-level `user` string is recorded with body provenance", %{token: token} do
      session = "oai-user-body-#{System.unique_integer([:positive])}"

      assert completions(token, @model, session: session, body: %{"user" => "ann@example.com"}).status ==
               200

      row = settled(session)
      assert row.asserted_user == "ann@example.com"
      assert row.asserted_user_source == "body"
      # Untouched: the Claude Code account is a different claim.
      assert row.account_uuid == nil
    end

    test "an x-ixway-user header is recorded with header provenance", %{token: token} do
      session = "oai-user-header-#{System.unique_integer([:positive])}"

      assert completions(token, @model, session: session, headers: [{"x-ixway-user", "bob"}]).status ==
               200

      row = settled(session)
      assert row.asserted_user == "bob"
      assert row.asserted_user_source == "header"
    end

    test "the header wins over the body when both assert, whichever is longer", %{token: token} do
      session = "oai-user-both-#{System.unique_integer([:positive])}"

      assert completions(token, @model,
               session: session,
               body: %{"user" => "the-body-said-someone-else"},
               headers: [{"x-ixway-user", "bob"}]
             ).status == 200

      row = settled(session)
      assert row.asserted_user == "bob"
      assert row.asserted_user_source == "header"
    end

    test "nothing asserted records none; a non-string `user` is not an assertion", %{
      token: token
    } do
      session = "oai-user-none-#{System.unique_integer([:positive])}"
      assert completions(token, @model, session: session).status == 200
      row = settled(session)
      assert row.asserted_user == nil
      assert row.asserted_user_source == "none"

      session = "oai-user-shape-#{System.unique_integer([:positive])}"

      assert completions(token, @model, session: session, body: %{"user" => %{"id" => "x"}}).status ==
               200

      assert settled(session).asserted_user == nil
    end

    test "an over-long assertion is bounded at the plug, never a failed insert", %{token: token} do
      session = "oai-user-long-#{System.unique_integer([:positive])}"
      long = String.duplicate("u", 4000)

      assert completions(token, @model, session: session, headers: [{"x-ixway-user", long}]).status ==
               200

      row = settled(session)
      assert byte_size(row.asserted_user) == 255
      assert row.asserted_user == String.slice(long, 0, 255)
    end
  end
end
