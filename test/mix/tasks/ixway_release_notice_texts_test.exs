defmodule Mix.Tasks.Ixway.Release.NoticeTextsTest do
  # The licence texts in the repository ship in the source, the SDKs and the
  # image as-is, so a truncated or edited copy would misstate the licence it
  # carries. Each text must end with the last words of its licence, and every
  # licence file must be listed here, so a new one can't arrive unchecked.
  use ExUnit.Case, async: true

  @apache "limitations under the License."
  @apache_terms "END OF TERMS AND CONDITIONS"
  @mit "SOFTWARE."
  @mit_terms "OTHER DEALINGS IN THE SOFTWARE."
  @ofl "OTHER DEALINGS IN THE FONT SOFTWARE."

  # Path => the words the file must end with (whitespace-normalised).
  @endings %{
    "LICENSE" => "<https://www.gnu.org/licenses/>.",
    "NOTICE" => @mit,
    "sdk/LICENSE" => @apache,
    "sdk/connect/LICENSE" => @apache,
    "sdk/connect/NOTICE" => @mit,
    "sdk/elixir/LICENSE" => @apache,
    "sdk/elixir/NOTICE" => @mit,
    "sdk/python/LICENSE" => @apache,
    "sdk/python/NOTICE" => @mit,
    "sdk/typescript/LICENSE" => @apache,
    "sdk/typescript/NOTICE" => @mit,
    "deploy/notices/base-image/Brotli-MIT.txt" => "THE SOFTWARE.",
    "deploy/notices/base-image/Erlang-OTP-LICENSE.txt" => @apache_terms,
    "deploy/notices/base-image/GCC-exception-3.1.txt" =>
      "unaffected by the copyleft requirements of the license of GCC.",
    "deploy/notices/base-image/GPL-2.0.txt" =>
      "use the GNU Library General Public License instead of this License.",
    "deploy/notices/base-image/GPL-3.0.txt" =>
      "<http://www.gnu.org/philosophy/why-not-lgpl.html>.",
    "deploy/notices/base-image/LGPL-2.1.txt" => "That's all there is to it!",
    "deploy/notices/base-image/glibc-LICENSES.txt" => @mit_terms,
    "deploy/notices/base-image/libxcrypt-BSD-NOTICES.txt" =>
      "* There's ABSOLUTELY NO WARRANTY, express or implied. */",
    "deploy/notices/base-image/libxcrypt-LICENSING.txt" =>
      "meant to apply to the library as a whole rather than specific files or portions of files.",
    "deploy/notices/base-image/MPL-2.0.txt" => "defined by the Mozilla Public License, v. 2.0.",
    "deploy/notices/base-image/OpenSSL-LICENSE.txt" => @apache_terms,
    "deploy/notices/base-image/Wolfi-LICENSE.txt" => @apache,
    "deploy/notices/base-image/netbase-NOTICE.txt" => ~s("ntske 4460/tcp" entry, which 6.3 has.),
    "deploy/notices/base-image/ncurses-COPYING.txt" =>
      "-- $Id: COPYING,v 1.15 2026/01/04 00:58:57 tom Exp $",
    "deploy/notices/base-image/wolfi-baselayout-MIT.txt" => @mit_terms,
    "deploy/notices/base-image/zlib-LICENSE.txt" => "jloup@gzip.org madler@alumni.caltech.edu",
    "deploy/notices/codex/THIRD-PARTY.txt" =>
      "SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.",
    "rel/notices/castore/MPL-2.0.txt" => "defined by the Mozilla Public License, v. 2.0.",
    "rel/notices/erabi/UNICODE-LICENSE-V3.txt" =>
      "dealings in these Data Files or Software without prior written authorization of the copyright holder.",
    "rel/notices/erts/VENDORED.txt" =>
      "SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.",
    "rel/notices/ex_cmd/GO-LICENSE.txt" =>
      "shall terminate as of the date such litigation is filed.",
    "rel/notices/exla/XLA-THIRD-PARTY.txt" =>
      "without including the above copyright and permission notices.",
    "rel/notices/mdex_native/RUST-THIRD-PARTY.txt" =>
      "repository: https://github.com/servo/stylo",
    "rel/notices/phantom_mcp/THIRD-PARTY.txt" => @mit,
    "rel/notices/phoenix_live_dashboard/OFL-1.1-Muli.txt" => @ofl,
    "rel/notices/phoenix_live_view/morphdom-LICENSE.txt" => @mit_terms,
    "rel/notices/tayori/morphdom-LICENSE.txt" => @mit_terms,
    "rel/notices/tokenizers/RUST-THIRD-PARTY.txt" =>
      "written authorization of the copyright holder.",
    "priv/static/fonts/Figtree-OFL.txt" => @ofl,
    "priv/static/fonts/IBMPlexMono-OFL.txt" => @ofl,
    "priv/static/fonts/JetBrainsMono-OFL.txt" => @ofl,
    "priv/static/fonts/Outfit-OFL.txt" => @ofl,
    "priv/static/fonts/SourceCodePro-OFL.txt" => @ofl
  }

  @base_image "deploy/notices/base-image"

  test "every licence text ends with its licence's last words" do
    for {path, ending} <- @endings do
      text = path |> File.read!() |> normalise()
      assert String.ends_with?(text, normalise(ending)), "#{path} is truncated or edited"
    end
  end

  test "every licence file in the repository is listed above" do
    found =
      ["LICENSE", "NOTICE", "sdk/LICENSE", "sdk/*/LICENSE", "sdk/*/NOTICE"]
      |> Enum.concat(["rel/notices/**/*", "deploy/notices/**/*", "priv/static/fonts/*OFL*"])
      |> Enum.flat_map(&Path.wildcard/1)
      |> Enum.filter(&File.regular?/1)
      |> Enum.reject(&(Path.basename(&1) in ["SOURCE.md", "LICENSES.tsv", "SHA256SUMS"]))

    assert found -- Map.keys(@endings) == []
  end

  test "the Unicode License v3 copy is the official text" do
    text = File.read!("rel/notices/erabi/UNICODE-LICENSE-V3.txt")
    assert text =~ "UNICODE LICENSE V3"
    assert text =~ "the Data Files or Software"
  end

  test "every base-image package has a licence text in the image" do
    index =
      Path.join(@base_image, "LICENSES.tsv")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, "#"))
      |> Map.new(fn line ->
        [package, texts | _] = String.split(line, "\t")
        {package, String.split(texts, " ", trim: true)}
      end)

    for {package, texts} <- index do
      assert texts != [], "the LICENSES.tsv row for #{package} names no licence file"
    end

    locked =
      "deploy/wolfi/runtime.lock.json"
      |> File.read!()
      |> Jason.decode!()
      |> get_in(["contents", "packages"])
      |> Enum.map(& &1["name"])
      |> Enum.uniq()

    assert locked -- Map.keys(index) == [], "add the package's licence text to LICENSES.tsv"

    for {package, texts} <- index, text <- texts do
      assert File.regular?(Path.join(@base_image, text)), "#{text} for #{package} is missing"
    end

    shipped = @base_image |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".txt"))
    assert shipped -- Enum.flat_map(index, &elem(&1, 1)) == []
  end

  # The image build and qualify-container.sh look for these lines, so a stub or a
  # truncated copy of a companion notice fails before an image is built.
  @companion_lines %{
    "glibc-LICENSES.txt" => [
      "GNU C Library distribution that have copyright owners other than the Free"
    ],
    "libxcrypt-LICENSING.txt" => ["# Detailed copyright and licensing information for libxcrypt"],
    "libxcrypt-BSD-NOTICES.txt" => [
      "FreeSec: libcrypt for NetBSD",
      "Copyright 2013-2018 Alexander Peslyak"
    ],
    "netbase-NOTICE.txt" => ["Copyright 1994-2010 Peter Tobias, Anthony Towns and Marco"]
  }

  test "the companion notices carry the lines the image checks for" do
    for {file, lines} <- @companion_lines, line <- lines do
      assert File.read!(Path.join(@base_image, file)) =~ line

      for script <- ["Dockerfile", "scripts/qualify-container.sh"] do
        assert File.read!(script) =~ line, "#{script} no longer looks for #{inspect(line)}"
      end
    end
  end

  # The image build and qualify-container.sh verify every base-image notice and
  # every maintained supplement against these pins, so a cut-down or edited
  # notice fails the build. An intended edit to a notice updates its pin in the
  # same change.
  for root <- ["deploy/notices/base-image", "rel/notices"] do
    test "#{root}/SHA256SUMS pins every file there at its current content" do
      root = unquote(root)

      pins =
        Path.join(root, "SHA256SUMS")
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Map.new(fn line ->
          [digest, file] = String.split(line, "  ", parts: 2)
          {file, digest}
        end)

      files =
        Path.join(root, "**/*")
        |> Path.wildcard()
        |> Enum.filter(&File.regular?/1)
        |> Enum.map(&Path.relative_to(&1, root))
        |> List.delete("SHA256SUMS")
        |> Enum.sort()

      assert Enum.sort(Map.keys(pins)) == files

      for file <- files do
        digest = :crypto.hash(:sha256, File.read!(Path.join(root, file)))

        assert pins[file] == Base.encode16(digest, case: :lower),
               "#{file} differs from its pin in #{root}/SHA256SUMS"
      end
    end
  end

  test "the image build and qualification verify the pins and every indexed file" do
    for script <- ["Dockerfile", "scripts/qualify-container.sh"] do
      checks = File.read!(script)
      assert checks =~ "SHA256SUMS", "#{script} no longer verifies the base-image pins"
      assert checks =~ "third-party/INDEX names", "#{script} no longer checks indexed files"
      assert checks =~ "SUPPLEMENTS.sha256", "#{script} no longer verifies the supplement pins"
    end
  end

  test "NOTICE names the versions of the third-party code in the static assets" do
    notice = File.read!("NOTICE")
    [_, topbar] = Regex.run(~r/^ \* topbar (\S+)$/m, File.read!("assets/vendor/topbar.js"))
    assert notice =~ "Topbar #{topbar} "

    tailwind = Application.get_env(:tailwind, :version)
    assert notice =~ "Tailwind CSS #{tailwind} "
  end

  defp normalise(text), do: text |> String.split() |> Enum.join(" ")
end
