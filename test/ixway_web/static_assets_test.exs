defmodule IxwayWeb.StaticAssetsTest do
  use IxwayWeb.ConnCase, async: true

  describe "production static compression" do
    test "the digester writes Brotli alongside the gzip fallback" do
      root =
        Path.join(
          System.tmp_dir!(),
          "ixway-static-digest-#{System.unique_integer([:positive])}"
        )

      input = Path.join(root, "input")
      output = Path.join(root, "output")
      body = String.duplicate("const dashboard = 'ixway';\n", 1_000)

      File.mkdir_p!(input)
      File.write!(Path.join(input, "app.js"), body)
      on_exit(fn -> File.rm_rf!(root) end)

      assert :ok = Phoenix.Digester.compile(input, output, true)
      assert File.exists?(Path.join(output, "app.js.gz"))

      brotli = File.read!(Path.join(output, "app.js.br"))

      assert byte_size(brotli) < byte_size(body)
      assert {:ok, ^body} = :brotli.decode(brotli)
    end

    test "the endpoint prefers Brotli and retains gzip and identity fallbacks", %{conn: conn} do
      name = "encoding-#{System.unique_integer([:positive])}.txt"
      directory = Application.app_dir(:ixway, "priv/static/images")
      path = Path.join(directory, name)

      File.mkdir_p!(directory)
      File.write!(path, "identity-static")
      File.write!(path <> ".gz", "gzip-static")
      File.write!(path <> ".br", "brotli-static")

      on_exit(fn ->
        File.rm!(path)
        File.rm!(path <> ".gz")
        File.rm!(path <> ".br")
      end)

      brotli =
        conn
        |> put_req_header("accept-encoding", "gzip, br")
        |> get("/images/#{name}")

      assert brotli.status == 200
      assert get_resp_header(brotli, "content-encoding") == ["br"]
      assert brotli.resp_body == "brotli-static"
      assert get_resp_header(brotli, "vary") == ["Accept-Encoding"]

      gzip =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("accept-encoding", "gzip")
        |> get("/images/#{name}")

      assert gzip.status == 200
      assert get_resp_header(gzip, "content-encoding") == ["gzip"]
      assert gzip.resp_body == "gzip-static"

      identity = get(Phoenix.ConnTest.build_conn(), "/images/#{name}")

      assert identity.status == 200
      assert get_resp_header(identity, "content-encoding") == []
      assert identity.resp_body == "identity-static"
    end
  end
end
