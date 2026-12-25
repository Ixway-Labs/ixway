# Review efficiency findings

Findings are leads: large tool results replayed turn after turn, tool
definitions sent and never used, and calls retried without success. Open **Organization › Money › Efficiency › Findings** (`/efficiency`).

> #### Leads, not proven waste {: .info}
>
> A finding shows repeated exposure. It does not establish that the cost was
> avoidable or that a change saved money.

**Who can do this:** ixway looks for findings across the organization. What
you see depends on your access:

- **Your own:** everybody sees findings on their own personal keys.
- **Other people's:** you need **Identify people in reports** on the project,
  and the [privacy gate](see-who-spent-it.md#privacy) must allow person rows.
- **Shared service keys:** organization-wide readers see them.

The sidebar entry shows only to organization-wide readers who can identify
people. Reviewing needs Owner, Operator, the project's administrator, or the
personal key's owner. Turning detection on or off for a project, and asking for
a scan, need permission to configure the project and a recent sign-in.

**What you need first:** detection on for the project. See
[Efficiency detection](data-and-privacy.md#efficiency-detection) and
[why is this page empty](why-is-this-page-empty.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/efficiency-findings-grouped-light.webp" alt="The efficiency findings page: the Window picker, the Project, Review state, Type and Person filters with Refresh and the scan button, the Findings, Requests and Sessions tiles, By type and Requests with findings per day panels, the Re-sent tool results summary, the findings table with its Large tool result replay group row, and an empty Shared across people panel." width="1184" loading="lazy"><img class="ix-shot-dark" src="images/efficiency-findings-grouped-dark.webp" alt="The efficiency findings page: the Window picker, the Project, Review state, Type and Person filters with Refresh and the scan button, the Findings, Requests and Sessions tiles, By type and Requests with findings per day panels, the Re-sent tool results summary, the findings table with its Large tool result replay group row, and an empty Shared across people panel." width="1184" loading="lazy"></figure>

## Scan a project {: #scan}

Ixway scans by itself: hourly at :07 UTC where a project has new requests, and
at 02:17 UTC for requests that were processed late. A project with nothing new
is not scanned. To change that for one project, or to scan it now:

1. In **Project**, choose one project.
2. Open **Project detection** to see whether it is on and why.
3. Choose **Turn on for this project** or **Turn off for this project**.
   Turning it off stops new scans; findings already stored expire within 30
   days.
4. Choose **Ask Ixway to scan now** to read the last 30 days again. "Scan
   queued" appears.
5. Choose **Refresh** to follow progress.
6. **Check:** the scan appears under **Latest 10 scans** with a **Completed**
   time.

The scan list shows only to readers who may see everyone's findings in the
project. You can ask for a scan without that; the results still show only to
people allowed to see them. Scans run for the organization, so they continue
when the person who turned the project on leaves.

Scans read request structure, not captured text.

## Read a finding {: #read}

The list shows up to 50 recommendations by type. Filter by **Project**,
**Review state**, **Type** and **Person**. The window picker offers **24h**,
**7d** and **30d**, because findings are kept for 30 days; the list opens on
**30d**, and a link naming a longer window opens on **30d** too. The scope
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

A prompt about your own work needs no extra permission. Any other needs
**Export aggregate** on its project. Each populated prompt is audited.

## Patterns shared across people {: #shared}

Organization-wide readers see **Shared across people** on the Findings page:
finding types that many people on the same harness have in common over the last
30 days. A row needs at least five people, or the **Minimum visible group
size** rounded up to a multiple of five if that is larger. They must be a
quarter of those active on that harness, and at least three active people must
be without the finding. Only analyzed projects count. **People** is rounded down to a multiple of five, and
nobody is named. New work changes rows once a day, at midnight UTC. Privacy
mode, switching a project and expiry can change them sooner. A withheld group is
left out without a mention, and the page's filters do not apply. Personal pages and the harness tools never show it.

## The Library {: #library}

**Library** (`/efficiency/library`) lists the versioned definition behind
each finding type, with **Legitimate cases and verification** and **When to
abstain**. A badge reads **Pilot detector** or **Definition only**. Three
types have detectors: **Large tool result replay**, **Tool definition
exposure** and **Repeated unsuccessful attempts**.

## Your own findings {: #personal}

**Personal › Work › Findings** (`/me/findings`) shows your own findings,
read-only, whatever the privacy gate says about people. When ixway first sees
a finding in your work, the notification bell counts it for seven days, or
until you or somebody else reviews it.

## If it's empty {: #empty}

- **No findings in this selection:** detection is off, no scan has run yet, or
  it found nothing, which does not prove a clean window.
- **Ask Ixway to scan now is disabled:** choose exactly one project with
  detection on.
- **No finding type is shared widely enough to show:** no group reached the
  minimum. The page does not say how close one came.

## Related {: #related}

- [Find waste](find-waste.md)
- [Find work to automate](find-work-to-automate.md)
