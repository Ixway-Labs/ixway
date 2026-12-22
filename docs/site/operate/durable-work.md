# Durable work

Durable work is inference ixway holds in the database and runs later: batch
submissions, collected requests and work scheduled for a future window. Four
views show it, each to a different audience.

**Who can do this:** depends on the view; see the table below. Every control
also needs recent authentication.

**What you need first:** a batch submission. See
[durable batches](routing-and-batches.md#durable-batches) and
[why a page is empty](why-is-this-page-empty.md).

## Which view to open {: #which-view}

| View | Open it if you are | It shows |
|---|---|---|
| **Personal › Jobs** (`/me/jobs`) | Anyone signed in | Your own submissions, or a service key you hold custody of |
| **Organization › Observe › Work › Workload** (`/workload`) | A reader of a project's aggregates, such as a project lead or analyst | Backlog and seven-day outcomes per project. Read-only |
| **Jobs, project scope** (`/workload/jobs`) | A project reader who may also identify people | The job board for those projects. A project administrator can act on it |
| **Gateway › Jobs** (`/gateway/queue`) | An Owner, Platform operator or Security admin who may identify people | Every project's jobs. An Owner or Platform operator can act on it |

The full scope and authority of each view is in
[inspect and manage queued work](routing-and-batches.md#inspect-and-manage-queued-work).
No view loads credentials, prompts or results.

## Read the job board {: #board}

The Personal, project and Gateway views share one board, titled **Jobs**. The line under the heading names the scope: `mine`, `project` or `gateway`.

1. Open the view for your role.
2. Search with **Find job, request, key or model**, or filter by **State**
   and **Project**. To open one submission directly, enter its **Submission
   ID** and choose **Open submission**.
3. Read the six lanes: **Needs attention**, **Running**, **Ready**,
   **Collecting**, **Scheduled** and **Paused**.
4. Select a card to open its inspector.
5. **Check:** the line under the title reads "… active requests · updated"
   with the current time.

<figure class="ix-shot"><img class="ix-shot-light" src="images/gateway-queue-submission-selected-light.webp" alt="Gateway › Jobs: the backlog summary, the Submission inspector for the selected card with its State and next step, Planned eligibility, Projected cost and Result, and the lanes from Needs attention to Paused." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/gateway-queue-submission-selected-dark.webp" alt="Gateway › Jobs: the backlog summary, the Submission inspector for the selected card with its State and next step, Planned eligibility, Projected cost and Result, and the lanes from Needs attention to Paused." width="1440" loading="lazy"></figure>

The board refreshes every five seconds. On the project and Gateway views,
**Freeze view** stops sampling and **Refresh** reads once. **Recent outcomes** keeps the latest 20 finished
submissions from the last seven days, failures and cancellations included.

The inspector shows each request's **State and next step**, **Planned
eligibility**, **Projected cost** and **Result**. Projected cost is a
**Scheduling estimate** from the scheduler, not a charge; unknown cost shows
as a dash. Projected dispatch turns are fair-share claims across keys. They do
not predict completion order or a provider's own order.

## Manage a submission {: #manage}

A submission's custodian on the Personal view, a project administrator on the
project view, or an Owner or Platform operator on the Gateway view can act on it.

1. Select the submission, not a whole collection.
2. Choose **Pause pending**, **Resume pending**, **Release hold** or **Cancel
   submission**. Each button names how many pending requests it affects.
3. If the page says the action needs recent authentication, sign in again
   and retry.
4. **Check:** the card moves to its new lane. Each action is audited.

**Pause pending** leaves running requests and provider reconciliation alone.
**Release hold** removes collection and planned-window holds; routing, budgets
and capacity still apply.

> #### Cancelling can still cost money {: .warning}
>
> Cancellation after dispatch is best effort. A provider can still finish the
> work and charge for it.

## Read Workload {: #workload}

**Workload** is a report, not a board. Its window picker offers **24h** and
**7d**, with **7d** the default: batch submissions are kept for seven days, so
a longer window would silently return less than it names. A link that names a
longer window opens on **7d**.

- **Delivery outcomes** counts completed, unsuccessful and cancelled requests
  over the chosen window. Unsuccessful includes failed, interrupted, expired
  and unauthorized requests.
- **Project workload** lists each project's **Pending**, **Running**,
  **Oldest pending**, **Expiring in 5m**, **Expired attempts**, and the
  **Completed**, **Unsuccessful** and **Cancelled** counts for the chosen
  window. The backlog columns are current state, whatever the window.
- **Inspect jobs →** opens the project jobs view when you may identify people there.
  Otherwise the column reads **Aggregate access**.

Workload links to Spend and Savings for eligible readers. It does not join a
job to its cost; completion time and business value need separate evidence.

## If it's empty {: #if-empty}

- **No matching active work:** nothing is queued, or a filter hides it.
  Clear the search, or submit through the batch API.
- **"Batch admission and new claims are paused":** batches are turned off for
  the instance. Known provider work keeps reconciling. See
  [durable batches](routing-and-batches.md#durable-batches).
- **No projects in this scope** on Workload: you hold no aggregate grant on a
  project. Open **Your jobs →** instead.
- **Queue will not open:** you lack the operator access above.

## Related {: #related}

- [Economic routing and inference queues](routing-and-batches.md)
- [Check gateway health](gateway-health.md#batch-and-placement)
- [Provider health and capacity](provider-health-and-capacity.md)
