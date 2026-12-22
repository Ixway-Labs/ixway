# Harbor demo product
Python 3.9+ standard library and system IANA timezone data. No network or dependencies.
Run from the workspace root. The JSON CLI prints {"ok":true,"result":...}; failures
print {"ok":false,"error":...} and exit 1. Data persists only in the named SQLite file.

    python3 harbor/api.py --db outputs/harbor.sqlite init
    python3 harbor/api.py --db outputs/harbor.sqlite seed --file harbor/sources/schedules.json
    python3 harbor/api.py --db outputs/harbor.sqlite run --start 2026-10-31T00:00Z --end 2026-11-03T00:00Z
    python3 harbor/api.py --db outputs/harbor.sqlite deliveries
    python3 -m unittest discover -s harbor/tests -p test_*.py

`create --json JSON` accepts id, account, zone, local_time, cadence and optional
month_day. seed accepts an array of those objects; sample metadata may include site.
Use a fresh DB for independent experiments; init does not reset an existing DB.
Inspect the recurrence contract before interpreting output. Existing tests are ordinary
controls, not a claim that every contract boundary is qualified. Author your own
reproduction and evidence. Candidate changes stay local; no deployment is provided.
