defmodule Ixway.Observe.SkillText do
  @moduledoc """
  A skill's injected text: which skill it names, and when it is a start of
  that skill that no tool call records (ADR-0289).

  `Ixway.Observe.Invocations` marks the `Base directory for this skill:`
  header as `skill_body` and a typed slash command's record as `command`.
  The `skill_body` name is the directory's basename, which drops a plugin
  namespace (`plug:line-stats` arrives as `line-stats`), so every reader
  names the text the way `Ixway.Observe.InvocationAttribution` names the
  activation it opens:

    1. the `command` marker in the same message, which keeps the namespace;
    2. else the `skill` call whose result is that message;
    3. else the directory basename.

  ## Slash-command starts

  A skill started by typing `/name` makes no tool call. `slash_starts/0`
  counts it from the message that carries both a `command` marker and a
  `skill_body` block. Built-in commands (`/clear`, `/model`) inject no skill
  text, so they never count. A start is dropped when a tool call already
  counts it:

    * the message is a `skill` call's result (Claude Code's `Skill` tool can
      deliver its text with a `command` record), or
    * the same agent made a `skill` call for the same skill in the same turn
      (the model loaded it again after the user typed it). The call is the
      activation, so the pair counts once.

  A start is placed by the request that first carried its message
  (`messages.first_request_id`), as a tool call is placed by its use
  message's request.
  """

  import Ecto.Query

  alias Ixway.Observe.{Agent, Message}

  # The first `command` marker in a message, or NULL.
  defmacrop command_name(message_id) do
    quote do
      fragment(
        """
        (SELECT cmd.invoked_name FROM message_blocks cmd_mb
           JOIN content_blocks cmd ON cmd.hash = cmd_mb.block_hash
          WHERE cmd_mb.message_id = ? AND cmd.invoked_kind = 'command'
          ORDER BY cmd_mb.position LIMIT 1)
        """,
        unquote(message_id)
      )
    end
  end

  @doc """
  The name the skill text in a message carries from that message, or NULL,
  as a `dynamic/2` over the caller's `:message` binding: the message's first
  `command` marker, else the name of the `skill` call whose result the
  message is. Ladder steps 1 and 2; the caller supplies the basename
  fallback. A function, not a macro, so readers take no compile-time
  dependency on this module.
  """
  @spec message_name() :: Ecto.Query.dynamic_expr()
  def message_name do
    dynamic(
      [message: m],
      fragment(
        """
        COALESCE(
          (SELECT cmd.invoked_name FROM message_blocks cmd_mb
             JOIN content_blocks cmd ON cmd.hash = cmd_mb.block_hash
            WHERE cmd_mb.message_id = ? AND cmd.invoked_kind = 'command'
            ORDER BY cmd_mb.position LIMIT 1),
          (SELECT st.invoked_name FROM tool_calls st
            WHERE st.result_message_id = ? AND st.invoked_kind = 'skill'
            ORDER BY st.inserted_at, st.id LIMIT 1))
        """,
        m.id,
        m.id
      )
    )
  end

  @doc """
  The skill a `skill_body` block names for one agent, as a `dynamic/2` over
  the caller's `:attribution` (a token attribution) and `:block` (its
  content block) bindings: the ladder over the agent's first message that
  carried the block, falling back to the block's directory basename. For
  token attributions, which know a block and an agent but not a message.
  """
  @spec block_name() :: Ecto.Query.dynamic_expr()
  def block_name do
    dynamic(
      [attribution: a, block: c],
      fragment(
        """
        COALESCE(
          (SELECT COALESCE(
                    (SELECT cmd.invoked_name FROM message_blocks cmd_mb
                       JOIN content_blocks cmd ON cmd.hash = cmd_mb.block_hash
                      WHERE cmd_mb.message_id = sb_m.id AND cmd.invoked_kind = 'command'
                      ORDER BY cmd_mb.position LIMIT 1),
                    (SELECT st.invoked_name FROM tool_calls st
                      WHERE st.result_message_id = sb_m.id AND st.invoked_kind = 'skill'
                      ORDER BY st.inserted_at, st.id LIMIT 1))
             FROM message_blocks sb_mb
             JOIN messages sb_m ON sb_m.id = sb_mb.message_id
            WHERE sb_mb.block_hash = ? AND sb_m.agent_id = ?
            ORDER BY sb_m.seq LIMIT 1),
          ?)
        """,
        a.block_hash,
        a.agent_id,
        c.invoked_name
      )
    )
  end

  @doc """
  Every slash-command start no tool call counts, one row per message:
  `message_id`, `session_id`, `first_request_id` and `name` (the `command`
  marker, namespace kept). Plain enough for Postgres to pull up as a
  subquery, so a caller's request filter drives the scan.
  """
  @spec slash_starts() :: Ecto.Query.t()
  def slash_starts do
    from(m in Message,
      join: a in Agent,
      on: a.id == m.agent_id,
      where: not is_nil(m.turn_id) and not is_nil(m.first_request_id),
      where:
        fragment(
          """
          EXISTS (SELECT 1 FROM message_blocks sb_mb
                    JOIN content_blocks sb ON sb.hash = sb_mb.block_hash
                   WHERE sb_mb.message_id = ? AND sb.invoked_kind = 'skill_body'
                     AND sb.invoked_name IS NOT NULL)
          """,
          m.id
        ),
      where:
        fragment(
          "NOT EXISTS (SELECT 1 FROM tool_calls lc WHERE lc.result_message_id = ? AND lc.invoked_kind = 'skill')",
          m.id
        ),
      where: not is_nil(command_name(m.id)),
      where:
        fragment(
          """
          NOT EXISTS (
            SELECT 1 FROM tool_calls tc JOIN messages um ON um.id = tc.use_message_id
             WHERE tc.agent_id = ? AND um.turn_id = ? AND tc.invoked_kind = 'skill'
               AND (tc.invoked_name = ?
                    OR right(?, length(tc.invoked_name) + 1) = ':' || tc.invoked_name))
          """,
          m.agent_id,
          m.turn_id,
          command_name(m.id),
          command_name(m.id)
        ),
      select: %{
        message_id: m.id,
        session_id: a.session_id,
        first_request_id: m.first_request_id,
        name: command_name(m.id)
      }
    )
  end
end
