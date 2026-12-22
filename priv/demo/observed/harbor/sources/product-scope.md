# Harbor maintenance schedules — R26.11 candidate
Owner: Malik Frost. Scope: local-date scheduling reliability through the existing JSON API.
Sites use daily or monthly maintenance reminders. Reports mention duplicate reminders;
establish affected accounts and a reproducible cause before proposing changes.
Preserve stored schedules, ordinary dates, window bounds and restart/retry behavior.
Non-goals: deployments, email delivery, billing credits, timezone UI and fleet benchmarks.
The release is not authorized or deployed. A readiness decision needs a final candidate,
independent QA receipts and a claim-to-evidence map. Block if evidence is missing.
