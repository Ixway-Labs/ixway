defmodule IxwayWeb.ClipboardComponents do
  @moduledoc """
  A copy-to-clipboard block for show-once secrets and configuration.

  Every screen that shows a credential exactly once — the Settings mint
  result, the Connect a harness bundle — renders it through `copy_block/1`,
  so "copy it now" always sits beside a control that does it.

  The copy happens in the browser through a colocated hook and never
  round-trips to the server: the value is already on the page, and sending a
  secret back over the socket to put it on the clipboard would be one more
  place it travels. The Clipboard API is only available in a secure context,
  and a homelab gateway is often served over plain HTTP on a LAN address, so
  the hook falls back to selecting the text for the reader to copy by hand
  and says so, rather than failing silently.
  """

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1]

  @doc """
  A preformatted value with a copy button.

  The value renders in `<pre id="<id>-value">` and the button is
  `#<id>-copy`. `label` names what is copied, for the button's accessible
  name ("Copy model key").
  """
  attr :id, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, default: "value"
  attr :class, :any, default: nil
  attr :wrap, :boolean, default: false, doc: "wrap long lines instead of scrolling them"

  attr :secret, :boolean,
    default: false,
    doc: "a credential shown exactly once: framed in dashed warning and badged \"shown once\""

  @spec copy_block(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def copy_block(assigns) do
    ~H"""
    <div
      id={@id}
      class={["ix-copy min-w-0", @secret && "ix-copy-secret", @class]}
    >
      <span :if={@secret} class="badge badge-warning ix-badge ix-badge-warn shrink-0">
        shown once
      </span>
      <pre
        id={"#{@id}-value"}
        class={[
          "min-w-0 overflow-x-auto pr-20 font-mono text-xs text-base-content",
          if(@secret, do: "flex-1 py-1", else: "p-3"),
          if(@wrap, do: "whitespace-pre-wrap break-all", else: "whitespace-pre")
        ]}
        phx-no-curly-interpolation
      ><%= @value %></pre>
      <button
        type="button"
        id={"#{@id}-copy"}
        phx-hook=".CopyToClipboard"
        data-copy-target={"#{@id}-value"}
        aria-label={"Copy #{@label}"}
        class="btn btn-ghost btn-xs absolute right-1.5 top-1.5 gap-1 bg-base-100/90"
      >
        <.icon name="hero-clipboard-document" class="size-4" />
        <span data-copy-status aria-live="polite">Copy</span>
      </button>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyToClipboard">
        export default {
          mounted() {
            this.el.addEventListener("click", () => this.copy())
          },
          copy() {
            const target = document.getElementById(this.el.dataset.copyTarget)
            if (!target) return
            const text = target.textContent

            if (navigator.clipboard && window.isSecureContext) {
              navigator.clipboard.writeText(text).then(
                () => this.say("Copied"),
                () => this.fallback(target, text)
              )
            } else {
              this.fallback(target, text)
            }
          },
          // Outside a secure context (plain HTTP on a LAN address) the
          // Clipboard API is absent. Try the legacy copy command, and if the
          // browser refuses that too, leave the text selected so one
          // keystroke finishes the job — and say which keystroke.
          fallback(target, text) {
            const scratch = document.createElement("textarea")
            scratch.value = text
            scratch.setAttribute("readonly", "")
            scratch.style.position = "fixed"
            scratch.style.opacity = "0"
            document.body.appendChild(scratch)
            scratch.select()
            let copied = false
            try { copied = document.execCommand("copy") } catch (_error) { copied = false }
            scratch.remove()

            if (copied) {
              this.say("Copied")
            } else {
              const range = document.createRange()
              range.selectNodeContents(target)
              const selection = window.getSelection()
              selection.removeAllRanges()
              selection.addRange(range)
              this.say(navigator.platform.startsWith("Mac") ? "Press ⌘C" : "Press Ctrl+C")
            }
          },
          say(message) {
            const status = this.el.querySelector("[data-copy-status]")
            if (!status) return
            status.textContent = message
            clearTimeout(this.timer)
            this.timer = setTimeout(() => { status.textContent = "Copy" }, 2000)
          },
          destroyed() { clearTimeout(this.timer) }
        }
      </script>
    </div>
    """
  end
end
