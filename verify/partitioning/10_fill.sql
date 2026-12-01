-- Fills one of the three tables with the same rows: one day of tune.logs (2026-11-23, 50,000,000 rows, written by
-- verify/query_patterns/10_gen_logs.sql) stretched over 400 days that start at {{BASE}} (a date, UTC).
-- That is about 125,000 rows per day. Choose {{BASE}} so that the first days are already past the 400-day TTL.
--
-- Variables: T = part_day | part_week | part_month, BASE = first day of the 400 days,
--            FROM / TO = the slice of the source day to copy (3 source hours become 50 days).
-- The INSERT outlasts the ~30 s the Query API waits and keeps running on the service: run one slice at a time and
-- wait until system.processes shows it finished.
--
--   for h in 0 3 6 9 12 15 18 21; do
--     python3 tools/chq.py --service <id> --var T=part_day --var BASE=2025-09-27 \
--       --var FROM="$(printf '2026-11-23 %02d:00:00' $h)" --var TO="$(printf '2026-11-23 %02d:00:00' $((h + 3)))" \
--       verify/partitioning/10_fill.sql
--     # wait here until: SELECT count() FROM system.processes WHERE query LIKE 'INSERT INTO tune.part_%' returns 0
--   done      # for the last slice TO is "2026-11-24 00:00:00"
INSERT INTO tune.{{T}}
SELECT * REPLACE (fromUnixTimestamp64Nano(toUnixTimestamp64Nano(toDateTime64('{{BASE}} 00:00:00', 9, 'UTC'))
    + (toUnixTimestamp64Nano(Timestamp) - toUnixTimestamp64Nano(toDateTime64('2026-11-23 00:00:00', 9, 'UTC'))) * 400) AS Timestamp)
FROM (SELECT * FROM tune.logs WHERE Timestamp >= '{{FROM}}' AND Timestamp < '{{TO}}')  -- a subquery, so that the filter reads the source Timestamp and not the replaced one
SETTINGS max_insert_threads = 4, log_comment = 'pt:fill:{{T}}';
