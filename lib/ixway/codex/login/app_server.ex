defmodule Ixway.Codex.Login.AppServer do
  @moduledoc """
  A sign-in-only Codex app-server subprocess in an isolated credential home.

  It receives no inference requests, user configuration or gateway keys. Its
  stdout is bounded JSON-RPC; stderr is discarded so upstream login diagnostics
  cannot reach application logs. The helper must exit before credentials pass
  to Ixway's refresh owner. The executable is deployment configuration, never
  browser input. macOS and Linux are supported; other hosts retain file import.
  """

  @doc "Opens the sign-in subprocess with its credential home confined to the supplied directory."
  @spec start(directory :: String.t()) :: {:ok, port()} | {:error, atom()}
  def start(directory) do
    executable =
      Application.get_env(:ixway, :codex_login_executable) || System.find_executable("codex")

    if is_binary(executable) and match?({:unix, _}, :os.type()) do
      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          :use_stdio,
          {:args, [Application.app_dir(:ixway, "priv/codex-login.sh"), executable]},
          {:cd, directory},
          {:env, child_environment(directory)}
        ])

      {:ok, port}
    else
      {:error, :login_unavailable}
    end
  rescue
    ArgumentError -> {:error, :login_unavailable}
  end

  @child_environment ~w(PATH HOME USER LOGNAME LANG LC_ALL LC_CTYPE TMPDIR
    CODEX_CA_CERTIFICATE SSL_CERT_FILE SSL_CERT_DIR
    HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy)

  # Port environments inherit by default. Remove everything except the minimum
  # runtime/network settings so database, encryption and gateway credentials
  # cannot travel to the helper through unrelated environment variables.
  defp child_environment(directory) do
    inherited =
      Enum.map(System.get_env(), fn {name, value} ->
        {String.to_charlist(name),
         if(name in @child_environment, do: String.to_charlist(value), else: false)}
      end)

    [
      {~c"CODEX_HOME", String.to_charlist(directory)}
      | Enum.reject(inherited, &(elem(&1, 0) == ~c"CODEX_HOME"))
    ]
  end

  @doc "Sends one newline-delimited JSON message to the subprocess."
  @spec write(port(), map()) :: :ok
  def write(port, message) do
    true = Port.command(port, [Jason.encode!(message), "\n"])
    :ok
  end

  @doc "Signals the helper to shut down and reports if the port refuses the request."
  @spec stop(port()) :: :ok | {:error, atom()}
  def stop(port) do
    true = Port.command(port, "\n")
    :ok
  rescue
    ArgumentError -> {:error, :helper_stop_refused}
  end

  @doc "Closes the subprocess port if it is still open."
  @spec close(port()) :: :ok
  def close(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
