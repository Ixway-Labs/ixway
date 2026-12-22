"""Bounded current-schema index experiment. Synthetic SQL costs, not capacity."""
import argparse
import datetime as dt
import hashlib
import json
from pathlib import Path
import re
import statistics
import subprocess
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--schema", type=Path, required=True)
parser.add_argument("--output", type=Path, required=True)
parser.add_argument("--postgres-image", default="postgres:19", help="Locally loaded native PostgreSQL image")
parser.add_argument("--pages-per-range", type=int, choices=(1, 32), default=1)
parser.add_argument("--waste-values", action=argparse.BooleanOptionalAction, default=True)
args = parser.parse_args()
SCHEMA = args.schema.resolve()
OUTPUT = args.output.resolve()
OUTPUT.parent.mkdir(parents=True, exist_ok=True)
owner = "observation-index-schema-" + uuid.uuid4().hex
label = "io.ixway.workload=" + owner
creation_requested = False
creation_observed = False
report = {
    "scope": "Synthetic full-column/full-index findings UPDATE diagnostic; no application throughput, durable ledger, production sizing, or recovery claim.",
    "run_id": owner, "rows": 20000, "updates": 2000, "repeats": 3,
    "acceptance_declared_before_run": {
        "write": "Candidate median WAL bytes must improve by at least 10% against B-tree at the same fillfactor.",
        "read": "Each candidate query median must remain <=2x baseline and <=20ms; no automatic adoption if either fails.",
        "correctness": "Same row count, immutable-field digest and exact cost/token totals before/after; valid indexes; owned cleanup confirmed.",
    },
    "measurements": [], "cleanup": {"confirmed": False},
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def run(args, input=None, timeout=120):
    return subprocess.run(args, input=input, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=True, timeout=timeout).stdout


def docker(*args, **kwargs):
    return run(["docker", *args], **kwargs)


def sql(query):
    return docker("exec", "-i", container, "psql", "-X", "-U", "postgres", "-d", "postgres",
                  "-Atq", "-v", "ON_ERROR_STOP=1", input=query)


def documents(raw):
    decoder = json.JSONDecoder()
    result = []
    while raw.strip():
        item, end = decoder.raw_decode(raw.lstrip())
        raw = raw.lstrip()[end:]
        result.append(item)
    return result


def invariant(table):
    return json.loads(sql(f"""SELECT json_build_object('rows',count(*),
      'immutable_digest',md5(string_agg(id::text || encode(row_hash,'hex') || chain_seq::text || usage::text || cost_usd::text,'' ORDER BY chain_seq)),
      'cost_total',sum(cost_usd)::text,'input_total',sum(total_input_tokens)::text)
      FROM {table};"""))


def stats(table):
    return json.loads(sql(f"""SELECT json_build_object('updates',n_tup_upd,'hot_updates',n_tup_hot_upd,
      'heap_bytes',pg_relation_size(relid),'total_bytes',pg_total_relation_size(relid),
      'index_bytes',pg_indexes_size(relid),'dead_tuples',n_dead_tup)
      FROM pg_stat_user_tables WHERE relname='{table}';"""))


def read_measurements(table):
    # Default planner, actual application dimensions/aggregates, fixed windows.
    queries = {
        "cache_recent": f"SELECT cache_miss_class,unpriced,count(*),sum(cost_usd),sum((usage->>'input_tokens')::bigint) FROM {table} WHERE requested_at>='2026-11-01'::timestamp+interval '19100 seconds' AND cache_miss_class IS NOT NULL GROUP BY cache_miss_class,unpriced",
        "cache_class": f"SELECT count(*),sum(cost_usd) FROM {table} WHERE requested_at>='2026-11-01'::timestamp+interval '18000 seconds' AND cache_miss_class='prefix_change'",
        "waste_recent": f"SELECT count(*),sum(replay_tokens),sum(replay_overpay_usd),sum(interrupted_output_tokens) FROM {table} WHERE requested_at>='2026-11-01'::timestamp+interval '19100 seconds' AND (replay_tokens>0 OR interrupted_output_tokens>0)",
        "waste_window": f"SELECT count(*),sum(replay_tokens),sum(replay_overpay_usd) FROM {table} WHERE requested_at>='2026-11-01'::timestamp+interval '3600 seconds' AND (replay_tokens>0 OR interrupted_output_tokens>0)",
    }
    result = {}
    for name, query in queries.items():
        samples = []
        for _ in range(5):
            item = json.loads(sql("EXPLAIN(ANALYZE,BUFFERS,FORMAT JSON) " + query))[0]
            samples.append({"execution_ms": item["Execution Time"], "plan": item["Plan"]})
        result[name] = {"median_ms": statistics.median(s["execution_ms"] for s in samples), "samples": samples}
    return result


try:
    schema = json.loads(SCHEMA.read_text())
    revision = run(["git", "rev-parse", "HEAD"]).strip()
    require(not run(["git", "status", "--porcelain"]).strip(), 'Commit the reviewed source before qualification')
    require(schema["provenance"]["source_revision"] == revision and not schema["provenance"]["source_dirty"], 'Schema source binding differs')
    require(schema["columns"] and schema["indexes"], 'Missing schema metadata')
    report["schema_shape"] = {"columns": len(schema["columns"]), "indexes": len(schema["indexes"])}
    require(all(not c[4] and re.fullmatch("[a-z_]+", c[0]) for c in schema["columns"]), 'Unsupported schema columns')
    require(not args.postgres_image.startswith("-"), "Invalid PostgreSQL image")
    info = json.loads(docker("image", "inspect", args.postgres_image))[0]
    native = docker("info", "--format", "{{.Architecture}}").strip()
    native = {"aarch64": "arm64", "x86_64": "amd64"}.get(native, native)
    require(info["Architecture"] == native, 'Native PostgreSQL hardware required')
    report["binding"] = {
        "source_revision": revision,
        "daemon_identity_sha256": hashlib.sha256(docker("info", "--format", "{{.ID}}").strip().encode()).hexdigest(),
        "postgres_image_reference": args.postgres_image, "postgres_image_id": info["Id"], "architecture": native, "native": True,
        "cpus": 2, "memory_bytes": 1073741824, "autovacuum_enabled": True,
        "schema_sha256": hashlib.sha256(SCHEMA.read_bytes()).hexdigest(),
        "pages_per_range": args.pages_per_range,
        "waste_values_index": args.waste_values,
        "script_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        "evaluated_at": dt.datetime.now(dt.timezone.utc).isoformat(),
    }
    creation_requested = True
    container = docker("create", "--name", owner, "--label", label, "--network", "none",
                       "--cpus", "2", "--memory", "1g", "--env", "POSTGRES_HOST_AUTH_METHOD=trust", info["Id"]).strip()
    creation_observed = True
    docker("start", container)
    for _ in range(60):
        try:
            docker("exec", container, "pg_isready", "-h", "127.0.0.1", "-U", "postgres")
            break
        except subprocess.CalledProcessError:
            time.sleep(.5)
    else:
        raise RuntimeError("Owned PostgreSQL not ready")
    report["postgres_version"] = sql("SELECT version();").strip()
    report["database_identity"] = sql("SELECT system_identifier::text FROM pg_control_system();").strip()
    report["database_settings"] = json.loads(sql("SELECT json_object_agg(name,setting) FROM pg_settings WHERE name IN ('fsync','full_page_writes','synchronous_commit','autovacuum','wal_compression','shared_buffers','checkpoint_timeout');"))
    columns = ",".join('"' + n + '" ' + t + (" NOT NULL" if required else "") + (" DEFAULT " + default if default else "")
                       for n, t, required, default, _generated in schema["columns"])
    targets = {
        "gateway_requests_cache_miss_class_index": "cache",
        "gateway_requests_findings_cache_brin": "cache",
        "gateway_requests_waste_index": "waste",
        "gateway_requests_findings_waste_brin": "waste",
    }
    require(sorted(targets[name] for name, _, _ in schema["indexes"] if name in targets) == ["cache", "waste"], 'Exactly one index of each target role is required')
    cases = [("btree", 100), ("brin", 100), ("btree", 80), ("brin", 80)]
    for repeat in range(1, 4):
        for method, fill in (cases if repeat % 2 else list(reversed(cases))):
            table = f"schema_{method}_{fill}_{repeat}"
            sql(f"CREATE TABLE {table}({columns}) WITH(fillfactor={fill});")
            sql(f"""INSERT INTO {table}(id,status,requested_at,idempotency_key,chain_id,chain_seq,row_hash,inserted_at,
                virtual_key_id,session_id,requested_model,resolved_model,backend_id,http_status,usage,cost_usd,
                routing_decision,total_input_tokens,first_block_hash,block_count,derived_at,derive_version,
                derived_session_id,request_class,derived_agent_id,accreted_at,cache_miss_class,replay_tokens,
                interrupted_output_tokens,replay_overpay_usd,application_name,completed_at,upstream_started_at)
                SELECT md5(i::text)::uuid,'ok','2026-11-01'::timestamp+i*interval '1 second',
                decode(md5('idem-'||i),'hex'),'synthetic',i,decode(md5('row-'||i),'hex'),'2026-11-01'::timestamp,
                md5((i%8)::text)::uuid,'session-'||(i/100),'synthetic','synthetic','stub',200,
                '{{"input_tokens":1000,"output_tokens":100,"cache_read_tokens":800}}'::jsonb,.001,
                jsonb_build_object('attempts','[]'::jsonb,'excluded','[]'::jsonb,'candidates','[]'::jsonb,
                'decision_id',i,'padding',repeat(md5(i::text),24)),1000,decode(md5((i/10)::text),'hex'),10,
                '2026-11-01'::timestamp,1,md5((i/100)::text)::uuid,'interactive',md5((i/100)::text)::uuid,
                '2026-11-01'::timestamp,CASE WHEN i<=18000 THEN 'cold_start' ELSE NULL END,
                CASE WHEN i<=18000 AND i%97=0 THEN 42 ELSE NULL END,
                CASE WHEN i<=18000 THEN 0 ELSE NULL END,
                CASE WHEN i<=18000 AND i%97=0 THEN .0001 ELSE NULL END,'fixture',
                '2026-11-01'::timestamp+i*interval '1 second'+interval '10 milliseconds',
                '2026-11-01'::timestamp+i*interval '1 second'
                FROM generate_series(1,20000) i;""")
            for number, (name, ddl, valid) in enumerate(schema["indexes"]):
                require(valid, 'Schema export contains an invalid index')
                role = targets.get(name)
                if role:
                    cols = "requested_at, cache_miss_class" if role == "cache" else "requested_at"
                    predicate = "" if role == "cache" else " WHERE ((replay_tokens > 0) OR (interrupted_output_tokens > 0))"
                    ddl = f"CREATE INDEX {name} ON public.gateway_requests USING btree ({cols})" + predicate
                ddl = ddl.replace(name, table + "_idx_" + str(number)).replace("ON public.gateway_requests", "ON " + table)
                if name in targets and method == "brin":
                    ddl = ddl.replace("USING btree", "USING brin")
                    if role == "waste" and args.waste_values:
                        ddl = ddl[:ddl.index(" WHERE ")].replace("(requested_at)", "(requested_at, replay_tokens, interrupted_output_tokens)")
                    where = ddl.find(" WHERE ")
                    point = where if where >= 0 else len(ddl)
                    ddl = ddl[:point] + f" WITH(pages_per_range={args.pages_per_range},autosummarize=on)" + ddl[point:]
                sql(ddl)
            sql(f"VACUUM(ANALYZE) {table}; CHECKPOINT;")
            before = stats(table)
            conserved = invariant(table)
            command = f"""SET synchronous_commit=off; PREPARE finding(uuid) AS UPDATE {table}
              SET cache_miss_class='prefix_change',cache_miss_detail='{{"fixture":true}}',
                  replay_tokens=42,replay_cached_usd=.00004,replay_overpay_usd=.0001,
                  unused_tool_def_tokens=0,unused_tool_def_usd=0,interrupted_output_tokens=0,
                  interrupted_output_usd=0,attribution_budget=700,attribution_basis='provider',
                  attributed_at='2026-11-01'::timestamp WHERE id=$1;
            """ + "\n".join("EXPLAIN(ANALYZE,BUFFERS,WAL,FORMAT JSON) EXECUTE finding('" + hashlib.md5(str(i).encode()).hexdigest() + "');" for i in range(18001,20001))
            updates = [x[0] for x in documents(sql(command))]
            require(len(updates) == 2000, 'Incomplete update cohort')
            after = stats(table)
            require(conserved == invariant(table), 'Immutable fields or totals changed')
            checks = json.loads(sql(f"""SELECT json_build_object('updated',count(*),'tokens',sum(replay_tokens),'cost',sum(replay_overpay_usd)::text,
              'valid_indexes',(SELECT bool_and(indisvalid) FROM pg_index WHERE indrelid='{table}'::regclass))
              FROM {table} WHERE chain_seq>18000 AND cache_miss_class='prefix_change';"""))
            require(checks == {"updated":2000,"tokens":84000,"cost":"0.2000","valid_indexes":True}, 'Finding totals or index validity changed')
            sql(f"VACUUM(ANALYZE) {table};")
            report["measurements"].append({
                "repeat":repeat,"method":method,"fillfactor":fill,"before":before,"after":after,
                "conservation":conserved,"checks":checks,
                "update_execution_ms":sum(x["Execution Time"] for x in updates),
                "wal":{k:(sum(x["Plan"][k] for x in updates) if all(k in x["Plan"] for x in updates) else None) for k in ("WAL Records","WAL FPI","WAL Bytes")},
                "reads":read_measurements(table),
            })
            OUTPUT.write_text(json.dumps(report,indent=2)+"\n")
            print(f"completed {repeat} {method} {fill}",flush=True)
            sql(f"DROP TABLE {table};")
    baseline = [m for m in report["measurements"] if m["method"] == "btree" and m["fillfactor"] == 80]
    candidate = [m for m in report["measurements"] if m["method"] == "brin" and m["fillfactor"] == 80]
    require(len(baseline) == len(candidate) == 3, 'Incomplete paired repeats')
    wal_ratio = statistics.median(m["wal"]["WAL Bytes"] for m in candidate) / statistics.median(m["wal"]["WAL Bytes"] for m in baseline)
    reads = {name: {
        "baseline_median_ms": statistics.median(m["reads"][name]["median_ms"] for m in baseline),
        "candidate_median_ms": statistics.median(m["reads"][name]["median_ms"] for m in candidate),
    } for name in baseline[0]["reads"]}
    for item in reads.values():
        item["ratio"] = item["candidate_median_ms"] / item["baseline_median_ms"]
    passed = wal_ratio <= .9 and all(x["ratio"] <= 2 and x["candidate_median_ms"] <= 20 for x in reads.values())
    report["candidate_criteria"] = {"passed": passed, "fillfactor": 80, "wal_ratio": wal_ratio, "reads": reads}
    report["completed"] = True
    report["ok"] = passed
except BaseException as error:
    report["ok"] = False
    report["error_type"] = type(error).__name__
    raise
finally:
    try:
        owned = docker("container","ls","--all","--filter","label="+label,"--format","{{.ID}}").split()
        volumes = []
        for identifier in owned:
            info = json.loads(docker("container","inspect",identifier))[0]
            require(info["Config"]["Labels"].get("io.ixway.workload") == owner, 'Container ownership differs')
            for mount in info["Mounts"]:
                if mount["Type"] == "volume":
                    volume = json.loads(docker("volume","inspect",mount["Name"]))[0]
                    require("com.docker.volume.anonymous" in (volume.get("Labels") or {}), 'Unexpected non-anonymous volume')
                    volumes.append(mount["Name"])
            docker("rm","--force","--volumes",identifier)
        remaining = docker("container","ls","--all","--filter","label="+label,"--format","{{.ID}}").split()
        all_volumes = set(docker("volume","ls","--format","{{.Name}}").split())
        require(not remaining and not set(volumes)&all_volumes, 'Owned cleanup inventory is not empty')
        require(not creation_requested or creation_observed or owned, 'Unacknowledged create cannot confirm cleanup')
        report["cleanup"] = {"confirmed":True,"remaining_containers":0,"remaining_owned_volumes":0}
    finally:
        report["ok"] = report.get("ok", False) and report["cleanup"]["confirmed"]
        OUTPUT.write_text(json.dumps(report,indent=2)+"\n")

if not report["ok"]:
    raise SystemExit("Index experiment failed; retain the report and failed arms")
