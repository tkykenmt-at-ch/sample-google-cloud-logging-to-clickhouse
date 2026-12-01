-- State of the three tables after 10_fill.sql. Read-only.
-- 1. Partitions, parts and size per table.
SELECT table, uniqExact(partition) AS partitions, count() AS parts, round(count() / uniqExact(partition), 2) AS parts_per_partition,
       max(c) AS max_parts_in_a_partition, sum(rows) AS rows, formatReadableSize(sum(bytes_on_disk)) AS size,
       formatReadableSize(avg(bytes_on_disk)) AS avg_part
FROM (SELECT table, partition, rows, bytes_on_disk, count() OVER (PARTITION BY table, partition) AS c
      FROM system.parts WHERE database = 'tune' AND table IN ('part_day', 'part_week', 'part_month') AND active)
GROUP BY table ORDER BY table;
-- 2. Rows already past the 400-day TTL that are still stored.
SELECT 'part_day' AS t, count() AS expired_rows, uniqExact(toDate(Timestamp)) AS expired_days, min(Timestamp) AS oldest FROM tune.part_day WHERE Timestamp < now() - INTERVAL 400 DAY
UNION ALL SELECT 'part_week', count(), uniqExact(toDate(Timestamp)), min(Timestamp) FROM tune.part_week WHERE Timestamp < now() - INTERVAL 400 DAY
UNION ALL SELECT 'part_month', count(), uniqExact(toDate(Timestamp)), min(Timestamp) FROM tune.part_month WHERE Timestamp < now() - INTERVAL 400 DAY;
-- 3. What the inserts and the background merges did (last day).
SELECT table, event_type, merge_reason, count() AS events, sum(rows) AS rows, round(sum(duration_ms) / 1000, 1) AS seconds,
       formatReadableSize(max(peak_memory_usage)) AS max_peak_memory
FROM clusterAllReplicas('default', system.part_log)
WHERE database = 'tune' AND table IN ('part_day', 'part_week', 'part_month') AND event_time > now() - INTERVAL 1 DAY
GROUP BY table, event_type, merge_reason ORDER BY table, event_type, merge_reason;
