defmodule Ixway.ReleaseVersionTest do
  use ExUnit.Case, async: true

  alias Ixway.ReleaseVersion

  describe "release/2" do
    test "uses the unpadded UTC month so the version stays valid SemVer" do
      version = ReleaseVersion.release(~D[2027-01-31], 1)

      assert version == "2027.1.1"
      assert {:ok, _parsed_version} = Version.parse(version)
      assert :error = Version.parse("2027.01.1")
    end

    test "numbers releases within the month" do
      assert ReleaseVersion.release(~D[2026-12-15], 12) == "2026.12.12"
    end
  end

  describe "promote/1" do
    test "drops the candidate suffix without changing the release" do
      assert {:ok, "2026.12.1"} = ReleaseVersion.promote("2026.12.1-rc.1")
      assert {:ok, "2026.12.10"} = ReleaseVersion.promote("2026.12.10-rc.3")
    end

    test "rejects releases, legacy nightlies and padded or impossible months" do
      for version <-
            ~w(2026.12.1 2026.50.0-nightly.4 2026.01.1-rc.1 2026.13.1-rc.1 2026.12.0-rc.1 2026.12.1-rc.0) do
        assert {:error, :not_a_candidate} = ReleaseVersion.promote(version), version
      end
    end
  end

  describe "changelog_url/1" do
    test "every released section resolves on the public repository's main changelog" do
      headings =
        Regex.scan(~r/^## (\d[^\s]*)$/m, File.read!("CHANGELOG.md"), capture: :all_but_first)

      assert length(headings) > 3

      for [version] <- headings do
        url = ReleaseVersion.changelog_url(version)

        assert url ==
                 "https://github.com/Ixway-Labs/ixway/blob/main/CHANGELOG.md#" <>
                   github_anchor(version)
      end
    end

    test "names no commit from history the public repository does not carry" do
      refute ReleaseVersion.changelog_url("0.6.0") =~ ~r/[0-9a-f]{40}/
    end
  end

  # GitHub's heading anchor: lower case, punctuation other than `-` dropped.
  defp github_anchor(heading),
    do:
      heading
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9 -]/, "")
      |> String.replace(" ", "-")
end
