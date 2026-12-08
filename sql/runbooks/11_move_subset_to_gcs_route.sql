-- Runbook 11 (optional): move a subset of logs from the Pub/Sub route to a Cloud Storage route, and back.
-- The Cloud Storage route: a second sink writes the subset to a bucket in hourly files, and an object
-- storage ClickPipe loads each new file. Its rows go through a small landing table and an MV into L0,
-- so MV1, the noise MV and the rollup see them as they see rows from Pub/Sub.
-- The sinks, the bucket and the pipe are created outside SQL. See docs/en/07-operations.md,
-- "Moving a subset of logs to a Cloud Storage route, and back".
--
-- Variables:
--   {{MV_DEFINER}}  as in sql/30_logs_v1_mv.sql
--   {{T}}           boundary for moving to Cloud Storage, UTC, e.g. 2026-12-07 13:30:00
--   {{T2}}          boundary for moving back to Pub/Sub, UTC (Step 5 only)
--   {{LOG_NAME}}    full logName of the subset, used by the checks,
--                   e.g. projects/<project>/logs/compute.googleapis.com%2Ffirewall
-- Both boundaries are on the LogEntry timestamp, not on _publish_time: the sink filters can only test
-- fields of the LogEntry, and both routes must agree on which side of the boundary an entry is.
-- An entry that reaches Cloud Logging late still goes to the route its timestamp selects.
-- Rows from Cloud Storage get _message_id = '' and _publish_time = receiveTimestamp (as runbooks 06, 10).
-- The object storage pipe writes to a staging copy of the tables and moves partitions, so it uses the
-- MVs as they were when the pipe was created or last resumed. Create the tables and the MV first.
-- A pipe created without the initial load still loads the files whose notifications are already waiting
-- in the notification subscription; the WHERE of Step 2 keeps their entries before {{T}} out of L0.
-- Verified (2026-12-07, ClickHouse Cloud 26.8, firewall logs at 110 to 250 entries per minute, {{T}} and
-- {{T2}} 25 minutes apart): over 62 minutes the L1 rows equalled Cloud Logging by insertId (10,856 =
-- 10,856) with 0 duplicates, no row was on the wrong side of a boundary (gcs_rows_before_t,
-- pubsub_rows_between and gcs_rows_after_t2 were 0), and the rollup equalled L1.
-- A sink that was created or changed took 5.5 to 7 minutes to apply to every entry, so set {{T}} and
-- {{T2}} 15 minutes or more after the sink change.

-- Step 1: landing table for the Cloud Storage pipe. The pipe maps the whole line and the file path;
--   _loaded_at is filled by its default. The table is only a staging copy, so it keeps one day.
CREATE TABLE IF NOT EXISTS gcl.gcl_gcs_landing_v1
(
    _raw_message String CODEC(ZSTD(3)),
    _source_path String,
    _loaded_at   DateTime DEFAULT now()
)
ENGINE = MergeTree
PARTITION BY toDate(_loaded_at)
ORDER BY _loaded_at
TTL _loaded_at + INTERVAL 1 DAY
SETTINGS ttl_only_drop_parts = 1;

-- Step 2: MV from the landing table into L0. Entries before {{T}} are left to the Pub/Sub route.
CREATE MATERIALIZED VIEW IF NOT EXISTS gcl.gcl_gcs_landing_v1_mv TO gcl.gcl_landing_v1
DEFINER = {{MV_DEFINER}} SQL SECURITY DEFINER
AS SELECT
    '' AS _message_id,
    parseDateTime64BestEffortOrZero(JSONExtractString(_raw_message, 'receiveTimestamp'), 3, 'UTC') AS _publish_time,
    map() AS _attributes,
    _raw_message
FROM gcl.gcl_gcs_landing_v1
WHERE parseDateTime64BestEffortOrZero(JSONExtractString(_raw_message, 'timestamp'), 9, 'UTC')
      >= toDateTime64('{{T}}', 9, 'UTC');

-- Step 3 (outside SQL): create the object storage ClickPipe into gcl.gcl_gcs_landing_v1, then add the
--   exclusion to the Pub/Sub sink. See the documentation for the commands and the order.

-- Step 4: checks, after the hourly file that contains {{T}} has been loaded.
-- 4a. Each route stays on its side of the boundary: both counts must be 0.
--   Run it before moving back. After {{T2}}, pubsub_rows_after_t counts the rows that are on Pub/Sub
--   again, and Step 5 replaces this check.
SELECT
    countIf(MessageId != '' AND Timestamp >= toDateTime64('{{T}}', 9, 'UTC')) AS pubsub_rows_after_t,
    countIf(MessageId = ''  AND Timestamp <  toDateTime64('{{T}}', 9, 'UTC')) AS gcs_rows_before_t
FROM gcl.gcl_logs_v1
WHERE LogName = '{{LOG_NAME}}'
  AND Timestamp >= toDateTime64('{{T}}', 9, 'UTC') - INTERVAL 1 HOUR;

-- 4b. No gap and no duplicate around the boundary. Compare `rows` per minute with Cloud Logging:
--   gcloud logging read 'logName="{{LOG_NAME}}" AND timestamp>="..." AND timestamp<"..."' \
--     --project=<project> --limit=100000 --format='value(insertId)' | wc -l
SELECT
    toStartOfMinute(Timestamp) AS minute,
    count() AS rows,
    count() - uniqExact(InsertId, Timestamp) AS duplicates,
    countIf(MessageId != '') AS via_pubsub,
    countIf(MessageId = '') AS via_gcs
FROM gcl.gcl_logs_v1
WHERE LogName = '{{LOG_NAME}}'
  AND Timestamp >= toDateTime64('{{T}}', 9, 'UTC') - INTERVAL 5 MINUTE
  AND Timestamp <  toDateTime64('{{T}}', 9, 'UTC') + INTERVAL 5 MINUTE
GROUP BY minute
ORDER BY minute;

-- Step 5: moving back. The boundary {{T2}} is set by the sink filters alone (see the documentation);
--   the MV of Step 2 stays as it is. After the hourly file that contains {{T2}} has been loaded:
SELECT
    countIf(MessageId = ''  AND Timestamp >= toDateTime64('{{T2}}', 9, 'UTC')) AS gcs_rows_after_t2,
    countIf(MessageId != '' AND Timestamp >= toDateTime64('{{T}}', 9, 'UTC')
                            AND Timestamp <  toDateTime64('{{T2}}', 9, 'UTC')) AS pubsub_rows_between
FROM gcl.gcl_logs_v1
WHERE LogName = '{{LOG_NAME}}'
  AND Timestamp >= toDateTime64('{{T}}', 9, 'UTC') - INTERVAL 1 HOUR;
--   Then run 4b around {{T2}}.

-- Step 6: after moving back, once the pipe has been deleted (outside SQL):
-- DROP VIEW  gcl.gcl_gcs_landing_v1_mv;
-- DROP TABLE gcl.gcl_gcs_landing_v1;
