defmodule IxwayWeb.Me.JobsLive do
  @moduledoc "Personal jobs, constrained to current personal ownership or service custody."
  use IxwayWeb, :live_view

  defdelegate mount(params, session, socket), to: IxwayWeb.QueueLive
  defdelegate handle_params(params, url, socket), to: IxwayWeb.QueueLive
  defdelegate handle_info(message, socket), to: IxwayWeb.QueueLive
  defdelegate handle_async(name, result, socket), to: IxwayWeb.QueueLive
  defdelegate handle_event(event, params, socket), to: IxwayWeb.QueueLive
  defdelegate render(assigns), to: IxwayWeb.QueueLive
end
