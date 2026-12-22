# Executed in the finished, non-root, read-only production image with networking
# disabled. Exercise the actual login adapter without provider consent or a DB.
{:ok, _} = Application.ensure_all_started(:jason)
executable = System.find_executable("codex") || raise("bundled Codex helper is missing")
version = File.read!("/usr/share/doc/codex/VERSION") |> String.trim()
{"codex-cli " <> reported, 0} = System.cmd(executable, ["--version"])
if String.trim(reported) != version, do: raise("bundled Codex version differs from its pin")
if not File.exists?("/usr/share/doc/codex/LICENSE"), do: raise("Codex license is missing")
if not File.exists?("/usr/share/doc/codex/NOTICE"), do: raise("Codex notice is missing")

if not File.exists?("/usr/share/doc/codex/THIRD-PARTY"),
  do: raise("Codex third-party notices are missing")

directory =
  Path.join(System.tmp_dir!(), "ixway-codex-smoke-#{System.unique_integer([:positive])}")

File.mkdir!(directory)
File.chmod!(directory, 0o700)

try do
  {:ok, port} = Ixway.Codex.Login.AppServer.start(directory)

  try do
    :ok =
      Ixway.Codex.Login.AppServer.write(port, %{
        "id" => 0,
        "method" => "initialize",
        "params" => %{
          "clientInfo" => %{"name" => "ixway", "title" => "ixway", "version" => "1"}
        }
      })

    read_initialized = fn read_initialized, buffer ->
      receive do
        {^port, {:data, bytes}} ->
          buffer = buffer <> bytes

          if byte_size(buffer) > 65_536,
            do: raise("Codex initialization exceeded its frame bound")

          lines = String.split(buffer, "\n")

          if Enum.any?(Enum.drop(lines, -1), fn line ->
               match?({:ok, %{"id" => 0, "result" => %{}}}, Jason.decode(line))
             end) do
            :ok
          else
            read_initialized.(read_initialized, List.last(lines))
          end

        {^port, {:exit_status, status}} ->
          raise("Codex exited before initialization: #{status}")
      after
        15_000 -> raise("Codex did not initialize")
      end
    end

    :ok = read_initialized.(read_initialized, "")
    :ok = Ixway.Codex.Login.AppServer.stop(port)

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      5_000 -> raise("Codex did not exit after cancellation")
    end

    if File.exists?(Path.join(directory, "auth.json")), do: raise("offline smoke created a login")
  after
    Ixway.Codex.Login.AppServer.close(port)
  end
after
  File.rm_rf!(directory)
end

IO.puts(
  "PASS bundled Codex #{version}: native version, app-server initialization and cancellation"
)
