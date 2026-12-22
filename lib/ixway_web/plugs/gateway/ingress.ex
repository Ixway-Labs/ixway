defmodule IxwayWeb.Plugs.Gateway.Ingress do
  @moduledoc """
  Identifies a gateway request from its credentials, headers and body.

  A session, trace or agent assertion describes the work. Only the leased
  key authorizes it. A subscription credential lives in the current
  process for the duration of the matched request, outside the connection.
  """

  import Plug.Conn

  alias Ixway.Dialect.Gemini
  alias Ixway.Egress
  alias Ixway.Gateway.ClaudeSubscriptionRelay
  alias Ixway.Gateway.InternalAuth
  alias Ixway.Gateway.Key
  alias Ixway.Gateway.Keys
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Security.Bearer
  alias IxwayWeb.MachineApi

  @subscription_credential {__MODULE__, :subscription_credential}

  @doc "Runs a relay with its credential and restores any enclosing request on exit."
  @spec with_subscription_credential(
          conn :: Plug.Conn.t(),
          credential :: map() | nil,
          run :: (-> result)
        ) :: result
        when result: term()
  def with_subscription_credential(_conn, nil, run) do
    # A nested request must never inherit the outer relay's credential.
    case Process.delete(@subscription_credential) do
      nil ->
        run.()

      previous ->
        try do
          run.()
        after
          Process.put(@subscription_credential, previous)
        end
    end
  end

  def with_subscription_credential(conn, credential, run) do
    path = MachineApi.normalize_path(conn.request_path)

    case MachineApi.claude_subscription_route(conn.method, path) do
      {:claude_subscription, kind} when kind in [:chat, :count_tokens] ->
        # No handle on the conn can resolve this value. Only this module's
        # dispatch and settlement read it, and unmatched routes never stash it.
        current = {credential.wire, Observe.credential_fingerprint(credential.original)}
        previous = Process.put(@subscription_credential, current)

        try do
          run.()
        after
          if previous,
            do: Process.put(@subscription_credential, previous),
            else: Process.delete(@subscription_credential)
        end

      _ ->
        with_subscription_credential(conn, nil, run)
    end
  end

  @doc "Builds the fixed-origin request with the active relay credential."
  @spec subscription_request(
          conn :: Plug.Conn.t(),
          kind :: :chat | :count_tokens,
          model :: String.t(),
          raw_body :: binary(),
          stream? :: boolean()
        ) ::
          {:ok, Egress.Request.t(), RoutingDecision.t()}
          | {:error, :relay_credential | :relay_query}
  def subscription_request(conn, kind, model, raw_body, stream?) do
    {wire, _fingerprint} = subscription_credential()
    ClaudeSubscriptionRelay.request(conn, kind, model, raw_body, stream?, wire)
  end

  @doc "Protects the relay envelope using only the original credential fingerprint."
  @spec protect_subscription(envelope :: Envelope.t()) :: Envelope.t()
  def protect_subscription(envelope) do
    {_wire, fingerprint} = subscription_credential()
    Envelope.protect_subscription(envelope, fingerprint)
  end

  defp subscription_credential, do: Process.get(@subscription_credential, {nil, nil})

  @doc "Resolves the request priority shared by admission, routing and dispatch."
  @spec priority(conn :: Plug.Conn.t()) :: :critical | :interactive | :batch
  def priority(conn), do: economic_priority(first_header(conn, ["x-ixway-priority"]))

  defp economic_priority("critical"), do: :critical
  defp economic_priority("batch"), do: :batch
  defp economic_priority("low"), do: :batch
  defp economic_priority(_priority), do: :interactive

  ## Auth: virtual key from x-ixway-key, x-api-key, or Authorization Bearer —
  ## apiKeyHelper sends two of these at once; check all three.

  @doc "Checks credentials against current local authority, including internal and relay-only requests."
  @spec authenticate(conn :: Plug.Conn.t()) ::
          {:ok, Key.t(), atom(), String.t() | nil} | {:error, atom()}
  def authenticate(%Plug.Conn{private: %{ixway_claude_subscription: true}} = conn) do
    case get_req_header(conn, "x-ixway-key") do
      [token] ->
        case Keys.authenticate(token) do
          {:ok, key} -> {:ok, key, :ixway_header, token}
          {:error, :authority_unavailable} = error -> error
          :error -> {:error, :relay_key_required}
        end

      _ ->
        {:error, :relay_key_required}
    end
  end

  def authenticate(conn) do
    case InternalAuth.authenticate(conn) do
      {:ok, key} -> {:ok, key, :internal, nil}
      {:error, :authority_unavailable} -> {:error, :authority_unavailable}
      :error -> authenticate_virtual_key(conn)
    end
  end

  defp authenticate_virtual_key(conn) do
    candidates =
      get_req_header(conn, "x-ixway-key") ++
        get_req_header(conn, "x-api-key") ++ bearer_tokens(conn) ++ gemini_key_tokens(conn)

    result =
      Enum.find_value(candidates, fn token ->
        case Keys.authenticate(token) do
          {:ok, key} -> {key, auth_mode(conn), token}
          {:error, :authority_unavailable} -> :authority_unavailable
          :error -> nil
        end
      end)

    case {result, candidates} do
      {{key, mode, token}, _candidates} -> {:ok, key, mode, token}
      {:authority_unavailable, _} -> {:error, :authority_unavailable}
      {nil, []} -> {:error, :no_key}
      {nil, _candidates} -> {:error, :unauthorized}
    end
  end

  # A Gemini client presents its key in `x-goog-api-key` or `?key=`
  # (ADR-0294). Read only on Gemini routes, so no other dialect grows a key
  # presentation. The query key is removed from the recorded path and from
  # the forwarded query (`Gemini.forwardable_query/1`).
  defp gemini_key_tokens(%Plug.Conn{private: %{ixway_gemini: %{}}} = conn),
    do: get_req_header(conn, "x-goog-api-key") ++ List.wrap(Gemini.query_key(conn.query_string))

  defp gemini_key_tokens(%Plug.Conn{private: %{ixway_route: {:gemini_models, _}}} = conn),
    do: get_req_header(conn, "x-goog-api-key") ++ List.wrap(Gemini.query_key(conn.query_string))

  defp gemini_key_tokens(_conn), do: []

  defp bearer_tokens(conn) do
    conn |> get_req_header("authorization") |> Bearer.tokens()
  end

  defp auth_mode(conn) do
    cond do
      get_req_header(conn, "x-ixway-key") != [] -> :ixway_header
      get_req_header(conn, "authorization") != [] -> :bearer
      true -> :api_key
    end
  end

  ## Session identity — the tiers: header, body metadata, generated.

  @doc "Resolves session and agent assertions, generating a session ID when none was supplied."
  @spec resolve_session(conn :: Plug.Conn.t(), parsed :: map()) :: map()
  def resolve_session(conn, parsed) do
    # The source distinguishes the tiers rather than flattening them to
    # "client_header". A body assertion and a header assertion are different
    # claims with different reliability, and telling them apart is what makes
    # "how much of our stitching depends on headers?" an answerable question
    # instead of an assumption.
    metadata = metadata_identity(parsed)

    # Codex CLI states its thread id outright, on every turn, in a header —
    # `thread-id`, with `session-id` carrying the same value at the top of a
    # session. That is a stronger claim than anything the Anthropic ingress
    # gets, and it makes ADR-0007's content-first reconstruction unnecessary
    # for Codex rather than merely redundant: there is no prefix break to
    # survive, because the client never stops asserting the identity.
    codex_child = codex_child(conn)
    {session_id, source} = asserted_session(conn, codex_child, metadata)
    {agent_id, parent_agent_id} = asserted_agent(conn, codex_child)

    {asserted_user, asserted_user_source} = asserted_user(conn, parsed)

    base = %{
      agent_id: agent_id,
      parent: parent_agent_id,
      account_uuid: bound(metadata.account_uuid),
      device_id: bound(metadata.device_id),
      asserted_user: asserted_user,
      asserted_user_source: asserted_user_source
    }

    case session_id do
      nil -> Map.merge(base, %{id: Ecto.UUID.generate(), source: "generated"})
      id -> Map.merge(base, %{id: id, source: source})
    end
  end

  defp asserted_session(_conn, %{session: session}, _metadata), do: {session, "client_header"}

  defp asserted_session(conn, nil, metadata) do
    case session_header(conn) do
      nil -> {bound(metadata.session_id), "metadata"}
      header -> {header, "client_header"}
    end
  end

  defp asserted_agent(conn, codex_child) do
    agent = bound(first_header(conn, ["x-claude-code-agent-id", "x-ixway-agent-id"]))

    parent =
      bound(first_header(conn, ["x-claude-code-parent-agent-id", "x-ixway-parent-agent-id"]))

    case codex_child do
      %{agent: child, parent: child_parent} -> {agent || child, parent || child_parent}
      nil -> {agent, parent}
    end
  end

  defp session_header(conn) do
    bound(
      first_header(conn, [
        "x-ixway-session-id",
        "x-claude-code-session-id",
        "thread-id",
        "session-id"
      ])
    )
  end

  # A Codex subagent (`spawn_agent`) runs on a thread of its own and says so:
  # its `thread-id` is the child's, while `session-id` keeps the root's and
  # `x-codex-parent-thread-id` names the thread that spawned it. Read as a
  # plain Codex turn, `thread-id` wins and every child opens a session of its
  # own, which content bridging then folds back into the parent's main loop.
  # So a child joins the root's session under its thread as the agent key,
  # with its parent's thread as the parent key — none when that parent is the
  # root, whose requests carry no agent key, exactly as Claude Code's main
  # loop sends none. An explicit `x-ixway-*` assertion still wins.
  defp codex_child(conn) do
    with nil <- first_header(conn, ["x-ixway-session-id", "x-claude-code-session-id"]),
         parent when is_binary(parent) <- first_header(conn, ["x-codex-parent-thread-id"]),
         session when is_binary(session) <- first_header(conn, ["session-id"]),
         thread when is_binary(thread) and thread != session <- first_header(conn, ["thread-id"]) do
      %{
        session: bound(session),
        agent: bound(thread),
        parent: if(parent == session, do: nil, else: bound(parent))
      }
    else
      _not_a_codex_child -> nil
    end
  end

  # An assertion, never a credential (ADR-0065): auth, budget and rate limits
  # all resolved from the key before this runs, and nothing after it reads the
  # value. The header wins over the body's OpenAI-native `user` because it is
  # addressed to this gateway on purpose, where the body field is whatever the
  # application was already sending its provider; the provenance is recorded
  # beside the value so a reader can tell the two apart.
  defp asserted_user(conn, parsed) do
    header = first_header(conn, ["x-ixway-user"])
    body = string_or_nil(parsed["user"])

    cond do
      header -> {bound(header), "header"}
      body -> {bound(body), "body"}
      true -> {nil, "none"}
    end
  end

  # Client-asserted identity is unbounded on the wire (header values run to
  # kilobytes). It is stored and indexed, so bound it here — an over-long
  # value must not be able to fail the ingest insert, which would serve a
  # request that is never recorded and never billed.
  @max_identity_bytes 255

  defp bound(nil), do: nil

  defp bound(value) when byte_size(value) <= @max_identity_bytes, do: value

  defp bound(value) do
    :telemetry.execute([:ixway, :gateway, :identity_truncated], %{bytes: byte_size(value)}, %{})
    binary_part(value, 0, @max_identity_bytes)
  end

  # `first_header/2` prefers Claude Code's agent id, so its presence says which
  # convention the resolved id follows: there the main loop sends none. A
  # Codex child follows the same convention (`codex_child/1`).
  @doc "Identifies the agent header convention to use when interpreting the session."
  @spec agent_header(conn :: Plug.Conn.t()) :: :claude_code | :ixway
  def agent_header(conn) do
    if first_header(conn, ["x-claude-code-agent-id"]) || codex_child(conn),
      do: :claude_code,
      else: :ixway
  end

  @doc "Returns the first nonempty header value in the given preference order."
  @spec first_header(conn :: Plug.Conn.t(), names :: [String.t()]) :: String.t() | nil
  def first_header(conn, names) do
    Enum.find_value(names, fn name ->
      case get_req_header(conn, name) do
        [value | _] when value != "" -> value
        _ -> nil
      end
    end)
  end

  # Claude Code asserts identity inside `metadata.user_id`, in two
  # shapes: a JSON object carrying `session_id`, and an older underscore-joined
  # string ending `..._session_<uuid>`. Both are read — handling only the
  # second left the fallback dead for exactly the clients that need one.
  #
  # The account and device ids ride in the same JSON object and are taken here
  # or not at all: with raw capture off, the body is gone by the time spend is
  # attributed to a person.
  defp metadata_identity(%{"metadata" => %{"user_id" => user_id}}) when is_binary(user_id) do
    case Jason.decode(user_id) do
      {:ok, %{} = decoded} ->
        %{
          session_id: string_or_nil(decoded["session_id"]),
          account_uuid: string_or_nil(decoded["account_uuid"]),
          device_id: string_or_nil(decoded["device_id"])
        }

      _not_json ->
        %{
          session_id: legacy_metadata_session_id(user_id),
          account_uuid: nil,
          device_id: nil
        }
    end
  end

  # Codex's body-asserted tier. `client_metadata` mirrors the headers above,
  # so this only carries the identity when a proxy in front of us stripped
  # them — but that is exactly the case the tiers exist to distinguish.
  # `x-codex-installation-id` is a per-machine install id, which is the same
  # kind of claim as Claude Code's `device_id`, not an account.
  defp metadata_identity(%{"client_metadata" => %{} = client_metadata}) do
    %{
      session_id: string_or_nil(client_metadata["thread_id"]),
      account_uuid: nil,
      device_id: string_or_nil(client_metadata["x-codex-installation-id"])
    }
  end

  defp metadata_identity(_parsed), do: %{session_id: nil, account_uuid: nil, device_id: nil}

  defp string_or_nil(value) when is_binary(value) and value != "", do: value
  defp string_or_nil(_value), do: nil

  defp legacy_metadata_session_id(user_id) do
    case Regex.run(~r/session_([0-9a-fA-F-]{36})/, user_id) do
      [_, session_id] -> session_id
      nil -> nil
    end
  end
end
