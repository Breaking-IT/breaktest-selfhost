"""Sample and screenshot writes of the TimescaleDB monitoring copy."""

from segments import SCHEMA, ERROR, compact, period_of, write_part
from hourly import summarize


def append_samples(tenant, state, stream, day, rows, merge=True):
    derived, summaries = summarize(stream, rows, state["request_count_column"])
    proof = (
        state["coverage"]
        .setdefault(stream, {})
        .setdefault(day, {"samples": 0, "summarized": 0})
    )
    sealed = write_part(tenant, state, stream, day, rows)
    write_part(tenant, state, derived, day, summaries)
    n = SCHEMA[derived].index(["count" if stream == ERROR else "samples", "BIGINT"])
    observations = sum(s[n] for s in summaries)
    if observations != sealed["rows"]:
        raise RuntimeError("hourly coverage mismatch")
    proof["samples"] += sealed["rows"]
    proof["summarized"] += observations
    if merge:
        compact(tenant, state, stream, day)
        compact(tenant, state, derived, day)


def screenshot(tenant, state, record):
    key, encoded, mime, size, created = record
    if key in state["screenshots"]:
        return
    day = period_of(created)
    write_part(
        tenant, state, "sm_screenshots", day, [[key, encoded, mime, size, created]]
    )
    state["screenshots"][key] = state["parts"]["sm_screenshots"][day][-1]
