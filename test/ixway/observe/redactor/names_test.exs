defmodule Ixway.Observe.Redactor.NamesTest do
  @moduledoc """
  Which names an export keeps. The rule has to tell a field name with a digit
  in it from an identifier, so it is measured both ways: against ordinary
  names, and against random identifiers drawn with a fixed seed.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Redactor.Names

  @ordinary ~w(addressLine1 addressLine2 phoneNumber1 s3BucketName ec2InstanceId sha256Checksum
               base64EncodedImage oauth2ClientId iso8601Timestamp x509Certificate md5HashOfFile
               sha256ChecksumAlgorithm ipv4Address utf8Encoding http2Enabled k8sClusterName
               h264VideoCodec p95LatencyMs last30DaysTotal base64ToUint8Array line1Column2
               maxLength16Bytes instruction3Text background2Color oauth2AccessTokenUrl
               ephemeral_5m_input_tokens partial_image_b64 comparison_reusable_tokens
               numberOfConcurrentBackgroundTasks alex_sample $ref x1)

  test "ordinary field names are kept" do
    assert Enum.reject(@ordinary, &Names.field?/1) == []
  end

  test "numbers are found across separators" do
    for name <- ~w(card_4111_1111_1111_1111 ssn_123_45_6789 phone-555-014-2377 phone_15550142377
                   alexsample19800101),
        do: refute(Names.field?(name), "#{name} was kept")
  end

  test "credentials and tokens split by separators are masked" do
    for name <- ~w(sk-ant-api03-AbCdEf0123456789 SG-abcdefghijkl-mnopqrstuvwx
                   sk_live_abcdefghijklmnop Zm9vYmFy-Zm9v_Mm9v-Nm9vYmFy
                   d41d8cd98f00b204e9800998ecf8427e
                   AROAEXAMPLEROLENAME2 AIDAEXAMPLEUSERNAME2),
        do: refute(Names.field?(name), "#{name} was kept")
  end

  test "most random identifiers are masked" do
    lower = Enum.concat(?a..?z, ?0..?9)
    mixed = Enum.concat(lower, ?A..?Z)

    for {alphabet, length, least} <- [
          {mixed, 16, 0.91},
          {mixed, 22, 0.96},
          {lower, 12, 0.84},
          {lower, 16, 0.91},
          {~c"0123456789abcdef", 16, 0.99}
        ] do
      rate = masked_rate(List.to_tuple(alphabet), length)
      assert rate >= least, "#{length} of #{length(alphabet)} characters: #{rate}"
    end
  end

  test "a schema reference gives the names it goes through, decoded" do
    assert Names.pointer("#") == {:ok, []}

    assert Names.pointer("#/$defs/List%3CAlex%3E/items/0") ==
             {:ok, ["$defs", "List<Alex>", "items", "0"]}

    assert Names.pointer("#/properties/a~1b~01") == {:ok, ["properties", "a/b~1"]}

    for other <- ["#alex", "https://example.com/a", "#/a~2", nil],
        do: assert(Names.pointer(other) == :error)
  end

  defp masked_rate(alphabet, length) do
    {masked, _state} =
      Enum.map_reduce(1..10_000, :rand.seed_s(:exsss, {1, 2, 3}), fn _nth, state ->
        {characters, state} =
          Enum.map_reduce(1..length, state, fn _at, state ->
            {at, state} = :rand.uniform_s(tuple_size(alphabet), state)
            {elem(alphabet, at - 1), state}
          end)

        {if(Names.secret?(List.to_string(characters)), do: 1, else: 0), state}
      end)

    Enum.sum(masked) / 10_000
  end
end
