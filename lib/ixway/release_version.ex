defmodule Ixway.ReleaseVersion do
  @moduledoc """
  CalVer names for ixway releases and their candidates.

  A release is `YEAR.MONTH.NUMBER`, where `NUMBER` counts releases within that
  UTC month from 1. Months and numbers stay unpadded: `2026.1.1` is valid
  SemVer, while `2026.01.1` is not, and Mix refuses a non-SemVer version.

  A candidate build of a release appends `-rc.N`. Promotion retags the
  candidate's exact image under the plain release version, so the version
  embedded in the image is always the release version itself.
  """

  @doc "The version packaged in this running OTP application."
  @spec current() :: String.t()
  def current, do: to_string(Application.spec(:ixway, :vsn))

  @doc """
  The changelog section for `source` in the public repository.

  It reads the changelog on `main`, which keeps every version's section, so
  the link resolves for any version, including ones released before the
  repository was public and so tagged nowhere it can reach.
  """
  @spec changelog_url(source :: String.t()) :: String.t()
  def changelog_url(source \\ Application.fetch_env!(:ixway, :source_version)) do
    anchor = String.replace(source, ".", "")
    "#{Ixway.SourceCode.repository()}/blob/main/CHANGELOG.md##{anchor}"
  end

  @type validation_error :: :not_a_candidate

  @doc "The release version for the `number`th release in the month of `date`."
  @spec release(date :: Date.t(), number :: pos_integer()) :: String.t()
  def release(%Date{year: year, month: month}, number) when is_integer(number) and number > 0 do
    "#{year}.#{month}.#{number}"
  end

  @doc "The release version a candidate tag promotes to."
  @spec promote(candidate_version :: String.t()) ::
          {:ok, String.t()} | {:error, validation_error()}
  def promote(candidate_version) when is_binary(candidate_version) do
    case Regex.run(~r/\A(\d{4})\.(1[0-2]|[1-9])\.([1-9]\d*)-rc\.[1-9]\d*\z/, candidate_version) do
      [_, year, month, number] -> {:ok, "#{year}.#{month}.#{number}"}
      _otherwise -> {:error, :not_a_candidate}
    end
  end
end
