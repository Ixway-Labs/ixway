defmodule IxwayWeb.SessionLive.Show.Clock do
  @moduledoc "Session timeline ticks and elapsed or local clock readings."

  alias IxwayWeb.{TimeText, Waterfall}

  # An absolute instant under the reader's clock. `elapsed` has no origin to
  # count from here — a call's issue instant is not a point on the
  # waterfall's axis — so it renders as the reader's wall clock like `local`.
  @doc "Shows an absolute event time where the timeline has no origin."
  @spec stamp(at :: DateTime.t() | nil, clock :: String.t()) ::
          Phoenix.HTML.safe() | String.t() | nil
  def stamp(nil, _clock), do: nil
  def stamp(%DateTime{} = at, _clock), do: TimeText.display(at, :second)

  # A request row: the bar carries both an offset from the axis origin and
  # the instant itself, so neither reading has to be reconstructed.
  @doc "Shows the offset since dispatch or the request’s absolute time."
  @spec bar_stamp(bar :: map(), clock :: String.t()) :: Phoenix.HTML.safe() | String.t() | nil
  def bar_stamp(bar, "elapsed"), do: Waterfall.elapsed(bar.started_ms)
  def bar_stamp(bar, clock), do: stamp(bar.requested_at, clock)

  # The axis, where the date is repeated on every tick and the reader is
  # comparing six labels side by side: time of day only.
  @doc "Keeps elapsed labels or converts an axis offset to a time of day."
  @spec tick_label(tick :: map(), clock :: String.t(), origin :: DateTime.t() | nil) ::
          Phoenix.HTML.safe() | String.t()
  def tick_label(%{label: label}, "elapsed", _origin), do: label
  def tick_label(%{label: label}, _clock, nil), do: label

  def tick_label(%{at_ms: ms}, _clock, %DateTime{} = origin),
    do: origin |> DateTime.add(ms, :millisecond) |> TimeText.display(:clock)

  # What the axis is counting in, said once next to it rather than on every
  # tick.
  @doc "Names the scale used for the timeline."
  @spec clock_caption(clock :: String.t()) :: String.t()
  def clock_caption("elapsed"), do: "elapsed from the first dispatch"
  def clock_caption("local"), do: "your time zone, UTC where the browser does not report one"
end
