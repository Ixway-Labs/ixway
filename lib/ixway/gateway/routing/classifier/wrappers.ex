defmodule Ixway.Gateway.Routing.Classifier.Wrappers do
  @moduledoc false

  # Wrapper handling is deliberately an enumerated, typed projection. Adding
  # a tag changes what the judge reads and therefore also requires bumping
  # Ask.ask_revision/0.
  @strip [
    {:claude_code, "<system-reminder>", "</system-reminder>"},
    {:claude_code, "<local-command-caveat>", "</local-command-caveat>"},
    {:claude_code, "<local-command-stdout>", "</local-command-stdout>"}
  ]

  @command_open "<command-name>"
  @command_name_close "</command-name>"
  @command_message_open "<command-message>"
  @command_message_close "</command-message>"
  @command_args_open "<command-args>"
  @command_args_close "</command-args>"

  @command_markers [
    @command_open,
    @command_name_close,
    @command_message_open,
    @command_message_close,
    @command_args_open,
    @command_args_close
  ]

  @control_commands ["/model"]

  @doc "Removes recognized harness wrappers before classifying the user's text."
  @spec project(String.t()) :: String.t()
  def project(text) when is_binary(text) do
    @strip
    |> Enum.reduce(text, fn {_harness, open, close}, acc -> without(acc, open, close) end)
    |> unwrap_commands()
    |> String.trim()
  end

  # A command is recognized only as the complete typed name/message/args
  # trio. That keeps unknown, malformed, and literal XML byte-for-byte intact.
  # The message is harness boilerplate; name and args carry the user's task.
  defp unwrap_commands(text), do: unwrap_commands(text, []) |> IO.iodata_to_binary()

  defp unwrap_commands(text, acc) do
    case String.split(text, @command_open, parts: 2) do
      [tail] ->
        Enum.reverse([tail | acc])

      [before, after_open] ->
        unwrap_command(after_open, before, acc)
    end
  end

  defp unwrap_command(after_open, before, acc) do
    case command(after_open) do
      {:ok, replacement, remainder} ->
        unwrap_commands(remainder, [replacement, before | acc])

      :error ->
        # Once a command-shaped prefix is malformed, preserve it and the
        # remainder byte-for-byte. Looking for a nested opener would turn
        # literal XML inside the malformed value into a command.
        Enum.reverse([after_open, @command_open, before | acc])
    end
  end

  defp command(text) do
    with {:ok, name, rest} <- element(text, @command_name_close),
         true <- command_name?(name),
         {:ok, rest} <- opening(rest, @command_message_open),
         {:ok, message, rest} <- element(rest, @command_message_close),
         {:ok, rest} <- opening(rest, @command_args_open),
         {:ok, args, rest} <- element(rest, @command_args_close),
         true <- unnested?([name, message, args]) do
      name = String.trim(name)
      args = String.trim(args)

      replacement =
        if name in @control_commands do
          ""
        else
          [name, args] |> Enum.reject(&(&1 == "")) |> Enum.join(" ")
        end

      {:ok, replacement, rest}
    else
      _ -> :error
    end
  end

  defp command_name?(name), do: Regex.match?(~r/^\/[^\s<>]+$/u, String.trim(name))

  defp unnested?(parts) do
    Enum.all?(parts, fn part -> Enum.all?(@command_markers, &(not String.contains?(part, &1))) end)
  end

  defp opening(text, open) do
    trimmed = String.trim_leading(text)

    if String.starts_with?(trimmed, open) do
      rest_size = byte_size(trimmed) - byte_size(open)
      {:ok, binary_part(trimmed, byte_size(open), rest_size)}
    else
      :error
    end
  end

  defp element(text, close) do
    case String.split(text, close, parts: 2) do
      [content, rest] -> {:ok, content, rest}
      [_unterminated] -> :error
    end
  end

  # Literal pair matching is non-greedy and repeated. An unterminated open
  # removes nothing, because it may be text the user actually typed.
  defp without(text, open, close) do
    case String.split(text, open, parts: 2) do
      [^text] ->
        text

      [before, rest] ->
        remove_wrapped_pair(text, before, rest, open, close)
    end
  end

  defp remove_wrapped_pair(original, before, rest, open, close) do
    case String.split(rest, close, parts: 2) do
      [_unterminated] -> original
      [_wrapped, remainder] -> before <> without(remainder, open, close)
    end
  end
end
