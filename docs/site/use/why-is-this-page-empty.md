# Why is this page empty?

Most pages fill only after something else has happened: traffic, background
analysis, labeling, a scan or capture. Find the message you see, then what
fills the page and how to turn it on. Quoted text is the app's own wording.

**Who can do this:** anyone can read this page. Turning features on needs
the Settings area named in each row; see [role presets](access.md#role-presets).

## Traffic and access {: #traffic}

| Page or message | What fills it | How to turn it on |
|---|---|---|
| **Connect your first provider**, **Connect your first client**, **No requests yet** | A provider, and a client sending requests with a key | [Connect a provider](connect-a-provider.md), [Get a key](get-a-key.md), [Connect your tools](connect-your-tools.md) |
| Personal pages: **Nothing on your keys in this window** | Requests on personal keys you own. Service keys and other people's keys never count | Widen the window, or send traffic on your own key |
| Organization **Sessions**: "A session appears once a client sends a conversation; no header is needed." | Requests. A session id only makes grouping exact across breaks | [Send a session id](sessions-turns-and-threads.md#send-a-session-id) |
| **No projects yet** on Workspace | A project grant | Ask your organization owner |
| "This page is outside your permissions." | A role or grant that opens the page | See [why you see what you see](find-your-way-around.md#access) |

## Background analysis {: #analysis}

| Page or message | What fills it | How to turn it on |
|---|---|---|
| **Analysis pending**, **Not analysed yet**, **No tree yet**, a **pending** session row | Analysis, which is automatic: "Analysis runs in the background, usually within seconds of a request finishing, and this fills in by itself. If it never does, re-run analysis from Settings." | Nothing. If it stays, **Re-run analysis**: **Re-derive requests** on [Settings › Instance › Operations](instance.md#operations) |
| Personal **Findings**, **Efficiency › Findings**: **No findings …** | [Efficiency detection](data-and-privacy.md#efficiency-detection) on for the project. Ixway then scans hourly by itself | **Turn on for this project** under **Project detection** on **Efficiency › Findings**, if you may configure the project. See [Efficiency findings](efficiency-findings.md) |
| **Recurring work**: "No recurring task in this window ran the same procedure often enough to suggest a replacement." | Captured turns that open with the same text, numbers and paths aside, at least three times across two or more sessions. No local intelligence is needed | Widen the window. The threshold is **Recurring-work minimum**; see [inference debt](intelligence.md#inference-debt) |
| **Applications**: **No application traces yet** | OpenTelemetry traces sent to `POST /v1/traces` with a project telemetry credential | [Trace an application](trace-an-application.md) |

## Labeling {: #labeling}

Labels are turn descriptions, tool-call intents, session summaries, Purpose,
Turns and the work products on Outputs. They come from labeling, which is
off until an operator chooses a **Labeling backend**; see
[turn on labeling](what-spend-was-for.md#labeling).

| Chip or message | What it says | Next step |
|---|---|---|
| **Labeling off** | "Labeling is off, so nothing here has been described yet. Once it is on, each turn and tool call is described as traffic arrives." | **Turn on labeling in Settings** |
| **Labeling pending** | "Not labeled yet. Each turn is labeled by itself shortly after it goes quiet; turns recorded before labeling was turned on need a one-off backfill." | **Label earlier turns** (**Extract insights** on Operations) |
| **Calls unlabeled** | With **Tool-call coverage** on sample: "only each session's largest calls, failed calls and always-included tools are labeled." | **Change tool-call coverage** |
| **Summary in progress** | "A session is summarized once it stops producing turns." | Wait |
| **Summary pending** | "Not summarized yet. This session has finished and its turns are labeled; its summary is written in the background shortly after it goes quiet." | **Summarize earlier sessions** for older ones |
| **Summaries off** | "A summary sends this session's turn descriptions and its opening line to the labeling backend, so it is a separate permission from labeling turns." | **Allow session summaries in Settings** |
| **No labeled turns** | "No turn in this session is labeled yet, so there is nothing to summarize from." | **Label earlier turns** |
| **Outputs unlinked** | "Labeling links each work product it describes to the output it produced, as the producing turn is labeled." | Operators: `mix ixway.extract --relink-outputs` on the gateway host |

Labeling does not need stored bodies: with capture off, turns are still
labeled from memory while **Analyze without stored bodies** is on (the
default). A key or project in privacy mode gets no labels at all. See
[content consents](intelligence.md#content-consents).

## Content {: #content}

| Page or message | What fills it | How to turn it on |
|---|---|---|
| **Content not disclosed** | **Read captured request content** on the project, or **Own content** for your own requests | An access administrator grants it; see [Access](access.md#accounts-and-roles) |
| **Nothing to replay**, **No raw capture for this request** | Stored bodies: **Store request and response bodies** (on by default) and the key's capture flag, within **Raw body retention** (30 days) and the **Capture limit** (4 MiB) | [Body capture](data-and-privacy.md#capture), [retention](data-and-privacy.md#raw-body-retention) |
| **Outputs**: "Outputs are minted from tool results while content is retained." | Captured tool results; none under privacy mode | Keep capture on; titles also need **Store output descriptions** (on by default). See [outputs](data-and-privacy.md#outputs) |
| An output's URL shown as plain text | **Allow links to captured URLs**, off by default | [Outputs](data-and-privacy.md#outputs) |
| Prose beside a named person marked withheld | **Show narratives on person pages**, off by default, with no role override | [Person visibility](data-and-privacy.md#person-visibility) |

## Queries, Ask and prices {: #features}

| Page or message | What fills it | How to turn it on |
|---|---|---|
| Data Explorer: "Queries are turned off on this deployment. An operator can turn them on in Settings." | **Enable Explore and query API**, on by default | Settings › Intelligence › Ask. See [query bounds](intelligence.md#query-bounds) |
| Ask: "Ask needs N more steps" | Ask turned on and set up; it is off by default | Follow each step's link. See [set up Ask](ask-about-your-usage.md#setup) |
| Spend: **Nothing priced yet**, or a `+N` or **UNPRICED** beside a money figure | Prices for the models used. Unpriced is unknown, never $0 | **Refresh provider pricing**. See [Fix unpriced requests](fix-unpriced-requests.md) and [pricing](pricing.md#unpriced) |
| **Saved vs baseline** with **Declare a baseline in Settings** | A baseline model to compare against | [Savings baseline](pricing.md#savings-baseline) |

## Related {: #related}

- [Capture, privacy and insight](capture-and-privacy.md#prerequisites)
- [Find your way around](find-your-way-around.md)
- [Intelligence settings](intelligence.md)
- [Data and privacy](data-and-privacy.md)
