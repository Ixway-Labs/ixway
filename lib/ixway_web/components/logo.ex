defmodule IxwayWeb.Logo do
  @moduledoc """
  The ixway logo as inline SVG, so each part takes `currentColor` and follows
  the theme.

  The path data is copied from the logo kit in `design/telemetry/brand/svg/`,
  which `design/telemetry/brand/source/build.py` generates from the stroke
  geometry. The release image does not contain `design/`, so the paths live
  here; `IxwayWeb.LogoTest` fails when they drift from the kit. Change the
  kit, then copy the `d` and `viewBox` attributes across.
  """
  use Phoenix.Component

  @mark_view_box "0 0 38.4 34.4"
  @mark_path "M13.13 14L5.971 1.6A3.2 3.2 0 0 0 0.429 4.8L7.588 17.2L0.429 29.6" <>
               "A3.2 3.2 0 0 0 5.971 32.8L13.13 20.4L25.27 20.4L32.429 32.8A3.2 3.2 0 0 0 37.971 29.6" <>
               "L30.812 17.2L37.971 4.8A3.2 3.2 0 0 0 32.429 1.6L25.27 14Z"

  # The mark at its standard weight (stroke 5.4), for 24px and up.
  @flow_mark_view_box "0 0 37.4 33.4"
  @flow_mark_path "M12.342 14L5.038 1.35A2.7 2.7 0 0 0 0.362 4.05L7.665 16.7L0.362 29.35" <>
                    "A2.7 2.7 0 0 0 5.038 32.05L12.342 19.4L25.058 19.4L32.362 32.05" <>
                    "A2.7 2.7 0 0 0 37.038 29.35L29.735 16.7L37.038 4.05A2.7 2.7 0 0 0 32.362 1.35" <>
                    "L25.058 14Z"

  @wordmark_view_box "0 0 119.6 45.6"
  @wordmark_path "M90.6 11.4L90.6 33.4C90.6 34.615 89.615 35.6 88.4 35.6" <>
                   "C87.185 35.6 86.2 34.615 86.2 33.4L86.2 32.239C83.865 34.329 80.781 35.6 77.4 35.6" <>
                   "C70.11 35.6 64.2 29.69 64.2 22.4C64.2 15.11 70.11 9.2 77.4 9.2" <>
                   "C80.781 9.2 83.865 10.471 86.2 12.561L86.2 11.4C86.2 10.185 87.185 9.2 88.4 9.2" <>
                   "C89.615 9.2 90.6 10.185 90.6 11.4ZM62.6 11.4C62.6 11.618 62.568 11.829 62.509 12.027" <>
                   "L56.535 33.933C56.297 34.89 55.431 35.6 54.4 35.6" <>
                   "C53.369 35.6 52.503 34.89 52.265 33.933L48.4 19.761L44.535 33.933" <>
                   "C44.297 34.89 43.431 35.6 42.4 35.6C41.369 35.6 40.503 34.89 40.265 33.933" <>
                   "L34.291 12.027C34.232 11.829 34.2 11.618 34.2 11.4C34.2 10.185 35.185 9.2 36.4 9.2" <>
                   "C37.431 9.2 38.297 9.91 38.535 10.867L42.4 25.039L46.265 10.867" <>
                   "C46.503 9.91 47.369 9.2 48.4 9.2C49.431 9.2 50.297 9.91 50.535 10.867L54.4 25.039" <>
                   "L58.265 10.867C58.503 9.91 59.369 9.2 60.4 9.2C61.615 9.2 62.6 10.185 62.6 11.4Z" <>
                   "M119.6 11.4C119.6 11.769 119.509 12.118 119.348 12.423L108.389 34.341" <>
                   "C108.376 34.369 108.362 34.396 108.348 34.423L103.389 44.341" <>
                   "C103.036 45.085 102.278 45.6 101.4 45.6C100.185 45.6 99.2 44.615 99.2 43.4" <>
                   "C99.2 43.031 99.291 42.682 99.452 42.377L103.94 33.4L93.452 12.423" <>
                   "C93.291 12.118 93.2 11.769 93.2 11.4C93.2 10.185 94.185 9.2 95.4 9.2" <>
                   "C96.278 9.2 97.036 9.715 97.389 10.459L106.4 28.481L115.411 10.459" <>
                   "C115.764 9.715 116.522 9.2 117.4 9.2C118.615 9.2 119.6 10.185 119.6 11.4ZM31.1 33.4" <>
                   "C31.1 34.615 30.115 35.6 28.9 35.6C28.207 35.6 27.589 35.28 27.186 34.779L19.9 25.874" <>
                   "L12.614 34.779C12.211 35.28 11.593 35.6 10.9 35.6C9.685 35.6 8.7 34.615 8.7 33.4" <>
                   "C8.7 32.866 8.891 32.376 9.207 31.995L17.057 22.4L9.207 12.805" <>
                   "C8.891 12.424 8.7 11.934 8.7 11.4C8.7 10.185 9.685 9.2 10.9 9.2" <>
                   "C11.593 9.2 12.211 9.52 12.614 10.021L19.9 18.926L27.186 10.021" <>
                   "C27.589 9.52 28.207 9.2 28.9 9.2C30.115 9.2 31.1 10.185 31.1 11.4" <>
                   "C31.1 11.934 30.909 12.424 30.593 12.806L22.743 22.4L30.593 31.995" <>
                   "C30.909 32.376 31.1 32.866 31.1 33.4ZM86.2 22.4C86.2 17.54 82.26 13.6 77.4 13.6" <>
                   "C72.54 13.6 68.6 17.54 68.6 22.4C68.6 27.26 72.54 31.2 77.4 31.2" <>
                   "C82.26 31.2 86.2 27.26 86.2 22.4ZM5.1 11.4L5.1 33.4C5.1 34.615 4.115 35.6 2.9 35.6" <>
                   "C1.685 35.6 0.7 34.615 0.7 33.4L0.7 11.4C0.7 10.185 1.685 9.2 2.9 9.2" <>
                   "C4.115 9.2 5.1 10.185 5.1 11.4ZM5.8 2.9C5.8 4.502 4.502 5.8 2.9 5.8" <>
                   "C1.298 5.8 0 4.502 0 2.9C0 1.298 1.298 0 2.9 0C4.502 0 5.8 1.298 5.8 2.9Z"

  @stacked_view_box "0 0 119.6 120.75"
  @stacked_path "M50.263 21L39.307 2.025A4.05 4.05 0 0 0 32.293 6.075L43.248 25.05" <>
                  "L32.293 44.025A4.05 4.05 0 0 0 39.307 48.075L50.263 29.1L69.337 29.1" <>
                  "L80.293 48.075A4.05 4.05 0 0 0 87.307 44.025L76.352 25.05L87.307 6.075" <>
                  "A4.05 4.05 0 0 0 80.293 2.025L69.337 21ZM90.6 86.55L90.6 108.55" <>
                  "C90.6 109.765 89.615 110.75 88.4 110.75C87.185 110.75 86.2 109.765 86.2 108.55" <>
                  "L86.2 107.389C83.865 109.479 80.781 110.75 77.4 110.75" <>
                  "C70.11 110.75 64.2 104.84 64.2 97.55C64.2 90.26 70.11 84.35 77.4 84.35" <>
                  "C80.781 84.35 83.865 85.621 86.2 87.711L86.2 86.55" <>
                  "C86.2 85.335 87.185 84.35 88.4 84.35C89.615 84.35 90.6 85.335 90.6 86.55Z" <>
                  "M62.6 86.55C62.6 86.768 62.568 86.979 62.509 87.177L56.535 109.083" <>
                  "C56.297 110.04 55.431 110.75 54.4 110.75" <>
                  "C53.369 110.75 52.503 110.04 52.265 109.083L48.4 94.911L44.535 109.083" <>
                  "C44.297 110.04 43.431 110.75 42.4 110.75" <>
                  "C41.369 110.75 40.503 110.04 40.265 109.083L34.291 87.177" <>
                  "C34.232 86.979 34.2 86.768 34.2 86.55C34.2 85.335 35.185 84.35 36.4 84.35" <>
                  "C37.431 84.35 38.297 85.06 38.535 86.017L42.4 100.189L46.265 86.017" <>
                  "C46.503 85.06 47.369 84.35 48.4 84.35C49.431 84.35 50.297 85.06 50.535 86.017" <>
                  "L54.4 100.189L58.265 86.017C58.503 85.06 59.369 84.35 60.4 84.35" <>
                  "C61.615 84.35 62.6 85.335 62.6 86.55ZM119.6 86.55" <>
                  "C119.6 86.919 119.509 87.268 119.348 87.573L108.389 109.491" <>
                  "C108.376 109.519 108.362 109.546 108.348 109.573L103.389 119.491" <>
                  "C103.036 120.235 102.278 120.75 101.4 120.75" <>
                  "C100.185 120.75 99.2 119.765 99.2 118.55" <>
                  "C99.2 118.181 99.291 117.832 99.452 117.527L103.94 108.55L93.452 87.573" <>
                  "C93.291 87.268 93.2 86.919 93.2 86.55C93.2 85.335 94.185 84.35 95.4 84.35" <>
                  "C96.278 84.35 97.036 84.865 97.389 85.609L106.4 103.631L115.411 85.609" <>
                  "C115.764 84.865 116.522 84.35 117.4 84.35" <>
                  "C118.615 84.35 119.6 85.335 119.6 86.55ZM31.1 108.55" <>
                  "C31.1 109.765 30.115 110.75 28.9 110.75" <>
                  "C28.207 110.75 27.589 110.43 27.186 109.929L19.9 101.024L12.614 109.929" <>
                  "C12.211 110.43 11.593 110.75 10.9 110.75C9.685 110.75 8.7 109.765 8.7 108.55" <>
                  "C8.7 108.016 8.891 107.526 9.207 107.145L17.057 97.55L9.207 87.955" <>
                  "C8.891 87.574 8.7 87.084 8.7 86.55C8.7 85.335 9.685 84.35 10.9 84.35" <>
                  "C11.593 84.35 12.211 84.67 12.614 85.171L19.9 94.076L27.186 85.171" <>
                  "C27.589 84.67 28.207 84.35 28.9 84.35C30.115 84.35 31.1 85.335 31.1 86.55" <>
                  "C31.1 87.084 30.909 87.574 30.593 87.956L22.743 97.55L30.593 107.145" <>
                  "C30.909 107.526 31.1 108.016 31.1 108.55ZM86.2 97.55" <>
                  "C86.2 92.69 82.26 88.75 77.4 88.75C72.54 88.75 68.6 92.69 68.6 97.55" <>
                  "C68.6 102.41 72.54 106.35 77.4 106.35C82.26 106.35 86.2 102.41 86.2 97.55Z" <>
                  "M5.1 86.55L5.1 108.55C5.1 109.765 4.115 110.75 2.9 110.75" <>
                  "C1.685 110.75 0.7 109.765 0.7 108.55L0.7 86.55" <>
                  "C0.7 85.335 1.685 84.35 2.9 84.35C4.115 84.35 5.1 85.335 5.1 86.55ZM5.8 78.05" <>
                  "C5.8 79.652 4.502 80.95 2.9 80.95C1.298 80.95 0 79.652 0 78.05" <>
                  "C0 76.448 1.298 75.15 2.9 75.15C4.502 75.15 5.8 76.448 5.8 78.05Z"

  @doc "The kit file each component is drawn from, mapped to its viewBox and path data."
  @spec sources() :: %{Path.t() => {view_box :: String.t(), path :: String.t()}}
  def sources do
    %{
      "ixway-mark-small-current.svg" => {@mark_view_box, @mark_path},
      "ixway-mark-current.svg" => {@flow_mark_view_box, @flow_mark_path},
      "ixway-wordmark-current.svg" => {@wordmark_view_box, @wordmark_path},
      "ixway-lockup-stacked-current.svg" => {@stacked_view_box, @stacked_path}
    }
  end

  @doc """
  The mark inside the lime brand chip (`ix-brand-mark`). The chip sets the
  size and the mark fills 72% of it, so a 22px sidebar chip and a 40px
  sign-in chip need no other change. Decorative: the wordmark beside it, or
  the surrounding label, names the product.
  """
  attr :class, :any, default: nil
  attr :rest, :global

  @spec brand_mark(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def brand_mark(assigns) do
    assigns = assign(assigns, view_box: @mark_view_box, path: @mark_path)

    ~H"""
    <span class={["ix-brand-mark", @class]} aria-hidden="true" {@rest}>
      <svg viewBox={@view_box} width="16" height="14" focusable="false">
        <path fill="currentColor" d={@path} />
      </svg>
    </span>
    """
  end

  @doc """
  The drawn wordmark (`ix-wordmark`). It is 1.1em tall, so it scales with the
  font size of whatever holds it. Never typeset the name where this belongs.

  Both components carry `width`/`height` attributes at their sidebar size. CSS
  overrides them; they only matter when the stylesheet is missing or stale,
  which would otherwise collapse an SVG with no intrinsic size.
  """
  attr :class, :any, default: nil
  attr :rest, :global

  @spec wordmark(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def wordmark(assigns) do
    assigns = assign(assigns, view_box: @wordmark_view_box, path: @wordmark_path)

    ~H"""
    <svg
      class={["ix-wordmark", @class]}
      viewBox={@view_box}
      width="52"
      height="20"
      role="img"
      aria-label="ixway"
      {@rest}
    >
      <path fill="currentColor" d={@path} />
    </svg>
    """
  end

  @doc """
  The stacked lockup (`ix-lockup-stacked`): the mark above the wordmark, for
  the square-ish spaces with room around them, the sign-in and error pages.
  One colour, `currentColor`; CSS sets the width and the kit's rules set its
  floor, 64px wide with half the mark's height clear on every side.
  """
  attr :class, :any, default: nil
  attr :rest, :global

  @spec lockup_stacked(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def lockup_stacked(assigns) do
    assigns = assign(assigns, view_box: @stacked_view_box, path: @stacked_path)

    ~H"""
    <svg
      class={["ix-lockup-stacked", @class]}
      viewBox={@view_box}
      width="96"
      height="97"
      role="img"
      aria-label="ixway"
      {@rest}
    >
      <path fill="currentColor" d={@path} />
    </svg>
    """
  end

  @doc """
  The mark carrying traffic (`ix-flow-mark`, ADR-0219). Packets enter the two
  left arms, cross the bridge and leave by the two right arms, shrinking from
  dashes to dots on the way. The `FlowMark` hook cuts them out of this path
  through a mask, so the outline is never redrawn and the mark stays one
  colour. Rendered, it is the plain mark: that is what shows without
  JavaScript, under reduced motion, while `paused` and while the socket is
  down.

  `rate` is an observed request rate in requests per second. The hook maps it
  to a packet rate, and 0 holds the mark still, so the motion is a reading:
  never pass a rate nothing measured. Use it 40px tall or larger; below that
  a packet is under 2px wide.
  """
  attr :id, :string, required: true
  attr :rate, :any, default: 0, doc: "observed requests per second"
  attr :paused, :boolean, default: false
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(x y width height)

  @spec flowing_mark(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def flowing_mark(assigns) do
    assigns =
      assign(assigns,
        view_box: @flow_mark_view_box,
        path: @flow_mark_path,
        rate: assigns.rate |> Kernel.*(1.0) |> max(0.0) |> Float.round(2)
      )

    ~H"""
    <svg
      id={@id}
      class={["ix-flow-mark", @class]}
      viewBox={@view_box}
      phx-hook="FlowMark"
      phx-update="ignore"
      data-rate={@rate}
      data-paused={to_string(@paused)}
      role="img"
      aria-label="ixway"
      focusable="false"
      {@rest}
    >
      <path fill="currentColor" d={@path} />
    </svg>
    """
  end
end
