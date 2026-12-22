defmodule Ixway.Agents.Environment do
  @moduledoc """
  Internal analysis agents have no filesystem or command authority. This also
  prevents Lemieux's prompt-reference expansion from reading host files.
  """
  @behaviour Lemieux.Environment

  @impl true
  def read_file(_state, _cwd, _path), do: {:error, :not_found}
  @impl true
  def list_dir(_state, _cwd, _path), do: {:error, :not_found}
  @impl true
  def write_file(_state, _cwd, _path, _contents), do: {:error, :forbidden}
  @impl true
  def run(_state, _command, _opts), do: {:error, :forbidden}
end
