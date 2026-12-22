# Executed by `bin/ixway eval`, inside the finished production image, with
# networking disabled. Nothing here starts Ixway or connects to a database.
assert = fn condition, label ->
  if condition, do: IO.puts("PASS #{label}"), else: raise("FAIL #{label}")
end

# The release has no source docs directory: these must be embedded at build time.
assert.(
  Ixway.Docs.section("judges-and-experiments#judges") != nil,
  "embedded judge setup guide"
)

terms = IxwayWeb.RoutingGlossary.entries()
assert.(terms != [], "embedded routing glossary")

for {key, _label, definition} <- terms do
  assert.(
    is_binary(definition) and definition != "" and
      IxwayWeb.RoutingGlossary.definition(key) == definition,
    "routing tooltip #{key}"
  )
end

# The build's demo refusal must survive a runtime declaration of development.
# These calls run before Ixway or a database starts; no callback may execute.
deployment = Application.fetch_env(:ixway, :deployment)
Application.put_env(:ixway, :deployment, :development)

try do
  settings = Application.get_all_env(:ixway) |> Enum.sort()

  context = %{
    database: "ixway_demo_production_probe",
    dataset_id: "production-probe",
    anchored_at: DateTime.utc_now(),
    specification: %{}
  }

  assert.(
    Ixway.Demo.Safety.configure(database: context.database) == {:error, :production},
    "production demo configuration refuses runtime override"
  )

  assert.(
    Ixway.Demo.Safety.with_run_lock(fn -> raise "production demo callback ran" end) ==
      {:error, :production},
    "production demo run lock refuses before callback"
  )

  assert.(
    Ixway.Demo.Safety.authorize_seed(dataset_id: context.dataset_id, specification: %{}) ==
      {:error, :production},
    "production demo seed refuses before database access"
  )

  assert.(
    Ixway.Demo.Safety.validate_context(context) == {:error, :production},
    "production demo context refuses before database access"
  )

  assert.(
    Ixway.Demo.Reset.run([], fn _ -> raise "production demo importer ran" end) ==
      {:error, :test_build_required},
    "production demo reset requires a test build"
  )

  assert.(Enum.sort(Application.get_all_env(:ixway)) == settings, "demo refusal keeps settings")
after
  case deployment do
    {:ok, value} -> Application.put_env(:ixway, :deployment, value)
    :error -> Application.delete_env(:ixway, :deployment)
  end
end

assert.(byte_size(:crypto.strong_rand_bytes(32)) == 32, "OTP crypto NIF")
assert.(:file.native_name_encoding() == :utf8, "UTF-8 native filenames")
{:ok, _} = Application.ensure_all_started(:ssl)
assert.(:ssl.versions()[:supported] != [], "OTP SSL application")
assert.(length(:public_key.cacerts_get()) > 0, "system CA bundle")

password = "container-native-smoke"
hash = Bcrypt.hash_pwd_salt(password, log_rounds: 4)
assert.(Bcrypt.verify_pass(password, hash), "bcrypt native hash and verify")
assert.(not Bcrypt.verify_pass("wrong", hash), "bcrypt rejects wrong password")

output = ExCmd.stream!(["/bin/sh", "-c", "printf container-helper-ok"]) |> Enum.into("")
assert.(output == "container-helper-ok", "rebuilt ExCmd process helper")

fixture = %{
  "version" => "1.0",
  "truncation" => nil,
  "padding" => nil,
  "added_tokens" => [],
  "normalizer" => nil,
  "pre_tokenizer" => %{"type" => "Whitespace"},
  "post_processor" => nil,
  "decoder" => nil,
  "model" => %{
    "type" => "WordLevel",
    "vocab" => %{"[UNK]" => 0, "hello" => 1, "world" => 2},
    "unk_token" => "[UNK]"
  }
}

path = Path.join(System.tmp_dir!(), "ixway-container-tokenizer.json")

try do
  File.write!(path, Jason.encode!(fixture))
  {:ok, tokenizer} = Tokenizers.Tokenizer.from_file(path)
  {:ok, encoding} = Tokenizers.Tokenizer.encode(tokenizer, "hello world")
  assert.(Tokenizers.Encoding.get_ids(encoding) == [1, 2], "Rust tokenizer NIF")
after
  File.rm(path)
end

{:ok, _} = Application.ensure_all_started(:exla)
tensor = Nx.tensor([1, 2, 3])
result = Nx.Defn.jit_apply(fn value -> Nx.add(value, 1) end, [tensor], compiler: EXLA)
assert.(Nx.to_flat_list(result) == [2, 3, 4], "EXLA CPU compilation and execution")

cache = System.fetch_env!("XDG_CACHE_HOME")
File.write!(Path.join(cache, "native-smoke"), "writable")
File.rm!(Path.join(cache, "native-smoke"))

assert.(
  File.write("/opt/ixway/release-must-be-read-only", "refused") in [
    {:error, :erofs},
    {:error, :eacces}
  ],
  "read-only release"
)
