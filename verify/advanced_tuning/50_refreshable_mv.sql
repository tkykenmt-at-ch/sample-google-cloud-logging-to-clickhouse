-- The INSERTs, OPTIMIZEs and MATERIALIZE statements here outlast the ~30 s the Query API waits and keep running on the
-- service. Run one statement at a time and wait until system.processes and system.mutations show it finished.
-- A query run every day, turned into a refreshable materialized view: requests per day (JST) x client type x first
-- path segment x status. ReplacingMergeTree keeps one row per key, so a refresh that runs twice does not double counts.
-- The view here aggregates a fixed day (2026-11-23 JST) so that it has data to work on; in production the day is
-- yesterday: toDate(now(), 'Asia/Tokyo') - 1.
CREATE TABLE IF NOT EXISTS tune.daily_requests
(
    Day Date,
    Client LowCardinality(String),
    Section LowCardinality(String),
    HttpStatus UInt16,
    Requests UInt64,
    RefreshedAt DateTime
)
ENGINE = ReplacingMergeTree(RefreshedAt)
PARTITION BY toYYYYMM(Day)
ORDER BY (Day, Client, Section, HttpStatus);

CREATE MATERIALIZED VIEW IF NOT EXISTS tune.daily_requests_rmv
REFRESH EVERY 1 DAY OFFSET 16 HOUR APPEND TO tune.daily_requests
AS SELECT
    toDate(Timestamp, 'Asia/Tokyo') AS Day,
    Client,
    splitByChar('/', UrlPath)[2] AS Section,
    HttpStatus,
    count() AS Requests,
    now() AS RefreshedAt
FROM tune.logs
WHERE Timestamp >= toDateTime('2026-11-23 00:00:00', 'Asia/Tokyo')
  AND Timestamp < toDateTime('2026-11-24 00:00:00', 'Asia/Tokyo')
  AND ServiceName = 'http_load_balancer/web-frontend'
GROUP BY Day, Client, Section, HttpStatus;
