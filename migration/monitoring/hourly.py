"""Mergeable hourly states published in the same generation as their source samples."""

from segments import SCHEMA, HOUR, ERROR, ERROR_HOURS

STREAMS = {
    "custom_metrics_sm": (
        "custom_metrics_1h_sm",
        ("scenario_name", "thread_group_name", "metric_name", "unit"),
        ("metric_value",),
    ),
    "requests_raw_sm": (
        "requests_aggregated_1h_sm",
        ("scenario_name", "thread_group_name", "transaction_name", "sampler_name"),
        (
            "response_time",
            "response_latency",
            "response_connect_time",
            "response_size",
            "request_size",
        ),
    ),
    "transactions_sm": (
        "transactions_aggregated_1h_sm",
        ("scenario_name", "thread_group_name", "transaction_name"),
        ("response_time",),
    ),
    "k6_browser_requests_sm": (
        "k6_browser_requests_1h_sm",
        (
            "scenario_name",
            "scheme",
            "hostname",
            "path",
            "name",
            "method",
            "resource_type",
            "status",
        ),
        ("browser_http_req_duration", "browser_data_received"),
    ),
}
for stream, (_, dims, metrics) in STREAMS.items():
    cols = dict(SCHEMA[stream])
    SCHEMA["hours_" + stream] = [
        ["bucket", "TIMESTAMPTZ"],
        *[[k, cols[k]] for k in dims],
        ["samples", "BIGINT"],
        ["count", "BIGINT"],
        ["error_count", "BIGINT"],
    ]
    for metric in metrics:
        typ = "DOUBLE" if cols[metric] == "DOUBLE" else "BIGINT"
        SCHEMA["hours_" + stream].extend(
            [
                [metric + "_" + fn, "BIGINT" if fn == "count" else typ]
                for fn in ("sum", "count", "min", "max")
            ]
        )


def summarize(stream, rows, count_column):
    if stream == ERROR:
        groups = {}
        for row in rows:
            key = (row[0] // HOUR * HOUR, row[1], row[4], row[5], row[6])
            count, last = groups.get(key, (0, None))
            groups[key] = (
                count + 1,
                max((v for v in (last, row[7]) if v is not None), default=None),
            )
        return ERROR_HOURS, [list(key) + list(v) for key, v in groups.items()]
    _, dims, metrics = STREAMS[stream]
    names = [c[0] for c in SCHEMA[stream]]
    positions = [names.index(k) for k in dims]
    values = [names.index(m) for m in metrics]
    code = (
        names.index("response_code")
        if stream == "requests_raw_sm" and count_column == "response_code"
        else None
    )
    browser = stream == "k6_browser_requests_sm"
    success = names.index("browser_http_req_failed" if browser else "success")
    groups = {}
    for r in rows:
        key = (r[0] // HOUR * HOUR, *(r[i] for i in positions))
        s = groups.get(key)
        if s is None:
            s = groups[key] = [0, 0, 0] + [None, 0, None, None] * len(metrics)
        s[0] += 1
        s[1] += code is None or r[code] is not None
        s[2] += r[success] is browser
        for j, i in enumerate(values):
            v = r[i]
            if v is None:
                continue
            k = 3 + 4 * j
            s[k] = (s[k] or 0) + v
            s[k + 1] += 1
            s[k + 2] = v if s[k + 2] is None else min(s[k + 2], v)
            s[k + 3] = v if s[k + 3] is None else max(s[k + 3], v)
    return "hours_" + stream, [list(key) + s for key, s in groups.items()]


def merge_state(stream, records):
    # Input is a single closed UTC day. Min/max and denominators are retained
    # across compaction, including sparse or entirely null measurements.
    groups = {}
    if stream == ERROR_HOURS:
        for r in records:
            k = tuple(r[:-2])
            count, code = groups.get(k, (0, None))
            groups[k] = (
                count + r[-2],
                max((v for v in (code, r[-1]) if v is not None), default=None),
            )
    else:
        base = stream.removeprefix("hours_")
        dims = 1 + len(STREAMS[base][1])
        for r in records:
            k = tuple(r[:dims])
            if k not in groups:
                groups[k] = r[dims:]
                continue
            a = groups[k]
            b = r[dims:]
            for i in range(3):
                a[i] += b[i]
            for i in range(3, len(a), 4):
                if b[i + 1]:
                    a[i] = (a[i] or 0) + b[i]
                    a[i + 1] += b[i + 1]
                    a[i + 2] = b[i + 2] if a[i + 2] is None else min(a[i + 2], b[i + 2])
                    a[i + 3] = b[i + 3] if a[i + 3] is None else max(a[i + 3], b[i + 3])
    for k, values in groups.items():
        yield [*k, *values]


def seal_months(tenant, state, now):
    from segments import DAY, month_key, read_part, write_part
    from collections import defaultdict

    current = month_key(now // DAY)
    eligible = (
        {v[0] for v in STREAMS.values()}
        | {"hours_" + s for s in STREAMS}
        | {ERROR_HOURS}
    )
    for stream in eligible:
        parts = state["parts"].get(stream, {})
        months = defaultdict(list)
        for day in parts:
            if (
                day != "unknown"
                and not day.startswith("m-")
                and month_key(day) < current
            ):
                months[month_key(day)].append(day)
        for month, days in months.items():

            def merged_days():
                for day in sorted(days, key=int):
                    values = (r for part in parts[day] for r in read_part(tenant, part))
                    if stream.startswith("hours_") or stream == ERROR_HOURS:
                        yield from merge_state(stream, values)
                    else:
                        yield from values

            write_part(tenant, state, stream, month, merged_days())
            for day in days:
                del parts[day]
