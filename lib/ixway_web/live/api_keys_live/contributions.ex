defmodule IxwayWeb.ApiKeysLive.Contributions do
  @moduledoc "Subscription custody, available resets and automatic redemption controls."

  use IxwayWeb, :html

  alias IxwayWeb.{Charts, Controls}

  attr :contributions, :list, required: true

  @doc "Shows subscriptions held by the current user and their reset controls."
  @spec contributions(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def contributions(assigns) do
    ~H"""
    <.panel id="my-subscriptions" title="My contributed subscriptions">
      <:info>
        These are credentials explicitly recorded in your custody, not every account your keys can use.
      </:info>
      <p :if={@contributions == []} id="my-subscriptions-empty" class="p-4 text-sm">
        No subscriptions are recorded in your custody.
      </p>
      <ul :if={@contributions != []} class="space-y-3 p-4">
        <li
          :for={account <- @contributions}
          id={"my-subscription-#{account.id}"}
          class="flex flex-wrap items-center justify-between gap-3"
        >
          <div class="min-w-0 break-words">
            <span>{account.label} · {account.state}</span>
            <.subscription_resets
              :if={account.state in ["active", "pending", "paused"]}
              id={"my-subscription-#{account.id}-allowance"}
              allowance={account.reset_allowance}
              reset_policy={account.reset_policy}
            />
            <.subscription_reset_policy :if={is_nil(account.withdrawn_at)} account={account} />
          </div>
          <button
            :if={is_nil(account.withdrawn_at)}
            id={"withdraw-subscription-#{account.id}"}
            type="button"
            class="btn btn-error btn-outline btn-sm"
            phx-click="withdraw_subscription"
            phx-value-id={account.id}
            data-confirm="Withdraw this subscription? This permanently removes the gateway’s live credential. Running requests, the provider session and backups are unaffected."
          >
            Withdraw subscription
          </button>
        </li>
      </ul>
    </.panel>
    """
  end

  defp subscription_resets(assigns) do
    ~H"""
    <div class="mt-1 space-y-1 text-sm text-base-content/70">
      <div :if={@allowance.weekly}>
        <Charts.meter
          id={@id <> "-weekly"}
          label="Weekly allowance"
          unit={:percent}
          value={@allowance.weekly["used_percent"]}
        />
        <p>
          Refreshes <.subscription_time seconds={@allowance.weekly["reset_at"]} />
        </p>
      </div>
      <p :if={@allowance.banked == :unknown}>Banked reset availability unknown</p>
      <p :if={@allowance.banked == :stale}>Banked reset information is stale</p>
      <div :if={is_map(@allowance.banked)}>
        <p>Banked resets available · {@allowance.banked.count}</p>
        <ul :if={@allowance.banked.details != []} class="list-inside list-disc">
          <li :for={reset <- @allowance.banked.details}>
            {subscription_reset_coverage(reset["windows"])} ·
            <%= if reset["expires_at"] do %>
              expires <.subscription_time seconds={reset["expires_at"]} />
              <span :if={expires_before_redemption?(reset, @allowance.weekly, @reset_policy)}>
                · before the automatic redemption window
              </span>
            <% else %>
              no expiry
            <% end %>
          </li>
        </ul>
        <p :if={@allowance.banked.count > length(@allowance.banked.details)}>
          Expiry and coverage unavailable for some resets.
        </p>
      </div>
      <.link
        :if={@allowance.banked != %{count: 0, details: []}}
        href="https://help.openai.com/en/articles/20001498-how-resets-work-in-codex"
        class="link inline-block"
      >How to redeem in Codex</.link>
    </div>
    """
  end

  defp subscription_reset_policy(assigns) do
    id = "banked-reset-#{assigns.account.id}"
    policy = assigns.account.reset_policy

    form =
      to_form(%{"id" => assigns.account.id, "enabled" => map_size(policy) > 0}, as: :banked_reset)

    assigns = assign(assigns, id: id, form: form, policy: policy)

    ~H"""
    <details id={"#{@id}-settings"} class="mt-2 space-y-2">
      <summary class="cursor-pointer text-sm font-medium">
        Automatic reset redemption · {if @form[:enabled].value, do: "On", else: "Off"}
      </summary>
      <.form for={@form} id={@id} phx-submit="save_reset_policy" class="space-y-2">
        <input type="hidden" name={@form[:id].name} value={@form[:id].value} />
        <.input
          type="checkbox"
          field={@form[:enabled]}
          id={"#{@id}-enabled"}
          label="Allow automatic redemption"
        />
        <p class="text-sm text-muted">
          Blocked interactive requests can use a banked reset and restart the weekly and five-hour schedules.
        </p>
        <div class="flex flex-wrap gap-3">
          <div>
            <label for={"#{@id}-lead"} class="text-sm">Redeem within this time before refresh</label>
            <Controls.number
              id={"#{@id}-lead"}
              name="banked_reset[lead_hours]"
              value={Map.get(@policy, "lead_hours", 6)}
              control={%{unit: "hours", min: 1, max: 48, step: 1}}
            />
          </div>
          <div>
            <label for={"#{@id}-reserve"} class="text-sm">Banked resets to keep</label>
            <Controls.number
              id={"#{@id}-reserve"}
              name="banked_reset[reserve]"
              value={Map.get(@policy, "reserve", 1)}
              control={%{unit: "resets", min: 0, max: 1000, step: 1}}
            />
          </div>
        </div>
        <.button class="btn-sm">Save reset preference</.button>
      </.form>
    </details>
    """
  end

  defp expires_before_redemption?(
         %{"expires_at" => expiry},
         %{"reset_at" => refresh},
         %{"lead_hours" => hours}
       ),
       do: expiry <= refresh - hours * 3600

  defp expires_before_redemption?(_reset, _weekly, _policy), do: false

  defp subscription_reset_coverage(["five_hour", "weekly"]), do: "Five-hour and weekly allowance"
  defp subscription_reset_coverage(_), do: "Coverage unknown"

  defp subscription_time(assigns) do
    at = DateTime.from_unix!(assigns.seconds)
    assigns = assign(assigns, :at, at)

    ~H"""
    <time datetime={DateTime.to_iso8601(@at)} data-local-time="second">{IxwayWeb.TimeText.format(
      @at,
      :second
    )}</time>
    """
  end
end
