"""Immutable BTC3 segments, per-tenant atomic catalog, and independently retained UTC partitions."""

import base64
import contextlib
from datetime import datetime, timezone, timedelta
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid

HERE = Path(__file__).resolve().parent
SCHEMA = json.loads((HERE / "schema.json").read_text())
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
DAY = 86_400_000_000
HOUR = DAY // 24
RAW = ("requests_raw_sm", "transactions_sm", "k6_browser_requests_sm", "custom_metrics_sm")
ERROR = "requests_error_sm"
ERROR_HOURS = "monitor_error_hours"
SCHEMA[ERROR_HOURS] = [
    ["bucket", "TIMESTAMPTZ"],
    ["scenario_name", "VARCHAR"],
    ["thread_group_name", "VARCHAR"],
    ["transaction_name", "VARCHAR"],
    ["sampler_name", "VARCHAR"],
    ["count", "BIGINT"],
    ["last_code", "VARCHAR"],
]
TYPES = {
    "TIMESTAMPTZ": "timestamp with time zone",
    "BIGINT": "bigint",
    "INTEGER": "integer",
    "DOUBLE": "double precision",
    "BOOLEAN": "boolean",
    "VARCHAR": "text",
    "UUID": "text",
    "NUMERIC": "numeric",
    "BLOB": "bytea",
}


class Forbidden(PermissionError):
    """The request is not allowed. A file the service may not open is a storage failure."""


class Missing(FileNotFoundError):
    """The requested dataset or item does not exist. A lost file is a storage failure."""


def micros(t):
    if isinstance(t, int):
        return t
    if isinstance(t, str):
        t = datetime.fromisoformat(t)
    d = t.astimezone(timezone.utc) - EPOCH
    return d.days * DAY + d.seconds * 1_000_000 + d.microseconds


def canonical(v, kind):
    if v is None:
        return None
    if kind == "TIMESTAMPTZ":
        return micros(v)
    if kind in ("INTEGER", "BIGINT"):
        return int(v)
    if kind == "DOUBLE":
        return float(v)
    if kind == "BOOLEAN":
        if isinstance(v, str):
            if v.lower() not in ("true", "t", "1", "false", "f", "0"):
                raise ValueError("invalid boolean")
            return v.lower() in ("true", "t", "1")
        return bool(v)
    if kind == "BLOB":
        return base64.b64encode(v).decode() if isinstance(v, (bytes, memoryview)) else v
    return str(v)


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def publish(path, data):
    with tempfile.NamedTemporaryFile(
        dir=path.parent, delete=False, prefix=".pending-"
    ) as f:
        tmp = Path(f.name)
        try:
            f.write(json.dumps(data, separators=(",", ":"), allow_nan=False).encode())
            f.flush()
            os.fsync(f.fileno())
        except BaseException:
            tmp.unlink(missing_ok=True)
            raise
    try:
        os.replace(tmp, path)
        sync_dir(path.parent)
    finally:
        tmp.unlink(missing_ok=True)


def initial(cid):
    return {
        "version": 2,
        "customer_id": cid,
        "parts": {},
        "assignments": {},
        "receipts": {},
        "coverage": {},
        "screenshots": {},
        "runs": {},
        "request_count_column": "*",
        "cutoff": None,
        "expired": {},
    }


@contextlib.contextmanager
def locked(tenant, write):
    # Readers pin the immutable generation. Writers only need to wait for readers
    # when unlinking superseded segments, not when publishing new samples.
    lock_file = ".migration.lock" if write else ".sweep.lock"
    with (tenant / lock_file).open("rb") as f:
        fcntl.flock(f, fcntl.LOCK_EX if write else fcntl.LOCK_SH)
        yield


def catalog(tenant):
    # A catalog that cannot be read is damaged storage, never a bad request:
    # the producer must keep its batch and retry.
    try:
        data = json.loads((tenant / "native.json").read_bytes())
    except ValueError as exc:
        raise OSError("damaged monitoring catalog") from exc
    # Every catalog is published whole, so a missing or mistyped section is damage too.
    template = initial(tenant.name)
    if (
        not isinstance(data, dict)
        or data.get("version") != 2
        or data.get("customer_id") != tenant.name
        or any(key not in data for key in template)
        or any(
            not isinstance(data[key], dict)
            for key, value in template.items()
            if isinstance(value, dict)
        )
    ):
        raise OSError("invalid monitoring catalog")
    return data


def command(action, directory, *bounds):
    return [
        os.environ.get("BREAKTEST_DB_BINARY", "breaktest-db"),
        "monitor-segment",
        action,
        str(directory),
        *map(str, bounds),
    ]


def write_part(tenant, state, stream, period, rows):
    # Names are never reused, including after expiration or a failed checkpoint.
    root = tenant / "segments"
    root.mkdir(exist_ok=True)
    name = uuid.uuid4().hex
    folder = root / name
    with subprocess.Popen(command("pack", folder), stdin=subprocess.PIPE) as child:
        try:
            cols = SCHEMA[stream]
            header = {"columns": [(k, TYPES[t]) for k, t in cols]}
            child.stdin.write(json.dumps(header).encode() + b"\n")
            for row in rows:
                child.stdin.write(
                    json.dumps(row, separators=(",", ":"), allow_nan=False).encode()
                    + b"\n"
                )
        finally:
            child.stdin.close()
        if child.wait():
            raise OSError("native monitoring writer failed")
    seal = json.loads((folder / "seal.json").read_bytes())
    state["parts"].setdefault(stream, {}).setdefault(str(period), []).append(name)
    sync_dir(root)
    return seal["fingerprint"]


def read_part(tenant, name):
    if len(name) != 32 or any(c not in "0123456789abcdef" for c in name):
        raise ValueError("invalid segment identity")
    with subprocess.Popen(
        command("scan", tenant / "segments" / name), stdout=subprocess.PIPE
    ) as child:
        for line in child.stdout:
            yield json.loads(line)
        if child.wait():
            raise OSError("native monitoring reader failed")


def rows(tenant, state, stream, since=None, until=None):
    for day, parts in state["parts"].get(stream, {}).items():
        if day != "unknown":
            start, end = period_bounds(day)
            if (
                since is not None
                and end <= since
                or until is not None
                and start > until
            ):
                continue
        for part in parts:
            yield from read_part(tenant, part)


def compact(tenant, state, stream, day):
    parts = state["parts"][stream][day]
    if len(parts) < 16:
        return

    # Size-tiered merges bound write amplification for a busy UTC day.
    def row_count(part):
        return json.loads((tenant / "segments" / part / "seal.json").read_bytes())[
            "fingerprint"
        ]["rows"]

    levels = {}
    for part in parts:
        level = max(0, row_count(part).bit_length() // 4)
        levels.setdefault(level, []).append(part)
    for group in levels.values():
        if len(group) >= 16:
            write_part(
                tenant,
                state,
                stream,
                day,
                (r for part in group for r in read_part(tenant, part)),
            )
            removed = set(group)
            parts[:] = [p for p in parts if p not in removed]
            break


def sweep(tenant, state, wait=True):
    live = {
        part
        for days in state["parts"].values()
        for parts in days.values()
        for part in parts
    }
    with (tenant / ".sweep.lock").open("ab") as backup_lock:
        try:
            fcntl.flock(backup_lock, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        except BlockingIOError:
            # A backup or long reader pins this generation. Superseded segments
            # are only garbage; a later sweep collects them.
            return
        for folder in (tenant / "segments").glob("*"):
            if folder.is_dir() and folder.name not in live:
                shutil.rmtree(folder)


def period_of(value):
    return "unknown" if value is None else str(value // DAY)


def date_string(us):
    return (EPOCH + timedelta(microseconds=us)).isoformat()


def period_bounds(period):
    if period == "unknown":
        return None, None
    if period.startswith("m-"):
        year, month = map(int, period[2:].split("-"))
        start = micros(datetime(year, month, 1, tzinfo=timezone.utc))
        end = micros(
            datetime(
                year + (month == 12),
                1 if month == 12 else month + 1,
                1,
                tzinfo=timezone.utc,
            )
        )
        return start, end
    start = int(period) * DAY
    return start, start + DAY


def month_key(day):
    return "m-" + (EPOCH + timedelta(days=int(day))).strftime("%Y-%m")
