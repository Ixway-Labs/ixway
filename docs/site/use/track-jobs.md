# Track your jobs

**Jobs** shows the durable batch work you submitted: what is waiting,
running or finished, and the result of each request. You can pause,
release or cancel a submission from it.

**Who can do this:** anyone signed in. The board lists submissions made
with keys you own or are custodian of, in projects you may read. Pausing,
releasing or cancelling needs current custody of the submission and a
recent sign-in. Viewing a result also needs access to your own captured
content, or to that project's; a finance account never sees results.

**What you need first:** a submission to the batch API with your key. See
[durable batches](routing-and-batches.md) and
[why is this page empty?](why-is-this-page-empty.md#traffic).

## Submit a job {: #submit}

Jobs come only from `POST /v1/ixway/batches`. A synchronous request with a
batch priority hint is not a job.

```http
POST /v1/ixway/batches
x-ixway-key: <YOUR_KEY>
Content-Type: application/json

{
  "idempotency_key": "daily-summary-2026-12-04",
  "name": "Daily summaries",
  "requests": [{
    "custom_id": "summary-1",
    "path": "/v1/messages",
    "body": {"model": "<MODEL>", "max_tokens": 1024,
             "messages": [{"role": "user", "content": "Summarize this report."}]}
  }]
}
```

`<YOUR_KEY>` is your `ixk_…` key and `<MODEL>` a model or alias the
gateway serves. The `202` response carries the submission ID in `data.id`.
Keep content out of `name`, because metadata readers see it.

## Open the board {: #open}

Open **Personal › Build › Jobs** (`/me/jobs`). The line under the heading
reads like `live · mine · 3 active requests · updated 14:02:07 UTC`, and the page
updates itself.

<figure class="ix-shot"><img class="ix-shot-light" src="images/personal-jobs-running-inspector-light.webp" alt="Personal › Jobs with a submission selected: the triage line, the Submission inspector listing its requests with the pause, release and cancel controls, and the lanes below with one card under Running." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/personal-jobs-running-inspector-dark.webp" alt="Personal › Jobs with a submission selected: the triage line, the Submission inspector listing its requests with the pause, release and cancel controls, and the lanes below with one card under Running." width="1440" loading="lazy"></figure>

Above the lanes, a triage line counts what needs attention, what expires
within five minutes, and the oldest pending age.

| Lane | Holds |
|---|---|
| **Needs attention** | Requests being cancelled, and pending requests past their attempt expiry or with no worker scheduled to run them |
| **Running** | Requests dispatched and in flight |
| **Ready** | Requests eligible to dispatch now |
| **Collecting** | Requests held to be released together with compatible work |
| **Scheduled** | Requests waiting for a planned time |
| **Paused** | Requests in a submission you paused |

## Find a submission {: #find}

1. Type in **Find job, request, key or model**, or pick lanes under
   **State**.
2. Or open **Open submission by ID**, paste the `data.id` into
   **Submission ID** and select **Open submission**.
3. Select a card to open the inspector.
4. **Check:** the inspector names the submission and lists its requests.

The inspector shows **Submitted**, **Collection releases by**, **Attempt
expiry**, **Collection released**, **Results retained until** and
**Destination**. Its table lists each **Request** by `custom_id`, its
**State and next step**, **Planned eligibility**, **Projected cost** and
**Result**.

**Projected cost** is a scheduling estimate made before dispatch. It is
not what the request cost; the spend pages show that once it settles.
Unknown cost stays blank.

## Download results {: #results}

1. Open the submission in the inspector.
2. In the **Result** column, select **View result →**.
3. **Check:** the result opens as JSON, with the provider body and the
   gateway's routing disclosure.

Results are kept for seven days after submission, then deleted. If the
column reads **Retained · submitting key API**, you cannot read it here.
Fetch it with the submitting key instead:

```http
GET /v1/ixway/batches/<BATCH_ID>/results/<CUSTOM_ID>
x-ixway-key: <YOUR_KEY>
```

`<BATCH_ID>` is the submission ID and `<CUSTOM_ID>` the request's
`custom_id`.

**Recent outcomes** lists the latest 20 finished submissions from the past
seven days, failures and cancellations included. Select one to inspect it.

## Pause, release or cancel {: #manage}

The inspector's buttons name how many requests they affect:

| Button | Does |
|---|---|
| **Pause pending** / **Resume pending** | Holds or resumes requests not yet dispatched. Running requests continue |
| **Release hold** | Releases collection and planned-window holds now. Current prices, routing, budgets and capacity still apply |
| **Cancel submission** | Cancels pending and running requests |

> #### Cancelling does not undo spend {: .warning}
>
> A request already dispatched may still run and bill. An `interrupted`
> request may have executed too. Check before you resubmit.

If the page asks you to sign in again, select **Authenticate →** first.

## If it's empty {: #empty}

| You see | Why | Do this |
|---|---|---|
| `No matching active work` | Nothing active in your custody, or the filters exclude it | Clear the filters; check **Recent outcomes**; submit through the batch API |
| `Batch admission and new claims are paused.` | An operator turned batches off | Ask your operator |
| `This submission or collection is unavailable in your current scope.` | Not your key, or your access changed | Use the submitting key's API |
| `Showing 2,000 matching active requests.` | The board is capped | Narrow the search, or open by ID |

## Related {: #related}

- [Economic routing and inference queues](routing-and-batches.md)
- [Get a key](get-a-key.md)
- [Why is this page empty?](why-is-this-page-empty.md)
