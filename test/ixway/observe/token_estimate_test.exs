defmodule Ixway.Observe.TokenEstimateTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.TokenEstimate

  describe "tokens/1" do
    test "is zero for empty content and grows with length" do
      assert TokenEstimate.tokens(%{block_type: "text", char_len: 0}) == 0
      assert TokenEstimate.tokens(%{block_type: "text", char_len: 1}) >= 1

      short = TokenEstimate.tokens(%{block_type: "text", char_len: 400})
      long = TokenEstimate.tokens(%{block_type: "text", char_len: 4_000})
      assert long > short
    end

    test "JSON-shaped blocks are denser than prose at equal length" do
      prose = TokenEstimate.tokens(%{block_type: "text", char_len: 10_000})
      json = TokenEstimate.tokens(%{block_type: "tool_result", char_len: 10_000})
      assert json > prose
    end

    test "an unknown block type still gets an estimate rather than crashing" do
      assert TokenEstimate.tokens(%{block_type: "something_new", char_len: 3_000}) > 0
    end

    test "images with known dimensions use the patch formula" do
      # 1120 / 28 = 40 patches a side.
      assert TokenEstimate.tokens(%{block_type: "image", image_w: 1120, image_h: 1120}) == 1600
    end

    test "images without dimensions fall back to a fixed budget" do
      assert TokenEstimate.tokens(%{block_type: "image", char_len: 200_000}) ==
               TokenEstimate.image_fallback_tokens()
    end
  end

  describe "calibration" do
    test "the blended ratio over a JSON-heavy mix lands near the measured corpus median" do
      # Real traffic measured a median of 2.74 chars/token on Claude
      # Code roots whose bytes were roughly 40% JSON-shaped. A mix in that
      # proportion should estimate within a few percent of it — this is what
      # pins the constants to the measurement rather than to folklore.
      chars = 100_000

      tokens =
        TokenEstimate.tokens(%{block_type: "tool_result", char_len: div(chars * 4, 10)}) +
          TokenEstimate.tokens(%{block_type: "text", char_len: div(chars * 6, 10)})

      ratio = chars / tokens
      assert_in_delta ratio, 2.74, 0.2
    end
  end
end
