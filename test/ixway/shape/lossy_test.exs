defmodule Ixway.Shape.LossyTest do
  @moduledoc """
  The lossy contract as `Ixway.Shape` enforces it: a lossy fold goes
  upstream only with a marker that is the original's own hash, present in
  the replacement, and stored for the request's key — on every turn, memo
  hit or miss. Every other case forwards the client's bytes (Headroom #1307:
  "the agent would act on a fabricated summary").
  """

  # Application env, the shaping memo, the originals store and the session
  # table — global state throughout.
  use ExUnit.Case, async: false

  alias Ixway.LossyTestFamily
  alias Ixway.Shape
  alias Ixway.Shape.{Cache, Marker, Originals, Sessions}
  alias Ixway.ShapingSettings

  @session %{id: "lossy-session", source: "client_header"}
  @owner "11111111-1111-1111-1111-111111111111"
  @policy %{shape: true}
  @no_limits %{ttl_ms: :timer.hours(1), max_entries: 1_000_000, max_bytes: 1_000_000_000}

  setup do
    original = Application.get_env(:ixway, Ixway.Shape)
    # These tests check the lossy contract, not the 20ms production deadline.
    # A deadline kill on a busy runner forwards the client's bytes unshaped.
    Application.put_env(:ixway, Ixway.Shape,
      families: [LossyTestFamily],
      deadline_ms: :timer.seconds(2)
    )

    ShapingSettings.enable()
    System.put_env("IXWAY_SHAPING_RETRIEVAL", "true")
    Cache.clear()
    Sessions.reset()
    Originals.reset()
    LossyTestFamily.misbehave(nil)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Shape, original)
      ShapingSettings.reset()
      System.delete_env("IXWAY_SHAPING_RETRIEVAL")
      Cache.clear()
      Sessions.reset()
      Originals.reset()
      Originals.limit(@no_limits)
      LossyTestFamily.misbehave(nil)
    end)

    :ok
  end

  # Long enough that the marker notice is a saving: the inflation guard
  # applies to lossy folds exactly as to lossless ones.
  @dropped Enum.map_join(1..40, "\n", &"line #{&1} of the part that is dropped and retrievable")
  @content "first line\n" <> @dropped

  defp body(content \\ @content) do
    Jason.encode!(%{
      "model" => "m",
      "messages" => [
        %{
          "role" => "user",
          "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => content}]
        }
      ]
    })
  end

  defp shape(raw \\ body()),
    do: Shape.apply(raw, :chat, :anthropic, @session, @policy, owner: @owner)

  test "a lossy fold forwards a marker the request's key can redeem for the exact original" do
    result = shape()
    assert result.outcome == :shaped

    [block] = result.blocks
    [marker] = block.markers
    assert marker == Marker.id(@dropped)
    assert result.body =~ marker
    assert Originals.fetch(marker, @owner) == {:ok, @dropped}
    assert Originals.fetch(marker, "some-other-key") == :error
  end

  test "the same bytes shape to the same marker on a cold memo — identity is content-addressed" do
    first = shape()
    Cache.clear()
    Originals.reset()
    second = shape()
    assert first.body == second.body
    assert first.blocks == second.blocks
  end

  test "a memo hit re-puts the original, so a swept store is refilled on the next turn" do
    result = shape()
    [%{markers: [marker]}] = result.blocks
    Originals.sweep(%{@no_limits | ttl_ms: -1})
    assert Originals.fetch(marker, @owner) == :error

    again = shape()
    assert again.outcome == :shaped
    assert Originals.fetch(marker, @owner) == {:ok, @dropped}
  end

  test "a marker that is not the original's hash is rejected and the client's bytes go up" do
    LossyTestFamily.misbehave(:bad)
    result = shape()
    assert result.outcome == :unchanged
    assert result.body == body()
    assert Originals.size() == 0
  end

  test "a replacement carrying no marker is rejected outright" do
    LossyTestFamily.misbehave(:unmarked)
    result = shape()
    assert result.outcome == :unchanged
    assert result.body == body()
  end

  test "a full originals store forwards the original this turn rather than a stranded marker" do
    Originals.limit(%{@no_limits | max_entries: 0})
    result = shape()
    assert result.outcome == :unchanged
    assert result.body == body()

    # And the memo did not learn a verdict it could not honor: once there is
    # room, the next turn shapes.
    Originals.limit(@no_limits)
    assert shape().outcome == :shaped
  end

  test "a lossy family is not offered to a session while the retrieval channel is off" do
    System.put_env("IXWAY_SHAPING_RETRIEVAL", "false")
    Sessions.reset()
    assert shape().outcome == :unchanged
    assert Shape.decision(:chat, @session, @policy) == {:shape, []}
  end

  test "the originals are telemetry-visible when a fold is rejected" do
    ref = make_ref()
    parent = self()

    :telemetry.attach(
      ref,
      [:ixway, :shape, :lossy_rejected],
      fn _event, _measure, meta, _ -> send(parent, {:rejected, meta.reason}) end,
      nil
    )

    LossyTestFamily.misbehave(:unmarked)
    shape()
    assert_receive {:rejected, :no_marker}
    :telemetry.detach(ref)
  end
end
