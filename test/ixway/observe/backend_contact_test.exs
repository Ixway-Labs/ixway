defmodule Ixway.Observe.BackendContactTest do
  use Ixway.DataCase, async: true

  alias Ixway.Observe.{BackendContact, RequestRecord}
  alias Ixway.Repo

  defp seed!(backend_id, at, status, http_status) do
    unique = System.unique_integer([:positive])

    Repo.insert!(%RequestRecord{
      requested_model: "m",
      resolved_model: "m",
      backend_id: backend_id,
      status: status,
      http_status: http_status,
      request_class: "main",
      requested_at: at,
      completed_at: at,
      unpriced: true,
      idempotency_key: :crypto.hash(:sha256, "contact-#{unique}"),
      chain_id: "contact-#{unique}",
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "contact-row-#{unique}"),
      hash_version: 1,
      inserted_at: at
    })
  end

  describe "latest/1" do
    test "answers each named backend's newest request, and leaves out one with none" do
      now = DateTime.utc_now()
      earlier = DateTime.add(now, -3_600, :second)

      seed!("a", earlier, "ok", 200)
      seed!("a", now, "upstream_error", 401)
      seed!("b", now, "ok", 200)
      seed!("b", earlier, "upstream_error", 500)
      seed!("unnamed", now, "ok", 200)

      contacts = BackendContact.latest(["a", "b", "never", "a"])

      assert Map.keys(contacts) |> Enum.sort() == ["a", "b"]
      assert %{status: "upstream_error", http_status: 401, at: at_a} = contacts["a"]
      assert DateTime.compare(at_a, now) == :eq
      assert %{status: "ok", http_status: 200} = contacts["b"]
    end

    test "no backends is no query and no contacts" do
      assert BackendContact.latest([]) == %{}
    end
  end

  describe "fold/2" do
    test "keeps the request made last, whatever order the rows settled in" do
      now = DateTime.utc_now()
      older = DateTime.add(now, -60, :second)

      contacts =
        BackendContact.fold(%{}, [
          %{backend_id: "a", requested_at: now, status: "ok", http_status: 200},
          %{backend_id: "a", requested_at: older, status: "upstream_error", http_status: 503},
          %{backend_id: nil, requested_at: now, status: "gateway_error", http_status: 500}
        ])

      assert contacts == %{"a" => %{at: now, status: "ok", http_status: 200}}

      assert %{"a" => %{status: "upstream_error", http_status: 429}} =
               BackendContact.fold(contacts, [
                 %{
                   backend_id: "a",
                   requested_at: DateTime.add(now, 1, :second),
                   status: :upstream_error,
                   http_status: 429
                 }
               ])
    end
  end

  test "merge/2 keeps the newer contact where both sides name a backend" do
    now = DateTime.utc_now()
    old = %{at: DateTime.add(now, -10, :second), status: "ok", http_status: 200}
    new = %{at: now, status: "upstream_error", http_status: 401}

    assert BackendContact.merge(%{"a" => new, "b" => old}, %{"a" => old}) ==
             %{"a" => new, "b" => old}

    assert BackendContact.merge(%{"a" => old}, %{"a" => new}) == %{"a" => new}
  end
end
