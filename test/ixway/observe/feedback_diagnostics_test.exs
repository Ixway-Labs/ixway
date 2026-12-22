defmodule Ixway.Observe.FeedbackDiagnosticsTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Observe.{FeedbackDiagnostics, RequestRecord}

  test "only current operators can preview recent, anonymous gateway error buckets" do
    owner = user_fixture(%{role: "owner"})
    scope = Scope.for_user(owner)
    now = DateTime.utc_now()

    for {age, status, code} <- [
          {5, "upstream_error", 503},
          {5, "upstream_error", 503},
          {5, "upstream_error", 429},
          {5, "ok", 200},
          {16, "gateway_error", 500}
        ] do
      at = DateTime.add(now, -age, :minute)

      Repo.insert!(%RequestRecord{
        requested_at: at,
        inserted_at: at,
        status: status,
        http_status: code,
        interrupted: false,
        unpriced: true,
        backend_id: "private-backend-name",
        chain_id: Ecto.UUID.generate(),
        chain_seq: 1,
        idempotency_key: :crypto.strong_rand_bytes(32),
        row_hash: :crypto.strong_rand_bytes(32)
      })
    end

    assert %{window_minutes: 15, events: [rate, up]} = FeedbackDiagnostics.recent_errors(scope)
    assert %{category: "rate_limited", count: 1, minutes_ago: minutes} = rate
    assert up == %{category: "upstream_error", count: 2, minutes_ago: minutes}
    assert Map.keys(rate) |> Enum.sort() == [:category, :count, :minutes_ago]
    assert minutes in 5..6

    Repo.update!(Ecto.Changeset.change(owner, role: "member"))
    refute FeedbackDiagnostics.recent_errors(scope)
    refute FeedbackDiagnostics.recent_errors(nil)
  end
end
