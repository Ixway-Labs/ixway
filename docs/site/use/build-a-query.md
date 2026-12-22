# Build a query

Data Explorer answers a precise question of your gateway's data as a chart
or a table. You can save, share, pin and export it.

**Who can do this:** any signed-in account. Results cover only what you
may read. **Export CSV** needs **Export usage and spend reports**. Sharing
with a project needs aggregate reporting access to it.

**What you need first:** traffic, and queries on (the default). See
[why is this page empty?](why-is-this-page-empty.md#features).

## Start from a question {: #start}

1. Select **Data Explorer** in the header (`/explore`).
2. Open **Questions to start from**.
3. Choose a starter, for example **What each model cost this week**.
4. **Check:** a chart or table appears, with a line such as
   `12 rows · 84 ms · bar · result …` above it.

Starters are grouped by intent, such as **Where the money goes**. **Where
you have been** lists the last eight questions you ran in this browser tab.
Closing the tab clears it.

<figure class="ix-shot"><img class="ix-shot-light" src="images/explore-starter-bar-with-library-light.webp" alt="Data Explorer after running the starter What each application cost: a bar chart of spend by application with the rows, time and shape line under it, and Questions to start from open below with the starter groups and Saved queries listing a pinned query." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/explore-starter-bar-with-library-dark.webp" alt="Data Explorer after running the starter What each application cost: a bar chart of spend by application with the rows, time and shape line under it, and Questions to start from open below with the starter groups and Saved queries listing a pinned query." width="1440" loading="lazy"></figure>

## Build it as a sentence {: #builder}

The builder reads as one sentence:

| Slot | Choose |
|---|---|
| **Show** | A measure and how to aggregate it, such as the sum of cost. **+ measure** adds another |
| **of** | What to count: requests, sessions, turns, spend, keys, tool calls, outputs and more |
| **by** | A time bucket, and dimensions to split by. **+ dimension** lists them; hover a name for its meaning |
| **over** | The time window |
| **where** | Filters. **add filter** opens the list |

Select **Run**. **Advanced** adds **Order**, **Limit**, bins and **Shape**,
the question as editable JSON, and **The SQL the planner ran**. The JSON is
what [Ask](ask-about-your-usage.md) and the query API speak.

## Type it instead {: #text}

The box above the builder takes the same question as text; the two stay in
step:

```text
requests since:7d | stats sum(cost_usd) as spend by model | sort -spend | limit 10
```

| Write | Means |
|---|---|
| `model:claude` | equals; `not model:claude` for not |
| `model:(a or b)` | any of |
| `model:claude*` | starts with; `summary:*retry*` contains |
| `http_status >= 500` | compare; `http_status:[400 TO 499]` for a range |
| `since:7d` | time range: `1h`, `24h`, `7d`, `30d`, `90d`, `today`, `last_month` |
| `stats sum(cost_usd) as spend by model` | aggregate and split |
| `sort -spend`, `limit 10`, `shape bar` | order, cap and draw |

Stages after the filters start with a pipe (`|`). Pick a suggestion with
the arrow keys and Tab or Enter. **Syntax** repeats this table. Text that
does not parse is marked and blocks **Run**.

## Read and export the result {: #result}

- The shape buttons switch between table, stat, timeseries, bar, pie and
  histogram.
- **truncated at the row cap**: the answer was cut. Narrow the window or
  group coarser.
- **Export CSV** downloads the result. It re-runs under the same limits,
  so a cut result exports cut. **with prose**, offered when the result has
  text columns such as summaries, titles or purposes, includes them and
  needs **Export captured request content**.
- Owners and operators who read everything can select a row to open the
  request, session or person behind it. Other readers refine the query.

Window and row limits are in [query bounds](intelligence.md#query-bounds).

## Save and share a query {: #save}

1. Open **Questions to start from**. Under **Saved queries**, enter a name.
2. In **Visible to**, keep **Only me** or choose a project.
3. Select **Save**.
4. **Check:** the query is listed under **Saved queries**, badged
   **shared** if you chose a project.

Sharing shares the definition, never the result. Each viewer runs it with
their own access, so two people may see different numbers.

## Pin a query to the overview {: #pin}

1. Under **Saved queries**, select **pin** beside a query.
2. Open **Organization › Overview**.
3. **Check:** the query appears as a panel near the foot of the page.

Pins are yours alone. Up to four show, refreshing at most once a minute.
They appear only on the full overview, which needs aggregate reports.

## Keep a filtered page: saved views {: #saved-views}

A saved view keeps a page's filters and window. Views are yours alone.

1. Filter a page, such as Purpose or Outputs.
2. Beside its title, open **Saved views** and choose **Save this view…**.
3. Enter a **Name** and select **Save view**.
4. **Check:** the control beside the title now shows the view's name.

After a change the control reads **· modified** and offers **Update
“…”**, **Save as new view…** and **Revert to saved**. **All saved views**
in the header menu opens `/views` to rename or delete. Detail pages and
Data Explorer cannot be saved. Opening a view re-checks your access.

## If it's empty {: #empty}

| You see | Why | Do this |
|---|---|---|
| `Queries are turned off on this deployment.` | **Enable Explore and query API** is off | Ask an operator; see [query bounds](intelligence.md#query-bounds) |
| `No rows match.` | Nothing in scope for the filters and window | Widen the window or remove a filter |
| No **Export CSV** link | You lack the export grant | Ask an administrator |
| `Your current permissions do not allow sharing with that project.` | You lack reporting access there | Save it as **Only me** |

## Related {: #related}

- [Ask about your usage](ask-about-your-usage.md)
- [Query bounds](intelligence.md#query-bounds)
- [Why is this page empty?](why-is-this-page-empty.md)
