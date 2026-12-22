defmodule Ixway.Security.RedactTest do
  @moduledoc """
  No PII from the seeded corpus survives redaction — seeded, generated PII
  spliced into *captured-corpus* text (real Claude Code traffic shapes via
  `Ixway.SessionFixture`), never synthetic sentences alone.

  Property-style with hand-rolled seeded generators, the repo's idiom: every
  case runs many seeds through `:rand.seed(:exsss, ...)`, so a failure
  prints a reproducible seed rather than a flake.
  """

  use ExUnit.Case, async: true

  alias Ixway.Security.Redact
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"
  @seeds 1..60

  describe "legacy equivalence" do
    test "ordered output and counts agree over captured text with every generated class" do
      chunks = corpus_chunks()

      for seed <- @seeds do
        chunk = Enum.at(chunks, rem(seed, length(chunks)))
        literals = Enum.map(generate_all(seed), &elem(&1, 1))
        text = Enum.join([chunk | literals], "\n")
        assert Redact.redact(text) == Ixway.RedactLegacyOracle.redact(text)
      end
    end

    test "adversarial boundaries, Unicode, rejected candidates and long runs stay identical" do
      fragments = [
        "",
        "bearer token",
        "é雪🙂",
        <<0>>,
        "\r\n\t",
        "[PII:email]",
        "[IXWAY-REDACT:0123456789ABCDEF01234567]",
        "name+tag@example.com",
        "a@bad",
        "a..+%@host.example",
        "x::8",
        "::1",
        "fe80::1",
        "999.1.2.3",
        "4111 1111 1111 1111",
        "1111 1111 1111 1112",
        "+14155550123",
        "sk-abcdefghijklmnop",
        "Bearer\nabcdefghijklmnop",
        "/Users/person",
        String.duplicate("a", 1000),
        String.duplicate("+", 1000),
        String.duplicate("1", 1000),
        String.duplicate("-", 1000)
      ]

      for left <- fragments, right <- fragments do
        text = left <> right
        assert Redact.redact(text) == Ixway.RedactLegacyOracle.redact(text)
      end
    end
  end

  describe "seeded PII injected into the captured corpus" do
    test "no generated PII literal survives redaction, over every class and seed" do
      chunks = corpus_chunks()

      for seed <- @seeds, {class, literal} <- generate_all(seed) do
        chunk = Enum.at(chunks, rem(seed, length(chunks)))
        {spliced, _at} = splice(chunk, literal, seed)

        {redacted, counts} = Redact.redact(spliced)

        refute String.contains?(redacted, literal),
               "seed #{seed}: #{class} literal #{inspect(literal)} survived redaction"

        assert counts != %{},
               "seed #{seed}: #{class} produced no redactions at all"
      end
    end

    test "phone numbers do not survive as bare digit runs either" do
      chunks = corpus_chunks()

      for seed <- @seeds do
        literal = phone(seed)
        {spliced, _at} = splice(Enum.at(chunks, rem(seed, length(chunks))), literal, seed)

        digits_in = digits_only(literal)
        redacted = Redact.scrub(spliced)

        refute String.contains?(digits_only(redacted), digits_in),
               "seed #{seed}: phone #{inspect(literal)} survives as digits #{digits_in}"
      end
    end
  end

  describe "contract" do
    test "large inline fixture retains its pre-optimization output and counts" do
      text =
        File.read!("test/support/fixtures/sessions/cc-2.1.332-content-bridge/015.request.json")

      {scrubbed, counts} = Redact.redact(text)

      assert Base.encode16(:crypto.hash(:sha256, scrubbed), case: :lower) ==
               "493867a96c112bd877b89d4444f6c1e9a09cdfd59eea57d463c818a0a38937c7"

      assert counts == %{uuid: 2, base64_token: 16}
    end

    test "literal prefilters retain every prefix variant and compressed-address shape" do
      for prefix <- ~w(ghp_ gho_ ghu_ ghs_ ghr_) do
        assert Redact.redact(prefix <> String.duplicate("a", 20)) ==
                 {"[PII:api_key]", %{api_key: 1}}
      end

      for prefix <- ~w(xoxb- xoxa- xoxp- xoxr- xoxs-) do
        assert Redact.redact(prefix <> String.duplicate("a", 10)) ==
                 {"[PII:api_key]", %{api_key: 1}}
      end

      for address <- ~w(fe80::1 2001:db8::8a2e ::1 ::ffff:1234 1:2:3:4:5:6:7:8) do
        assert Redact.redact("(#{address})") == {"([PII:ipv6])", %{ipv6: 1}}
      end

      assert Redact.redact("AKIA" <> String.duplicate("A", 16)) ==
               {"[PII:api_key]", %{api_key: 1}}

      jwt =
        "eyJ" <>
          String.duplicate("x", 8) <>
          "." <>
          String.duplicate("y", 8) <> "." <> String.duplicate("z", 4)

      assert Redact.redact(jwt) == {"[PII:jwt]", %{jwt: 1}}
      assert Redact.scrub("Bearer\n" <> String.duplicate("a", 16)) == "[PII:bearer]"
      assert Redact.scrub("<<x::8>> normal: code") == "<<x::8>> normal: code"
    end

    test "deterministic and idempotent over corpus text" do
      for chunk <- corpus_chunks() do
        {redacted, _counts} = Redact.redact(chunk)
        assert {^redacted, _} = Redact.redact(chunk)
        assert Redact.scrub(redacted) == redacted
      end
    end

    test "non-PII prose passes through untouched" do
      text = "Explain how the supervision tree restarts a crashed worker."
      assert Redact.redact(text) == {text, %{}}
    end

    test "placeholders name the class" do
      assert Redact.scrub("mail me at sam@example.com") =~ "[PII:email]"
      assert Redact.scrub("box at 10.0.0.15 please") =~ "[PII:ipv4]"
    end

    test "an unversioned detector change cannot ship: the set is pinned" do
      # The detector classes are part of the pipeline identity — a fingerprint
      # embeds redacted text, so adding or removing a class must bump
      # `Redact.version/0` (and with it every generation). This pins the pair.
      classes =
        ("sk-#{String.duplicate("a", 20)} sam@x.example Bearer #{String.duplicate("b", 20)} " <>
           "10.1.2.3 fe80:12:34:56:78:9a:bc:de 123-45-6789 4111 1111 1111 1111 " <>
           "DE89370400440532013000 +1 415-555-0123 " <>
           "0a1b2c3d-4e5f-6071-8293-a4b5c6d7e8f9 #{String.duplicate("c0ffee77", 4)} " <>
           "#{String.duplicate("Qm", 21)} /home/sam eyJ#{String.duplicate("x", 8)}." <>
           "#{String.duplicate("y", 9)}.#{String.duplicate("z", 9)}")
        |> Redact.redact()
        |> elem(1)
        |> Map.keys()
        |> Enum.sort()

      assert {classes, Redact.version()} ==
               {[
                  :api_key,
                  :base64_token,
                  :bearer,
                  :card,
                  :email,
                  :hex_token,
                  :home_path,
                  :iban,
                  :ipv4,
                  :ipv6,
                  :jwt,
                  :phone,
                  :ssn,
                  :uuid
                ], "ixway.intel-redact.v2"}
    end
  end

  # -- corpus ---------------------------------------------------------------

  defp corpus_chunks do
    texts =
      for %{request: request} <- SessionFixture.load(@session),
          message <- request["messages"] || [],
          text <- message_texts(message["content"]),
          byte_size(text) > 200,
          do: text

    assert length(texts) > 5, "corpus yielded too few text chunks to be a real test"
    texts
  end

  defp message_texts(content) when is_binary(content), do: [content]

  defp message_texts(blocks) when is_list(blocks) do
    for %{"type" => "text", "text" => text} <- blocks, do: text
  end

  defp message_texts(_other), do: []

  # Splices the literal into the chunk at a seeded offset, on a whitespace
  # boundary so the injected value sits in text the way real PII does.
  defp splice(chunk, literal, seed) do
    :rand.seed(:exsss, {seed, 17, 29})
    words = String.split(chunk, " ")
    at = :rand.uniform(max(length(words) - 1, 1))

    {words |> List.insert_at(at, literal) |> Enum.join(" "), at}
  end

  # -- seeded generators ----------------------------------------------------

  defp generate_all(seed) do
    [
      {:email, email(seed)},
      {:phone, phone(seed)},
      {:ssn, ssn(seed)},
      {:card, card(seed)},
      {:api_key, api_key(seed)},
      {:bearer, bearer(seed)},
      {:jwt, jwt(seed)},
      {:ipv4, ipv4(seed)},
      {:ipv6, ipv6(seed)},
      # The two shapes the first detector set missed entirely: an address
      # written the way RFC 5952 says to write it, and a phone number with
      # no separators to key on.
      {:ipv6_compressed, ipv6_compressed(seed)},
      {:e164, e164(seed)},
      {:iban, iban(seed)},
      {:uuid, uuid(seed)},
      {:hex_token, hex_token(seed)},
      {:base64_token, base64_token(seed)},
      {:home_path, home_path(seed)}
    ]
  end

  defp rand_from(seed, salt), do: :rand.seed(:exsss, {seed, salt, 4242})

  defp email(seed) do
    rand_from(seed, 1)
    names = ~w(sam alex kiran jordan casey robin dana lee)
    hosts = ~w(example.com corp.internal mail.example.org startup.example)
    "#{Enum.random(names)}.#{:rand.uniform(999)}@#{Enum.random(hosts)}"
  end

  defp phone(seed) do
    rand_from(seed, 2)

    case rem(seed, 4) do
      0 -> "+1 (#{200 + :rand.uniform(700)}) 555-#{1000 + :rand.uniform(8999)}"
      1 -> "#{200 + :rand.uniform(700)}-555-#{1000 + :rand.uniform(8999)}"
      2 -> "+44 20 7#{100 + :rand.uniform(899)} #{1000 + :rand.uniform(8999)}"
      3 -> "+49 30 #{100_000 + :rand.uniform(899_999)}"
    end
  end

  defp ssn(seed) do
    rand_from(seed, 3)
    "#{100 + :rand.uniform(799)}-#{10 + :rand.uniform(89)}-#{1000 + :rand.uniform(8999)}"
  end

  defp card(seed) do
    rand_from(seed, 4)
    body = [4] ++ Enum.map(1..14, fn _index -> :rand.uniform(10) - 1 end)
    digits = body ++ [luhn_check_digit(body)]

    digits
    |> Enum.chunk_every(4)
    |> Enum.map_join(" ", &Enum.join/1)
  end

  defp luhn_check_digit(body) do
    sum =
      body
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce(0, fn
        {digit, index}, acc when rem(index, 2) == 0 ->
          doubled = digit * 2
          acc + if doubled > 9, do: doubled - 9, else: doubled

        {digit, _index}, acc ->
          acc + digit
      end)

    rem(10 - rem(sum, 10), 10)
  end

  defp api_key(seed) do
    rand_from(seed, 5)

    case rem(seed, 3) do
      0 -> "sk-ant-api03-#{random_token(seed, 32, :base62)}"
      1 -> "ghp_#{random_token(seed, 30, :base62)}"
      2 -> "AKIA#{random_token(seed, 16, :upper_digits)}"
    end
  end

  defp bearer(seed), do: "Bearer #{random_token(seed, 28, :base62)}"

  defp jwt(seed) do
    "eyJ#{random_token(seed, 12, :base64url)}.#{random_token(seed + 1, 20, :base64url)}." <>
      random_token(seed + 2, 16, :base64url)
  end

  defp ipv4(seed) do
    rand_from(seed, 6)
    Enum.map_join(1..4, ".", fn _octet -> :rand.uniform(254) end)
  end

  defp ipv6(seed) do
    rand_from(seed, 7)

    Enum.map_join(1..8, ":", fn _group ->
      Integer.to_string(:rand.uniform(65_535), 16) |> String.downcase()
    end)
  end

  defp ipv6_compressed(seed) do
    rand_from(seed, 13)
    group = fn -> Integer.to_string(:rand.uniform(65_535), 16) |> String.downcase() end

    case rem(seed, 3) do
      0 -> "fe80::#{group.()}"
      1 -> "2001:db8::#{group.()}:#{group.()}"
      2 -> "#{group.()}::#{group.()}"
    end
  end

  defp e164(seed) do
    rand_from(seed, 14)
    "+#{1 + :rand.uniform(98)}#{100_000_000 + :rand.uniform(899_999_999)}"
  end

  defp iban(seed) do
    rand_from(seed, 8)

    "DE#{10 + :rand.uniform(89)}#{Enum.map_join(1..18, "", fn _digit -> :rand.uniform(10) - 1 end)}"
  end

  defp uuid(seed) do
    rand_from(seed, 9)
    hex = fn count -> Enum.map_join(1..count, "", fn _n -> Enum.random(hex_chars()) end) end
    "#{hex.(8)}-#{hex.(4)}-#{hex.(4)}-#{hex.(4)}-#{hex.(12)}"
  end

  defp hex_chars, do: ~w(0 1 2 3 4 5 6 7 8 9 a b c d e f)

  defp hex_token(seed) do
    rand_from(seed, 10)
    Enum.map_join(1..40, "", fn _n -> Enum.random(~w(0 1 2 3 4 5 6 7 8 9 a b c d e f)) end)
  end

  defp base64_token(seed), do: random_token(seed, 44, :base64)

  defp home_path(seed) do
    rand_from(seed, 11)
    "/home/#{Enum.random(~w(sam alex kiran jordan))}#{:rand.uniform(99)}"
  end

  defp random_token(seed, length, alphabet) do
    rand_from(seed, 12)

    chars =
      case alphabet do
        :base62 -> Enum.concat([?a..?z, ?A..?Z, ?0..?9])
        :upper_digits -> Enum.concat([?A..?Z, ?0..?9])
        :base64 -> Enum.concat([?a..?z, ?A..?Z, ?0..?9, [?+, ?/]])
        :base64url -> Enum.concat([?a..?z, ?A..?Z, ?0..?9, [?-, ?_]])
      end

    List.to_string(Enum.map(1..length, fn _n -> Enum.random(chars) end))
  end

  defp digits_only(string), do: String.replace(string, ~r/\D/, "")
end
