defmodule Ixway.Accounts.AuthAttemptsCleanupTest do
  use Ixway.DataCase, async: true

  alias Ixway.Accounts.{AuthAttempts, AuthAttemptsWorker}

  for planner <- [:default, :rescanning] do
    @tag planner: planner
    test "the worker bounds cleanup and preserves active MFA windows with #{planner} plans", %{
      planner: planner
    } do
      if planner == :rescanning do
        # Exercise the legal plan that rescans a locking IN-subquery. All
        # planner settings are local to this test's sandbox transaction.
        for setting <-
              ~w(enable_hashjoin enable_mergejoin enable_material enable_hashagg enable_sort) do
          Repo.query!("SET LOCAL #{setting} = off")
        end
      end

      # The worker sweeps the whole table, oldest first, in bounded batches,
      # so an expired row committed by an earlier run would take a slot in
      # the batch this test counts. Cleared inside the sandbox: rolled back.
      Repo.delete_all(
        from a in "account_auth_attempts", where: a.expires_at < ^DateTime.utc_now()
      )

      subject = Ecto.UUID.generate()
      for _attempt <- 1..10, do: assert(AuthAttempts.allow?(:mfa, subject))
      refute AuthAttempts.allow?(:mfa, subject)

      now = DateTime.utc_now(:second)
      old = DateTime.add(now, -90_000, :second)
      keys = for index <- 1..1001, do: :crypto.hash(:sha256, "#{subject}:#{index}")
      recent = :crypto.hash(:sha256, "#{subject}:recent")

      Repo.insert_all(
        "account_auth_attempts",
        Enum.map(keys, &%{key: &1, attempts: 1, expires_at: old})
      )

      Repo.insert_all("account_auth_attempts", [
        %{key: recent, attempts: 1, expires_at: DateTime.add(now, -60, :second)}
      ])

      assert :ok = perform_job(AuthAttemptsWorker, %{})

      assert Repo.aggregate(from(a in "account_auth_attempts", where: a.key in ^keys), :count) ==
               1

      assert Repo.exists?(from a in "account_auth_attempts", where: a.key == ^recent)
      refute AuthAttempts.allow?(:mfa, subject)

      assert :ok = perform_job(AuthAttemptsWorker, %{})
      refute Repo.exists?(from a in "account_auth_attempts", where: a.key in ^keys)
      assert Repo.exists?(from a in "account_auth_attempts", where: a.key == ^recent)
      refute AuthAttempts.allow?(:mfa, subject)
    end
  end
end
