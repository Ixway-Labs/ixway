#!/usr/bin/env python3
"""Verify an exported session fixture directory against its recording plan.

    python3 -I verify.py <fixture dir> [--session 1|2|auto] [--forbid STRING ...]
                         [--owner NAME ...] [--no-leak-scan] [--json]

<fixture dir> holds manifest.json plus NNN.request.json / NNN.response.{json,sse}
as written by `mix ixway.export_fixtures`.

Profiles (what the recording is meant to reproduce):
  1  records cc-2.1.332-subagent-compaction (subagent, compaction, cancel, ...)
  2  records cc-2.1.332-content-bridge (25 KB opener, six Bash results, resume, > 300 KB)
  auto  pick 1 if the manifest has subagent exchanges, otherwise 2

Checks without a profile are shared. Results: PASS, FAIL, WARN (cannot be decided
from this export, e.g. redaction destroyed the text; re-run on a raw export), SKIP.
Exit status 1 if any FAIL. Stdlib only. Reads files only; never writes.
"""
import argparse
import getpass
import hashlib
import json
import os
import re
import subprocess
import sys
from datetime import datetime

COMPACTION_PHRASE = "Your task is to create a detailed summary"
NEUTRAL_EMAIL_DOMAINS = {"example.com", "example.org", "example.net"}
# anthropic.com appears in Claude Code's own prompt text (co-author trailer); not owner data.
TOLERATED_EMAIL_DOMAINS = NEUTRAL_EMAIL_DOMAINS | {"anthropic.com"}
NEUTRAL_GIT_NAME = "Recorder"
NEUTRAL_GIT_EMAIL = "recorder@example.com"
ALLOWED_HOME_USERS = {"Shared", "recorder", "someone", "user", "example", "Example", "<name>", "me"}
ALLOWED_MCP_SERVERS = {"samplehub", "samplestock"}
REAL_PRODUCT_WORDS = ["shopify", "gmail", "google drive", "google calendar", "google docs", "google sheets",
                      "google slides", "slack", "notion", "linear.app", "zapier", "jira", "confluence",
                      "salesforce", "hubspot", "stripe", "zendesk", "asana", "dropbox", "github.com/"]
HOSTNAME_RE = re.compile(r"\b[A-Za-z0-9][A-Za-z0-9-]{1,40}\.(?:local|lan|internal|home|corp|localdomain|ts\.net)\b")
EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)")
HOME_RE = re.compile(r"/(?:Users|home)/([A-Za-z0-9._-]+)")
AUTHOR_RE = re.compile(r"(?:Author|From|Committer): ([^<\n]{1,60}) <([^>\n]{3,80})>")
GITNAME_RE = re.compile(r"user\.(?:name|email)[= ]+([^\s\"\\]{2,60})")


# ----------------------------------------------------------------- loading

def load(d):
    with open(os.path.join(d, "manifest.json")) as fh:
        man = json.load(fh)
    ex = []
    for e in man["exchanges"]:
        rq = os.path.join(d, e["request_file"])
        item = dict(e)
        item["_req_path"] = rq
        item["_req_bytes"] = os.path.getsize(rq)
        with open(rq) as fh:
            item["req"] = json.load(fh)
        rp = os.path.join(d, e["response_file"]) if e.get("response_file") else None
        item["_resp_path"] = rp
        item["resp_raw"] = open(rp).read() if rp and os.path.exists(rp) else ""
        item["resp"] = None
        item["events"] = []
        if rp and rp.endswith(".json") and item["resp_raw"]:
            try:
                item["resp"] = json.loads(item["resp_raw"])
            except ValueError:
                pass
        elif rp and rp.endswith(".sse"):
            item["events"] = parse_sse(item["resp_raw"])
        ex.append(item)
    ex.sort(key=lambda x: x["seq"])
    return man, ex


def parse_sse(text):
    out = []
    for block in text.split("\n\n"):
        for line in block.splitlines():
            if line.startswith("data:"):
                try:
                    out.append(json.loads(line[5:].strip()))
                except ValueError:
                    pass
    return out


def blocks(content):
    if isinstance(content, str):
        return [{"type": "text", "text": content}]
    return [b for b in content or [] if isinstance(b, dict)]


def text_of(content):
    return "".join(b.get("text", "") for b in blocks(content) if b.get("type") == "text")


def tool_results(msgs):
    for m in msgs:
        if m.get("role") == "user" and isinstance(m.get("content"), list):
            for b in m["content"]:
                if isinstance(b, dict) and b.get("type") == "tool_result":
                    yield b


def result_text(b):
    c = b.get("content")
    if isinstance(c, str):
        return c
    return "".join(x.get("text", "") for x in c or [] if isinstance(x, dict))


def tool_uses(msgs):
    for m in msgs:
        if m.get("role") == "assistant" and isinstance(m.get("content"), list):
            for b in m["content"]:
                if isinstance(b, dict) and b.get("type") == "tool_use":
                    yield b


def classify(e):
    r = e["req"]
    if "count_tokens" in (e.get("path") or ""):
        return "count_tokens"
    if e.get("agent_id"):
        return "subagent"
    if r.get("max_tokens") == 1 and not r.get("tools"):
        return "probe"
    fmt = (r.get("output_config") or {}).get("format") or {}
    if fmt.get("type") == "json_schema" and not r.get("tools"):
        return "opener"
    if not r.get("tools") and r.get("max_tokens") == 64:
        return "utility"
    if r.get("tools"):
        return "main"
    return "other"


def is_compaction(e):
    msgs = e["req"].get("messages") or []
    return bool(msgs) and msgs[-1].get("role") == "user" and COMPACTION_PHRASE in text_of(msgs[-1].get("content"))


def norm(m):
    return (m.get("role"), text_of(m.get("content")) if not any(
        b.get("type") in ("tool_use", "tool_result") for b in blocks(m.get("content"))) else json.dumps(m.get("content"), sort_keys=True))


def parse_time(s):
    return datetime.fromisoformat(s.replace("Z", ""))


# ------------------------------------------------------------------ checks

class Report:
    def __init__(self):
        self.rows = []

    def add(self, cid, name, status, detail=""):
        self.rows.append((cid, name, status, detail))

    def ok(self, cid, name, cond, detail=""):
        self.add(cid, name, "PASS" if cond else "FAIL", detail)


def shared_checks(rep, man, ex):
    cls = {}
    for e in ex:
        cls.setdefault(classify(e), []).append(e["seq"])
    rep.add("-", "exchanges by class", "INFO", ", ".join("%s=%d" % (k, len(v)) for k, v in sorted(cls.items())) + "; total=%d" % len(ex))

    probes = [e for e in ex if classify(e) == "probe"]
    rep.ok("A8", "quota probe present (max_tokens 1, no tools)", bool(probes), "seq %s" % [e["seq"] for e in probes])

    errs = [e for e in ex if not (200 <= (e.get("http_status") or 0) < 300)]
    good = [e for e in errs if not e.get("stream") and e.get("usage") in (None, {}) and (e["resp"] or {}).get("type") == "error"]
    rep.ok("A8", "non-2xx exchange, non-streamed JSON error, usage nil", bool(good),
           "%s" % [(e["seq"], e.get("http_status")) for e in errs] if errs else "none; mint per record-session-1.md step 9")

    mains = [e for e in ex if classify(e) == "main"]
    bad = []
    for e in ex:
        uid = (e["req"].get("metadata") or {}).get("user_id")
        if classify(e) in ("main", "subagent", "opener", "utility") or uid is not None:
            try:
                u = json.loads(uid) if isinstance(uid, str) else None
            except ValueError:
                u = None
            if not (isinstance(u, dict) and {"account_uuid", "device_id", "session_id"} <= set(u)):
                bad.append(e["seq"])
    rep.ok("A15", "metadata.user_id is a JSON string with account_uuid, device_id, session_id", not bad and bool(mains),
           "bad seq %s" % bad if bad else "")
    sids = set()
    for e in ex:
        uid = (e["req"].get("metadata") or {}).get("user_id")
        try:
            sids.add(json.loads(uid)["session_id"])
        except Exception:
            pass
    rep.add("A15", "session_id values seen", "INFO", "%d distinct (%s)" % (len(sids), "one session" if len(sids) == 1 else "resume may legitimately change it"))

    sigs = 0
    for e in ex:
        for ev in e["events"]:
            d = ev.get("delta") or {}
            if d.get("type") == "signature_delta" and len(d.get("signature", "")) > 100:
                sigs += 1
            cb = ev.get("content_block") or {}
            if cb.get("type") == "thinking" and len(cb.get("signature", "")) > 100:
                sigs += 1
        for m in e["req"].get("messages", []):
            for b in blocks(m.get("content")):
                if b.get("type") == "thinking" and len(b.get("signature", "")) > 100:
                    sigs += 1
    rep.ok("A11", "thinking signatures (> 100 chars)", sigs > 0, "%d found" % sigs)
    thinking_req = [e["seq"] for e in mains if e["req"].get("thinking")]
    rep.ok("A11", "thinking enabled on main-loop requests", bool(thinking_req))

    def has_1h(o):
        if isinstance(o, dict):
            cc = o.get("cache_control")
            if isinstance(cc, dict) and cc.get("ttl") == "1h":
                return True
            return any(has_1h(v) for v in o.values())
        if isinstance(o, list):
            return any(has_1h(v) for v in o)
        return False
    seqs = [e["seq"] for e in ex if has_1h(e["req"].get("system"))]
    rep.ok("A12", 'cache_control ttl "1h" on system blocks', bool(seqs), "seq %s" % seqs[:8])

    sysmsg = {}
    for e in ex:
        for i, m in enumerate(e["req"].get("messages", [])):
            if m.get("role") == "system":
                sysmsg.setdefault(i, []).append(e["seq"])
    rep.ok("A17", 'role:"system" message inside messages', bool(sysmsg), "index -> requests: %s" % {k: len(v) for k, v in sysmsg.items()})

    cm = [e["seq"] for e in mains if e["req"].get("context_management")]
    oc = [e["seq"] for e in mains if (e["req"].get("output_config") or {}).get("effort")]
    rep.ok("A13", "context_management and output_config.effort on tool-bearing turns", bool(cm) and bool(oc),
           "context_management %d, effort %d of %d main" % (len(cm), len(oc), len(mains)))

    opener = [e for e in ex if classify(e) == "opener"]
    rep.ok("A10", "session opener (json_schema output, no tools)", bool(opener), "seq %s" % [e["seq"] for e in opener])

    # MCP tool naming
    names = set()
    for e in mains:
        for t in e["req"].get("tools", []):
            if t.get("name", "").startswith("mcp__"):
                names.add(t["name"])
    servers = {n.split("__")[1] for n in names if n.count("__") >= 2}
    rep.ok("A21", "MCP tools present, only stub servers (samplehub/samplestock)", bool(names) and servers <= ALLOWED_MCP_SERVERS,
           "%d tools, servers %s" % (len(names), sorted(servers)))
    rep.add("A21", "'Vendor connector' prefix mcp__claude_ai_", "INFO",
            "present" if any(n.startswith("mcp__claude_ai_") for n in names) else "absent: re-pin tests that expect claude_ai_Example1/2 (see the kit README)")
    return cls


def profile_1(rep, ex):
    cls = {}
    for e in ex:
        cls.setdefault(classify(e), []).append(e)
    cancelled = [e["seq"] for e in ex if e.get("status") == "client_cancelled"]
    rep.ok("A1", "client_cancelled stream", bool(cancelled), "seq %s" % cancelled)
    sub = cls.get("subagent", [])
    rep.ok("A2", "subagent chain (agent_id set), >= 3 requests", len(sub) >= 3, "%d requests, tools %s" % (len(sub), sorted({len(e["req"].get("tools", [])) for e in sub})))
    mains = cls.get("main", [])
    main_tools = {len(e["req"].get("tools", [])) for e in mains}
    rep.ok("A2", "subagent has fewer tools than the main loop", bool(sub) and bool(mains) and max(len(e["req"].get("tools", [])) for e in sub) < max(main_tools),
           "main %s, subagent %s" % (sorted(main_tools), sorted({len(e["req"].get("tools", [])) for e in sub})))

    all_msgs = [e["req"].get("messages", []) for e in ex]
    agent_ids, bash_ids = {}, {}
    for msgs in all_msgs:
        for b in tool_uses(msgs):
            if b.get("name") == "Agent" or b.get("name") == "Task":
                agent_ids[b["id"]] = b
            if b.get("name") == "Bash":
                bash_ids[b["id"]] = b
    for e in ex:
        for ev in e["events"]:
            cb = ev.get("content_block") or {}
            if cb.get("type") == "tool_use":
                (agent_ids if cb.get("name") in ("Agent", "Task") else bash_ids if cb.get("name") == "Bash" else {})[cb.get("id")] = cb
    rep.ok("A3", "exactly one Agent tool_use", len(agent_ids) == 1, "%d" % len(agent_ids))
    rep.ok("A4", ">= 4 Bash tool_use calls", len(bash_ids) >= 4, "%d" % len(bash_ids))

    sizes = {}
    later = {}
    for e in ex:
        for b in tool_results(e["req"].get("messages", [])):
            tid = b.get("tool_use_id")
            n = len(result_text(b).encode())
            sizes[tid] = max(sizes.get(tid, 0), n)
            later.setdefault(tid, set()).add(e["seq"])
    big = [(tid, n, len(s)) for tid, n in sizes.items() for s in [later[tid]] if n >= 16384]
    replayed = [x for x in big if x[2] >= 2]
    rep.ok("A5", "tool_result >= 16 KiB re-sent in >= 2 requests", bool(replayed),
           "%s" % [(n, "in %d requests" % c) for _, n, c in big] if big else "none >= 16384 bytes; largest %d" % max(sizes.values() or [0]))
    graded = sorted(sizes.values(), reverse=True)
    rep.add("A4", "tool_result sizes (bytes, descending)", "INFO", str(graded[:8]))

    comp = [e["seq"] for e in ex if is_compaction(e)]
    if comp:
        rep.ok("A6", "compaction request (summary phrase)", True, "seq %s" % comp)
    else:
        rep.add("A6", "compaction request (summary phrase)", "WARN",
                "phrase not found; redaction destroys it. Re-run on the raw export. Largest main output (tokens, seq): %s" % (max(
                    [(((e.get("usage") or {}).get("output_tokens")) or 0, e["seq"]) for e in mains] or [(0, 0)]),))

    util = cls.get("utility", [])
    rep.ok("A7", "utility one-shots >= 3 (no tools, max_tokens 64)", len(util) >= 3, "%d [check in dry run]" % len(util))
    ct = cls.get("count_tokens", [])
    rep.ok("A9", "count_tokens call", bool(ct), "%d [check in dry run]" % len(ct))

    frames = 0
    for e in ex:
        for ev in e["events"]:
            if (ev.get("delta") or {}).get("type") == "input_json_delta":
                frames += 1
    rep.ok("A18", "streamed input_json_delta, multiple fragments", frames > 1, "%d frames" % frames)

    groups = {}
    for e in mains:
        msgs = e["req"].get("messages", [])
        if len(msgs) > 1:
            h = hashlib.sha256(json.dumps([norm(m) for m in msgs[:-1]]).encode()).hexdigest()
            groups.setdefault(h, []).append(e["seq"])
    br = [v for v in groups.values() if len(v) >= 2]
    rep.ok("A20", "branch: >= 2 main requests extending the same parent", bool(br), "%s" % br)

    drift = False
    seen = {}
    for e in ex:
        for i, m in enumerate(e["req"].get("messages", [])):
            if m.get("role") != "user":
                continue
            t = text_of(m.get("content"))
            if len(t) < 20 or any(b.get("type") == "tool_result" for b in blocks(m.get("content"))):
                continue
            shape = "str" if isinstance(m.get("content"), str) else "list"
            seen.setdefault(t, set()).add(shape)
    drift = [1 for s in seen.values() if len(s) == 2]
    rep.ok("A16", "content-representation drift (list of text blocks vs bare string)", bool(drift), "%d messages [check in dry run]" % len(drift))

    iso = False
    for e in mains[:1]:
        iso = bool(re.search(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}", json.dumps(e["req"].get("tools", []))))
    rep.ok("A22", "tool definitions contain ISO-8601 example dates", iso)

    t0, t1 = parse_time(ex[0]["requested_at"]), parse_time(ex[-1]["requested_at"])
    span = (t1 - t0).total_seconds() / 60
    rep.ok("A25", "all requests within 30 minutes", span <= 30, "%.1f min" % span)
    rep.ok("A26", ">= 12 exchanges for the derive queue", len(ex) >= 12, "%d" % len(ex))


def profile_2(rep, ex):
    mains = [e for e in ex if classify(e) == "main"]
    first_user = None
    for e in ex:
        for m in e["req"].get("messages", []):
            if m.get("role") == "user":
                t = len(text_of(m.get("content")))
                if classify(e) == "main":
                    first_user = t
                    break
        if first_user is not None:
            break
    rep.ok("B5", "opening main-loop user message about 25 KB (>= 24,000 chars)", (first_user or 0) >= 24000, "%s chars" % first_user)
    if not mains:
        rep.add("B5", "final main-loop request", "FAIL", "no main-loop requests")
        return
    final = mains[-1]
    rep.ok("B5", "final main-loop request body > 300,000 bytes", final["_req_bytes"] > 300000, "seq %d: %d bytes" % (final["seq"], final["_req_bytes"]))
    msgs = final["req"].get("messages", [])
    trs = list(tool_results(msgs))
    rep.ok("B5", "final request has exactly 6 tool_result blocks", len(trs) == 6, "%d" % len(trs))
    sizes = [len(result_text(b).encode()) for b in trs]
    rep.add("B5", "tool_result sizes (bytes, in order)", "INFO", str(sizes))
    rep.ok("B5", "5 results >= 1,024 bytes, largest < 32,768, one small (< 1,024)",
           sum(1 for s in sizes if s >= 1024) == 5 and max(sizes or [0]) < 32768 and sum(1 for s in sizes if s < 1024) == 1,
           "tiny ones: %s" % [s for s in sizes if s < 1024])
    errs = [b for b in trs if b.get("is_error")]
    rep.ok("B5", "no tool_result is an error", not errs, "%d errors" % len(errs))
    nontext = []
    for b in trs:
        t = result_text(b)
        s = t.lstrip()[:1]
        if s in ("{", "[") or re.search(r"^(diff --git|@@ |\+\+\+ |--- a/)", t, re.M):
            nontext.append(len(t))
    rep.ok("B5", "all results plain text (no JSON, no diff)", not nontext, "suspect sizes %s" % nontext)
    tools_used = sorted({b.get("name") for b in tool_uses(msgs)})
    rep.ok("B6", "history uses only the Bash tool (no Read/Edit/Write/plan)", tools_used == ["Bash"], "tools used: %s" % tools_used)
    rep.ok("B5", "metadata.user_id names a session; thinking enabled", bool((final["req"].get("metadata") or {}).get("user_id")) and bool(final["req"].get("thinking")))
    rep.add("B5", "final request messages / tool defs", "INFO", "%d messages, %d tools" % (len(msgs), len(final["req"].get("tools", []))))

    # bridged resume: a main request that does not extend the previous main request,
    # yet replays an earlier assistant text of >= 200 chars.
    bridged = None
    for prev, cur in zip(mains, mains[1:]):
        pm = [norm(m) for m in prev["req"].get("messages", [])]
        cm = [norm(m) for m in cur["req"].get("messages", [])]
        extends = cm[:len(pm)] == pm
        gap = (parse_time(cur["requested_at"]) - parse_time(prev["requested_at"])).total_seconds() / 60
        long_asst = any(m.get("role") == "assistant" and len(text_of(m.get("content"))) >= 200 for m in cur["req"].get("messages", []))
        tools_changed = prev["req"].get("tools") != cur["req"].get("tools")
        if long_asst and len(cm) > 2 and (gap > 30 or tools_changed) :
            bridged = (cur["seq"], gap, tools_changed, extends)
            break
    if bridged:
        seq, gap, tc, ext = bridged
        rep.ok("B2/B3", "bridged resume: replayed assistant text >= 200 chars after gap > 30 min or tools change", True,
               "seq %d, gap %.1f min, tools_changed=%s, prefix_extends=%s" % (seq, gap, tc, ext))
        rep.add("B3", "resume variant", "INFO", "idle gap (a)" if gap > 30 else "tools-change (b): timestamps show no gap")
        c0 = next(e for e in ex if e["seq"] == seq)
        usage = (c0.get("usage") or {}).get("cache_read_tokens")
        rep.add("B3", "cold cache on the resume request (cache_read 0)", "PASS" if usage == 0 else "WARN", "cache_read_tokens=%s [check in dry run]" % usage)
    else:
        rep.add("B2/B3", "bridged resume request", "FAIL", "no main request with a replayed >= 200-char assistant text after a >30 min gap or tools change")
    t = {e["requested_at"][:19] for e in ex}
    rep.add("B1", "request count", "INFO", "%d (old corpus 13; re-pin tests to this)" % len(ex))


# ---------------------------------------------------------------- leak scan

def real_identity_terms(extra_owner):
    terms = set(extra_owner)
    try:
        terms.add(getpass.getuser())
    except Exception:
        pass
    for key in ("user.name", "user.email"):
        try:
            v = subprocess.run(["git", "config", "--global", key], capture_output=True, text=True, timeout=5).stdout.strip()
            if v:
                terms.add(v)
        except Exception:
            pass
    return {t for t in terms if len(t) >= 3 and t.lower() not in ("recorder", "root")}


def leak_scan(rep, d, forbid):
    hits = {}

    def hit(kind, what, where):
        hits.setdefault(kind, {}).setdefault(what, set()).add(where)

    files = sorted(f for f in os.listdir(d) if f.endswith((".json", ".sse")))
    for f in files:
        txt = open(os.path.join(d, f)).read()
        low = txt.lower()
        for term in forbid:
            if term.lower() in low:
                hit("forbidden term (owner identity / --forbid)", "%s..." % term[:2] + "*" * max(0, len(term) - 2), f)
        for m in HOME_RE.finditer(txt):
            if m.group(1) not in ALLOWED_HOME_USERS:
                hit("home path", "/Users|home/" + m.group(1), f)
        for m in EMAIL_RE.finditer(txt):
            if m.group(1).lower() not in TOLERATED_EMAIL_DOMAINS:
                hit("email outside example.com", m.group(0), f)
        for m in HOSTNAME_RE.finditer(txt):
            hit("private-looking hostname", m.group(0), f)
        for w in REAL_PRODUCT_WORDS:
            if w in low:
                hit("real product/service name", w, f)
        if "mcp__claude_ai_" in txt or "claude.ai/" in low and "connector" in low:
            hit("claude.ai connector name", "mcp__claude_ai_*", f)
        for m in AUTHOR_RE.finditer(txt):
            if m.group(1).strip() != NEUTRAL_GIT_NAME or m.group(2).strip() != NEUTRAL_GIT_EMAIL:
                hit("git identity other than neutral", "%s <%s>" % (m.group(1).strip(), m.group(2).strip()), f)
    if not hits:
        rep.add("LEAK", "leak scan (%d files)" % len(files), "PASS", "no hits")
        return
    for kind, items in sorted(hits.items()):
        detail = "; ".join("%s (%d files)" % (w, len(fs)) for w, fs in sorted(items.items())[:6])
        if len(items) > 6:
            detail += "; +%d more" % (len(items) - 6)
        rep.add("LEAK", kind, "FAIL", detail)


# -------------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("dir")
    ap.add_argument("--session", choices=["1", "2", "auto"], default="auto")
    ap.add_argument("--forbid", action="append", default=[], help="extra string that must not appear (repeatable)")
    ap.add_argument("--owner", action="append", default=[], help="owner username/name to hunt for (repeatable)")
    ap.add_argument("--no-leak-scan", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()

    man, ex = load(a.dir)
    rep = Report()
    shared_checks(rep, man, ex)
    prof = a.session
    if prof == "auto":
        prof = "1" if any(e.get("agent_id") for e in ex) else "2"
    rep.add("-", "profile", "INFO", "session %s" % prof)
    (profile_1 if prof == "1" else profile_2)(rep, ex)
    if not a.no_leak_scan:
        leak_scan(rep, a.dir, sorted(real_identity_terms(a.owner) | set(a.forbid)))

    if a.json:
        print(json.dumps([dict(zip(("id", "check", "status", "detail"), r)) for r in rep.rows], indent=1))
    else:
        w = max(len(r[1]) for r in rep.rows)
        print("%-6s %-*s  %-5s  %s" % ("ID", w, "CHECK", "", "DETAIL"))
        for cid, name, st, det in rep.rows:
            print("%-6s %-*s  %-5s  %s" % (cid, w, name, st, det))
        counts = {s: sum(1 for r in rep.rows if r[2] == s) for s in ("PASS", "FAIL", "WARN", "INFO")}
        print("\n%s" % "  ".join("%s=%d" % kv for kv in counts.items()))
    return 1 if any(r[2] == "FAIL" for r in rep.rows) else 0


if __name__ == "__main__":
    sys.exit(main())
