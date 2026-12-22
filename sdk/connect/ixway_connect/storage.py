"""Private journal, atomic file replacement, conflict checks and crash recovery.

Undo is intentionally file-granular: a user-edited file is refused rather than
merging away changes. Snapshots include credentials and never leave local disk.
"""

import base64
import hashlib
import json
import os
import stat
import tempfile
from contextlib import contextmanager
from pathlib import Path

from . import ConnectError


def digest(value):
    return hashlib.sha256(value).hexdigest() if value is not None else None


def safe_path(path):
    path = Path(path).absolute()
    for item in (path, *path.parents):
        if item.is_symlink():
            raise ConnectError(f"Refusing a symlink in configuration path: {item}")
    if path.exists() and not path.is_file():
        raise ConnectError(f"Expected a regular configuration file: {path}")
    return path


def read(path):
    path = safe_path(path)
    if not path.exists():
        return None
    if path.stat().st_size > 4_000_000:
        raise ConnectError(f"Configuration exceeds 4 MB: {path}")
    return path.read_bytes()


def private_write(path, content, mode=0o600):
    path = safe_path(path)
    missing = []
    parent = path.parent
    while not parent.exists():
        missing.append(parent)
        parent = parent.parent
    for directory in reversed(missing):
        directory.mkdir(mode=0o700)
    fd, temp = tempfile.mkstemp(prefix=".ixway-", dir=path.parent)
    try:
        os.fchmod(fd, mode) if hasattr(os, "fchmod") else None
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        safe_path(path)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def snapshot(path, content):
    old = read(path)
    return {
        "path": str(path),
        "before": base64.b64encode(old).decode() if old is not None else None,
        "before_mode": stat.S_IMODE(path.stat().st_mode) if old is not None else None,
        "after_hash": digest(content),
    }


def previous(record):
    return base64.b64decode(record["before"]) if record["before"] is not None else None


class Store:
    def __init__(self, directory):
        self.directory = Path(directory).absolute()
        self.path = self.directory / "connections.json"

    def load(self):
        raw = read(self.path)
        if raw is None:
            return {"version": 1, "harnesses": {}}
        try:
            result = json.loads(raw)
            if result["version"] != 1 or not isinstance(result["harnesses"], dict):
                raise ValueError()
            return result
        except (ValueError, KeyError, TypeError):
            raise ConnectError(
                "Invalid connection journal; restore its protected backup before continuing."
            ) from None

    def save(self, state):
        private_write(self.path, (json.dumps(state, indent=2) + "\n").encode())

    @contextmanager
    def lock(self):
        safe_path(self.path)
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        lock = self.directory / "connect.lock"
        try:
            descriptor = os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            raise ConnectError(
                f"Another setup holds {lock}. If it crashed, verify no setup is running, remove that lock, then run ixway recover."
            ) from None
        try:
            os.write(descriptor, str(os.getpid()).encode())
            os.close(descriptor)
            yield
        finally:
            lock.unlink(missing_ok=True)

    def require_clean(self, state):
        if state.get("pending"):
            raise ConnectError(
                "An interrupted change is journaled. Run ixway recover before making another change."
            )

    def transaction(self, state, writes, new_state):
        """Journal before writes. On interruption, recover restores the old state."""
        self.require_clean(state)
        records = [snapshot(path, content) for path, content in writes]
        journal = {**state, "pending": records}
        self.save(journal)
        try:
            for (path, content), record in zip(writes, records):
                if digest(read(path)) != digest(previous(record)):
                    raise ConnectError(f"Configuration changed during setup: {path}")
                if content is None:
                    safe_path(path).unlink(missing_ok=True)
                else:
                    private_write(path, content)
            self.save(new_state)
        except (Exception, KeyboardInterrupt):
            self.recover()
            raise

    def recover(self):
        state = self.load()
        records = state.get("pending")
        if not records:
            return False
        # Preflight the whole recovery: do not partially restore a conflict.
        for record in records:
            current = digest(read(record["path"]))
            if current not in (record["after_hash"], digest(previous(record))):
                raise ConnectError(
                    f"Recovery conflict; preserve and reconcile the edited file: {record['path']}"
                )
        for record in reversed(records):
            path, content = Path(record["path"]), previous(record)
            if content is None:
                safe_path(path).unlink(missing_ok=True)
            else:
                private_write(path, content, record["before_mode"])
        state.pop("pending")
        self.save(state)
        return True


def unchanged(records):
    for record in records:
        if digest(read(record["path"])) != record["after_hash"]:
            raise ConnectError(
                f"Managed file changed; no files were restored or overwritten: {record['path']}. Preserve your edits and reconcile with the private journal first."
            )
