# MIX_ENV=test mise exec -- mix run --no-start scripts/qualify_codex_device_login.exs
# Starts only crypto/Jason and the bounded sign-in supervisor. No application,
# Repo, Oban node, credential import or inference. Provider consent is not taken.
if Mix.env() != :test, do: raise("requires MIX_ENV=test")
Application.ensure_all_started(:crypto)
Application.ensure_all_started(:jason)

case Ixway.Codex.Login.start(self()) do
  {:error, :login_unavailable} -> :ok
  _ -> raise("a missing sign-in supervisor must return unavailable without crashing its caller")
end

{:ok, supervisor} =
  DynamicSupervisor.start_link(name: Ixway.Codex.LoginSupervisor, strategy: :one_for_one, max_children: 1)
{:ok, pid, id} = Ixway.Codex.Login.start(self())
monitor = Process.monitor(pid)

try do
  receive do
    {:codex_login, ^id, %{status: :waiting, code: code, verification_url: url}}
        when is_binary(code) and url == "https://auth.openai.com/codex/device" ->
      :ok = Ixway.Codex.Login.cancel(pid)
      receive do
        {:DOWN, ^monitor, :process, ^pid, :normal} -> :ok
      after
        5_000 -> raise("sign-in helper did not stop")
      end
      IO.puts("CODEX DEVICE INITIATION PASSED: verified origin, bounded code, cancellation and helper exit. No credentials imported; browser consent and inference remain unqualified.")

    {:codex_login, ^id, %{status: :failed, error: reason}} ->
      raise("device sign-in unavailable: #{reason}")
  after
    30_000 -> raise("device sign-in did not produce a code within the qualification bound")
  end
after
  Ixway.Codex.Login.cancel(pid)
  Supervisor.stop(supervisor)
end
