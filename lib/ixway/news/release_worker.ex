defmodule Ixway.News.ReleaseWorker do
  @moduledoc """
  Announce the running version to this installation's readers. The unique
  Tayori slug survives restarts, overlapping nodes and repeat upgrades.
  """
  use Oban.Worker, queue: :default, max_attempts: 3

  alias Ixway.{Access, News, ReleaseVersion, Repo}

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: announce(ReleaseVersion.current(), ReleaseVersion.changelog_url())

  @doc false
  def announce(version, changelog_url) do
    slug = "ixway-release-" <> Base.encode16(:crypto.hash(:sha256, version), case: :lower)

    if Repo.get_by(Tayori.Entry, slug: slug) do
      :ok
    else
      News.publish(Access.deployment_operator(), %{
        "slug" => slug,
        "title" => "Ixway v#{version} is here",
        "summary" => "Your installation is running v#{version}.",
        "body" => "[See what’s new in the changelog on GitHub](#{changelog_url})."
      })
      |> publication_result()
    end
  end

  defp publication_result({:ok, _entry}), do: :ok

  defp publication_result({:error, %Ecto.Changeset{errors: errors}} = error) do
    case errors[:slug] do
      {_message, [constraint: :unique, constraint_name: "tayori_entries_slug_index"]} -> :ok
      _other -> error
    end
  end

  defp publication_result(error), do: error
end
