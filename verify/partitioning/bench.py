#!/usr/bin/env python3
"""Run the same queries on tune.part_day, tune.part_week and tune.part_month, 3 times each, and print
timings, rows read and parts selected from system.query_log.

Usage: bench.py --service <id> [CASE_PREFIX ...]   (no prefix = all cases)
Run from the directory where `clickhousectl` finds its credentials.
The ranges assume 10_fill.sql was run with BASE=2025-09-27 (rows from 2025-09-27 to 2026-10-31).
Every run carries SETTINGS log_comment='pt:<tag>:<case>:<run>', use_query_condition_cache=0.
"""
import os, subprocess, sys, time

CHQ = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools", "chq.py")
TABLES = {"day": "tune.part_day", "week": "tune.part_week", "month": "tune.part_month"}


def rng(a, b):
    return (f"Timestamp >= '{a} 00:00:00' AND Timestamp < '{b} 00:00:00' AND toStartOfFiveMinutes(Timestamp) >= '{a} 00:00:00'"
            f" AND toStartOfFiveMinutes(Timestamp) < '{b} 00:00:00'")


RANGES = {"001d": rng("2026-10-31", "2026-11-01"), "030d": rng("2026-10-02", "2026-11-01"), "365d": rng("2025-11-01", "2026-11-01")}
APP = "ServiceName = 'k8s_container/app-a'"
LOOKUP_ID = "7AFA42487929F0A1"   # an InsertId of the source rows

CASES = {}
for tk, t in TABLES.items():
    for rk, r in RANGES.items():
        # chart-style count
        CASES[f"count_{rk}_{tk}"] = f"SELECT toStartOfDay(Timestamp) d, count() FROM {t} WHERE {r} AND SeverityText = 'ERROR' GROUP BY d ORDER BY d"
        # latest 200 rows of one service, ORDER BY matching the sorting key
        CASES[f"latest_{rk}_{tk}"] = f"SELECT Timestamp, SeverityText, Body FROM {t} WHERE {r} AND {APP} ORDER BY toStartOfFiveMinutes(Timestamp) DESC, Timestamp DESC LIMIT 200"
        # full-text search served by the text index
        CASES[f"search_{rk}_{tk}"] = f"SELECT count() FROM {t} WHERE {r} AND hasAllTokens(lower(Body), 'timeout')"
    # one row by ID with no time filter: every part is read
    CASES[f"lookup_all_{tk}"] = f"SELECT Timestamp, Body FROM {t} WHERE InsertId = '{LOOKUP_ID}'"


def q(sql):
    out = subprocess.run(["python3", CHQ, "--service", SVC, "-q", sql], capture_output=True, text=True)
    return "\n".join(l for l in out.stdout.splitlines() if not l.startswith("-- ")) + out.stderr


def main():
    global SVC
    args = sys.argv[1:]
    if len(args) < 2 or args[0] != "--service":
        sys.exit(__doc__)
    SVC, pref = args[1], args[2:]
    cases = {k: v for k, v in CASES.items() if not pref or any(k.startswith(p) for p in pref)}
    tag = time.strftime("%H%M%S")
    first = {}
    for run in (1, 2, 3):
        for k, sql in cases.items():
            r = q(f"{sql} SETTINGS log_comment = 'pt:{tag}:{k}:{run}', use_query_condition_cache = 0")
            if run == 1:
                first[k] = r.strip().splitlines()[1:2]
    time.sleep(10)
    print(q(f"""SELECT splitByChar(':', log_comment)[3] k, groupArray(query_duration_ms) ms,
        any(read_rows) rr, formatReadableSize(any(read_bytes)) rb, any(ProfileEvents['SelectedParts']) parts,
        any(ProfileEvents['SelectedMarks']) marks, formatReadableSize(max(memory_usage)) mem, any(exception_code) ec
        FROM clusterAllReplicas('default', system.query_log)
        WHERE event_time > now() - INTERVAL 1 HOUR AND type IN ('QueryFinish', 'ExceptionWhileProcessing') AND log_comment LIKE 'pt:{tag}:%'
        GROUP BY k ORDER BY k FORMAT TSVWithNames"""))
    for k, v in first.items():
        print(k, "|", " / ".join(v)[:120])


if __name__ == "__main__":
    main()
