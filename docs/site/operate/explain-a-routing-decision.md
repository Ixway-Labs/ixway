# Explain a routing decision

ixway records each routing decision with every candidate's state at that
moment, including candidates no attempt reached. **Gateway › Routing** reads
them back.

**Who can do this:** the decision list and **Explain** need an Owner,
Platform operator or Security admin who also holds **Identify people in
reports**. The **Route inspector** opens for organization-wide readers and
holders of **Configure pricing**. See
[accounts and roles](access.md#accounts-and-roles).

**What you need first:** routed traffic, ideally through a
[routing profile](routing-profiles.md) with more than one model. See
[why a page is empty](why-is-this-page-empty.md).

## How a decision is made {: #how}

{: diagram="routing-decision" alt="The model name resolves to a profile, alias or model, filters remove ineligible candidates or refuse the request, the strategy ranks the rest, Shadow sends your order and Enforced sends the ranking, cooldowns and the session pin apply, dispatch fails over or uses a reserved fallback, and the decision is recorded"}

A strategy only reorders what the filters left. In **Shadow**, ixway sends
your declared order and records the ranking. Cooldowns and the session pin
apply after the strategy, so a pin wins over it. See
[routing](routing.md#shadow-and-enforced).

## Read the decision list {: #decisions}

1. In the sidebar, choose **Gateway › Routing**. The **Activity** tab opens.
2. Set the window (a week by default) and filters: **Model**, **Backend**,
   **Outcome**, **Person** or **Unit**.
3. Leave **Contested only** on for decisions with more than one candidate, an
   excluded candidate, or more than one attempt.
4. Select an outcome in **Outcomes** to narrow the list. **Top exclusions**
   names the commonest reasons a candidate was dropped.
5. **Check:** the row's attempts end in **Relayed**, and **Why** names the
   rule that chose the target.

<figure class="ix-shot"><img class="ix-shot-light" src="images/routing-activity-why-candidates-light.webp" alt="One decision on Routing › Activity: its time, status and model, the verdict line, the numbered attempts ending in Relayed, and both Why (the rule that chose the target) and Candidates (each candidate&#x27;s state) open." width="1198" loading="lazy"><img class="ix-shot-dark" src="images/routing-activity-why-candidates-dark.webp" alt="One decision on Routing › Activity: its time, status and model, the verdict line, the numbered attempts ending in Relayed, and both Why (the rule that chose the target) and Candidates (each candidate&#x27;s state) open." width="1198" loading="lazy"></figure>

Each row leads with an outcome and a one-line headline:

| Outcome | Meaning |
|---|---|
| **Decided** | An Enforced strategy, or measured routing, chose the order |
| **Declared order** | Your declared order was sent |
| **Named directly** | The client named a model, not a profile |
| **Pinned** | The session pin kept the session on its first backend |
| **Fell back** | The strategy could not decide, or the pinned backend was unavailable |
| **Declined** | The strategy stood aside, for example a candidate had no capability score yet |
| **Shadow** | The strategy's ranking was recorded, not sent |
| **Not recorded** | An older record with no decision |

The attempts follow in order, each with its target and how it ended, such
as **Relayed**, **Diverted**, **Upstream error** or **Safety refusal**.

- **Why** lists the facts: how the model name resolved, the strategy, the
  reason, and a sentence per attempt.
- **Candidates** shows each candidate's **In flight**, **Wait vs SLO**,
  status and **Cost basis** when it was decided. **Latched** means the
  backend was at its limit and diverting.
- **Excluded** lists the candidates a filter removed, with the reason.

**Decisions** on a profile in the **Profiles** tab opens this page on that
profile, including single-target requests. Every response carries
`x-ixway-decision-id` and `x-ixway-resolution-reason` headers, and each
request page has a **Routing** tab.

## Explain a placement {: #placement}

1. Open **Gateway overview** and find **Placement decisions & shadow
   proposals**.
2. Read the counts, from **Sampled decisions** to **Pin overrides**.
3. Choose **Explain** on a row.
4. **Check:** the panel shows **Before placement**, **Placement proposal**
   and the recorded relay.

The sample holds up to 100 routed requests from the last 15 minutes and
shows 12. Counts describe the sample, not all traffic, and shadow proposals
are estimates. **Explain** reads what was recorded with the request, not the
engine's state now. See
[explain recorded placement](local-inference-fleet.md#explain-recorded-placement).

## See how a route is priced {: #route-inspector}

The **Route inspector** sits below the decision list.

1. Choose **Routing profile** or **Route**, then a **Backend** and **Model**.
2. Pick **24 h**, **7 days** or **30 days**.
3. Read **Pricing Paths**, **Current Rates**, **Recent Traffic** and **Savings
   Baseline**.
4. **Check:** **Recent Traffic** splits the requests by how each was priced.

**Unpriced** is counted beside the priced total, never as $0. **Priced**
counts requests priced by a declared rate; **By pricing policy** counts
those costed $0.00 by policy or at an estimated API equivalent, with the
estimate's amount. They record a baseline but no saving, so **Savings
Baseline** lists them apart. A **Saving** is an estimate, not a bill. See
[the Route inspector](pricing.md#route-inspector).

## If it's empty {: #if-empty}

- **No decisions yet:** no routed traffic in the window.
- **No contested decisions:** every request had one target. Turn off
  **Contested only**, or add a second model to the profile.
- **Only the Route inspector shows:** you lack the decision list's access.
- **Routing opens the Profiles tab instead:** you hold only **Configure the
  gateway**; the Activity tab needs organization-wide or pricing access.
- **No routes yet** in the inspector: add a provider in **Gateway › Providers
  & Models**.

## Related {: #related}

- [Routing](routing.md)
- [Routing profiles](routing-profiles.md)
- [A request's path](a-requests-path.md)
- [Check gateway health](gateway-health.md)
- [Provider health and capacity](provider-health-and-capacity.md)
