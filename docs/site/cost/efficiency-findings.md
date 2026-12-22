# Review efficiency findings

Findings are leads: large tool results replayed turn after turn, tool
definitions sent and never used, and calls retried without success. Open **Organization › Money › Efficiency › Findings** (`/efficiency`).

> #### Leads, not proven waste {: .info}
>
> A finding shows repeated exposure. It does not establish that the cost was
> avoidable or that a change saved money.

**Who can do this:** any signed-in account. With **Identify people in
reports** on a project you see and scan all of it; otherwise, a plain member
included, you see and scan only your own personal-key requests. Nobody sees
findings when the [privacy gate](see-who-spent-it.md#privacy) hides people.
The sidebar entry shows only to organization-wide readers who can identify
people. Reviewing needs Owner, Operator, the project's administrator, or the
personal key's owner. Recurring scans need Owner, Operator or project
administrator with people visible across the project, and a recent sign-in.

**What you need first:** a scan. See
[why is this page empty](why-is-this-page-empty.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/efficiency-findings-grouped-light.webp" alt="The efficiency findings page: the Window picker, the Project, Review state, Type and Person filters with Refresh and Scan project, the Findings, Requests and Sessions tiles, By type and Requests with findings per day panels, the Re-sent tool results summary, and the findings table with its Large tool result replay group row." width="1184" loading="lazy"><img class="ix-shot-dark" src="images/efficiency-findings-grouped-dark.webp" alt="The efficiency findings page: the Window picker, the Project, Review state, Type and Person filters with Refresh and Scan project, the Findings, Requests and Sessions tiles, By type and Requests with findings per day panels, the Re-sent tool results summary, and the findings table with its Large tool result replay group row." width="1184" loading="lazy"></figure>

## Scan a project {: #scan}

1. In **Project**, choose one project.
2. Choose **Scan project**. "Background scan queued" appears.
3. Optional: open **Project scans and schedule** and choose **Enable
   recurring scans**.
4. Choose **Refresh** to follow progress.
5. **Check:** the scan appears under **Latest 10 scans** with a **Completed**
   time.

Steps 3 to 5 show only with full visibility of the project. A manual scan
reads the last 30 days. Recurring scans run hourly at :07 UTC and in full at
02:17 UTC, and stop if their account loses access or the project is
archived.

Scans read request structure, not captured text.

## Read a finding {: #read}

The list shows up to 50 recommendations by type. Filter by **Project**,
**Review state**, **Type** and **Person**. The window picker offers **24h**,
**7d** and **30d**, because findings are kept for 30 days; the list opens on
**30d**, and a link naming a longer window opens on that default. The scope
line under the heading states the window. Personal **Findings** has the same
picker, opening on **7d**.

| Column | Meaning |
|---|---|
| **Recommendation** | What was found, and the change to consider |
| **Owner** | The person or key the evidence belongs to |
| **Examples / requests** | Supporting examples, and the requests they appear in |
| **First / last seen** | When the evidence first and last appeared |
| **Est. token exposure** | A local estimate of the tokens involved |
| **Est. attributable input cost** | An estimated share of recorded input cost. Not a saving |
| **Status** | Open, Reviewed, Dismissed or Resolved |

A recommendation lists its **Supporting examples**, each with its
**Assessment provenance** and, with captured-content access, the excerpt.

## Review it {: #review}

1. Open the recommendation.
2. Under **Review this recommendation**, choose a **Review decision**:
   **Reviewed**, **Dismissed — necessary or not actionable**, **Resolved —
   intervention recorded** or **Reopen**.
3. Enter **Notes**. Add a **Change or task reference (optional)**, such as a
   pull request.
4. Choose **Save recommendation review**.
5. **Check:** the decision appears under **Recommendation review history**,
   and the list shows the new status.

One decision covers the whole group. To decide one example, use **Review
this example** on its page. Resolving does not certify savings.

## Compare later work {: #compare}

1. After a change ships, record its reference in your review.
2. Scan the project again once new traffic has arrived.
3. On the example page, under **Compare later work**, choose a **Later result
   to compare**.
4. Explain **Why is this work comparable?** and choose **Record comparison**.
5. **Check:** the comparison appears below the form.

A smaller input does not prove an equivalent outcome; missing evidence
leaves verification inconclusive.

## Copy the improvement prompt {: #prompt}

1. Choose **Preview improvement prompt** on a recommendation, an example or
   a Library definition.
2. Read it. It can summarize the evidence.
3. Choose **Copy** and paste it into a coding harness you may share that
   with.

## The Library {: #library}

**Library** (`/efficiency/library`) lists the versioned definition behind
each finding type, with **Legitimate cases and verification** and **When to
abstain**. A badge reads **Pilot detector** or **Definition only**. Three
types have detectors: **Large tool result replay**, **Tool definition
exposure** and **Repeated unsuccessful attempts**.

## Your own findings {: #personal}

**Personal › Work › Findings** (`/me/findings`) shows your own findings,
read-only.

## If it's empty {: #empty}

- **No findings in this selection:** no scan has run, or it found nothing,
  which does not prove a clean window.
- **Scan project is disabled:** choose exactly one project.
- **Coverage is withheld:** you lack full visibility of the project.

## Related {: #related}

- [Find waste](find-waste.md)
- [Find work to automate](find-work-to-automate.md)
