defmodule Ixway.Observe.ProducerTelemetryTest do
  # Reads the globally shared telemetry handler table, but only as a
  # membership check on the pipeline's own handler id, which nothing in the
  # suite detaches — handlers other tests attach cannot break it, so async.
  use ExUnit.Case, async: true

  alias Ixway.Observe.Pipeline.Producer

  describe "telemetry_handler_id/0" do
    test "names the handler the running producer actually attached" do
      id = Producer.telemetry_handler_id()

      attached_ids =
        Ixway.Observe.event()
        |> :telemetry.list_handlers()
        |> Enum.map(& &1.id)

      assert id in attached_ids,
             "exported handler id #{inspect(id)} is not attached to " <>
               "#{inspect(Ixway.Observe.event())} (attached: #{inspect(attached_ids)}). " <>
               "mix bench.overhead detaches this id to isolate the relay hot path; " <>
               "drift here silently un-isolates the bench"
    end
  end
end
