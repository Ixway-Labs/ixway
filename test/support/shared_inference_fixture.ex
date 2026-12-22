defmodule Ixway.SharedRuntime.InferenceFixture do
  @moduledoc false
  @behaviour Ixway.SharedRuntime.Adapter
  alias Ixway.SharedRuntime.{Context, InferenceService, KeyAuthority, TestAdapter}

  @impl true
  defdelegate contract_version(), to: TestAdapter
  @impl true
  def validate(%Context{purpose: :managed_key_eligibility} = ctx) do
    if :ets.member(__MODULE__, {:withdrawn, Context.scope_key(ctx)}),
      do: {:error, :unauthenticated},
      else: TestAdapter.validate(ctx)
  end

  def validate(context), do: TestAdapter.validate(context)
  @impl true
  defdelegate sql_credential(context, access), to: TestAdapter

  @impl true
  def resolve(%Plug.Conn{} = conn, :gateway_inference),
    do: lookup({Plug.Conn.get_peer_data(conn).ssl_cert, conn.host})

  def resolve(%Plug.Conn{} = conn, purpose)
      when purpose in [:capabilities_read, :usage_receipt_read, :usage_receipt_acknowledge],
      do: lookup({Plug.Conn.get_peer_data(conn).ssl_cert, conn.host, purpose})

  def resolve({:accepted_request, ctx, _admission, _id}, purpose),
    do: lookup({Context.scope_key(ctx), purpose})

  def resolve({:managed_key_eligibility, ctx, id, member}, :managed_key_eligibility),
    do: lookup({Context.scope_key(ctx), id, member})

  def resolve({:provider_credential, ctx, route, origin, ref}, :provider_credential),
    do: lookup({Context.scope_key(ctx), route, origin, ref})

  def resolve(_, _), do: {:error, :unauthenticated}

  @impl true
  def provider_credential(proof, route, ref),
    do: lookup({Context.scope_key(proof), route, ref, :bearer})

  defp lookup(key) do
    case :ets.lookup(__MODULE__, key) do
      [{^key, value}] -> {:ok, value}
      _ -> {:error, :unauthenticated}
    end
  end

  def start(opts, entries) do
    # Owned by the supervisor of this replica's fixture, independent of RPC callers.
    {:ok, owner} =
      Agent.start(
        fn ->
          :ets.new(__MODULE__, [:set, :named_table, :protected])
          :ets.insert(__MODULE__, entries)
        end,
        name: __MODULE__
      )

    {:ok, service} = InferenceService.start_link(opts)
    Process.unlink(service)

    {_, socket, _, [Bandit]} =
      Enum.find(Supervisor.which_children(service), fn {_, _, _, modules} ->
        modules == [Bandit]
      end)

    {:ok, {_, port}} = ThousandIsland.listener_info(socket)
    {service, owner, port}
  end

  def install(ctx) do
    Agent.update(__MODULE__, fn state ->
      :ets.insert(__MODULE__, {{Context.scope_key(ctx), ctx.purpose}, ctx})
      state
    end)
  end

  def withdraw(ctx) do
    Agent.update(__MODULE__, fn state ->
      :ets.insert(__MODULE__, {{:withdrawn, Context.scope_key(ctx)}, true})
      state
    end)
  end

  def refresh(ctx), do: KeyAuthority.refresh(ctx)

  defmodule Provider do
    @moduledoc false
    @behaviour Plug
    alias Ixway.Egress.Result
    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, {owner, tag, secret}) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      [authorization] = Plug.Conn.get_req_header(conn, "authorization")
      true = authorization == "Bearer " <> secret
      body = Jason.decode!(raw)
      send(owner, {:upstream, tag, self(), raw})

      case body do
        %{"stream" => true} ->
          conn =
            conn
            |> Plug.Conn.put_resp_content_type("text/event-stream")
            |> Plug.Conn.send_chunked(200)

          {:ok, conn} = Plug.Conn.chunk(conn, "data: " <> Jason.encode!(%{tenant: tag}) <> "\n\n")

          receive do
            :finish ->
              case Plug.Conn.chunk(conn, "data: [DONE]\n\n") do
                {:ok, latest} -> latest
                {:error, _} -> conn
              end
          after
            10_000 -> conn
          end

        %{"messages" => [%{"content" => "meter independently"}]} ->
          metered =
            Jason.encode!(%{tenant: tag, usage: %{prompt_tokens: 7, completion_tokens: 3}})

          now = DateTime.utc_now()

          send(
            owner,
            {:metered_outcome, tag,
             %Result{
               http_status: 200,
               body: metered,
               headers: [],
               completed_at: now,
               upstream_started_at: now,
               first_byte_at: now
             }}
          )

          Process.exit(self(), :kill)

        %{"messages" => [%{"content" => "provider unavailable"}]} ->
          conn
          |> Plug.Conn.put_resp_content_type("text/html")
          |> Plug.Conn.send_resp(503, "Provider maintenance")

        %{"messages" => [%{"content" => "provider rejection"}]} ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(400, ~s({"error":"Provider rejection"}))

        %{"messages" => [%{"content" => "wait"}]} ->
          receive do
            :finish -> Plug.Conn.send_resp(conn, 200, "{}")
          after
            10_000 -> conn
          end

        _ ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{tenant: tag, usage: %{prompt_tokens: 7, completion_tokens: 3}})
          )
      end
    end
  end
end
