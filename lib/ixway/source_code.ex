defmodule Ixway.SourceCode do
  @moduledoc """
  Where a user of this installation can get the source it runs.

  AGPL-3.0 §13 asks a modified version that users reach over a network to
  offer them its corresponding source. Every browser page carries a
  **Source** link built here (`IxwayWeb.CoreComponents.source_link/1`), and
  the unmodified release meets that offer by default: the link resolves to
  the commit the image was built from, `IXWAY_SOURCE_REVISION`, in the
  upstream repository.

  A fork that changes the gateway is responsible for its own offer and names
  it with `IXWAY_SOURCE_URL` (`priv/runtime.exs` validates it into this
  module's application environment). The override wins outright, because
  the upstream commit is not the source a modified build runs.
  """

  @repository "https://github.com/Ixway-Labs/ixway"
  @revision ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/

  @doc "The upstream public source repository."
  @spec repository() :: String.t()
  def repository, do: @repository

  @doc """
  The commit the running image was built from, or `nil`: `IXWAY_SOURCE_REVISION`
  when it is a 40- or 64-character lowercase hexadecimal hash, never anything
  else (the image's default, `unknown`, and any other text read as absent).
  """
  @spec revision() :: String.t() | nil
  def revision do
    case System.get_env("IXWAY_SOURCE_REVISION") do
      value when is_binary(value) -> if Regex.match?(@revision, value), do: value
      nil -> nil
    end
  end

  @doc """
  The Source link's target: the operator's `IXWAY_SOURCE_URL` when set,
  otherwise the running commit in the upstream repository, otherwise (a build
  that recorded no commit) the repository itself.
  """
  @spec url() :: String.t()
  def url do
    case Application.get_env(:ixway, __MODULE__, [])[:url] do
      url when is_binary(url) -> url
      nil -> upstream(revision())
    end
  end

  @doc false
  @spec upstream(revision :: String.t() | nil) :: String.t()
  def upstream(nil), do: @repository
  def upstream(revision) when is_binary(revision), do: "#{@repository}/tree/#{revision}"
end
