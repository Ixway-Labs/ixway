defmodule Mix.Tasks.Ixway.Release.Version do
  @moduledoc """
  Prints an ixway CalVer release version.

      mix ixway.release.version --release --date 2026-12-15 --number 1
      # 2026.12.1
      mix ixway.release.version --promote 2026.12.1-rc.2
      # 2026.12.1

  `scripts/prepare_release.py` chooses the next release number from the
  release tags; this task names a version and checks a candidate.
  """

  use Mix.Task

  alias Ixway.ReleaseVersion

  @shortdoc "Prints an ixway CalVer release version"

  @switches [release: :boolean, promote: :string, date: :string, number: :integer]

  @impl Mix.Task
  def run(args) do
    {options, arguments, invalid_options} = OptionParser.parse(args, strict: @switches)

    if arguments != [] or invalid_options != [] do
      Mix.raise(usage())
    end

    options
    |> version()
    |> Mix.shell().info()
  end

  defp version(options) do
    case {options[:release], options[:promote]} do
      {true, nil} ->
        ReleaseVersion.release(parse_date(options[:date]), parse_number(options[:number]))

      {nil, candidate} when is_binary(candidate) ->
        if options[:date] || options[:number] do
          Mix.raise("--date and --number only apply to --release\n\n#{usage()}")
        end

        case ReleaseVersion.promote(candidate) do
          {:ok, release} -> release
          {:error, :not_a_candidate} -> Mix.raise("not a candidate version\n\n#{usage()}")
        end

      _otherwise ->
        Mix.raise("choose exactly one of --release or --promote\n\n#{usage()}")
    end
  end

  defp parse_date(nil), do: Date.utc_today()

  defp parse_date(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      {:error, _reason} -> Mix.raise("--date must be YYYY-MM-DD, got: #{inspect(value)}")
    end
  end

  defp parse_number(number) when is_integer(number) and number > 0, do: number
  defp parse_number(_number), do: Mix.raise("--number must be a positive integer\n\n#{usage()}")

  defp usage do
    """
    usage:
      mix ixway.release.version --release [--date YYYY-MM-DD] --number N
      mix ixway.release.version --promote CANDIDATE_VERSION
    """
  end
end
