# Times the fixture redactor over doubling input sizes, on synthetic bytes.
#
#     MIX_ENV=test mix run --no-start scripts/fixtures/redaction_scaling.exs [LARGEST_KIB]
#
# Each row doubles the one before it, so a linear redactor shows a ratio near
# 2 and a quadratic one a ratio near 4. Compare ratios, not milliseconds: the
# times belong to the machine that ran them. The default largest size is the
# default capture limit, 4096 KiB.

alias Ixway.Observe.Redactor

largest =
  case System.argv() do
    [] -> 4096
    [kib] -> String.to_integer(kib)
  end

sizes = Enum.map(4..0//-1, &(div(largest, Integer.pow(2, &1)) * 1024))
phrase = "synthetic words on a line\nand more after it. "

prose = fn size ->
  phrase |> String.duplicate(div(size, byte_size(phrase)) + 1) |> binary_part(0, size)
end

frame = &("data: " <> Jason.encode!(&1) <> "\n\n")

# The frame count grows with the size here; each frame stays about the same.
stream = fn event ->
  fn size ->
    count = div(size, byte_size(frame.(event.(0))))
    Enum.map_join(1..count, &frame.(event.(&1)))
  end
end

anthropic = fn _n ->
  %{
    "type" => "content_block_delta",
    "index" => 0,
    "delta" => %{"type" => "text_delta", "text" => phrase}
  }
end

chat = fn _n -> %{"choices" => [%{"index" => 0, "delta" => %{"content" => phrase}}]} end

# Every chunk has two choices with two tool calls each.
calls = fn _n ->
  calls = for index <- 0..1, do: %{"index" => index, "function" => %{"arguments" => "words "}}
  %{"choices" => for(index <- 0..1, do: %{"index" => index, "delta" => %{"tool_calls" => calls}})}
end

responses = fn n ->
  %{
    "type" => "response.output_text.delta",
    "output_index" => rem(n, 1000),
    "content_index" => 0,
    "delta" => phrase
  }
end

# One JSON string sent in many pieces, which is decoded and masked as a value.
arguments = fn size ->
  piece = &frame.(%{"type" => "response.function_call_arguments.delta", "delta" => &1})
  count = div(size, byte_size(piece.("words ")))
  piece.(~s({"text":")) <> String.duplicate(piece.("words "), count) <> piece.(~s("}))
end

shapes = [
  {"opaque request body", prose, &Redactor.text/2},
  {"one opaque event", &("data: " <> String.replace(prose.(&1), "\n", " ") <> "\n\n"),
   &Redactor.sse/2},
  {"Anthropic text deltas", stream.(anthropic), &Redactor.sse/2},
  {"Chat Completions text deltas", stream.(chat), &Redactor.sse/2},
  {"Chat Completions calls, 2 in each of 2 choices", stream.(calls), &Redactor.sse/2},
  {"Responses text deltas over 1000 items", stream.(responses), &Redactor.sse/2},
  {"Responses argument deltas of one call", arguments, &Redactor.sse/2}
]

key = Redactor.new_key()

median = fn run ->
  times =
    for _ <- 1..3 do
      :erlang.garbage_collect()
      run |> :timer.tc() |> elem(0)
    end

  times |> Enum.sort() |> Enum.at(1)
end

for {name, build, redact} <- shapes do
  IO.puts("\n#{name}\n     KiB          ms   ratio")

  Enum.reduce(sizes, nil, fn size, previous ->
    input = build.(size)
    micros = median.(fn -> redact.(input, key) end)
    ratio = if previous, do: :erlang.float_to_binary(micros / previous, decimals: 2), else: "-"

    IO.puts(
      String.pad_leading("#{div(size, 1024)}", 8) <>
        String.pad_leading(:erlang.float_to_binary(micros / 1000, decimals: 1), 12) <>
        String.pad_leading(ratio, 8)
    )

    micros
  end)
end
