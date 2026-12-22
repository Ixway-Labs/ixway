defmodule Ixway.Observe.VolatilePrefixReportTest do
  @moduledoc """
  The session report grades a volatile-shaped token by whether the block
  carrying it actually varied across the session's requests.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, RequestRecord, VolatilePrefix}

  @model "volatile-model"

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp settle!(session_id, system_text) do
    body =
      ~s({"model":"#{@model}","system":[{"type":"text","text":"#{system_text}"}],) <>
        ~s("messages":[{"role":"user","content":"hello"}]})

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: @model,
      resolved_model: @model,
      backend_id: "volatile-backend",
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      egress_path: :passthrough,
      request_body: body,
      usage_override: %{"input_tokens" => 50, "output_tokens" => 5}
    })

    Observe.sync()

    Oban.Testing.with_testing_mode(:inline, fn ->
      Repo.all(
        from r in RequestRecord, where: is_nil(r.derived_at), select: type(r.id, Ecto.UUID)
      )
      |> Enum.each(&Derive.enqueue/1)
    end)
  end

  defp derived_session_id do
    Repo.one!(
      from r in RequestRecord,
        where: not is_nil(r.derived_session_id),
        select: r.derived_session_id,
        limit: 1
    )
  end

  test "a system prompt whose UUID changes between turns is a confirmed volatile prefix" do
    session = "volatile-#{System.unique_integer([:positive])}"
    settle!(session, "Session 0f8fad5b-d9cb-469f-a165-70867728950e. Be brief.")
    settle!(session, "Session 7c9e6679-7425-40de-944b-e07fc1f90ae7. Be brief.")

    report = VolatilePrefix.session_report(derived_session_id())

    assert report.requests == 2
    assert report.omitted == 0
    assert [first, second] = report.volatile
    assert first.status == :confirmed and second.status == :confirmed
    assert first.variants == 2
    assert Enum.map(first.findings, & &1.kind) == [:uuid]
  end

  test "the same shape sent identically every turn is stable, not volatile" do
    session = "volatile-#{System.unique_integer([:positive])}"
    settle!(session, "Examples use 2024-01-01 as the epoch. Be brief.")
    settle!(session, "Examples use 2024-01-01 as the epoch. Be brief.")

    report = VolatilePrefix.session_report(derived_session_id())

    assert [block] = report.volatile
    assert block.status == :stable
    assert block.variants == 1
    assert block.requests == 2
  end
end
