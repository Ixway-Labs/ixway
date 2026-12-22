# Bring your team

ixway admits people by invitation only. You invite each person with a
role; they verify their email, accept, and create their own key. This page
covers that path, what each role sees, and how to keep recovery possible.

## Before you invite {: #before}

- **Use HTTPS.** Invitation and sign-in links use the origin in
  `IXWAY_PUBLIC_URL`. Anything but `localhost` needs HTTPS; see the
  [team quickstart](quickstart-team.md).
- **Mail is optional.** Without a mail provider, you send each invitation
  link yourself, and teammates' verification and sign-in links reach the
  operator mailbox for you to pass on.
- **Decide privacy first.** New keys capture request bodies by default. Set
  capture and retention on **Settings › Data & Privacy** before traffic
  arrives; see [data and privacy](data-and-privacy.md).

## Invite someone {: #invite}

1. Open **Settings › Access** and the **Accounts** tab.
2. Choose **Invite**.
3. In **Invite Someone**, enter the **Email address**.
4. Choose a **Role**.
5. Choose the **Access scope**: **Organization**, or one project. A
   project role asks for a **Project** instead.
6. Optional: open **Disclosure permissions** and tick what this person may
   see. Leave them off unless the person needs them.
7. If mail is set up, tick **Email private link to recipient**.
8. Choose **Create invitation**.
9. Copy the link from **Invitation ready to share** and send it privately.
   It expires after 7 days and works once.
10. **Check:** the invitation is listed under **Invitations Awaiting
    Acceptance** on **Accounts**.

Owners invite into any role. A security administrator cannot invite an
owner, operator or security administrator. A project administrator invites
only into the projects they administer.

<figure class="ix-shot"><img class="ix-shot-light" src="images/access-invite-someone-light.webp" alt="Settings › Access on the Accounts tab, with the Invite Someone dialog open over the account list: an email address entered, and the Role, Access scope and Disclosure permissions fields below it." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/access-invite-someone-dark.webp" alt="Settings › Access on the Accounts tab, with the Invite Someone dialog open over the account list: an email address entered, and the Role, Access scope and Disclosure permissions fields below it." width="1440" loading="lazy"></figure>

## What your teammate does {: #accept}

1. Open the invitation link and choose **Verify email to review
   invitation**.
2. Open the verification link from email, or from you if mail is not set
   up.
3. Review the role, project, disclosures and expiry, then choose **Accept
   invitation and stay logged in** or **Accept invitation and log in**.
   **Decline invitation** refuses it.
4. Set a password under **Account settings** (`/users/settings`).
5. **Check:** they land on **Personal › Overview** (`/me`).

## Roles and what they see {: #roles}

A role sets what a person may do and whose data they read. Disclosure
grants set how much detail they see.

| Role | Reads | Can change |
|---|---|---|
| Owner | Every project | Everything |
| Operator | Every project | Gateway settings, pricing, organization, the vault, sign-in policy and maintenance. Not access or Data & Privacy |
| Security administrator | Organization totals | Access, Data & Privacy, the vault and sign-in policy |
| Finance | Organization totals | Pricing. Never captured content |
| Leader | Organization totals | Nothing |
| Project administrator | Its projects | Project settings and keys there |
| Analyst | Its projects | Nothing; aggregate reports only |
| Member | Their own activity | Their own keys |

The four disclosure grants are **Identify people in reports**, **Read
captured request content**, **Export usage and spend reports** and **Export
captured request content**. No role includes them, not even Owner. You
grant them per account, or per project for project roles.

Presets bundle a role with common grants, such as **Builder** (a member who
reads their own content) or **Platform operator**. Open an account on
**Accounts** and choose a **Preset**. See
[accounts and roles](access.md#accounts-and-roles) and
[role presets](access.md#role-presets).

## Projects {: #projects}

A project is the boundary that keys, grants and telemetry live inside.
Everyone starts in the **Default** project, which allows every model and
sets no ceilings. Add a project under **Settings › Access › Projects** to
separate work, such as one team's agents from a production app. Each
project can cap key lifetime, rates, spend and allowed routing profiles.
See [projects](access.md#projects).

## Units {: #units}

A unit is a node in your organization tree, such as a department or a team.
Units decide who spend is reported under, not who may do what. Placing
someone in a unit grants no access. Build the tree under **Settings ›
Organization › Units**, or import it. See
[organization](organization.md#units).

## Give each person a key {: #member-keys}

Members cannot open **Connect a harness**. Each member creates a key on
**Personal › Keys & connections**, as in
[Get a key](get-a-key.md#keys-and-connections), then sets up their client
from [Connect your tools](connect-your-tools.md#clients) or with the
[Ixway Connect CLI](connect-your-tools.md#ixway-connect).

An owner, operator or project administrator can also create a key for
someone by choosing that person under **Person** on **Keys &
connections**. Hand the token over privately.

## Add a second owner {: #second-owner}

The first owner is created once, from the server shell, and that path then
closes. If your only owner is locked out, nobody can manage access from the
browser.

1. Invite a second person with **Role** set to **Owner**.
2. Optional: tick **Identify people in reports** and **Read captured
   request content**. Without both, they cannot use **Connect a harness**.
3. **Check:** after they accept, **Accounts** lists two active owners.

ixway never lets you remove the last active owner. If an owner loses an
authenticator, a trusted operator can reset it from the shell; see the
[deployment guide](deployment.md).

> #### Test as an ordinary user {: .tip}
>
> Before you rely on ixway, sign in as two members and check what each can
> see. The [self-hosting guide](team-self-hosting.md) has a checklist.
