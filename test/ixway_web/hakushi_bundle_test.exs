defmodule IxwayWeb.HakushiBundleTest do
  use ExUnit.Case, async: true

  # Hakushi's script is shipped minified with no source map, so it cannot be
  # reviewed by reading (ADR-0288). These digests are of the files reviewed
  # for 0.7.0. An upgrade changes them: check the new release's changes, the
  # flow view in a real browser and the content security policy, then update
  # the digests here.
  @reviewed %{
    "hakushi.esm.js" => "b8f287df2ac24f0ffb7365271c90c58e7d3247f0fc654db672df16f1b6c2d3e9",
    "hakushi.css" => "138215afc6e834e7b58944c5e397d06d228709064d34ebca0a23a70dd8958e38"
  }

  for {file, digest} <- @reviewed do
    test "#{file} is the file that was reviewed" do
      path = Application.app_dir(:hakushi, Path.join("priv/static", unquote(file)))
      actual = :sha256 |> :crypto.hash(File.read!(path)) |> Base.encode16(case: :lower)

      assert actual == unquote(digest),
             "#{unquote(file)} changed; review the Hakushi upgrade (ADR-0288) before updating this digest"
    end
  end
end
