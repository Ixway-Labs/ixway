defmodule IxwayWeb.AskUI do
  @moduledoc """
  Completion synchronization for Ask UI integration tests.

  A question can make several provider requests, execute tools, stream updates
  and persist an audit row. Joining that work is not an assertion that Ask
  answers within the generic one-second LiveView test wait. Keep a bounded
  five-second completion wait here for both hosts; individual tests still
  assert the answer, authority, privacy and audit behavior they exercise.

  Application deadlines and explicit timeout/cancellation assertions are unchanged.
  """

  alias IxwayWeb.AskPanel

  @completion_timeout 5_000

  @doc "Waits for a page or drawer's current question tasks, then renders it."
  @spec await_question(view :: map()) :: String.t()
  def await_question(view) do
    Phoenix.LiveViewTest.render_async(view, @completion_timeout)
  end

  @doc "Delivers an observed loop event to the host's current question component."
  @spec emit_event(view :: map(), event :: term()) :: String.t()
  def emit_event(view, event) do
    {components, _, _} = :sys.get_state(view.pid).components

    {id, question_id} =
      Enum.find_value(components, fn
        {_cid, {AskPanel, id, %{question_id: question_id}, _, _}} when not is_nil(question_id) ->
          {id, question_id}

        _ ->
          nil
      end)

    Phoenix.LiveView.send_update(view.pid, AskPanel, id: id, ask_event: {question_id, event})
    Phoenix.LiveViewTest.render(view)
  end
end
