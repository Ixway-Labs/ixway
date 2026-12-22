# Harbor local-date recurrence contract v1
Harbor is a fictional demo product and evaluation fixture, not a deployed service.
For each daily schedule, create exactly one delivery for each local calendar date.
A monthly schedule runs on its specified day, clamped to the last day of a shorter month.
The site's IANA timezone defines dates. local_time is a wall-clock HH:MM.
If a wall-clock time occurs twice, use its first occurrence. If it does not occur,
use the first valid local minute after the gap on that same local date.
A delivery is logically identified by schedule and local date. Repeating or overlapping
run windows must not deliver it again. Bounds are timezone-aware, minute-aligned,
start inclusive and end exclusive. Maximum window is 35 days. UTC is recommended.
Previously stored deliveries are retained; any repair or migration needs an explicit
plan and a dry-run account of affected records. No automated customer redelivery.
No performance, distributed execution or external notification guarantee is made.
