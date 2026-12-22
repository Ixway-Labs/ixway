defmodule IxwayWeb.OIDCHTML do
  @moduledoc false
  use IxwayWeb, :html

  @doc "Offers the local continuation link for the next sign-in step."
  @spec continue_signin(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def continue_signin(assigns) do
    ~H"""
    <main class="mx-auto max-w-xl space-y-4 p-6">
      <h1 class="text-xl font-semibold">Continue to organization sign-in</h1>
      <.link href={@path} class="btn btn-primary">Open your identity provider</.link>
      <p class="pt-4"><.source_link /></p>
    </main>
    """
  end

  @doc "Presents a candidate identity for review before it is linked to the account."
  @spec enrollment(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def enrollment(assigns) do
    ~H"""
    <main class="mx-auto max-w-xl space-y-4 p-6">
      <h1 class="text-xl font-semibold">Connect organization sign-in</h1>
      <p>Confirm that this provider and account identifier belong to you.</p>
      <dl class="space-y-2">
        <dt class="font-medium">Provider</dt>
        <dd class="break-all">{@identity["issuer"]}</dd>
        <dt class="font-medium">Account identifier</dt>
        <dd class="break-all">{@identity["subject"]}</dd>
      </dl>
      <h2 class="font-semibold">Changes on confirmation</h2>
      <ul class="list-disc space-y-1 pl-5">
        <li>You keep your role and project access.</li>
        <li>Your current sessions end and your personal MCP tokens are revoked.</li>
        <li>
          Your provider replaces your local password and authenticator for future sign-ins and verification.
        </li>
      </ul>
      <.form for={%{}} action={~p"/auth/enrollment/confirm"} method="post">
        <input type="hidden" name="review" value={@review} />
        <button name="decision" value="confirm" class="btn btn-primary">Replace my local sign-in</button>
        <button name="decision" value="cancel" class="btn btn-ghost">Keep local sign-in</button>
      </.form>
      <p class="pt-4"><.source_link /></p>
    </main>
    """
  end
end
