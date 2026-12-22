"""Build a complete reviewable plan before changing any harness."""

import copy
from importlib.resources import files
from pathlib import Path

from . import ConnectError
from .adapters import (
    HARNESSES,
    configure,
    configure_extra,
    extra_paths,
    instructions,
    paths,
)
from .storage import digest, previous, read, snapshot, unchanged


def text(raw):
    try:
        return raw.decode("utf-8") if raw else ""
    except UnicodeError:
        raise ConnectError(
            "A configuration file is not UTF-8; it was not overwritten."
        ) from None


def plan_connections(
    store,
    home,
    selections,
    endpoint,
    key,
    models,
    logins,
    *,
    environ=None,
    opencode_major=1,
    companion=True,
    verified=False,
):
    state = store.load()
    store.require_clean(state)
    new_state = copy.deepcopy(state)
    writes, guards, summary = [], [], []
    skill = files("ixway_connect").joinpath("SKILL.md").read_bytes()
    used_paths = {
        record["path"]
        for name, entry in state["harnesses"].items()
        if name not in selections
        for record in entry["files"]
    }
    for name in selections:
        config, skill_path = paths(home, name, environ or {})
        old = state["harnesses"].get(name)
        if old:
            unchanged(old["files"])
        originals = {r["path"]: r for r in old["files"]} if old else {}

        def original(path, originals=originals):
            return (
                previous(originals[str(path)]) if str(path) in originals else read(path)
            )

        model, login = models.get(name), logins.get(name, "gateway")
        content = configure(
            name,
            text(original(config)),
            endpoint,
            key,
            model,
            login,
            opencode_major,
            home=home,
        ).encode()
        outputs = [(config, content)]
        for extra in extra_paths(home, name, config):
            value = configure_extra(name, extra, text(original(extra)), model, config)
            outputs.append((extra, value.encode()))
        if companion and skill_path is not None:
            existing = original(skill_path)
            if existing is not None and existing != skill:
                raise ConnectError(
                    f"An unmanaged ixway skill already exists at {skill_path}; preserve or rename it before setup."
                )
            outputs.append((skill_path, skill))
        # Update cannot orphan previous tracked files when scope/settings change.
        output_paths = {str(p) for p, _ in outputs}
        if originals.keys() - output_paths:
            raise ConnectError(
                f"{name} paths or companion selection changed. Disconnect its current configuration first."
            )
        records = []
        for path, value in outputs:
            if str(path) in used_paths:
                raise ConnectError(
                    "Two harnesses resolve to the same configuration path; use distinct paths."
                )
            used_paths.add(str(path))
            record = copy.deepcopy(originals.get(str(path)) or snapshot(path, value))
            record["after_hash"] = digest(value)
            records.append(record)
            guards.append((path, digest(read(path))))
            writes.append((path, value))
        entry = {
            "endpoint": endpoint,
            "key": key,
            "model": model,
            "login": login,
            "dialect": HARNESSES[name].dialect,
            "files": records,
            "state": (
                "manual_action_required" if HARNESSES[name].manual else "configured"
            ),
            "discovery_verified": verified,
            "next_step": instructions(name, config),
        }
        new_state["harnesses"][name] = entry
        summary.append(
            {
                k: v
                for k, v in {
                    "harness": name,
                    **entry,
                    "files": [str(p) for p, _ in outputs],
                }.items()
                if k != "key"
            }
        )
    return {
        "before": state,
        "after": new_state,
        "writes": writes,
        "guards": guards,
        "summary": summary,
    }


def apply_plan(store, plan):
    with store.lock():
        if store.load() != plan["before"]:
            raise ConnectError(
                "Connection state changed after preview; run setup again."
            )
        for path, expected in plan["guards"]:
            if digest(read(path)) != expected:
                raise ConnectError(f"Configuration changed after preview: {path}")
        store.transaction(plan["before"], plan["writes"], plan["after"])


def disconnect(store, selections):
    with store.lock():
        state = store.load()
        store.require_clean(state)
        new_state = copy.deepcopy(state)
        writes = []
        for name in selections:
            entry = state["harnesses"].get(name)
            if not entry:
                raise ConnectError(f"{name} is not managed by Ixway Connect.")
            unchanged(entry["files"])
            writes.extend((Path(r["path"]), previous(r)) for r in entry["files"])
            del new_state["harnesses"][name]
        store.transaction(state, writes, new_state)


def status(store):
    state = store.load()
    result = {"pending_recovery": bool(state.get("pending")), "harnesses": {}}
    for name, entry in state["harnesses"].items():
        intact = all(digest(read(r["path"])) == r["after_hash"] for r in entry["files"])
        result["harnesses"][name] = {
            k: entry[k]
            for k in (
                "endpoint",
                "model",
                "login",
                "state",
                "discovery_verified",
                "next_step",
            )
        }
        result["harnesses"][name]["configuration_intact"] = intact
    return result
