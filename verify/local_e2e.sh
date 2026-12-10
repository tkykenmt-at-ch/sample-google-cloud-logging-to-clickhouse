#!/bin/bash
# End-to-end check of the SQL in this repository on a local ClickHouse (no cloud resources).
# Generates synthetic LogEntry messages, loads them into L0 the way the ClickPipe does
# (raw message + Pub/Sub virtual columns), and checks L1, the rollup (L3), the noise counts and
# the optional L2 example (sql/examples/l2_audit_events_v1.sql) including its backfill from L0,
# that the stuck-row check of verify/checks.sql ignores rows dropped by the noise rule, that rows loaded
# through the Cloud Storage landing table (sql/60) reach L0, and that the
# rollups keep projects apart (per-project totals match L1 and L0), with ProjectId taken from logName
# even when resource.labels.project_id holds the project number, and the parent for organization and folder logs.
# Usage: verify/local_e2e.sh [entries]    Needs: clickhouse (local), python3.
# WORKDIR=<dir> keeps the database there for exploring: clickhouse local --path <dir>/db
set -euo pipefail
cd "$(dirname "$0")/.."
N=${1:-20000}
if [ -n "${WORKDIR:-}" ]; then
  W=$WORKDIR; rm -rf "$W/db"; mkdir -p "$W"
else
  W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fi
export TZ=UTC

ch() { clickhouse local --path "$W/db" --multiquery "$@"; }
render() { sed -e "s/{{LANDING_TTL_DAYS}}/7/g; s/{{LOGS_TTL_DAYS}}/400/g; s/{{MV_DEFINER}}/default/g; s/{{T}}/$2/g" "$1"; }
load() {  # load <file> [noid]: L0 rows as the pipe writes them, published "now"; noid = no message ID (runbook 10)
  local id="toString(generateUUIDv4())"; [ "${2:-}" = noid ] && id="''"
  ch -q "INSERT INTO gcl.gcl_landing_v1 (_message_id, _publish_time, _attributes, _raw_message)
         SELECT $id, now64(3), map(), line FROM file('$1', 'LineAsString')"
}

python3 loadgen/gen_logentry.py --out "$W/a.jsonl" --count "$N" --seed 1 --lease-rate 0.2 --late-rate 0.02 --future-rate 0.01 --missing-ts-rate 0.01 >/dev/null
python3 loadgen/gen_logentry.py --out "$W/b.jsonl" --count "$N" --seed 2 >/dev/null
NC=500  # copied from Cloud Storage by runbook 10: no message ID
python3 loadgen/gen_logentry.py --out "$W/c.jsonl" --count "$NC" --seed 3 >/dev/null
NG=300  # loaded by the object storage pipe of the Cloud Storage route (sql/60): whole line and file path
python3 loadgen/gen_logentry.py --out "$W/d.jsonl" --count "$NG" --seed 4 >/dev/null

for f in sql/10_landing_v1.sql sql/20_logs_v1.sql sql/30_logs_v1_mv.sql sql/40_rollup_1m_v1.sql sql/50_noise_rollup_v1.sql sql/60_gcs_landing_v1.sql; do
  render "$f" "" | ch
done
load "$W/a.jsonl"
load "$W/c.jsonl" noid
ch -q "INSERT INTO gcl.gcl_gcs_landing_v1 (_raw_message, _source_path)
       SELECT line, 'gs://bucket/app/2026/12/10/00:00:00_00:59:59_S0.json' FROM file('$W/d.jsonl', 'LineAsString')"
# One insert whose timestamps fall on 150 dates (one in 2100, the others 0.5 to 149.5 days old). L1 is
# partitioned by date and accepts at most 100 partitions per insert, so MV1 must replace the timestamps
# outside its window (30 days before to 1 day after the publish time) with the publish time.
NW=150
ch -q "INSERT INTO gcl.gcl_landing_v1 (_message_id, _publish_time, _attributes, _raw_message)
       SELECT toString(generateUUIDv4()), now64(3), map(),
              concat('{\"logName\":\"projects/window-test/logs/app\",\"insertId\":\"w', toString(number),
                     '\",\"textPayload\":\"timestamp window\",\"timestamp\":\"',
                     if(number = 0, '2100-01-01T00:00:00Z',
                        formatDateTime(now() - toIntervalDay(number) + toIntervalHour(12), '%Y-%m-%dT%H:%i:%SZ', 'UTC')), '\"}')
       FROM numbers($NW)"

# Optional L2 added later, with a boundary T: batch b arrives after T, batch a is backfilled from L0.
sleep 1
T=$(date -u +"%Y-%m-%d %H:%M:%S")
sleep 1
render sql/examples/l2_audit_events_v1.sql "$T" | ch
load "$W/b.jsonl"
render sql/examples/l2_audit_events_v1_backfill.sql "$T" | awk '/^-- Same answer as L1/{exit} {print}' | ch

ch -q "
WITH
  (SELECT count() FROM gcl.gcl_landing_v1) AS l0,
  (SELECT count() FROM gcl.gcl_logs_v1) AS l1,
  (SELECT countIf(_message_id = '' AND toYear(_publish_time) > 2000) FROM gcl.gcl_landing_v1) AS l0_noid,
  (SELECT count() FROM gcl.gcl_landing_v1 WHERE position(_raw_message, 'io.k8s.coordination.v1.leases.update') > 0) AS lease_l0,
  (SELECT sum(Cnt) FROM gcl.gcl_noise_1m_v1 WHERE Rule = 'k8s-lease-update') AS lease_counted,
  (SELECT sum(Cnt) FROM gcl.gcl_logs_1m_v1) AS l3,
  (SELECT count() FROM gcl.gcl_logs_v1 WHERE mapContains(LogAttributes, 'audit.methodName')) AS audit_l1,
  (SELECT count() FROM gcl.audit_events_v1) AS audit_l2,
  (SELECT countIf(MessageId != '') FROM gcl.audit_events_v1) AS audit_l2_with_id,
  (SELECT uniqExactIf(MessageId, MessageId != '') FROM gcl.audit_events_v1) AS audit_l2_ids,
  (SELECT countIf(MessageId = '') FROM gcl.audit_events_v1) AS audit_l2_noid,
  (SELECT countIf(MessageId = '' AND mapContains(LogAttributes, 'audit.methodName')) FROM gcl.gcl_logs_v1) AS audit_l1_noid,
  (SELECT countIf(countSubstrings(Body, '=') > 1000) FROM gcl.gcl_logs_v1) AS kv_flood,
  (SELECT countIf(ServiceName = '' OR Body = '') FROM gcl.gcl_logs_v1) AS empty_svc_body,
  (SELECT countIf(toYear(Timestamp) < 2000) FROM gcl.gcl_logs_v1) AS ts_1970,
  (SELECT count() FROM gcl.gcl_logs_v1 WHERE hasAllTokens(lower(Body), lower('タイムアウト'))) AS ja_index,
  (SELECT count() FROM gcl.gcl_logs_v1 WHERE Body LIKE '%タイムアウト%') AS ja_like,
  -- verify/checks.sql 2 (stuck rows) must not count rows dropped by the noise rule
  (SELECT count() FROM gcl.gcl_landing_v1
   WHERE _message_id NOT IN (SELECT MessageId FROM gcl.gcl_logs_v1)
     AND JSONExtractString(_raw_message, 'protoPayload', 'methodName') != 'io.k8s.coordination.v1.leases.update') AS stuck,
  (SELECT countIf(match(ServiceName, '^[0-9]+$')) FROM gcl.gcl_logs_v1 WHERE ResourceType = 'gce_instance') AS gce_numeric,
  -- the rollups keep projects apart: per-project totals match their sources
  (SELECT uniqExact(ProjectId) FROM gcl.gcl_logs_v1) AS projects,
  (SELECT count() FROM (SELECT ProjectId, count() AS c FROM gcl.gcl_logs_v1 GROUP BY ProjectId) AS a
   FULL JOIN (SELECT ProjectId, sum(Cnt) AS c FROM gcl.gcl_logs_1m_v1 GROUP BY ProjectId) AS b USING ProjectId
   WHERE a.c != b.c OR ProjectId = '') AS l3_project_diff,
  (SELECT count() FROM (SELECT if(startsWith(JSONExtractString(_raw_message, 'logName'), 'projects/'), extract(JSONExtractString(_raw_message, 'logName'), '^projects/([^/]+)/'), extract(JSONExtractString(_raw_message, 'logName'), '^([^/]+/[^/]+)/')) AS ProjectId, count() AS c
                        FROM gcl.gcl_landing_v1 WHERE position(_raw_message, 'io.k8s.coordination.v1.leases.update') > 0 GROUP BY ProjectId) AS a
   FULL JOIN (SELECT ProjectId, sum(Cnt) AS c FROM gcl.gcl_noise_1m_v1 GROUP BY ProjectId) AS b USING ProjectId
   WHERE a.c != b.c OR ProjectId = '') AS noise_project_diff,
  -- ProjectId comes from logName: the project ID even when resource.labels.project_id holds the number,
  -- and the parent (organizations/<id>, folders/<id>) for logs outside projects
  (SELECT count() FROM gcl.gcl_logs_v1 WHERE match(ResourceAttributes['project_id'], '^[0-9]+$')) AS number_labels,
  (SELECT count() FROM gcl.gcl_logs_v1 WHERE ProjectId != if(startsWith(LogName, 'projects/'), extract(LogName, '^projects/([^/]+)/'), extract(LogName, '^([^/]+/[^/]+)/'))) AS l1_project_mismatch,
  (SELECT uniqExactIf(ProjectId, ProjectId LIKE '%/%') FROM gcl.gcl_logs_v1) AS l1_parents,
  (SELECT countIf(ProjectId = '') FROM gcl.gcl_logs_v1) AS l1_project_empty,
  (SELECT count() FROM gcl.gcl_noise_1m_v1 WHERE match(ProjectId, '^[0-9]+$')) AS noise_project_number,
  -- 30 of the 150 timestamps are inside the window; the other 120 become the publish time and keep the original as text
  (SELECT countIf(Timestamp = PublishTime AND mapContains(LogAttributes, 'entry.timestamp')) FROM gcl.gcl_logs_v1 WHERE ProjectId = 'window-test') AS ts_replaced,
  (SELECT countIf(Timestamp NOT BETWEEN PublishTime - INTERVAL 30 DAY AND PublishTime + INTERVAL 1 DAY) FROM gcl.gcl_logs_v1) AS ts_outside
SELECT check, expected, actual, if(expected = actual, 'PASS', 'FAIL') AS result FROM (
  SELECT 1 AS n, 'L0 rows = generated'    AS check, toUInt64($N * 2 + $NC + $NG + $NW) AS expected, l0 AS actual UNION ALL
  SELECT 2, 'L1 rows = L0 rows - noise',          l0 - lease_l0,       l1 UNION ALL
  SELECT 3, 'Noise counts = noise rows in L0',    lease_l0,            lease_counted UNION ALL
  SELECT 4, 'L3 rollup total = L1 rows',          l1,                  l3 UNION ALL
  SELECT 5, 'L2 audit rows = L1 audit rows',      audit_l1,            audit_l2 UNION ALL
  SELECT 6, 'L2 has no duplicates',               audit_l2_with_id,    audit_l2_ids UNION ALL
  SELECT 7, 'ServiceName/Body never empty',       toUInt64(0),                   empty_svc_body UNION ALL
  SELECT 8, 'No 1970 timestamps',                 toUInt64(0),                   ts_1970 UNION ALL
  SELECT 9, 'Japanese search (index) = LIKE',     ja_like,             ja_index UNION ALL
  SELECT 10, 'Stuck-row check ignores noise',     toUInt64(0),                   stuck UNION ALL
  SELECT 11, 'GCE ServiceName is the VM name',    toUInt64(0),                   gce_numeric UNION ALL
  SELECT 12, 'Several projects in the input',     toUInt64(projects > 1),        toUInt64(1) UNION ALL
  SELECT 13, 'L3 per project = L1 per project',   toUInt64(0),                   l3_project_diff UNION ALL
  SELECT 14, 'Noise per project = L0 per project', toUInt64(0),                  noise_project_diff UNION ALL
  SELECT 15, 'Input has project-number labels',   toUInt64(1),                   toUInt64(number_labels > 0) UNION ALL
  SELECT 16, 'L1 ProjectId follows LogName'    , toUInt64(0),                   l1_project_mismatch UNION ALL
  SELECT 17, 'Noise ProjectId is never a number', toUInt64(0),                   noise_project_number UNION ALL
  SELECT 18, 'Org and folder logs keep parent',   toUInt64(2),                   l1_parents UNION ALL
  SELECT 19, 'L1 ProjectId never empty',          toUInt64(0),                   l1_project_empty UNION ALL
  SELECT 20, 'Backfill keeps rows without an ID', audit_l1_noid,                 audit_l2_noid UNION ALL
  SELECT 21, 'Huge key=value bodies are kept',    toUInt64(1),                   toUInt64(kv_flood > 0) UNION ALL
  SELECT 22, 'Timestamps outside window replaced', toUInt64(120),                ts_replaced UNION ALL
  SELECT 23, 'No Timestamp outside the window',   toUInt64(0),                   ts_outside UNION ALL
  SELECT 24, 'Cloud Storage route rows reach L0', toUInt64($NC + $NG),           l0_noid
)
ORDER BY n
FORMAT PrettyCompactMonoBlock"
