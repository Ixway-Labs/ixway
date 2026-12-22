defmodule Ixway.PromptCache.Provider do
  @moduledoc """
  Provider and model capability boundary for request-side cache controls.

  A wire dialect alone does not grant a capability: translated, subscription,
  and compatible endpoints must never inherit native OpenAI controls.
  Additional providers can declare a contract here without changing the
  write decision or raw-byte editor.
  """

  @type contract :: :anthropic_marker | :openai_older_key | :openai_explicit | :none

  @doc "Selects the cache mechanism supported by the dialect and provider options."
  @spec contract(dialect :: atom(), opts :: keyword()) :: contract()
  def contract(:anthropic, _opts), do: :anthropic_marker

  def contract(dialect, opts) when dialect in [:responses, :openai_chat] do
    if Keyword.get(opts, :native_openai, false) do
      model = Keyword.get(opts, :model)

      cond do
        dialect == :responses and explicit_model?(model) -> :openai_explicit
        older_model?(model) -> :openai_older_key
        true -> :none
      end
    else
      :none
    end
  end

  def contract(_dialect, _opts), do: :none

  defp explicit_model?("gpt-" <> rest), do: version_at_least?(rest, 5, 6)
  defp explicit_model?(_), do: false

  defp older_model?("gpt-" <> rest) do
    case version(rest) do
      {major, minor} -> major < 5 or (major == 5 and minor < 6)
      nil -> false
    end
  end

  defp older_model?(_), do: false

  defp version_at_least?(rest, floor_major, floor_minor) do
    case version(rest) do
      {major, minor} -> major > floor_major or (major == floor_major and minor >= floor_minor)
      nil -> false
    end
  end

  defp version(rest) do
    case Regex.run(~r/^(\d+)(?:\.(\d+))?(?:\D|$)/, rest) do
      [_, major, minor] -> {String.to_integer(major), String.to_integer(minor)}
      [_, major] -> {String.to_integer(major), 0}
      _ -> nil
    end
  end
end
