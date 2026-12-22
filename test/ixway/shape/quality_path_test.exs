defmodule Ixway.Shape.QualityPathTest do
  @moduledoc """
  Where `Ixway.Shape.Quality` looks for the committed benchmark harness manifest.

  The path used to be a module attribute built from `:code.priv_dir/1`, which
  Elixir evaluates at compile time — so the beam carried the *build* tree's
  path (`_build/prod/lib/ixway/priv/...`) and a release, which unpacks
  somewhere else, would never find the file. `File.read/1` fails soft, so
  every family would have read "no benchmark harness run yet" forever, in production
  only, with nothing red anywhere.

  In dev and test the two paths coincide, which is why no behavioural test
  can tell them apart and this one reads the compiled artefact instead.
  """

  use ExUnit.Case, async: true

  alias Ixway.Shape.Quality

  @tag :regression
  test "the manifest path is not compiled into the beam" do
    {Quality, beam, _path} = :code.get_object_code(Quality)

    {:ok, {_module, [{~c"Dbgi", chunk}]}} =
      :beam_lib.chunks(beam, [~c"Dbgi"])

    compiled = inspect(:erlang.binary_to_term(chunk), limit: :infinity)

    refute compiled =~ "ixway/priv/ixbench",
           "the priv path is baked into the beam again; resolve it in default_path/0"
  end

  test "default_path/0 resolves under the loaded application's priv directory" do
    assert Quality.default_path() ==
             Path.join(:code.priv_dir(:ixway), "ixbench/shaping_quality.json")
  end

  test "an absent manifest is absent, not an error" do
    absent =
      Path.join(System.tmp_dir!(), "no-such-shaping-quality-#{System.unique_integer()}.json")

    assert Quality.runs(absent) == []
    assert Quality.for_family(:json_array, absent) == nil
    refute Quality.cleared?(:sampling, absent)
  end
end
