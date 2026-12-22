A queue board for accepted durable work, grouped by what releases it.

**In ixway:** `IxwayWeb.QueueComponents`, `QueueLive`, `Me.JobsLive` and `ProjectJobsLive`: `/gateway/queue`, `/me/jobs`, `/workload/jobs`.

## Usage

- Compose existing panels, cards and DataTable. Attention leads reading order,
  followed by Running, Ready, Collecting, Scheduled and Paused. One column on
  phones, two on medium screens and three on wide screens.
- My jobs and Project jobs group requests by submission within each state;
  Operations keeps individual claim-turn cards. Desktop lanes scroll within a
  bounded height so large backlogs leave other states visible.
- Name the job first; key/application and requested model are secondary. Show
  age since submission and the next release condition. A ready number says
  “Projected dispatch turn”; scoped, filtered and clipped views withhold it.
- A collection opens a group inspector with every displayed submission and
  its request count. Select a submission before showing workflow actions.
  No group card silently controls its first member.
- The selected inspector sits above the board, receives keyboard focus, and
  names the submission's pending/running counts. Label the action “Release hold”.
  Collection deadline, planned eligibility, attempt expiry and retention differ.
- Search/state/project filters run before the cap; direct ID lookup survives
  clipping. Show partial counts explicitly, including triage and group membership.
- Keep recent finished outcomes and native “Cancellation requested” visible.
  Results require verified custody and content disclosure; metadata is separate.
- Explain permission, recent authentication and read-only serving distinctly.
  Configure and audit links require their own authority.
- First paint uses skeletons; failed refreshes keep labelled stale data. Freeze
  stops sampling. No decorative activity animation; every status carries a word.
- The preview is synthetic. Co-release proves no engine batch or savings;
  projected cost is a scheduling estimate, and unknown cost stays —.
