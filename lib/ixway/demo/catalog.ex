defmodule Ixway.Demo.Catalog do
  @moduledoc """
  A fictional company's repeatable workload, without database or provider access.

  Larkspur Works builds scheduling software for maintenance teams. Thirty
  fictional employees carry sixty role-specific tasks through a shared release,
  customer rollout and operating review. Each task runs once per cycle; the
  default two cycles produce four sessions per employee and 120 sessions total.
  Most sessions have two tool-assisted turns; the workflow inventory has three. Shared source packets and repeated
  tasks give downstream efficiency analysis something inspectable to compare.

  `sessions/1` accepts an exclusive `:anchor` DateTime, a `:days` window
  (default 14), and `:cycles` (default 2). The default anchor is today's UTC
  midnight, so the workload is recent and entirely in the past. Supplying the
  same options produces the same identifiers, timestamps and content. Timestamps
  occupy weekday working hours within the supplied window. Each available day
  reserves a minute at both ends for the replay adapter's synthetic request
  timing; windows with no remaining working time are rejected.

  IDs are namespaced **strings, not database UUIDs**. The replay adapter owns
  stable UUID derivation and wire/usage accounting. Turns are authored fixture
  content, not model responses or real tool executions. `:outcome` describes a
  synthetic scenario (`:success`, `:error`, `:retry` or `:interrupted`); it does
  not claim that a gateway attempted failover. No existing roster or observed
  identity is read or associated with these people.
  """

  @namespace "ixway-demo:v2"
  @company_id "larkspur-works"
  @version 2

  @departments [
    {"engineering", "Engineering",
     [{"platform", "Platform"}, {"product-engineering", "Product Engineering"}]},
    {"product", "Product",
     [{"product-management", "Product Management"}, {"design-research", "Design & Research"}]},
    {"customer", "Customer", [{"customer-success", "Customer Success"}, {"support", "Support"}]},
    {"go-to-market", "Go to Market", [{"sales", "Sales"}, {"marketing", "Marketing"}]},
    {"operations", "Operations",
     [{"leadership", "Leadership"}, {"finance-people", "Finance & People"}]}
  ]

  # Attribution and reporting relationships only: these are not login accounts.
  @people [
    {"e01", "mara-ellis", "Mara Ellis", "Head of Engineering", "engineering", "platform", "e27"},
    {"e02", "dev-patel", "Dev Patel", "Platform Engineer", "engineering", "platform", "e01"},
    {"e03", "ines-cho", "Ines Cho", "Site Reliability Engineer", "engineering", "platform",
     "e01"},
    {"e04", "owen-mercer", "Owen Mercer", "Security Engineer", "engineering", "platform", "e01"},
    {"e05", "zara-bennett", "Zara Bennett", "Data Engineer", "engineering", "platform", "e01"},
    {"e06", "leo-navarro", "Leo Navarro", "Product Engineering Lead", "engineering",
     "product-engineering", "e01"},
    {"e07", "anika-brooks", "Anika Brooks", "Backend Engineer", "engineering",
     "product-engineering", "e06"},
    {"e08", "noel-farah", "Noel Farah", "Frontend Engineer", "engineering", "product-engineering",
     "e06"},
    {"e09", "tessa-kim", "Tessa Kim", "Quality Engineer", "engineering", "product-engineering",
     "e06"},
    {"e10", "rafa-solano", "Rafa Solano", "Integrations Engineer", "engineering",
     "product-engineering", "e06"},
    {"e11", "elin-park", "Elin Park", "Head of Product", "product", "product-management", "e27"},
    {"e12", "malik-frost", "Malik Frost", "Product Manager", "product", "product-management",
     "e11"},
    {"e13", "bea-walsh", "Bea Walsh", "Product Analyst", "product", "product-management", "e11"},
    {"e14", "soren-vale", "Soren Vale", "Product Designer", "product", "design-research", "e11"},
    {"e15", "lina-santos", "Lina Santos", "User Researcher", "product", "design-research", "e11"},
    {"e16", "amira-quinn", "Amira Quinn", "Head of Customer", "customer", "customer-success",
     "e27"},
    {"e17", "finn-das", "Finn Das", "Customer Success Manager", "customer", "customer-success",
     "e16"},
    {"e18", "celia-ramos", "Celia Ramos", "Implementation Specialist", "customer",
     "customer-success", "e16"},
    {"e19", "rowan-price", "Rowan Price", "Support Lead", "customer", "support", "e16"},
    {"e20", "nia-foster", "Nia Foster", "Support Specialist", "customer", "support", "e19"},
    {"e21", "hugo-chen", "Hugo Chen", "Technical Support Engineer", "customer", "support", "e19"},
    {"e22", "leila-reed", "Leila Reed", "Head of Revenue", "go-to-market", "sales", "e27"},
    {"e23", "mateo-hale", "Mateo Hale", "Account Executive", "go-to-market", "sales", "e22"},
    {"e24", "sasha-ibrahim", "Sasha Ibrahim", "Solutions Engineer", "go-to-market", "sales",
     "e22"},
    {"e25", "theo-morgan", "Theo Morgan", "Content Marketer", "go-to-market", "marketing", "e22"},
    {"e26", "priya-west", "Priya West", "Demand Generation Manager", "go-to-market", "marketing",
     "e22"},
    {"e27", "esme-tran", "Esme Tran", "Chief Executive Officer", "operations", "leadership", nil},
    {"e28", "jasper-cole", "Jasper Cole", "Business Operations Manager", "operations",
     "leadership", "e27"},
    {"e29", "ada-kapoor", "Ada Kapoor", "Finance Manager", "operations", "finance-people", "e27"},
    {"e30", "milo-silva", "Milo Silva", "People Operations Manager", "operations",
     "finance-people", "e27"}
  ]

  # {owner, collaborator, [{title, shared_project, tool, evidence, deliverable, review}]}
  # The source facts are deliberately authored rather than copied from traffic.
  @workloads [
    {"e01", "e11",
     [
       {"Release capacity review", "Harbor release", "read_planning_packet",
        "The release has 23 engineering days available. The scheduler fix needs 8, migration rehearsal 5, accessibility fixes 4 and optional export styling 9. Security review must finish before the rollout.",
        "Commit to the scheduler, rehearsal and accessibility work: 17 days with 6 reserved for review and defects. Defer export styling; do not disguise its 9 days as contingency.",
        "Product agrees to defer styling if the export still contains every required field. Check that the release note names the narrower scope."},
       {"Architecture decision review", "Cedar Grove rollout", "read_design_document",
        "Cedar Grove has 42 sites in three time zones. Its pilot needs local-day reporting and idempotent imports. The proposed shared queue lacks a per-customer concurrency limit.",
        "Use a shared queue with customer admission limits and preserve the site's timezone beside UTC timestamps. Require a replay test before increasing concurrency.",
        "The implementation team can begin with four imports per customer. Record this as a starting configuration, not a measured safe ceiling."}
     ]},
    {"e02", "e03",
     [
       {"Bound import workers", "Cedar Grove rollout", "read_repository",
        "import_worker.ex starts one task per input file. A pilot fixture contains 120 files, while the pool has 12 connections. Failed files are retried with the same import key.",
        "Replace unbounded fan-out with a bounded stream and preserve import keys on retries. Exercise partial failure and assert that a replay does not create duplicate assets.",
        "Operations needs queue age alongside active workers. Add the metric to the implementation checklist before the rollout rehearsal."},
       {"Review cache key behavior", "Harbor release", "run_fixture_tests",
        "The fixture cache key is customer_id plus report type. Requests for local dates 14 and 15 currently select the same entry. One stale daily report is reproduced in the fixture.",
        "Include the local report date and timezone in the cache key. Keep the existing customer boundary; a global date key would mix customer reports.",
        "Quality wants a timezone boundary regression and a separate customer isolation assertion. Include both in the patch review."}
     ]},
    {"e03", "e02",
     [
       {"Investigate queue latency", "Cedar Grove rollout", "query_fixture_metrics",
        "The simulated import queue grows from 8 to 61 jobs during a bulk upload. Database checkout p95 rises from 12 to 180 ms while CPU remains at 38 percent. No jobs are lost.",
        "Treat connection contention as the first hypothesis. Bound import concurrency, track queue age and compare a repeated load profile before adding workers.",
        "The platform engineer supplied a bounded worker patch. The next rehearsal must compare the same arrival profile; lower traffic alone does not validate it."},
       {"Prepare restore exercise", "Operating review", "read_runbook",
        "The fictional recovery target is four hours. The last rehearsal restored in 77 minutes but omitted attachment checks and customer-scoped permission verification.",
        "Keep the measured 77 minutes labeled as an incomplete rehearsal. Add attachments, permissions and counts to the restore checklist before declaring the target demonstrated.",
        "Business operations needs an owner and an observable completion condition for each restoration step, including the missing checks."}
     ]},
    {"e04", "e24",
     [
       {"Review customer export access", "Harbor release", "read_repository",
        "The proposed export endpoint checks login and customer_id from a query parameter. Its fixture suite has an allowed-user example but no request across customer boundaries.",
        "Derive customer access from the authenticated membership and reject mismatched query parameters. Add an unauthorized customer fixture and verify no rows are disclosed.",
        "Solutions engineering needs the questionnaire answer to say what is implemented and tested, without claiming an independent certification."},
       {"Triage dependency findings", "Operating review", "read_dependency_report",
        "The synthetic report has one reachable high-severity parser issue, two unreachable development-only findings and a library with no patched version. A temporary parser size limit exists.",
        "Prioritize the reachable parser update and verify the fixed version. Keep the unpatched library on a tracked mitigation with an owner; do not count it as resolved.",
        "Engineering leadership asks for the mitigation's expiry condition and a follow-up owner. Preserve those beside the unresolved item."}
     ]},
    {"e05", "e13",
     [
       {"Validate adoption dataset", "Operating review", "query_fixture_warehouse",
        "The fixture has 3,120 completion events but only 2,940 distinct work orders. Retries reuse work_order_id. Forty-eight records have no site timezone and cannot enter local-day cohorts.",
        "Deduplicate on customer and work-order identity before counting completed work. Report 2,940 distinct orders and keep missing-timezone records in an explicit unknown cohort.",
        "Product analytics needs numerator and denominator definitions in the dataset description so the activation report cannot count retry events as new users."},
       {"Reconcile import schema", "Cedar Grove rollout", "read_schema_mapping",
        "Cedar Grove exports asset_code, location_code and serviced_at. Two source rows share asset_code across sites. serviced_at carries local wall time without an offset.",
        "Use site plus asset_code as the source key. Require a site timezone mapping and quarantine ambiguous local times rather than guessing UTC.",
        "Implementation has supplied timezone mappings for 40 of 42 sites. Keep the remaining two sites outside the launch batch."}
     ]},
    {"e06", "e09",
     [
       {"Break down scheduler fix", "Harbor release", "read_issue_tracker",
        "HAR-104 reproduces a duplicate visit when a technician moves a job during daylight-saving fallback. API and UI independently compute the next occurrence.",
        "Make the server return a canonical next occurrence and have the UI display it. Split the change into API contract, migration compatibility and boundary regressions.",
        "Quality requires a repeated local hour and a skipped local hour in the acceptance examples, plus one existing schedule that remains unchanged."},
       {"Review rollout readiness", "Cedar Grove rollout", "read_release_checklist",
        "The fixture release checklist has green unit tests, an incomplete permission review and a migration rehearsal that has not used the largest customer's data shape.",
        "Hold the wider rollout until the permission review and representative rehearsal finish. A passing unit suite is not evidence for those two missing checks.",
        "Customer success can move training earlier while launch remains held. Separate training readiness from production readiness in the handoff."}
     ]},
    {"e07", "e06",
     [
       {"Fix duplicate scheduled visits", "Harbor release", "read_repository",
        "schedule_next/2 adds 24 hours to a UTC instant. The customer contract instead says the next local calendar day at 08:00. The fallback fixture produces two visits on one date.",
        "Advance the local calendar date before resolving the next instant. Deduplicate by schedule and local date, and cover both daylight-saving transitions.",
        "The lead engineer asks whether existing stored UTC values need a migration. Limit the patch to future occurrence calculation and document the compatibility decision."},
       {"Add import idempotency", "Cedar Grove rollout", "run_fixture_tests",
        "A worker timeout occurs after asset insert but before acknowledgment. Replaying source key site-7/pump-12 creates a second fixture row because the unique key includes the job ID.",
        "Use the stable customer, site and source asset key for conflict handling. A job ID identifies an attempt, not an asset. Test timeout then replay.",
        "Data engineering confirms the same asset code can exist at two sites. Keep site identity in the constraint and the documented import contract."}
     ]},
    {"e08", "e14",
     [
       {"Repair keyboard scheduling", "Harbor release", "inspect_component",
        "The schedule dialog moves focus to the page header after validation. Its date error uses color alone and the confirm button has no pending label.",
        "Focus the first invalid field, connect its message with aria-describedby, and announce pending confirmation. Keep the dialog open until the server acknowledges.",
        "Design asks for the error and pending states in the review capture, with a keyboard-only path through correction and successful confirmation."},
       {"Clarify site import progress", "Cedar Grove rollout", "inspect_component",
        "The fixture progress panel says Complete when 40 sites import successfully and 2 are awaiting timezone mappings. The backend returns both processed and quarantined counts.",
        "Show 40 imported and 2 awaiting configuration. Link the two pending sites to their mapping task and reserve Complete for a zero-pending result.",
        "Implementation needs an export of unresolved sites. Include the site key and missing field, without attaching raw customer contact data."}
     ]},
    {"e09", "e07",
     [
       {"Design calendar regressions", "Harbor release", "run_fixture_tests",
        "Existing scheduler examples use UTC and a normal Tuesday. None includes a repeated hour, skipped hour, month boundary or request retry.",
        "Add a compact boundary matrix for two timezones, both clock transitions, month end and a retried save. Assert one visit per intended local date.",
        "The backend engineer has changed calendar advancement. Verify public behavior and avoid asserting a specific private helper implementation."},
       {"Exercise customer rollout", "Cedar Grove rollout", "read_test_plan",
        "The synthetic pilot has 42 sites, 120 files and one invalid timezone field. A prior smoke test only imported one clean CSV as an administrator.",
        "Exercise the full file batch, a limited user, duplicate replay and correction of the invalid field. Reconcile accepted, rejected and pending row totals.",
        "Customer success wants the pilot evidence in plain language. Distinguish executed fixture cases from checks still awaiting the launch environment."}
     ]},
    {"e10", "e18",
     [
       {"Map Cedar Grove assets", "Cedar Grove rollout", "read_csv_fixture",
        "The source sample uses LOCATION for site, EQUIP_NO for asset and LAST_PM for the last service date. Blank LAST_PM means unknown, while 1900-01-01 is an exporter sentinel.",
        "Map the two identifiers explicitly and normalize both missing-date forms to unknown. Preserve the raw source value in the import error artifact for review.",
        "Implementation wants a ten-row preview signed off by the customer champion before loading the complete fictional source packet."},
       {"Diagnose webhook replay", "Harbor release", "read_webhook_log",
        "Three fixture deliveries share event_id evt_demo_42. Attempts 1 and 2 time out; attempt 3 succeeds. The receiver currently opens one work order for every delivery.",
        "Deduplicate on event_id before creating a work order and return the existing result on replay. Keep delivery attempts in transport diagnostics.",
        "Support needs a short explanation of why three deliveries can still mean one business event. Include the event ID in the diagnostic example."}
     ]},
    {"e11", "e01",
     [
       {"Prioritize Harbor scope", "Harbor release", "read_product_brief",
        "Five interviewees mention scheduling trust, three mention report styling and two mention bulk export. Engineering has room for reliability and accessibility fixes this cycle.",
        "Prioritize reliable scheduling and accessible correction flows. Keep report styling in discovery; interview mentions alone are not prevalence estimates.",
        "Engineering confirms export fields remain available. Update the release promise to avoid implying that styling is included."},
       {"Review activation definition", "Operating review", "query_fixture_analytics",
        "The draft activation metric counts sign-in. In the fixture, 26 of 40 new accounts sign in, 19 import an asset and 12 schedule their first completed maintenance visit.",
        "Track sign-in, import and first completed visit as a funnel. Propose the completed visit as activation while preserving the earlier steps as diagnostics.",
        "Customer leadership asks to split assisted and self-serve cohorts. Keep cohort sizes beside rates and do not turn this small fixture into a benchmark."}
     ]},
    {"e12", "e08",
     [
       {"Write import correction spec", "Cedar Grove rollout", "read_product_document",
        "Two sites lack timezone mappings. Users can currently restart the whole import but cannot resume only rejected rows. Site keys remain stable between uploads.",
        "Specify a correction flow that lists blocked sites, accepts mappings and retries only unresolved rows under the original import identity.",
        "Frontend requests explicit empty, partial, pending and complete states. Include the counts and action available in each state."},
       {"Draft scheduler release notes", "Harbor release", "read_release_diff",
        "The release changes local-date recurrence, keyboard error focus and webhook deduplication. It does not include export styling or a general performance claim.",
        "Explain the three shipped behaviors with customer-facing examples. Tell administrators to review future occurrences at timezone transitions and omit unmeasured speed claims.",
        "Support wants a linkable troubleshooting section for existing schedules. State which behavior changes for future occurrences and which data remains historical."}
     ]},
    {"e13", "e05",
     [
       {"Explain activation funnel", "Operating review", "query_fixture_analytics",
        "Forty fictional trial accounts produce 26 sign-ins, 19 first imports and 12 first completed visits. Assisted trials are 8 of the 12 activations but their denominator is 10.",
        "Report overall activation as 12/40 and assisted activation as 8/10, with self-serve at 4/30. Do not compare cohorts without noting selection and small samples.",
        "Data engineering warns that retry events inflated the old numerator. Use distinct work orders and identify the corrected definition in the report."},
       {"Inspect scheduler adoption", "Harbor release", "query_fixture_warehouse",
        "The pilot fixture has 18 eligible sites; 11 enable recurring scheduling and 7 complete a recurring visit. Three enabled sites have no scheduled date inside the review window.",
        "Separate enablement from completed-use adoption. Show 11/18 enabled and 7/18 completed, explaining that three enabled sites have not yet reached their first scheduled visit.",
        "Product requests a follow-up window that permits every enabled site to reach a due date. Keep that as a future analysis rather than imputing completion."}
     ]},
    {"e14", "e20",
     [
       {"Design schedule error states", "Harbor release", "read_design_notes",
        "The tested dialog has two errors: nonexistent local time and missing technician. Both currently say Invalid input. Users cannot tell whether their text was saved.",
        "Give each error a concrete correction and retain entered values. For a nonexistent local time, offer the next valid time with explicit confirmation.",
        "Support asks for language that avoids blaming the user for a clock transition. Include the date, timezone and proposed alternative in the message."},
       {"Review partial import flow", "Cedar Grove rollout", "read_design_notes",
        "The import prototype has one green completion banner above 40 imported sites and 2 unresolved sites. The unresolved rows are below the fold.",
        "Lead with a partial-completion summary and put the two required actions beside it. Keep successful rows available in a secondary detail view.",
        "Research wants to test whether users can identify the next action without opening details. Include that observation task in the prototype brief."}
     ]},
    {"e15", "e11",
     [
       {"Synthesize maintenance interviews", "Harbor release", "read_interview_fixture",
        "Five fictional interview excerpts describe uncertainty about the next visit; three describe difficult date correction. The convenience sample includes no night-shift technicians.",
        "Group the evidence into schedule trust and correction clarity. Preserve contradictory excerpts and call out the missing night-shift perspective.",
        "Product asks for prioritization support. Offer hypotheses and next research questions, without converting eight excerpts into an organization-wide percentage."},
       {"Plan rollout usability sessions", "Cedar Grove rollout", "read_research_plan",
        "The pilot has site administrators, dispatchers and technicians. The current study recruits only administrators and asks whether they like the import screen.",
        "Recruit across all three roles and observe correction of a blocked import, finding the next scheduled visit and recovering from an invalid time.",
        "Customer success can introduce two dispatchers. Keep recruiting and consent as planned actions; the fixture does not claim that interviews occurred."}
     ]},
    {"e16", "e22",
     [
       {"Review account health", "Operating review", "read_crm_fixture",
        "Cedar Grove has strong sponsor attendance but two blocked sites. Juniper Fleet has declining weekly use and no confirmed champion. Alder Services renewed after an assisted rollout.",
        "Use separate adoption, sponsor and blocker signals. Escalate Juniper's missing champion and Cedar Grove's mappings rather than collapsing everything into a green health score.",
        "Revenue needs a renewal view. Separate known renewal dates from speculative churn risk and assign an owner to each next action."},
       {"Prepare pilot handoff", "Cedar Grove rollout", "read_handoff_packet",
        "Forty of 42 sites are mapped. Training materials cover administrators but omit dispatcher correction and technician schedule lookup. The launch permission review is still open.",
        "Publish a handoff with readiness by area: mapped sites, missing training and unresolved release checks. Keep launch approval pending the security and rehearsal evidence.",
        "Engineering approves training before rollout. Make clear that a training milestone does not unlock the production release."}
     ]},
    {"e17", "e18",
     [
       {"Prepare Cedar Grove check-in", "Cedar Grove rollout", "read_customer_notes",
        "The fictional champion expects all 42 sites next week. The implementation packet has 40 mappings, two open timezone questions and administrator training scheduled.",
        "Draft an agenda that confirms the two mappings, expands role training and agrees a phased launch only after readiness checks pass.",
        "Implementation needs the customer's local timezone owner for each blocked site. Put names as fictional role placeholders, not invented customer approvals."},
       {"Draft renewal success recap", "Operating review", "read_account_fixture",
        "Alder Services has 18 of 22 sites active, 310 completed visits and two unresolved mobile support cases. The prior period counted delivery events rather than unique visits.",
        "Describe adoption and unresolved cases with the corrected visit definition. Avoid a period-over-period productivity claim until the old period is recomputed.",
        "Finance asks whether the recap supports expansion. Present expansion as a discussion topic and preserve the four inactive sites as a qualification gap."}
     ]},
    {"e18", "e10",
     [
       {"Build implementation checklist", "Cedar Grove rollout", "read_project_packet",
        "The rollout requires source-field approval, timezone mapping, limited-user access, a representative import rehearsal and role-specific training. Two site mappings remain absent.",
        "Assign each prerequisite an owner and completion artifact. Stage the 40 mapped sites for rehearsal while keeping the remaining two explicitly blocked.",
        "Integrations has prepared a ten-row mapping preview. Add customer review of that preview before the full import task."},
       {"Write training walkthrough", "Cedar Grove rollout", "read_training_fixture",
        "The administrator draft covers importing assets but skips partial failures. Dispatchers need to correct a schedule and technicians need to find their next visit.",
        "Create three role-specific exercises using fictional records, including a blocked import that resumes after correction. State the expected result of each exercise.",
        "Support requests a recovery step when a user selects an invalid local time. Add a correction example without clearing the remaining form."}
     ]},
    {"e19", "e12",
     [
       {"Triage release support themes", "Harbor release", "read_ticket_fixture",
        "The fixture contains 24 tickets: 9 schedule-time confusion, 6 import mappings, 5 notification delivery and 4 unrelated billing questions. Four schedule tickets come from one account.",
        "Group issues by distinct account as well as ticket count. Escalate schedule-time confusion with reproducible examples and prepare separate import and notification guidance.",
        "Product needs evidence for the release note. Distinguish repeated reports from independent accounts and link each claim to a fixture case."},
       {"Revise escalation playbook", "Operating review", "read_support_playbook",
        "The playbook escalates every import failure immediately. The new partial-import flow distinguishes mapping errors, permission failures and service errors.",
        "Route correctable mappings to implementation, access failures to the account administrator and reproducible service errors to engineering with correlation details.",
        "Customer leadership wants an explicit path for a blocked launch. Add severity based on customer impact while retaining the technical diagnostic category."}
     ]},
    {"e20", "e14",
     [
       {"Answer timezone confusion", "Harbor release", "search_help_fixture",
        "Ticket DEMO-218 asks why 02:30 cannot be selected on a spring clock-change date. The customer's site timezone is configured; the local clock skips that time.",
        "Explain the skipped local time in plain language and offer the next valid time for confirmation. Do not suggest changing the site's timezone to bypass validation.",
        "Design asks which wording helped. Capture the proposed wording as a draft support macro, without inventing a customer response."},
       {"Draft partial-import reply", "Cedar Grove rollout", "search_help_fixture",
        "Ticket DEMO-224 reports 40 imported sites and 2 pending. Both pending sites lack timezone mappings; reuploading all 120 files cannot supply those values.",
        "Tell the administrator where to set the two mappings and how to retry unresolved rows. Confirm that completed sites remain available.",
        "Implementation requests the site keys in the reply. Include fictional keys CG-041 and CG-042 and avoid implying that their configuration is already corrected."}
     ]},
    {"e21", "e10",
     [
       {"Trace duplicate webhook reports", "Harbor release", "read_diagnostic_fixture",
        "DEMO-231 contains three deliveries of evt_demo_42 and three receiver-created work orders. The sender retries on timeout and does not mint a new event ID.",
        "Explain transport retry versus business-event identity. Reproduce the receiver's missing deduplication and attach a minimal event-ID example to engineering.",
        "Integrations has proposed an idempotency check. Confirm that the customer-facing note promises a diagnosis, not deployment of an unverified patch."},
       {"Investigate permission mismatch", "Cedar Grove rollout", "read_diagnostic_fixture",
        "A dispatcher can view site CG-007 but cannot launch an organization-wide import. The account role is site-scoped and the request targets all 42 sites.",
        "Identify the scope mismatch and ask an authorized organization administrator to perform or delegate the import. Do not suggest sharing an administrator login.",
        "Security asks that the escalation include requested scope and current role without copying session credentials into the ticket."}
     ]},
    {"e22", "e29",
     [
       {"Review pipeline forecast", "Operating review", "read_crm_fixture",
        "The fictional pipeline has 90k in verbal commitments, 140k awaiting security review and 60k in early discovery. Two opportunities share the same parent account.",
        "Keep committed, review-stage and discovery amounts separate. Deduplicate the parent-account opportunity and explain uncertainty instead of adding every amount to a forecast.",
        "Finance asks for a downside case excluding unfinished security reviews. Provide that case with assumptions rather than inventing close probabilities."},
       {"Align launch messaging", "Harbor release", "read_launch_brief",
        "The release offers calendar-correct scheduling, accessible correction and webhook deduplication. A sales draft says it eliminates all scheduling errors.",
        "Replace the absolute claim with the specific corrected behaviors. Give sales a short qualification guide and link known limitations in the release packet.",
        "Product confirms export styling is deferred. Remove its screenshot and promise from the launch conversation."}
     ]},
    {"e23", "e24",
     [
       {"Prepare discovery follow-up", "Cedar Grove rollout", "read_discovery_fixture",
        "The fictional prospect Bay Orchard has 28 sites, spreadsheet planning and a part-time dispatcher. Budget ownership is unknown; the requested pilot starts with three sites.",
        "Summarize the workflow problem and propose a three-site pilot with agreed success criteria. Ask who owns budget and avoid presenting missing answers as qualification facts.",
        "Solutions engineering needs one sample schedule and timezone list before scoping. Add those as requested materials, not received evidence."},
       {"Draft proposal assumptions", "Operating review", "read_proposal_fixture",
        "The draft proposal includes 28 sites and standard onboarding. Custom payroll integration is mentioned in meeting notes but has no scope, owner or estimate.",
        "Separate the standard offer from the unscoped integration. State that any integration estimate follows technical discovery and make the proposal assumptions visible.",
        "Revenue leadership wants a clear next action. Schedule a proposed technical review in the draft but do not claim an invitation was sent."}
     ]},
    {"e24", "e04",
     [
       {"Answer security questionnaire", "Cedar Grove rollout", "read_security_packet",
        "The fixture evidence supports role-scoped access and encrypted transport. Independent certification and a completed customer penetration test are not present in the packet.",
        "Answer only the supported controls, mark unsupported evidence as unavailable and route certification questions to the security owner.",
        "Security has a pending export authorization patch. Keep that implementation status visible rather than writing a blanket assurance."},
       {"Build pilot solution outline", "Operating review", "read_solution_fixture",
        "Bay Orchard's proposed pilot covers three sites and weekly schedules. Their payroll API contract is unavailable; CSV import is documented.",
        "Scope the pilot around CSV import and scheduling outcomes. Treat payroll integration as a discovery dependency with a named owner and separate estimate.",
        "The account executive asks for acceptance criteria. Include successful asset import, one completed scheduled visit and administrator review of access scopes."}
     ]},
    {"e25", "e12",
     [
       {"Write Harbor launch article", "Harbor release", "read_launch_brief",
        "The approved brief describes three concrete improvements and a phased release. There is no measured productivity study and no approved customer quote.",
        "Write a practical walkthrough of corrected scheduling and recovery steps. Use labeled fictional examples and omit invented quotes or time-saved percentages.",
        "Product asks that the deferred export styling be excluded. Add the actual release scope and link the troubleshooting guidance."},
       {"Prepare onboarding email drafts", "Cedar Grove rollout", "read_content_packet",
        "The onboarding series has separate administrator, dispatcher and technician audiences. The draft sends every role a 12-step import guide.",
        "Create three short drafts organized around each role's first successful task. Keep blocked-import recovery in the administrator version and schedule lookup in the technician version.",
        "Customer success wants training readiness called out. Mark all messages as draft copy; no fictional recipient list is sent anywhere."}
     ]},
    {"e26", "e25",
     [
       {"Review campaign conversion", "Operating review", "query_campaign_fixture",
        "The fixture campaign has 800 visits, 40 sign-ups, 16 qualified trials and 4 sales discussions. Two channels have different attribution windows and 7 sign-ups are duplicates.",
        "Deduplicate sign-ups and align attribution windows before comparing channels. Present the funnel counts and flag the remaining qualification uncertainty.",
        "Revenue asks for spend efficiency. Use only the fictional campaign costs supplied in the packet and label any ratio as a fixture calculation."},
       {"Plan release webinar", "Harbor release", "read_campaign_brief",
        "The proposed webinar covers scheduling corrections and partial-import recovery. The demo script relies on a feature that remains behind a rollout check.",
        "Use the isolated fictional demo dataset and a recorded fallback for the pending feature. Align the invitation with available behaviors and assign rehearsal owners.",
        "Content marketing needs a final claims pass. Remove the unsupported promise that every maintenance error disappears."}
     ]},
    {"e27", "e29",
     [
       {"Draft operating review", "Operating review", "read_operating_packet",
        "The fictional company has 30 employees, two active customer rollouts and a bounded Harbor release. Revenue forecasts exclude unfinished security reviews; adoption definitions changed this period.",
        "Write an operating review separating outcomes, risks and decisions. Explain the changed adoption definition and keep unqualified pipeline out of committed revenue.",
        "Finance asks for decisions on hiring and rollout timing. Record those as proposals with owners, not as board approvals."},
       {"Resolve launch tradeoffs", "Harbor release", "read_leadership_brief",
        "Engineering can ship the reliability scope while export styling waits. Customer teams can train now but the wide rollout still needs permission and migration checks.",
        "Support the narrower release scope and parallel training. Keep launch approval contingent on the two unresolved checks and state the customer impact of delay.",
        "The product lead wants consistent language across internal and external plans. Use the same included and deferred scope in both drafts."}
     ]},
    {"e28", "e18",
     [
       {"Coordinate rollout dependencies", "Cedar Grove rollout", "read_project_packet",
        "The rollout board has five owners and two tasks labeled Done without artifacts. The missing artifacts are a mapping review and the representative migration rehearsal.",
        "Reopen completion verification for the two tasks, attach evidence requirements and publish the dependency order. A status label alone does not establish readiness.",
        "Implementation has the mapping preview ready for review. Keep the task pending until the reviewer and resulting corrections are recorded."},
       {"Review AI workflow inventory", "Operating review", "read_workflow_inventory",
        "The fictional inventory lists recurring ticket summaries, release drafts, sales briefs and engineering investigations. Five teams reuse the same handbook packet in every assistant request.",
        "Map each workflow to an owner and useful outcome. Highlight repeated handbook context as an efficiency hypothesis and distinguish token reduction from proven work-quality gains.",
        "Finance needs spend by workflow and team. Request consistent attribution before recommending a provider change or claiming savings."}
     ]},
    {"e29", "e22",
     [
       {"Prepare budget variance note", "Operating review", "read_finance_fixture",
        "Fictional monthly software budget is 18,000 units and posted spend is 19,350. A 1,100-unit annual renewal is recognized entirely this month; 250 units are higher usage.",
        "Explain the 1,350-unit variance as renewal timing plus usage. Keep cash outlay distinct from an amortized management view and label both assumptions.",
        "Revenue asks to offset the variance with unsigned expansion. Keep that pipeline out of actual results and show it only in a separate scenario."},
       {"Review rollout cost assumptions", "Cedar Grove rollout", "read_finance_fixture",
        "The draft rollout budget assumes 20 implementation hours, 12 training hours and 4 support hours. Two missing timezone mappings and additional role training are not estimated.",
        "List the baseline 36 hours and the two unestimated dependencies. Request owner estimates and show a range only once the assumptions have an evidence source.",
        "Customer leadership can supply training scope but not yet duration. Preserve that uncertainty rather than filling it with a convenient number."}
     ]},
    {"e30", "e01",
     [
       {"Draft engineering role scorecard", "Operating review", "read_people_fixture",
        "The fictional hiring request seeks an engineer to own imports and reliability. The draft mixes five must-have requirements with twelve optional tools and lacks evaluation examples.",
        "Center the scorecard on reliable data ingestion, debugging and collaboration. Distinguish requirements from learnable tools and use job-relevant work examples.",
        "Engineering leadership requests a practical exercise. Use a small fictional import failure and a consistent rubric; avoid unpaid production work."},
       {"Plan cross-team onboarding", "Harbor release", "read_people_fixture",
        "The onboarding checklist covers access setup but omits customer workflow context. New hires need a safe place to practice import recovery and schedule correction.",
        "Add a guided session in the isolated fictional organization, with customer-support and engineering partners. Define the task outcomes and where to ask for help.",
        "Business operations wants repeatable completion evidence. Record exercise completion and follow-up questions without treating the fixture as real customer work."}
     ]}
  ]

  @shared_packet """
  SYNTHETIC DEMO SOURCE — Larkspur Works is a fictional company. Every person,
  customer, issue, metric and document in this packet was authored for the ixway
  demonstration. No customer traffic was copied and no external tool ran.

  Company context: Larkspur Works makes maintenance scheduling software for
  multi-site service operators. The Harbor release addresses calendar-correct
  recurrence, accessible correction flows and idempotent event handling. Its
  release scope does not include export styling. Cedar Grove is a fictional
  customer rolling out to 42 sites; 40 have timezone mappings and two remain
  blocked. Juniper Fleet, Alder Services and Bay Orchard are fictional examples.

  Working agreement: distinguish facts in the source packet from assumptions.
  A proposed action is not an executed action. A draft is not a sent message.
  A fixture test is not live production evidence. Preserve missing values and
  unknowns, name the next owner, and state what evidence closes each dependency.
  Customer-facing statements describe supported behavior without invented
  certification, quotations, invoices, productivity improvements or approvals.

  Shared operating review: include the release, rollout readiness, adoption
  funnel, recurring work and cost assumptions. Training may proceed while
  release checks are pending. Customer launch still requires an access review
  and representative rehearsal. Recurring assistants often re-read this full
  handbook packet; the demo intentionally preserves that repeated input so an
  efficiency investigation has concrete synthetic examples to inspect.
  """

  @type employee :: %{
          id: String.t(),
          slug: String.t(),
          name: String.t(),
          role: String.t(),
          department_id: String.t(),
          unit_id: String.t(),
          manager_id: String.t() | nil,
          asserted_user: String.t(),
          fictional: true
        }

  @type turn :: %{
          user: String.t(),
          tool_name: String.t(),
          tool_input: map(),
          tool_result: String.t(),
          assistant: String.t()
        }

  @type session :: %{
          id: String.t(),
          employee_id: String.t(),
          asserted_user: String.t(),
          scenario_id: String.t(),
          title: String.t(),
          project: String.t(),
          collaborators: [String.t()],
          started_at: DateTime.t(),
          model_tier: :efficient | :capable,
          outcome: :success | :error | :retry | :interrupted,
          turns: [turn()],
          provenance: map()
        }

  @doc "Versioned namespace shared by fixture identities, applications and key names."
  @spec namespace() :: String.t()
  def namespace, do: @namespace

  @doc "Stable dataset identity for replay receipts and scoped fixture lookup."
  @spec dataset_id() :: String.t()
  def dataset_id, do: "#{@namespace}:#{@company_id}"

  @doc "Version of the authored company and workload contract."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "Content identity of the authored catalog, independent of a run's clock."
  @spec fingerprint() :: String.t()
  def fingerprint do
    corpus = {version(), units(), employees(), sessions(anchor: ~U[2026-10-19 00:00:00Z])}

    :crypto.hash(:sha256, :erlang.term_to_binary(corpus, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @doc "The fictional company and explicit, portable provenance."
  @spec company() :: map()
  def company do
    %{
      id: @company_id,
      name: "Larkspur Works",
      description: "A fictional maintenance scheduling software company.",
      namespace: @namespace,
      version: @version,
      fictional: true,
      provenance: provenance()
    }
  end

  @doc "Five departments and ten teams, keyed by stable string IDs."
  @spec units() :: [map()]
  def units do
    Enum.flat_map(@departments, fn {id, name, teams} ->
      [%{id: id, name: name, kind: "department", parent_id: nil}] ++
        Enum.map(teams, fn {team_id, team_name} ->
          %{id: team_id, name: team_name, kind: "team", parent_id: id}
        end)
    end)
  end

  @doc "Thirty distinct fictional attribution identities and reporting lines."
  @spec employees() :: [employee()]
  def employees do
    Enum.map(@people, fn {id, slug, name, role, department, unit, manager} ->
      %{
        id: id,
        slug: slug,
        name: name,
        role: role,
        department_id: department,
        unit_id: unit,
        manager_id: manager,
        asserted_user: "#{@namespace}:person:#{slug}",
        fictional: true
      }
    end)
  end

  @doc "Sixty authored role-specific tasks with shared projects and review partners."
  @spec scenarios() :: [map()]
  def scenarios do
    Enum.flat_map(@workloads, fn {owner, collaborator, tasks} ->
      tasks
      |> Enum.with_index(1)
      |> Enum.map(fn {{title, project, tool, evidence, deliverable, review}, index} ->
        %{
          id: "#{@namespace}:scenario:#{owner}:#{index}",
          employee_id: owner,
          collaborators: [collaborator],
          title: title,
          project: project,
          tool_name: tool,
          evidence: evidence,
          deliverable: deliverable,
          review: review
        }
      end)
    end)
  end

  @doc """
  Builds a bounded workload in an explicit recent window.

  `:days` accepts 1..90 and `:cycles` accepts 1..10. Invalid options raise
  `ArgumentError` before any work is performed. The catalog has no side effects.
  """
  @spec sessions(opts :: keyword()) :: [session()]
  def sessions(opts \\ []) do
    opts = Keyword.validate!(opts, [:anchor, :days, :cycles])
    anchor = Keyword.get_lazy(opts, :anchor, &default_anchor/0)
    days = bounded_option!(opts, :days, 14, 1..90)
    cycles = bounded_option!(opts, :cycles, 2, 1..10)
    dates = dates!(anchor, days)
    people = Map.new(employees(), &{&1.id, &1})
    tasks = scenarios()

    for cycle <- 1..cycles, {scenario, index} <- Enum.with_index(tasks) do
      employee = Map.fetch!(people, scenario.employee_id)
      ordinal = (cycle - 1) * length(tasks) + index
      total = cycles * length(tasks)
      day_index = div(ordinal * length(dates), total)
      {from, until} = Enum.at(dates, day_index)
      available_seconds = DateTime.diff(until, from)
      started_at = DateTime.add(from, rem(ordinal * 37 * 60, max(available_seconds - 40, 1)))

      %{
        id:
          "#{@namespace}:session:#{DateTime.to_iso8601(anchor)}:#{days}:#{scenario.employee_id}:#{index}:#{cycle}",
        employee_id: employee.id,
        asserted_user: employee.asserted_user,
        scenario_id: scenario.id,
        title: "#{scenario.title} · cycle #{cycle}",
        project: scenario.project,
        collaborators: scenario.collaborators,
        started_at: started_at,
        model_tier: model_tier(employee, ordinal),
        outcome: outcome(ordinal),
        turns: turns(scenario, employee, people, cycle),
        provenance: provenance()
      }
    end
    |> Enum.sort_by(&{DateTime.to_unix(&1.started_at), &1.id})
  end

  @doc "Counts the workload without loading ixway or contacting a provider."
  @spec summary(opts :: keyword()) :: map()
  def summary(opts \\ []) do
    sessions = sessions(opts)

    %{
      company: @company_id,
      version: @version,
      employees: length(@people),
      units: length(units()),
      scenarios: length(scenarios()),
      sessions: length(sessions),
      turns: Enum.sum(Enum.map(sessions, &length(&1.turns))),
      outcomes: Enum.frequencies_by(sessions, & &1.outcome),
      model_tiers: Enum.frequencies_by(sessions, & &1.model_tier),
      provenance: provenance()
    }
  end

  @doc "The fresh fixture window ends at today’s UTC midnight, leaving authored work settled."
  @spec default_anchor() :: DateTime.t()
  def default_anchor do
    DateTime.utc_now()
    |> DateTime.to_date()
    |> DateTime.new!(~T[00:00:00], "Etc/UTC")
  end

  defp bounded_option!(opts, key, default, range) do
    value = Keyword.get(opts, key, default)

    if is_integer(value) and value in range do
      value
    else
      raise ArgumentError, "#{key} must be an integer in #{inspect(range)}"
    end
  end

  defp dates!(%DateTime{utc_offset: 0, std_offset: 0} = anchor, days) do
    since = DateTime.add(anchor, -days * 86_400)

    dates =
      since
      |> DateTime.to_date()
      |> Date.range(DateTime.to_date(anchor))
      |> Enum.filter(&(Date.day_of_week(&1) <= 5))
      |> Enum.map(fn date ->
        from = DateTime.new!(date, ~T[09:00:00], "Etc/UTC")
        until = DateTime.new!(date, ~T[17:00:00], "Etc/UTC")
        from = if DateTime.compare(from, since) == :lt, do: since, else: from
        until = if DateTime.compare(until, anchor) == :gt, do: anchor, else: until
        {DateTime.add(from, 60), DateTime.add(until, -60)}
      end)
      |> Enum.filter(fn {from, until} -> DateTime.diff(until, from) > 0 end)

    if dates == [] do
      raise ArgumentError, "demo window must contain weekday working hours"
    end

    dates
  end

  defp dates!(_anchor, _days), do: raise(ArgumentError, "anchor must be a UTC DateTime")

  defp model_tier(%{department_id: "engineering"}, ordinal) when rem(ordinal, 3) != 0,
    do: :capable

  defp model_tier(_employee, ordinal) when rem(ordinal, 9) == 0, do: :capable
  defp model_tier(_employee, _ordinal), do: :efficient

  defp outcome(ordinal) when rem(ordinal + 1, 23) == 0, do: :interrupted
  defp outcome(ordinal) when rem(ordinal + 1, 17) == 0, do: :error
  defp outcome(ordinal) when rem(ordinal + 1, 11) == 0, do: :retry
  defp outcome(_ordinal), do: :success

  defp turns(scenario, employee, people, cycle) do
    collaborator = people |> Map.fetch!(hd(scenario.collaborators)) |> Map.fetch!(:name)

    turns = [
      %{
        user:
          "Synthetic work assignment for #{employee.name}, #{employee.role}, at fictional Larkspur Works. " <>
            "For #{scenario.project}, complete: #{scenario.title}. This is work cycle #{cycle}. " <>
            "Read the fixture source, prepare a concrete deliverable and separate its evidence from assumptions.",
        tool_name: scenario.tool_name,
        tool_input: %{"fixture" => scenario.id, "section" => "source", "read_only" => true},
        tool_result: @shared_packet <> "\nTASK SOURCE\n" <> scenario.evidence,
        assistant:
          "Synthetic draft for #{scenario.title}:\n#{scenario.deliverable}\n" <>
            "Review partner: #{collaborator}. This fixture records proposed work, not an external action."
      },
      %{
        user:
          "Review the fictional handoff from #{collaborator} for cycle #{cycle}. " <>
            "Revise the deliverable and state the next action and its evidence requirement.",
        tool_name: "read_review_fixture",
        tool_input: %{"fixture" => scenario.id, "section" => "review", "read_only" => true},
        tool_result:
          @shared_packet <>
            "\nREVIEW SOURCE\n" <>
            scenario.review <>
            "\nORIGINAL SOURCE\n" <>
            scenario.evidence,
        assistant:
          "Synthetic reviewed deliverable:\n#{scenario.deliverable}\n" <>
            "Review incorporated: #{scenario.review}\n" <>
            "#{employee.name} owns the follow-up with #{collaborator}; closure requires the " <>
            "evidence named in that review. No message was sent or external system changed."
      }
    ]

    varied =
      case {scenario.employee_id, scenario.title} do
        {"e28", "Review AI workflow inventory"} ->
          [source, review] = turns
          source = %{source | tool_result: long_inventory("positive")}

          followup = %{
            review
            | user: "Finalize the fictional workflow inventory after the second review.",
              tool_input: Map.put(review.tool_input, "section", "final-check"),
              assistant: "Synthetic inventory finalized for review; no external change occurred."
          }

          [source, review, followup]

        {"e28", "Coordinate rollout dependencies"} ->
          [source, review] = turns
          [%{source | tool_result: long_inventory("negative-three-input-occurrences")}, review]

        {"e01", _} ->
          if String.ends_with?(scenario.id, ":1") do
            [source, review] = turns
            artifact = "docs/harbor-release-review.md"

            [
              source,
              %{
                review
                | tool_name: "Write",
                  tool_input: %{"file_path" => artifact, "content" => scenario.deliverable},
                  tool_result: @shared_packet <> "\nAuthored fixture result: wrote " <> artifact,
                  assistant:
                    "Synthetic artifact recorded at " <>
                      artifact <> "; no real filesystem was modified."
              }
            ]
          else
            turns
          end

        _ ->
          turns
      end

    # Content bridging can reconnect a fresh asserted session to an earlier
    # response. Each authored work occurrence therefore owns its assistant
    # output, while shared source packets retain byte-exact reuse.
    Enum.with_index(varied, fn turn, index ->
      %{
        turn
        | assistant:
            turn.assistant <>
              "\nSynthetic work record: #{scenario.id}; cycle #{cycle}; turn #{index + 1}."
      }
    end)
  end

  # These are distinct original anchors, not repeated calls with similar text.
  # Replay carries the first result through every subsequent input unchanged.
  defp long_inventory(case_name) do
    @shared_packet <>
      "\nAUTHORED EFFICIENCY CASE: " <>
      case_name <>
      "\n" <>
      Enum.map_join(1..200, "\n", fn n ->
        "Fictional workflow #{n}: support handbook context is re-read for ticket summaries; retain owner, escalation and unresolved evidence before recommending any change."
      end)
  end

  defp provenance do
    %{
      origin: "authored_synthetic_fixture",
      namespace: @namespace,
      catalog_version: @version,
      fictional: true,
      copied_customer_traffic: false,
      provider_calls: false,
      usage_basis: "fixture",
      outcome_basis: "scenario"
    }
  end
end
