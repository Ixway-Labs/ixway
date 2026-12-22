defmodule Ixway.Observe.PromptThreadTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.PromptThread

  # The shape every one of the 800 ChatML rows on one deployment carries:
  # a system block, a user block, and an open assistant cue.
  @rendered """
  <|im_start|>system
  # Tools

  You may call one or more functions.<|im_end|>
  <|im_start|>user
  Calculate the factorial of the number 5<|im_end|>
  <|im_start|>assistant
  """

  describe "a recognised ChatML prompt" do
    test "reconstructs the blocks and drops the open generation cue" do
      assert {:template, messages} = PromptThread.reconstruct(@rendered)

      assert [
               %{"role" => "system", "content" => system},
               %{"role" => "user", "content" => "Calculate the factorial of the number 5"}
             ] = messages

      assert system =~ "You may call one or more functions."
    end

    test "keeps a closed assistant block, so multi-turn history survives" do
      prompt =
        "<|im_start|>user\nhi<|im_end|>\n" <>
          "<|im_start|>assistant\nhello<|im_end|>\n" <>
          "<|im_start|>user\nagain<|im_end|>\n" <>
          "<|im_start|>assistant\n"

      assert {:template, messages} = PromptThread.reconstruct(prompt)
      assert Enum.map(messages, & &1["role"]) == ~w(user assistant user)
      assert Enum.map(messages, & &1["content"]) == ~w(hi hello again)
    end

    test "keeps a trailing open block that carries a prefill" do
      prompt = "<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\nSure, "

      assert {:template, messages} = PromptThread.reconstruct(prompt)
      assert List.last(messages) == %{"role" => "assistant", "content" => "Sure, "}
    end
  end

  describe "strictness — a mis-parse is worse than one message" do
    test "text before the first marker is unrecognised" do
      assert {:prompt, _one} = PromptThread.reconstruct("preamble\n" <> @rendered)
    end

    test "text between two blocks is unrecognised" do
      prompt = "<|im_start|>user\nhi<|im_end|>\nstray\n<|im_start|>assistant\n"

      assert {:prompt, [%{"content" => ^prompt}]} = PromptThread.reconstruct(prompt)
    end

    test "a start marker inside content is unrecognised, not a nested split" do
      prompt = "<|im_start|>user\nlook: <|im_start|>system<|im_end|>\n<|im_start|>assistant\n"

      assert {:prompt, [%{"content" => ^prompt}]} = PromptThread.reconstruct(prompt)
    end

    test "a role line that is not a bare identifier is unrecognised" do
      prompt = "<|im_start|>not a role\nhi<|im_end|>\n"

      assert {:prompt, [%{"content" => ^prompt}]} = PromptThread.reconstruct(prompt)
    end

    test "a prompt holding only the empty cue falls back rather than reconstructing nothing" do
      prompt = "<|im_start|>assistant\n"

      assert {:prompt, [%{"content" => ^prompt}]} = PromptThread.reconstruct(prompt)
    end
  end

  describe "the fallback" do
    test "is one message holding the whole prompt, never zero" do
      prompt = String.duplicate("You are a helpful assistant. ", 200)

      assert {:prompt, [message]} = PromptThread.reconstruct(prompt)
      assert message == %{"content" => prompt}
    end

    test "carries no role key, so its block hashes as ADR-0029's already did" do
      assert {:prompt, [message]} = PromptThread.reconstruct("plain text")
      refute Map.has_key?(message, "role")
    end

    test "walks a list prompt to one message per entry" do
      assert {:prompt, messages} = PromptThread.reconstruct(["one", "two"])
      assert messages == [%{"content" => ["one"]}, %{"content" => ["two"]}]
    end

    test "pins one list entry to one block, whatever the entry is" do
      # A bare token-id array lifts to three blocks if handed over unwrapped,
      # where ADR-0029's walk made it one `unknown`.
      assert {:prompt, [message]} = PromptThread.reconstruct([[1, 2, 3]])
      assert message == %{"content" => [[1, 2, 3]]}
    end
  end
end
