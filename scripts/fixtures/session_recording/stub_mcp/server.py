#!/usr/bin/env python3
"""Synthetic stdio MCP server for the session fixture recordings.

Dependency-free (stdlib only). Serves an invented library/inventory catalogue
domain: 54 tools in 6 domains of 9 tools. It exists only so that Claude Code
sends realistic, large MCP tool definitions; the tools are never expected to
do real work and return small deterministic results.

Usage (Claude Code launches it; flags are for humans):
    python3 -I server.py [--server NAME] [--domains a,b,c] [--pad N] [--stats]

    --server NAME    server name reported in initialize (default samplehub)
    --domains LIST   comma-separated subset of domains to serve (default: all)
    --pad N          append N extra guidance paragraphs (~250 chars each) to every
                     tool description, to enlarge tools/list if a recording's
                     final request must be bigger (default 0)
    --stats          print tool count and serialized tools/list size to stderr
                     and exit

Protocol: newline-delimited JSON-RPC 2.0 over stdin/stdout (MCP stdio
transport). stdout carries only protocol messages; diagnostics go to stderr.
Everything is generated deterministically in code: no randomness, no clock.
"""
import json
import sys

PROTOCOL = "2025-06-18"
SERVER_VERSION = "1.0.0"

# ---------------------------------------------------------------- vocabulary

# Reusable field schemas. Every call builds fresh dicts (no shared references).
def f_string(desc, **kw):
    d = {"type": "string", "description": desc}
    d.update(kw)
    return d

def f_int(desc, lo=None, hi=None):
    d = {"type": "integer", "description": desc}
    if lo is not None:
        d["minimum"] = lo
    if hi is not None:
        d["maximum"] = hi
    return d

def f_enum(desc, values):
    return {"type": "string", "description": desc, "enum": list(values)}

def f_date(desc, example):
    return {"type": "string", "format": "date-time",
            "description": desc + " ISO-8601 timestamp, for example " + example + "."}

def f_list(desc, item):
    return {"type": "array", "description": desc, "items": item, "maxItems": 100}

def f_page():
    return {
        "type": "object",
        "description": "Cursor-based pagination controls. Omit to receive the first page with the default page size.",
        "properties": {
            "cursor": f_string("Opaque cursor returned as next_cursor by the previous call. Do not construct cursors by hand."),
            "limit": f_int("Maximum number of records to return in this page.", 1, 200),
            "order": f_enum("Sort direction applied to the primary sort key.", ["ascending", "descending"]),
        },
        "additionalProperties": False,
    }

def f_money():
    return {
        "type": "object",
        "description": "A monetary amount expressed as an integer count of minor units plus an ISO-4217 currency code.",
        "properties": {
            "minor_units": f_int("Amount in the smallest currency unit, for example cents.", 0),
            "currency": f_enum("Three-letter currency code.", ["USD", "EUR", "GBP", "JPY", "CAD"]),
        },
        "required": ["minor_units", "currency"],
        "additionalProperties": False,
    }

def f_address():
    return {
        "type": "object",
        "description": "A postal address for a branch, supplier or delivery point.",
        "properties": {
            "line1": f_string("First address line."),
            "line2": f_string("Second address line, such as a suite or dock number."),
            "city": f_string("City or locality."),
            "region": f_string("State, province or region code."),
            "postal_code": f_string("Postal or ZIP code."),
            "country": f_string("Two-letter country code.", minLength=2, maxLength=2),
        },
        "required": ["line1", "city", "country"],
        "additionalProperties": False,
    }

def f_filter_block(kind_values, example):
    return {
        "type": "object",
        "description": "Optional filters narrowing the result set. All supplied filters are combined with logical AND.",
        "properties": {
            "kind": f_enum("Restrict results to one record kind.", kind_values),
            "tags": f_list("Only records carrying every one of these tags.", f_string("A single tag, lowercase, no spaces.")),
            "created_after": f_date("Only records created at or after this instant.", example),
            "created_before": f_date("Only records created strictly before this instant.", example),
            "branch_ids": f_list("Restrict to these branch identifiers.", f_string("Branch identifier such as br_0042.")),
        },
        "additionalProperties": False,
    }

# ------------------------------------------------------------------- domains
# Each tool: (name, one-line summary, kind). kind selects the schema template.
DOMAINS = {
    "catalogue": ("bibliographic catalogue of titles and editions", [
        ("search_titles", "Search the catalogue for titles by free text, author, subject or series.", "search"),
        ("get_title", "Fetch one title with its editions, contributors and subject headings.", "get"),
        ("list_editions", "List every edition of a title, newest first.", "list"),
        ("create_title", "Create a new title record with an initial edition.", "create"),
        ("update_title", "Update descriptive fields on an existing title.", "update"),
        ("merge_titles", "Merge a duplicate title into a surviving title and repoint its editions.", "action"),
        ("list_subjects", "List subject headings with the number of titles filed under each.", "list"),
        ("get_series", "Fetch a series with its ordered list of member titles.", "get"),
        ("export_catalogue_slice", "Export a filtered slice of the catalogue as a downloadable batch.", "action"),
    ]),
    "lending": ("circulation: loans, holds and returns", [
        ("search_loans", "Search loans by patron, item, status or due date window.", "search"),
        ("get_loan", "Fetch one loan including renewal history and fines accrued.", "get"),
        ("create_loan", "Check an item out to a patron and compute the due date.", "create"),
        ("renew_loan", "Renew an open loan if no hold blocks it.", "update"),
        ("record_return", "Record the return of an item and release any waiting hold.", "action"),
        ("list_holds", "List holds in queue order for an item or patron.", "list"),
        ("place_hold", "Place a hold for a patron on a title or a specific item.", "create"),
        ("cancel_hold", "Cancel a hold and reflow the queue behind it.", "action"),
        ("list_overdue", "List overdue loans with fine estimates, oldest first.", "list"),
    ]),
    "patrons": ("patron accounts and membership", [
        ("search_patrons", "Search patron accounts by name fragment, card number or membership tier.", "search"),
        ("get_patron", "Fetch a patron account with membership tier and standing.", "get"),
        ("create_patron", "Register a new patron account and issue a card number.", "create"),
        ("update_patron", "Update contact details or preferences for a patron.", "update"),
        ("list_patron_loans", "List current and past loans for one patron.", "list"),
        ("list_fines", "List fines for a patron with the reason and amount of each.", "list"),
        ("record_payment", "Record a payment against a patron's outstanding fines.", "action"),
        ("suspend_patron", "Suspend borrowing privileges for a patron until a given date.", "action"),
        ("export_patron_summary", "Produce a summary of activity for a patron over a period.", "action"),
    ]),
    "stock": ("physical inventory and shelving", [
        ("search_items", "Search physical items by barcode, call number, location or condition.", "search"),
        ("get_item", "Fetch one physical item with location, condition and movement history.", "get"),
        ("list_shelf", "List the items filed on a shelf in call-number order.", "list"),
        ("create_item", "Add a physical copy of an edition to a branch.", "create"),
        ("update_item", "Update the condition, shelf or status of an item.", "update"),
        ("move_item", "Transfer an item between shelves or branches.", "action"),
        ("withdraw_item", "Withdraw an item from circulation with a reason code.", "action"),
        ("start_stocktake", "Open a stocktake session for a shelf range.", "create"),
        ("list_stocktake_gaps", "List items expected on a shelf range but not scanned.", "list"),
    ]),
    "acquisitions": ("purchasing from suppliers", [
        ("search_orders", "Search purchase orders by supplier, status or date window.", "search"),
        ("get_order", "Fetch one purchase order with line items and receipt status.", "get"),
        ("create_order", "Draft a purchase order for a supplier.", "create"),
        ("update_order", "Change quantities, notes or shipping details on a draft order.", "update"),
        ("submit_order", "Submit a draft order to the supplier.", "action"),
        ("receive_shipment", "Record receipt of a shipment against an order.", "action"),
        ("list_suppliers", "List suppliers with lead times and contact details.", "list"),
        ("get_budget", "Fetch remaining budget for a fund and fiscal period.", "get"),
        ("list_invoices", "List supplier invoices awaiting reconciliation.", "list"),
    ]),
    "programs": ("events and reading programs", [
        ("search_events", "Search events by title, branch, audience or date window.", "search"),
        ("get_event", "Fetch one event with capacity, registrations and room booking.", "get"),
        ("create_event", "Schedule a new event and reserve a room.", "create"),
        ("update_event", "Change the time, room or capacity of an event.", "update"),
        ("cancel_event", "Cancel an event and notify registered patrons.", "action"),
        ("register_attendee", "Register a patron for an event, using the waitlist when full.", "action"),
        ("list_registrations", "List registrations and waitlist entries for an event.", "list"),
        ("list_rooms", "List bookable rooms with capacity and equipment.", "list"),
        ("get_program_report", "Fetch attendance statistics for a reading program.", "get"),
    ]),
}

EXAMPLE_DATES = ["2025-03-14T09:30:00Z", "2024-11-02T17:45:00Z", "2026-01-20T08:00:00Z"]

NOTES = [
    "Results reflect the state of the catalogue at the moment of the call; records changed by other staff while you page through results may appear or disappear between pages.",
    "Identifiers are opaque strings with a short type prefix. Never infer meaning from their digits and never reuse an identifier from a different record type.",
    "All timestamps are UTC unless an offset is given. Calendar dates without a time component are interpreted at 00:00:00 in the branch's local zone.",
    "Rate limits apply per staff session. When the service answers with a retry_after_seconds hint, wait at least that long before repeating the call.",
]

PAD_PARAGRAPHS = [
    "Staff guidance: prefer narrow queries over broad ones, because wide result sets are slower to produce and harder to review. When a result set is large, narrow it with filters and request further pages only if the first page does not answer the question.",
    "Audit note: every change made through this tool is written to the audit log together with the acting staff member, the time of the change and the reason supplied. Supplying a clear reason makes later review much easier.",
    "Compatibility note: fields marked optional may be absent from older records. Treat a missing field as unknown rather than as an empty value, and do not infer defaults from neighbouring records.",
    "Localisation note: names and titles are stored exactly as entered. Matching is case-insensitive and ignores diacritics, but results are returned with the original spelling and capitalisation.",
]

def _id_field(prefix, noun):
    return f_string("Identifier of the %s, for example %s_0042." % (noun, prefix), pattern="^%s_[0-9]{4,}$" % prefix)

def _build(domain, blurb, name, summary, kind, idx, pad=0):
    noun = name.split("_", 1)[1].replace("_", " ")
    prefix = domain[:3]
    ex = EXAMPLE_DATES[idx % len(EXAMPLE_DATES)]
    kinds = ["standard", "special", "archival", "reference"]
    props, required = {}, []
    if kind == "search":
        props = {
            "query": f_string("Free-text query. Supports quoted phrases and a leading minus to exclude a term."),
            "fields": f_list("Limit matching to these record fields.", f_enum("A searchable field.", ["title", "contributor", "subject", "identifier", "notes"])),
            "filters": f_filter_block(kinds, ex),
            "page": f_page(),
            "include_archived": {"type": "boolean", "description": "Also search archived records. Defaults to false."},
        }
        required = ["query"]
    elif kind == "get":
        props = {
            "id": _id_field(prefix, noun),
            "expand": f_list("Related collections to embed in the response.", f_enum("A related collection.", ["history", "relations", "attachments", "audit_log"])),
            "as_of": f_date("Return the record as it was at this instant instead of its current state.", ex),
        }
        required = ["id"]
    elif kind == "list":
        props = {
            "scope_id": _id_field(prefix, "parent record"),
            "filters": f_filter_block(kinds, ex),
            "sort_by": f_enum("Primary sort key.", ["created_at", "updated_at", "name", "status"]),
            "page": f_page(),
        }
    elif kind == "create":
        props = {
            "name": f_string("Human-readable name or title.", minLength=1, maxLength=200),
            "kind": f_enum("Record kind.", kinds),
            "attributes": {
                "type": "object",
                "description": "Free-form attributes stored with the record. Keys are lowercase snake_case; values are strings or numbers.",
                "additionalProperties": {"type": ["string", "number"]},
            },
            "contacts": f_list("People or organisations associated with the record.", {
                "type": "object",
                "description": "A contact entry.",
                "properties": {
                    "label": f_string("Role of the contact, such as author, supplier or organiser."),
                    "email": f_string("Contact email address, for example someone@example.com.", format="email"),
                    "address": f_address(),
                },
                "required": ["label"],
                "additionalProperties": False,
            }),
            "budget": f_money(),
            "starts_at": f_date("When the record becomes effective.", ex),
            "idempotency_key": f_string("Client-chosen key making retries safe. Reusing a key returns the original result."),
        }
        required = ["name", "kind"]
    elif kind == "update":
        props = {
            "id": _id_field(prefix, noun),
            "patch": {
                "type": "object",
                "description": "Fields to change. Omitted fields keep their value; null clears an optional field.",
                "properties": {
                    "name": f_string("New name or title."),
                    "kind": f_enum("New record kind.", kinds),
                    "notes": f_string("Staff-visible notes, replacing any existing notes."),
                    "tags": f_list("Complete replacement tag set.", f_string("A single tag.")),
                    "effective_at": f_date("New effective instant.", ex),
                },
                "additionalProperties": False,
            },
            "expected_version": f_int("Version number the caller last read; the update is rejected if it no longer matches.", 1),
            "reason": f_string("Short reason recorded in the audit log."),
        }
        required = ["id", "patch"]
    else:  # action
        props = {
            "id": _id_field(prefix, noun),
            "action": f_enum("Variant of the operation to perform.", ["apply", "preview", "undo"]),
            "parameters": {
                "type": "object",
                "description": "Operation parameters. Unknown keys are rejected.",
                "properties": {
                    "target_id": _id_field(prefix, "target record"),
                    "when": f_date("When the operation should take effect; defaults to now.", ex),
                    "amount": f_money(),
                    "notify": {"type": "boolean", "description": "Send notifications to affected patrons. Defaults to true."},
                    "recipients": f_list("Extra recipients for the notification.", f_string("Email address, for example staff@example.com.", format="email")),
                },
                "additionalProperties": False,
            },
            "reason": f_string("Short reason recorded in the audit log."),
        }
        required = ["id"]

    description = (
        summary + "\n\n"
        "This tool belongs to the " + blurb + " area of the sample library system. "
        "Use it when the user asks about " + noun + " and you already hold any identifiers the call needs; "
        "if an identifier is missing, call the matching search tool first instead of guessing one.\n\n"
        + NOTES[idx % len(NOTES)] + "\n\n"
        + NOTES[(idx + 2) % len(NOTES)] + "\n\n"
        "Errors are returned as a structured object with a code, a message and, where useful, a list of field paths that failed validation. "
        "A not_found code means the identifier is well formed but unknown; a conflict code means another change landed first and the record should be re-read."
    )
    for k in range(pad):
        description += "\n\n" + PAD_PARAGRAPHS[(idx + k) % len(PAD_PARAGRAPHS)]
    return {
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object",
            "description": "Arguments for " + name.replace("_", " ") + ".",
            "properties": props,
            "required": required,
            "additionalProperties": False,
        },
    }

def build_tools(domains=None, pad=0):
    tools = []
    i = 0
    for domain, (blurb, specs) in DOMAINS.items():
        for name, summary, kind in specs:
            if domains is None or domain in domains:
                tools.append(_build(domain, blurb, name, summary, kind, i, pad))
            i += 1
    return tools

def tools_list_bytes(tools):
    return len(json.dumps({"tools": tools}, separators=(",", ":")).encode())

# ------------------------------------------------------------------ protocol

def _digest(s):
    """Tiny deterministic checksum (no hash randomisation, no hashlib needed)."""
    h = 2166136261
    for ch in s.encode():
        h = ((h ^ ch) * 16777619) & 0xFFFFFFFF
    return "%08x" % h

def call_tool(tools_by_name, name, args):
    if name not in tools_by_name:
        return {"isError": True, "content": [{"type": "text", "text": "unknown tool: " + str(name)}]}
    canon = json.dumps(args or {}, sort_keys=True, separators=(",", ":"))
    body = {"ok": True, "tool": name, "args_digest": _digest(canon), "records": [], "next_cursor": None,
            "note": "synthetic result from the sample server; no data exists"}
    return {"content": [{"type": "text", "text": json.dumps(body, sort_keys=True)}], "isError": False}

def handle(msg, state):
    """Return a response dict for requests, None for notifications."""
    method = msg.get("method")
    mid = msg.get("id")
    is_request = "id" in msg

    def ok(result):
        return {"jsonrpc": "2.0", "id": mid, "result": result}

    def err(code, text):
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": text}}

    if method == "initialize":
        return ok({
            "protocolVersion": PROTOCOL,
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": state["server"], "version": SERVER_VERSION},
        })
    if method == "ping":
        return ok({})
    if method == "tools/list":
        return ok({"tools": state["tools"]})
    if method == "tools/call":
        p = msg.get("params") or {}
        return ok(call_tool(state["by_name"], p.get("name"), p.get("arguments")))
    if method in ("resources/list", "prompts/list"):
        return ok({method.split("/")[0]: []})
    if not is_request:
        return None  # notifications/initialized, notifications/cancelled, ...
    return err(-32601, "method not found: " + str(method))

def serve(state, stdin=sys.stdin, stdout=sys.stdout):
    for line in stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            stdout.write(json.dumps({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}}) + "\n")
            stdout.flush()
            continue
        resp = handle(msg, state)
        if resp is not None:
            stdout.write(json.dumps(resp, separators=(",", ":")) + "\n")
            stdout.flush()

def main(argv):
    server, domains, stats, pad = "samplehub", None, False, 0
    it = iter(argv)
    for a in it:
        if a == "--server":
            server = next(it)
        elif a == "--domains":
            domains = set(next(it).split(","))
        elif a == "--pad":
            pad = int(next(it))
        elif a == "--stats":
            stats = True
        else:
            sys.stderr.write("unknown argument: %s\n" % a)
            return 2
    if domains is not None and not domains <= set(DOMAINS):
        sys.stderr.write("unknown domain; choose from %s\n" % ",".join(DOMAINS))
        return 2
    tools = build_tools(domains, pad)
    if stats:
        sys.stderr.write("server=%s tools=%d tools_list_bytes=%d\n" % (server, len(tools), tools_list_bytes(tools)))
        return 0
    state = {"server": server, "tools": tools, "by_name": {t["name"]: t for t in tools}}
    serve(state)
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
