# Notifications and help

The header carries ixway's notices and its built-in references:
**Notifications**, **Docs** and **API Documentation**. The sidebar's foot
carries **Feedback and bugs** for reporting a problem.

**Who can do this:** everyone signed in can read notifications, Docs and
API Documentation. Publishing an update needs the **Instance** area of
Settings (`operate_instance`), which owners and operators hold.

## Notifications {: #notifications}

Select **Notifications** (the bell) in the header. Its number counts unread
updates, unfinished setup steps and MCP changes waiting for your review. New
efficiency findings in your own work add one, however many there are.

| Section | Who sees it | What to do |
|---|---|---|
| Product updates | Everyone | Read, then select **Dismiss** |
| Setup checklist | Owners and operators | Follow the next step; a count such as `2 of 5` shows progress |
| **MCP changes to review** | The person asked to approve | Select a change to review it |
| **Your findings** | Anyone with new findings in their own work, for seven days or until they are reviewed | Select it to open **Personal › Findings** |

**All notifications** opens the archive at `/news`. When nothing is
waiting, it reads `You're all caught up!`.

MCP changes are plans an agent proposed through the control MCP; see
[set up from your coding harness](coding-harness-mcp.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/notifications-panel-update-setup-light.webp" alt="The Notifications panel open from the bell in the header: the setup checklist with its progress count at the top, and a product update below it with its Dismiss button." width="460" loading="lazy"><img class="ix-shot-dark" src="images/notifications-panel-update-setup-dark.webp" alt="The Notifications panel open from the bell in the header: the setup checklist with its progress count at the top, and a product update below it with its Dismiss button." width="460" loading="lazy"></figure>

## Publish an update {: #publish}

Operators can post a notice to everyone on this instance.

1. Open **Notifications**, then **All notifications**.
2. Under **Publish an update**, enter a **Title**, an optional
   **Summary**, and the **Update (Markdown)**.
3. Optional: set **Publish at (UTC)**. Blank publishes now.
4. Select **Review update**, read the preview, then **Confirm
   publication**.
5. **Check:** the update appears in the archive, or under **Your scheduled
   updates** if you set a time.

The audience is always all signed-in readers. Move a scheduled update with
**Reschedule**, or withdraw it with **Cancel scheduled update**.

## In-app Docs {: #docs}

Select **Docs** in the header (`/docs`) and choose:

- **Ixway Documentation** (`/docs/ixway`): the configuration guide,
  matched to the version this instance runs. It is grouped as **Getting
  started**, **Configuring the gateway**, **Routing strategies**,
  **Administration** and **Reference**.
- **API Documentation** (`/api-docs`): the endpoints this instance serves.

The in-app guide covers configuration; this site adds usage, concepts and
integration. Its **Settings reference** lists each setting's declared
default, never this installation's value. For a current value, ask your
operator or [Ask](ask-about-your-usage.md).

## API Documentation {: #api-docs}

`/api-docs` is the API reference for the version you run.

| Part | Gives you |
|---|---|
| **OpenAPI 3.1** | The full contract to download |
| **Instance descriptor** | `/.well-known/ixway`, what this instance offers |
| **Conformance v1** | Machine-readable client, streaming and management contracts for SDK authors |
| **Connect a harness** | A key and paste-ready client configuration. Opens only for owners and operators who may issue credentials |
| **Model traffic**, **Execution telemetry**, **Administration** | Which key each family takes: `ixk_…`, `ixt_…`, `ixa_…` |
| **Base URLs** | The base URL per dialect |
| Operation list | Every operation, each with its own link into the contract |

**Guides** links the longer guides the SDKs point at. **Managed routing
setup** opens in-app at your version. The others open on
[docs.ixway.ai](https://docs.ixway.ai), which can be ahead of your version.

See [call the gateway](call-the-gateway.md) and [API](api.md) for worked
examples.

## Report a problem {: #report}

**Feedback and bugs** opens a form that gathers the context a report needs,
and this instance sends it to Ixway Labs.

1. Select **Feedback and bugs** at the foot of the sidebar.
2. Choose a **Submission type**: **Bug report**, **Suggestion** or **Other
   feedback**.
3. Describe what you saw in **Details**, up to 5,000 characters. Leave out
   keys, prompts and other secrets.
4. Optional: open **Preview submission JSON** to read exactly what is sent.
5. Select **Submit**.
6. **Check:** the form closes with **Thanks. Your feedback was sent.**

A bug report adds your theme, layout and counts of browser errors from the
last 15 minutes. For an owner or operator who reads the whole organization,
it adds counts of gateway errors from the same window. The instance adds its
version and whether it is self-hosted or on Ixway Cloud. A report carries no
account, email, prompts, keys or bodies beyond what you type.

Your ixway server sends the report, not your browser, so the instance needs
outbound HTTPS to `ixway.ai`. If sending fails, the form says why and offers
**Copy report**: paste the JSON into an issue instead. An operator can point
the form elsewhere or turn sending off with `IXWAY_FEEDBACK_URL` (see
[environment variables](environment-variables.md#boot-integrations)).
With sending off, the form offers only **Copy report**.

Do not use this form or a public issue for a suspected security problem.
Report it privately as the [security policy](../../../SECURITY.md) describes.
For questions, see [Get help](../../../CONTRIBUTING.md#get-help) in the
contribution guide.

## Related {: #related}

- [Ask about your usage](ask-about-your-usage.md)
- [Get a key](get-a-key.md)
- [Why is this page empty?](why-is-this-page-empty.md)
