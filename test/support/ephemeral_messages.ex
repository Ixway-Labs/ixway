defmodule Ixway.EphemeralMessages do
  @moduledoc false
  def text(content), do: %{"type" => "text", "text" => content}

  def user(blocks), do: %{"role" => "user", "content" => blocks}
  def assistant(blocks), do: %{"role" => "assistant", "content" => blocks}

  def tool_use(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  def tool_result(id, content),
    do: %{"type" => "tool_result", "tool_use_id" => id, "content" => content}

  def body(messages), do: %{"model" => "claude-x", "messages" => messages}
end
