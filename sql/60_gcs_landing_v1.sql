-- Optional Cloud Storage route: landing table for the object storage ClickPipe, and the MV into L0.
-- A second Log Router sink writes the logs chosen for this route to a bucket in hourly files, and the
-- pipe loads each new file. From L0 on, MV1, the noise MV and the rollup see these rows as they see
-- rows from Pub/Sub. Terraform creates this when gcs_route_filter is set (terraform/gcs.tf).
-- Rows from Cloud Storage get _message_id = '' and _publish_time = receiveTimestamp (as runbooks 06, 10).
-- The object storage pipe writes to a staging copy of the tables and moves partitions, so it uses the
-- MVs as they were when the pipe was created or last resumed. Create these before the pipe.
-- To move logs that already arrive through Pub/Sub without a gap or a duplicate, use
-- sql/runbooks/11_move_subset_to_gcs_route.sql instead: its MV has a boundary on the LogEntry timestamp.
--
-- Variables:
--   {{MV_DEFINER}}  as in sql/30_logs_v1_mv.sql

-- The pipe maps the whole line and the file path; _loaded_at is filled by its default.
-- The table is only a staging copy, so it keeps one day.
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

CREATE MATERIALIZED VIEW IF NOT EXISTS gcl.gcl_gcs_landing_v1_mv TO gcl.gcl_landing_v1
DEFINER = {{MV_DEFINER}} SQL SECURITY DEFINER
AS SELECT
    '' AS _message_id,
    parseDateTime64BestEffortOrZero(JSONExtractString(_raw_message, 'receiveTimestamp'), 3, 'UTC') AS _publish_time,
    map() AS _attributes,
    _raw_message
FROM gcl.gcl_gcs_landing_v1;
