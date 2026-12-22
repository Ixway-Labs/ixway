defmodule Ixway.SharedRuntime.UsageReceiptsTest do
  use ExUnit.Case, async: false

  alias Ixway.Management.Canonical
  alias Ixway.Repo
  alias Ixway.SharedRuntime.{Context, TestAdapter, TestDatabase, UsageReceipts}

  test "pending delivery keeps converted bytes, scope and immutable ownership" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    installation = Ecto.UUID.generate()
    tenant_a = Ecto.UUID.generate()
    tenant_b = Ecto.UUID.generate()
    legacy = receipt("legacy")

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')",
      [installation]
    )

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.usage_receipts (id, payload, digest, inserted_at)
      VALUES ($1::text::uuid, $2, $3, now())
      """,
      fields(legacy)
    )

    assert {:ok, _} = TestDatabase.convert_usage_receipts(db, installation, tenant_a)
    sibling = receipt("sibling")
    acknowledged = receipt("already acknowledged")
    insert(db.admin, tenant_b, sibling, false)
    insert(db.admin, tenant_b, acknowledged, true)

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Postgrex.query(
               db.admin,
               "UPDATE public.usage_receipts SET tenant_id = $1::text::uuid WHERE id = $2::text::uuid",
               [tenant_b, legacy.payload["id"]]
             )

    a = TestDatabase.context(db, %{tenant_id: tenant_a, purpose: :usage_receipt_read})
    b = TestDatabase.context(db, %{tenant_id: tenant_b, purpose: :usage_receipt_read})

    TestDatabase.on_pool(db.reader, fn ->
      assert {:error, :unauthenticated} = UsageReceipts.pending(TestAdapter, Repo)

      assert %{rows: [[pid, 0]]} =
               Repo.query!("SELECT pg_backend_pid(), count(id) FROM public.usage_receipts")

      assert {:ok, %{tenant_id: ^tenant_a, receipts: [^legacy]}} = pending(a)
      assert {:ok, %{tenant_id: ^tenant_b, receipts: [^sibling]}} = pending(b)

      assert %{rows: [[^pid, 0]]} =
               Repo.query!("SELECT pg_backend_pid(), count(id) FROM public.usage_receipts")

      Postgrex.query!(
        db.admin,
        "UPDATE public.usage_receipts SET acknowledged_at = now() WHERE id = $1::text::uuid",
        [legacy.payload["id"]]
      )

      assert {:ok, %{tenant_id: ^tenant_a, receipts: []}} = pending(a)

      corrupt = receipt("corrupt") |> Map.put(:digest, String.duplicate("aa", 32))
      insert(db.admin, tenant_a, corrupt, false)

      assert {:error, :receipts_unavailable} = pending(a)
      assert {:ok, %{tenant_id: ^tenant_b, receipts: [^sibling]}} = pending(b)
    end)
  end

  defp pending(context) do
    {:ok, result} =
      Context.within(TestAdapter, context, fn -> UsageReceipts.pending(TestAdapter, Repo) end)

    result
  end

  defp receipt(status) do
    payload = %{"id" => Ecto.UUID.generate(), "status" => status, "complete" => false}
    %{payload: payload, digest: payload |> Canonical.digest() |> Base.encode16(case: :lower)}
  end

  defp fields(receipt),
    do: [receipt.payload["id"], receipt.payload, Base.decode16!(receipt.digest, case: :lower)]

  defp insert(admin, tenant, receipt, acknowledged?) do
    Postgrex.query!(
      admin,
      """
      INSERT INTO public.usage_receipts
        (id, payload, digest, inserted_at, tenant_id, acknowledged_at)
      VALUES ($1::text::uuid, $2, $3, now(), $4::text::uuid, CASE WHEN $5 THEN now() ELSE NULL END)
      """,
      fields(receipt) ++ [tenant, acknowledged?]
    )
  end
end
