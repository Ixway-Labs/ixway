# Organization sign-in

A standalone installation can sign people in through your organization's
OpenID Connect (OIDC) identity provider instead of local passwords. Existing
accounts switch one at a time and keep their ID, role and project grants. OIDC
does not add public self-registration or organization selection: new colleagues
still need normal Ixway admission first.

## Configure OIDC

Set these variables on every serving node before boot. The
[environment variables reference](site/environment-variables.md#boot-sign-in) lists
them with their defaults.

| Variable | Meaning |
|---|---|
| `IXWAY_OIDC_ISSUER` | Exact HTTPS discovery issuer; omit to disable OIDC |
| `IXWAY_OIDC_CLIENT_ID` | Separate confidential client for this installation |
| `IXWAY_OIDC_CLIENT_SECRET` | Client secret from the deployment secret store |
| `IXWAY_OIDC_ORIGIN` | Exact browser origin, such as `https://router.example.com`, with no path or trailing slash |
| `IXWAY_OIDC_MFA_ACRS` | Comma-separated, explicitly trusted MFA ACR values for this issuer; empty grants no protected-operation assurance |

Register exactly `<origin>/auth/oidc/callback` and
`<origin>/auth/oidc_step_up/callback`. Behind a reverse proxy or an edge
sign-in, both must reach Ixway even when the edge session is missing or
expired; see [behind an edge sign-in](team-self-hosting.md#edge-sign-in). Their
query strings carry the authorization code, so keep them out of proxy access
logs ([keep credentials out of access logs](team-self-hosting.md#access-logs)).
Support PKCE S256 and
`client_secret_basic`. Requests use `openid email profile`; contact claims
never create or link accounts. Returned `auth_time` is required. Step-up asks
for fresh authentication and the configured ACRs, then verifies what was
actually returned. A password-only result can browse but cannot satisfy the
external account's protected-command policy.

Browser sessions preserve the original authentication evidence and expire at
the earliest of the organization inactivity limit, twelve hours from verified
provider authentication, and the provider ID-token expiry. Ixway stores the
validated evidence and the deadlines. Issuance prunes expired external sessions and
allows at most 100 live sessions per external account; it does not evict a live
session to admit another. Credential and factor management stays with
the provider. Every session lookup checks the current binding and account. See
[ADR-0230](adr/architecture-decisions.md#adr-0230).

The assertion choices follow [JWT best current practices](https://www.rfc-editor.org/rfc/rfc8725.html)
and use [JOSE strict algorithm verification](https://jose.hexdocs.pm/JOSE.JWT.html#verify_strict/3).

## Standalone organization sign-in

A standalone installation can adopt OIDC for existing accounts, including an
owner of a populated database. The account keeps its ID, role and project
grants. Each person chooses when to switch. New colleagues first need normal
Ixway admission. Switching an account retires its local password, passkeys,
authenticator codes, email sign-in, browser sessions and personal MCP tokens. Inference credentials
have their own access and offboarding controls.

Run `bin/ixway rpc 'Ixway.Release.standalone_signin_check()'` on the serving node.
It reports the browser origin, both registered callbacks, cached discovery and
S256 support, MFA classes, enrollment, policy and local recovery configuration.
Its two observation flags show whether this node issued a redirect and accepted an authenticated sign-in callback since discovery started. Reading the check makes no provider request. To check the redirect, explicitly open the provider
button in a private browser. To check a callback, complete sign-in with a bound
test account and open Account security. A failure reference matches the bounded
phase in the gateway log.

An unreachable issuer does not stop the node, at startup or on a later
discovery refresh. Discovery retries in the background, at most 30 seconds
apart, and resumes on its own when the issuer answers. Until the first
successful load, provider sign-in answers that discovery is unavailable. Later
failures keep the last configuration. Local recovery sign-in does not depend on
discovery.

1. Configure the issuer, confidential client, origin and trusted MFA ACRs
   ([Configure OIDC](#configure-oidc)).
   Set `IXWAY_OIDC_STANDALONE_ENROLLMENT=true` on each serving node to open
   enrollment. A dedicated issuer and client per installation make the identity
   boundary unambiguous. Before switching the first owner, verify the normal
   [deployment recovery procedure](deployment.md) with a separately controlled
   local owner address.
2. Sign in with your local password and the authenticator required by your
   account. Within ten minutes, open **Account settings → Account security**
   (`/users/security`) and select **Verify organization identity**.
3. Complete fresh multifactor authentication with the provider. Review the
   displayed issuer and stable subject for your own account before confirming.
   An email address from the provider does not select an Ixway account. Select **Keep local sign-in** to cancel. Changing accounts or signing out
   cancels the pending enrollment.
4. Confirm, sign in through the provider, and verify a protected action. Existing
   local sessions and password/email sign-in for this account can no longer
   authenticate. Setting the enrollment switch to false stops new or pending
   conversions. Existing bindings continue to use the configured provider.
5. To temporarily deny access, suspend the account under Access. For permanent
   revocation, a deployment operator can call
   `Ixway.Release.revoke_standalone_signin(user_id, expected_access_version)`
   through the release RPC. Read the current access revision with
   `Ixway.Release.standalone_signin_status(user_id)`. Read it again after an
   uncertain reply to confirm the binding is revoked. A final
   owner requires an independent recovery owner first. The revoked subject stays
   reserved. During an IdP outage, use the separately controlled local recovery
   account and the ordinary audited owner-recovery procedure.

### Connect a SAML identity provider through an OIDC broker

For a SAML-only company IdP, configure an operator-run broker such as Keycloak.
The browser starts at Ixway. Ixway redirects to the broker over OIDC, and the
broker redirects to the company IdP over SAML. The IdP posts its signed response
to the broker's assertion consumer service. The broker then completes the
original authorization-code flow with Ixway.

- Create a dedicated broker realm or client flow for this installation. In the
  broker's SAML identity provider settings, import the IdP signing metadata.
  Register the broker's SP entity ID and assertion consumer URL with the IdP.
  Enable signature validation, request signing, a stable persistent NameID and
  fresh upstream authentication. Configure a dedicated company-only path for
  this client, including account linking that requires proof of both identities.
- Register Ixway as a confidential OpenID Connect client in the broker. Use
  only the two exact Ixway callbacks ([Configure OIDC](#configure-oidc)), authorization code and PKCE S256.
  Configure a trusted MFA level whose returned ACR requires a verified factor.
  Check that a weaker broker sign-in cannot obtain it. Expose no broker admin
  or protocol signing credential to Ixway.
- Set the broker realm issuer in Ixway. The stable subject Ixway displays is the
  broker's OIDC subject. Check a populated owner and a member, a renamed email,
  an unassigned person, a stale browser session, provider certificate rollover,
  and independent recovery before enabling the connection for the wider team.
  Qualify each actual provider and its assurance mapping. Provider suspension
  and API-key offboarding are separate system events.

#### Example with SimpleSAMLphp and Keycloak

The following settings describe a single-company browser flow:

| Component | Settings |
|---|---|
| SimpleSAMLphp IdP | Configure a stable persistent NameID from an immutable user identifier. In the broker SP metadata, register its exact entity ID, HTTP-POST assertion consumer endpoint and signing certificate. Validate signed authentication requests and sign both responses and assertions. |
| Keycloak SAML identity provider | Import the IdP entity ID, signing certificate and single-sign-on endpoint. Enable signature validation, signed requests, signed assertions, force authentication and persistent NameID. Use the signed NameID as the principal. |
| Broker account | Link the expected issuer and persistent subject under administrative control, or use an account-linking flow that verifies both identities. Configure the SAML provider's post-login flow to require OTP when the broker supplies the second factor. |
| Keycloak OIDC client | Assign a dedicated browser flow with the identity-provider redirector targeting the SAML alias. Enable authorization code, require PKCE S256, register the two exact callbacks, and disable direct grants, implicit flow and service accounts. |
| ID-token mappers | Map the built-in `identity_provider` user session note to a string claim of that name. Return a trusted MFA ACR only on paths where authentication actually required the second factor, including any enabled alternative or token-issuance flow. |

Keep the independently administered IdP signing key with the IdP and the
broker's signing and client credentials with their designated operators.
Verify the returned OIDC subject and assurance values after changing either
provider's account-linking or authentication flow.

To rehearse signing-key rollover and restore end to end before relying on a
broker, run the optional SAML interoperability check from a source checkout.
The [management contract](management.md#saml-broker-rehearsal) describes it.

### Require the company connection for external accounts

In the broker, issue an ID-token claim named `identity_provider` from the
authenticated broker session's identity-provider note. Use the immutable SAML
connection alias. For Keycloak, optionally set `IXWAY_OIDC_CONNECTION_PARAMETER=kc_idp_hint`
to send the connection name during browser navigation.

1. Sign in as an enrolled owner through the company connection with MFA. Within
   ten minutes, also sign in as a separately controlled local recovery owner
   with its password and authenticator.
2. In the deployment shell, read `Ixway.Release.standalone_signin_policy()`.
   Call `Ixway.Release.configure_standalone_signin(:required, "company", revision)`
   with your connection alias and the observed revision. The operation checks
   both recent owner sessions and records the revision in the audit log.
   It expires existing external sessions, proofs and pending callbacks.
3. Verify fresh sign-in through the selected connection. Other connection
   claims and missing claims are refused for external accounts. Local accounts
   continue to use their own credentials, including the recovery owner.
4. To restore optional external sign-in, read the current revision and run
   `Ixway.Release.configure_standalone_signin(:optional, nil, revision)`.
   This recovery command also works during an issuer outage. Check the policy
   again after an uncertain reply.

### Require company sign-in for the whole standalone installation

Choose one separately controlled local owner for emergency access. Record its
account UUID and keep its password and authenticator available independently
of the company provider. Every other active local account must complete
organization sign-in enrollment or be deliberately suspended before switching.
An installation with colleagues still enrolled locally returns
`:local_accounts_pending` and keeps its current policy.

1. Sign in through the chosen company connection as an external owner with MFA.
   Sign in with the designated local owner's password and authenticator. Both
   verifications must be within ten minutes of the policy change.
2. Read `Ixway.Release.standalone_signin_policy()` in the deployment shell.
   Run `Ixway.Release.require_company_signin("company", recovery_owner_id, revision)`.
   Verify that the result names the expected owner UUID, connection and
   `"installation"` scope. This change invalidates interactive sessions, email
   links and outstanding sign-in challenges. Each person signs in afresh.
3. Bookmark `/users/log-in/recovery` for independent password and authenticator
   access during provider outages. The ordinary login page shows just the provider
   when installation-wide enforcement is active, or when discovery is ready and
   every active interactive account has a current provider binding. An empty
   installation keeps local bootstrap. Adding an eligible local user restores
   the local choices under optional policy.
   Test company sign-in and the designated owner's password plus authenticator in
   separate fresh browser profiles. Email links, passkeys, local registration
   and other local accounts cannot create a browser session under this policy.
   Reactivating a suspended local account grants no sign-in exception.

For a new employee, obtain the exact immutable OIDC subject for the configured
issuer and client from the trusted broker. Generate and record a new account
UUID and read the current policy revision. The deployment shell can then create
a member while company-only sign-in stays enforced.

```elixir
Ixway.Release.admit_company_member(%{
  account_id: account_id,
  issuer: "https://login.example.org/realms/ixway",
  client_id: "ixway",
  subject: broker_subject,
  email: "new.member@example.org",
  policy_revision: revision
})
```

The email is a contact address. The binding matches only the issuer, client and
subject. Repeat the same command after an uncertain reply. Existing local
accounts, address/subject collisions and revoked bindings require operator
review. Use `Ixway.Release.standalone_signin_status(account_id)` and
`Ixway.Release.revoke_standalone_signin(account_id, access_version)` to
inspect and revoke an admitted member.

The designated owner must retain an active owner role, a password and an
authenticator. During a provider outage, its normal password and authenticator
login remains available. To replace that owner, recover a lost factor or restore
ordinary local sign-in, use the deployment shell and the current revision to run
`Ixway.Release.configure_standalone_signin(:optional, nil, revision)`. This
also expires interactive sessions and outstanding challenges. Verify the new
recovery owner and company owner before enforcing the installation-wide policy
again. A restored backup requires reconciliation with later revocations and
policy changes before serving traffic.

See the [Keycloak identity brokering guide](https://www.keycloak.org/docs/latest/server_admin/index.html#_identity_broker),
[OASIS browser SSO profile](https://docs.oasis-open.org/security/saml/v2.0/saml-profiles-2.0-os.pdf)
and [OpenID Connect Core](https://openid.net/specs/openid-connect-core-1_0.html).
