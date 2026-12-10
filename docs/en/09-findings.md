# Findings

English | [日本語](../ja/09-findings.md)

Results observed on ClickHouse Cloud and Google Cloud test environments from 2026-10-01 to 05.
Pub/Sub ClickPipes is in Private Preview and ClickHouse Cloud upgrades automatically, so the behavior described here may change.

## Environment

| Item | Value |
|---|---|
| ClickHouse Cloud | GCP asia-northeast1, 1 replica, memory autoscaling 8 to 32 GiB, release channel fast, 26.6.1.2191 |
| ClickPipes | Pub/Sub, JSONEachRow, 1 replica (0.125 vCPU, 0.5 GB), created with `clickhousectl` |
| Pub/Sub | Dedicated test topic, 7-day message retention |
| Input | Synthetic LogEntry from `loadgen/gen_logentry.py` (711 bytes on average; 2% late, 0.2% future, 0.2% missing timestamp, 0.5% resent entries) |
| Real logs | Cloud Logging of an internal GCP project (mostly audit logs, about 1.5 KB on average). Used only for parser correctness and CPU comparison |
| Local | clickhouse local 26.7.7.19 |

Completeness was checked with `verify/completeness.sh`, reconciling every message ID the load generator recorded from Pub/Sub responses with `MessageId` in L0 and L1.

## Creating the pipe and its destination

| Question | Result |
|---|---|
| Can an existing table be the destination? | Yes, with columns given by `--column` |
| Virtual column types | `_message_id String`, `_publish_time DateTime64(3)`, and `_attributes Map(String, String)` were accepted and populated |
| Can a Null engine table be the destination? | Yes. The pipe was Running and rows were written through the MV |
| Can the start position be chosen? | `latest`, `earliest`, or `timestamp` at creation. With `timestamp`, reading started at the given time (with topic retention enabled) |
| Pipe inserts | Synchronous INSERT (`async_insert = 0`), Native format, about every 5 seconds |
| Managed subscription | Named `clickpipes-<pipe id>`. 7-day message retention, 60 s ack deadline, ordering enabled, 31-day expiry when inactive |

A pipe created with `clickhousectl` and `--column` was recorded as `managedTable: true` in the API even though an existing table was specified.
Deleting that pipe left the destination table and the error table in place.
The Pub/Sub managed subscription disappeared within 2 minutes of deleting the pipe.
A pipe that was only stopped kept its subscription (unacked messages presumably accumulate up to the 7-day retention).

## Permissions

The MV `SQL SECURITY` mode and the permissions the pipe user needs were tested with a user that has INSERT only.

| MV definition | INSERT by an INSERT-only user |
|---|---|
| No SQL SECURITY clause (the Cloud default) | Failed. SELECT on the MV's source was required; a second-level MV also required SELECT on the intermediate table |
| `DEFINER = default SQL SECURITY DEFINER` | Succeeded, through both MV levels |
| `SQL SECURITY INVOKER` | Not allowed on MVs (error at creation) |

When the MV without a SQL SECURITY clause lacked permissions, rows were written to the source table but not past the MV.

The user of a pipe created with `clickhousectl` has `default_role`, so it never lacked permissions.
When choosing "Only destination" in the UI, create the MVs with a DEFINER.

## When an MV throws

The MV was changed with `MODIFY QUERY` so that `throwIf` raised on specific insertIds, and three such messages were published.

| Observation | Result |
|---|---|
| The failing batch (303 rows) | Written to L0, never reached L1 or the rollup |
| Retries | The same batch was retried after 10 s, 30 s, 70 s, then every 2 minutes. From the second attempt on, L0 deduplicated it (`DuplicatedInsertedBlocks = 1`) |
| Other batches | Kept flowing in parallel |
| Pipe state | Degraded once in 30-second polling, otherwise Running |
| Error table | Stayed at 0 rows |
| Recovery | The first retry after fixing the MV delivered it to L1. Zero missing and zero duplicates across all message IDs |

Nothing was lost because a block deduplicated in L0 is still passed to dependent MVs (the Cloud default `deduplicate_blocks_in_dependent_materialized_views = 1`).
With that setting at 0, the MV would presumably not run once L0 deduplicates the retry, and the rows would be missing from L1 (not tested).

### Left unfixed for more than 60 minutes

On another pipe, the same failure was left unfixed.

| Elapsed | Observation |
|---|---|
| About 60 minutes after the first failure | Messages of the failing batch were redelivered, and L0 held up to three copies (606 duplicates in L0). Part of the redelivered messages was also written to L1 as a separate batch |
| About 62 minutes | Inserts from this pipe stopped. About 15 minutes later its state was Failed. A Failed pipe ingests nothing |
| Fix the MV and `clickpipe start` | Back to Running within 2 minutes; unacked messages were redelivered and the L0 to L1 gap went to 0. Nothing was lost |
| After recovery | 100 entries of the stuck batch were written to L1 twice (once in the redelivery at 60 minutes, once after the restart) |

In this test, ingestion continued with the failure unfixed only for about 60 minutes after the first failure.
After that the pipe stopped, and `MessageId` duplicates remained after recovery.
The restart must happen within the managed subscription's message retention (7 days by default) (derived).

## Schema changes and switches

All were done under a 50 msg/s load.

| Procedure | Result |
|---|---|
| `ADD COLUMN` then `MODIFY QUERY` | 0 failed inserts. Old and new versions never mixed within one INSERT |
| Blue/Green (ORDER BY changed, boundary T on `_publish_time`, backfill from L0) | v2 received only rows from T on; after backfill, zero missing and zero duplicates. The rollup matched v1 too |
| Pipe swap (new pipe seeked to 10 minutes before T2) | Zero missing and zero duplicates in L1. The new landing table received 500 redeliveries, all before T2 and dropped by the boundary condition |
| Rebuilding a day with `REPLACE PARTITION` | L1 was replaced but the rollup kept old values. Rebuilding the rollup made them match |
| Rebuilding from L0 without deduplication | 493 duplicates from redeliveries came back into L1. `LIMIT 1 BY _message_id` brought it to 0 |
| `INSERT ... SELECT` with the MV's SELECT | Columns mapped by position and the insert failed with a type conversion error. Columns must be listed by name in table order |

## EXCHANGE and RENAME (26.6.1, manual inserts)

| Operation | Result |
|---|---|
| `EXCHANGE TABLES` on an MV's target | The MV kept writing to the original physical table (now under the other name) |
| `EXCHANGE TABLES` on an MV's source | The MV followed the name (it fired on inserts into the table that now had the name, not on the original table) |
| `RENAME TABLE` on an MV's source, then recreate under the original name | Inserts into neither the old nor the new name fired the MV, with no error |

## Parsing cost

Reading each LogEntry field with `JSONExtract*` (A) was compared with parsing once with `JSONExtract(_raw_message, 'Tuple(...)')` (B, `sql/30_logs_v1_mv.sql`).
B also changes some outputs, such as `Body` as `serviceName methodName` for audit logs and `METHOD STATUS URL` for HTTP-only logs.
All other columns matched A on 300,000 synthetic rows.

| Data | CPU of A | CPU of B | Ratio |
|---|---|---|---|
| 300,000 synthetic rows (local, 4 threads) | 2.0 s | 0.55 s | about 3.7x |
| 2 million real rows (Cloud, average of 2 runs) | 57.1 s | 20.9 s | about 2.7x |
| Reference: CAST to the JSON type (synthetic, main columns only) | 1.8 s | | |

Across the whole ingest path (pipe INSERT, L0, MV1, L1, MV2), CPU time was about 18 microseconds per message at 2,000 msg/s (synthetic logs, `UserTimeMicroseconds` in `system.query_log`).

## Load and latency

With the smallest pipe (1 replica, 0.125 vCPU), the publish rate was raised every 5 minutes.
Latency is from `_publish_time` to when the MV produced the row (`InsertedAt`).

| Publish rate | Median | p99 |
|---|---|---|
| About 200 msg/s | 2.7 s | 5.2 s |
| About 480 msg/s | 2.6 to 2.9 s | 5.2 s |
| About 980 msg/s | 2.7 to 2.8 s | 5.3 s |
| About 1,950 msg/s (about 1.4 MB/s) | 2.7 to 2.9 s | 5.3 s |

The backlog did not grow at any step.
The p99 of about 5 seconds presumably reflects the pipe inserting about every 5 seconds.
Higher rates (tens of MB/s) were not tested.

## Migrating an existing pipeline (real logs)

An existing pipeline that ingested an internal GCP project's Cloud Logging (landing table with `_raw_message` only, MVs splitting audit and GKE logs) was moved to this layout with the procedure in `sql/runbooks/06_migrate_legacy_pipeline.sql` (appendix A5 in [Operations](07-operations.md)).
The rate was about 18 msg/s (about 1.55 million entries a day, 96% of them k8s.io Lease update audit logs).

| Item | Result |
|---|---|
| Backfill | 7 days of the old landing table (about 17.8 million rows) in 40 runs of 6 hours each, about 13 seconds per run |
| Duplicates in the old landing table | Dozens per day (e.g. 2,603,218 identities for 2,603,287 rows) |
| Reconciliation | Old and new identity sets matched for every receive hour from 9/24 to 10/01 |
| Pausing and resuming the new pipe | Messages published during the pause arrived after the resume; 4 `MessageId` duplicates remained |
| Parser CPU with the `audit.*` attributes added | 18.8 s on 2 million real rows (20.9 s before; within measurement noise) |

Storage (compressed, per row):

| Layer | Existing pipeline | This layout |
|---|---|---|
| Landing table | 178 bytes (`_raw_message` plus the whole entry in a JSON-typed column) | 99 bytes |
| Main table | 54 bytes (audit logs only, ORDER BY (serviceName, principalEmail, timestamp)) | 86 bytes (including about 13% for text indexes) |

The main table grew mostly because of `OperationId`, which is a unique UUID per event in k8s.io audit logs (22% of the columns), the raw `ProtoPayload` (25%), and the attribute text indexes.
Dropping unneeded logs such as Lease updates with a sink exclusion filter cuts long-term storage substantially.

## Japanese full-text search

ClickStack turned search box words into `hasAllTokens(lower(Body), lower('word'))` and used the text index on `lower(Body)` (confirmed in query_log).
Counts from ClickStack over 35 minutes of synthetic logs (about 1.1 million rows):

| lower(Body) tokenizer | 「タイムアウト」 | "timeout" | Index size |
|---|---|---|---|
| Words (splitByNonAlpha) | 0 | 70,311 | 3.3 MiB |
| 2-character n-grams (ngrams(2)) | 92,517 | 70,311 | 15.1 MiB |
| Reference: counted with LIKE | 92,517 | 70,311 | ― |

- With the word tokenizer, a whole Japanese sentence became one token, and Japanese searches returned 0 rows without an error.
- An expression could have only one text index.
- With ngrams(2), one-character search terms returned 0 rows in both Japanese and English.
- Some search paths in ClickStack emitted `hasToken(lower(Body), lower('word'))` (searches from the MCP server). The ngrams(2) index was used for `hasToken` on Cloud 26.6 (11 of 333 granules) but only for `hasAllTokens` on clickhouse local 26.7. Check both forms with EXPLAIN on your version.
- `hasAllTokens` used the index's tokenizer only in WHERE. In the SELECT list, `countIf(hasAllTokens(...))` returned 0 for Japanese (clickhouse local 26.7.7; in WHERE it returned 1,736, the same as LIKE). Count in WHERE when comparing.

## Reconciling with the sink's export count

The hourly difference between Cloud Monitoring `logging.googleapis.com/exports/log_entry_count` (per sink) and L0 rows per publish hour was under 0.1% in each of three hours (alternating sign, 0.03% over the three hours).

## Bytes that drive Pub/Sub cost

The [price list](https://cloud.google.com/pubsub/pricing) charges $40/TiB each for publish and delivery (the first 10 GiB per month, shared by publish and delivery, is free; minimum 1 KB per request).
Volumes over three hours were measured in Cloud Monitoring with one all-logs sink and one running pipe.

| Item | Bytes | Metric |
|---|---|---|
| Billable Cloud Logging ingestion | 74.3 MB | `logging.googleapis.com/billing/bytes_ingested` |
| Bytes exported by the sink | 369.1 MB | `logging.googleapis.com/exports/byte_count` |
| Pub/Sub publish | 368.2 MB | `pubsub.googleapis.com/topic/byte_cost` |
| Pub/Sub delivery | 376.9 MB | `pubsub.googleapis.com/subscription/byte_cost` (streaming_pull) |

- Bytes sent to Pub/Sub were about 5 times the billable Cloud Logging volume. 74% were Admin Activity audit logs routed to `_Required`, which Cloud Logging does not bill, and 59% were Kubernetes Lease updates.
- In price, Pub/Sub (publish and delivery) came to about 78% of the Cloud Logging ingestion charge.
- For the logs Cloud Logging bills, the JSON sent to Pub/Sub was about 1.2 times the billable volume, so Pub/Sub would cost about 20% of the ingestion charge.
- On the delivery side, acks (55.3 MB) and ack deadline extensions (179.8 MB) were also counted in byte_cost. Whether they are billed was not confirmed.
- Counting Lease updates alone over one day (2026-10-04, two GKE clusters) gave 2.1 million messages, 2.71 GiB of message data. At the publish and delivery prices that is about $6.4 a month, or about $3 per cluster (a rough figure that ignores the free tier and the 1 KB minimum). The counted rows (`gcl_noise_1m_v1`) and the matching rows in L0 were both 2,103,762, with zero in L1.
- A stopped pipe's managed subscription had accumulated 1.7 million messages, 2.3 GB, 19 hours after the stop. Messages older than one day incur storage charges.

## Attribute Maps and indexes (against the ClickStack default schema)

Attributes use the Map type, as ClickStack officially recommends (the JSON type is beta in ClickStack and suited to small, stable key sets).

**SQL and index use for attribute filters** (Cloud 26.6, 400,000 rows)

- With `LogAttributeItems` (an ALIAS column of `key=value` strings) on the table, ClickStack turned attribute filters into `has(LogAttributeItems, 'key=value')`. The text index on that column applied, and 8,192 rows were read.
- Without the column, ClickStack generated `LogAttributes['key'] = 'value' AND indexHint(mapContains(...))`. In that form the `key=value` index did not apply; an index on `mapValues` did (clickhouse local 26.7).
- L1 therefore has `ResourceAttributeItems` and `LogAttributeItems` with their indexes, as in the default schema.

**Map serialization (`with_buckets`)** (Cloud 26.6, one day of real logs, 1.2 million rows, 2 to 12 attribute keys per row on average and 22 at most, median of 3 runs)

| Query | Basic | with_buckets (default) | with_buckets (forced split) |
|---|---|---|---|
| Filter on one key | 196 ms | 167 ms | 150 ms |
| Search with `has(LogAttributeItems, ...)` | 20 ms | 19 ms | 20 ms |
| Aggregate on one key | 177 ms | 211 ms | 126 ms |
| Read the whole Map | 181 ms | 180 ms | 440 ms |
| Storage (compressed) | 23.6 MiB | 23.5 MiB | 26.0 MiB |
| One INSERT | 4.4 s | 4.1 s | 5.6 s |

- With the default `map_buckets_min_avg_size = 32`, the average key count was under 32, so nothing was split and the layout was the same as basic.
- Forcing the split (threshold 0) made single-key queries 20 to 30% faster, but whole-Map queries 2.4 times slower, storage about 10% larger, and inserts almost 30% slower.
- L1 sets `with_buckets` and keeps freshly inserted parts basic. Only parts whose average exceeds 32 keys are split, automatically, during merges.

## Moving the main L1 (Blue/Green, 2026-10-02)

The L1 with the old schema (index on attribute values, word tokenizer for the body) was moved to `gcl_logs_v2` with the new schema (`key=value` indexes, ngrams(2) for the body, `with_buckets` Maps) following `sql/runbooks/03_blue_green.sql` (appendix A3 in [Operations](07-operations.md)).

- The MV feeding rows published from T on was created 5 minutes before T. The first v2 row was published 0.348 seconds after T, and the number of MessageIds from T on matched v1 (1,813).
- Rows before T were copied from v1 in 6-hour ranges, checking counts per range (18,921,930 rows in total). One count check failed and stopped the run, but it was before the copy, so the run resumed by skipping completed ranges.
- Daily counts, MessageId duplicates (641), and rollup totals matched between v1 and v2.
- The ClickStack source and the stable view were switched to v2. Attribute filters were generated as `has(LogAttributeItems, ...)`, narrowing rare values down to 1 of 333 granules.

## Parser v7 (strict envelope, loose payload)

v6 parsed L1 with audit logs in mind and listed LogEntry envelope fields by hand. v7 drops assumptions per log kind and puts envelope fields without a column into attributes without listing their names.

**Checks with differently shaped logs** (clickhouse local 26.7)

| LogEntry shape | v7 ServiceName | v7 Body | Attributes added |
|---|---|---|---|
| Non-audit protoPayload (App Engine, with httpRequest) | Module name | `GET 200 /items` | `http.responseSize`, `http.protocol`, `proto.type` |
| Same, without httpRequest | Module name | `[google.appengine.logging.v1.RequestLog] {...}` | `proto.type` |
| jsonPayload with httpRequest and no message (load balancer style) | resource type/log id | `GET 503 https://...` | `http.responseSize`, `http.cacheHit`, `http.referer` |
| Split entry | resource type/log id | textPayload | `entry.split` |
| With `otel`, `apphub`, `errorGroups`, `operation.first` | Service name | message | `entry.otel`, `entry.apphub`, `entry.errorGroups`, `operation.first` |
| No payload | resource type/log id | `[log id]` | None |
| Audit log | API service name | `service method` | `audit.*`, `proto.type` |

In v6, non-audit protoPayloads had an empty ServiceName and a single-space Body.

- On 300,000 synthetic rows, ServiceName, Body, and existing attributes matched v6, and the attribute count grew by 16%. INSERT CPU time went from 1.53 s to 1.78 s (16% more).
- After applying it to the main pipeline with `MODIFY QUERY`, failed inserts and stuck batches were 0. In real logs, `operation.first` and `operation.last` of GKE operation logs are now kept (v6 dropped them).

## Extracting from L1 versus a typed table (L2)

A table of GKE upgrade notifications (node pool, versions, count, failures, average duration) was built by extracting from L1 attributes at query time and compared with a typed table (9 days; L1 had 18.94 million rows).

| Built from | Result | Time | Rows read |
|---|---|---|---|
| L2 (typed table) | 6 rows | 13 ms | 55,000 |
| L1 (filtered by log id) | The same 6 rows | 623 ms | 18.94 million |
| L1 (filtered by ServiceName, 1 day) | ― | 159 ms | 1.1 million |

- The L1 sort key starts with a 5-minute bucket, so filtering by ServiceName barely reduces reads; the time range decides.
- Reads grow with the number of rows in the time range: 159 ms for one day (1.1 million rows) and 623 ms for nine days (18.94 million rows). At this scale, dashboards run well on L1 alone.

## Text index

`hasToken(lower(Body), 'timeout')` used `idx_lower_body`.
The plan was the same through the stable view (`gcl.logs`).

## Deployment procedures (Terraform and gcloud/clickhousectl, 2026-10-02)

Both procedures were run from creation to removal on a test project and service.
`cli/deploy.sh` and `cli/destroy.sh` were later removed from the repository; the same commands are in part 3 of the [Hands-on](06-hands-on.md).

| Procedure | Result |
|---|---|
| `terraform apply` (including the ClickStack source and dashboard) | Created 11 resources in about 50 seconds; the pipe was Running. A pipe into the existing L0 (`managed_table = false`) was accepted |
| `cli/deploy.sh` | Created everything in about 70 seconds; the pipe was Running. A second run skipped the topic, sink, role, service account, key file, and pipe |
| Publishing 600 synthetic messages and reconciling (both) | Zero missing and zero duplicates in L0. Only the mixed-in Lease updates stayed out of L1; L1 plus noise counts equaled L0, and the L3 total equaled L1. Real logs from the sink started arriving within minutes |
| ClickStack source (created by Terraform) | Searching 「タイムアウト」 returned logs with Japanese bodies |
| `terraform destroy`, `cli/destroy.sh` | The topic, sink, managed subscription, service account, and pipe were gone. The custom role remained soft-deleted (restorable) |

## Deploying to a new service in Tokyo (Terraform, 2026-10-05)

A new service (26.6, 8 GB memory) was created in GCP Tokyo (`asia-northeast1`) with `clickhousectl cloud service create`, and the [Setup](04-setup.md) steps were run against it from an empty state.
Message storage was pinned to Tokyo with `topic_storage_regions = ["asia-northeast1"]`, the sink filter matched no real logs, and only synthetic logs were published.

| Step | Result |
|---|---|
| `terraform plan` | 9 resources to add (before `terraform_data.subscription_cleanup` was added) |
| `terraform apply` | Done in about 57 seconds; the pipe was Running. Message storage was `asia-northeast1` only, with the label `managed-by=terraform` |
| Managed subscription | 60 s ack deadline, 7-day retention, ordering on, 31-day expiration |
| 600 synthetic messages (20% Lease updates) | No loss and no duplicates in L0. L1 (476) plus the noise counts (124) equalled L0, and the L3 total equalled L1. The GCE ServiceName was the VM name |
| `verify/checks.sql` | 0 stuck batches, 0 failed inserts, 0 `MessageId` duplicates, publish-to-insert p99 about 5.7 s |
| `terraform destroy` (without the wait) | Removed 9 resources, but the managed subscription was left behind, attached to the deleted topic (`_deleted-topic_`). Deleting the pipe returned in 0 seconds and the key and binding were removed right after |
| `terraform destroy` (with the wait) | Waited 23 seconds after deleting the pipe until the managed subscription was gone, then removed the key and binding. Nothing was left |

- The first `tools/chq.py` run against the new service made `clickhousectl` create a Query API endpoint and key.
- The same project held two older managed subscriptions attached to `_deleted-topic_`, dated before this test. The 2026-10-02 removal check may have missed this.

## Setup in the browser (2026-10-05)

The [Setup in the browser](05-setup-console.md) steps were run in the Google Cloud and ClickHouse Cloud consoles only, against a test project and a new service in Tokyo (Mini, 26.6).
The sink filter was replaced with one that matches no real logs after the screenshot was taken, and only synthetic logs were published.

| Step | Result |
|---|---|
| Topic | "Add a default subscription" was checked by default on the create page. Message storage could be restricted to `asia-northeast1` under Storage policy in the info panel of the edit page |
| Sink | Created in the console by an account with Owner access to the topic, the sink's writer identity (the project-wide `service-<project-number>@gcp-sa-logging.iam.gserviceaccount.com`) got publish permission on the topic (`roles/pubsub.publisher`) automatically |
| Custom role | The permission picker's filter accumulates conditions; the seven permissions were selected one at a time, removing the filter in between. The API showed all seven |
| SQL console | `sql/10` to `50` pasted into one query ran together with Run, creating four tables and three MVs |
| ClickPipe | "GCP Pub/Sub" was labelled Beta in the source list. With the existing L0 selected, the four virtual columns were mapped to the columns of the same names automatically and the JSON fields stayed unmapped. A sample fetch was required before the next step |
| Permission "Only destination" | The page warned "No access to Materialized Views". The pipe user had only SELECT, INSERT and similar grants on L0 and its error table (`system.grants`), yet with 600 synthetic messages (115 Lease updates) L0 had no loss or duplicates, L1 (485) plus the noise counts (115) equalled L0, and the L3 total equalled L1 |
| ClickStack source | Saved with the optional fields set as in Terraform; タイムアウト ("timeout") returned 42 rows. The GCE ServiceName was the VM name |
| Removal | After deleting the pipe and confirming its managed subscription was gone, the sink, topic, role binding, service account, role and service were deleted |

## Backfilling existing logs (2026-10-05)

The "Backfilling existing logs" procedure in [Operations](07-operations.md) and `sql/runbooks/10_backfill_from_gcs.sql` were tried on 3 hours of the test project's `_Default` bucket (2026-10-04 00:00 to 03:00 UTC).
The destination was a separate database with no pipe.
The same window had also reached the main L1 through the sink, so the two were compared row by row.

| Item | Result |
|---|---|
| Copy (`entries:copy`) | 151,192 entries, 48 files, 116 MB. 76 minutes from start to finish (10 queued). Progress seemed stuck at 71% for over 30 minutes, and no file appeared until just before completion |
| File layout | `<log id>/YYYY/MM/DD/<time range>_copy_log_entries_..._S0.json`, one file per hour. One LogEntry JSON per line, the same shape the sink publishes |
| Read check (runbook Step 2) | 151,192 lines, equal to the copy count. 0 lines that are not JSON, 0 duplicate LogEntry identities |
| Insert into L0 (`gcs()`, HMAC key) | Four one-hour chunks of receive time, 1.5 to 2.6 s each. L0 = L1 = L3 total = 151,192, 0 duplicates. Noise 0 (Lease updates go to `_Required`) |
| Comparison with the main L1 | 0 backfilled rows missing from the main L1. The 32,379 rows only in the main L1 were 32,376 Admin Activity and 3 System Event audit logs, both stored only in `_Required` |
| HMAC key | `system.query_log` kept the key ID; the secret was `[HIDDEN]` |
| Copy from `_Required` (same day, 00:00 to 00:10) | Succeeded: 16,300 entries, 2 files (Admin Activity, System Event), 23 MB, about 48 minutes. The 14,617 Lease updates equalled the main noise counts (14,617), and every other row was in the main L1 |

The boundary handling and rows older than the L0 TTL were checked on clickhouse local 26.7:

- 3,000 synthetic entries with the boundary in the middle of the receive times: the part after it was inserted as the pipe would, the rest with Steps 3 and 4 of the runbook. L1 (2,364) plus the noise counts (636) made 3,000, with 0 duplicate LogEntry identities. Without the L0 check of Step 4, 319 rows were duplicated in L1 and the noise counts grew by 81.
- 10 rows dated 20 days ago in a table set up like L0 (7-day TTL, `ttl_only_drop_parts = 1`): 10 right after the insert, 0 after 3 s; they stayed with background merges stopped. The MVs run on the INSERT, so L1 got them.
- On Cloud 26.6 with the same table and an MV, `system.part_log` showed a `TTLDropMerge` 0.1 s after the inserted part (10 rows), and the MV target had all 10 rows.

## Final check (2026-10-06)

After the final-review fixes, the Terraform steps of [Setup](04-setup.md) and part 2 of the hands-on were run against a Tokyo service with `topic_storage_regions = ["asia-northeast1"]`.

| Step | Result |
|---|---|
| `terraform apply` | About 69 seconds, 10 resources, pipe Running |
| 3,000 synthetic messages (20% Lease updates, 1% repeated content) | No loss in L0. L0 3,050 = L1 2,428 + noise counts 622, L3 total = L1. `MessageId` duplicates (Pub/Sub redeliveries): 50 in L0, 45 in L1 |
| Adding the L2 (with the wait for T) | The wait ended 3 seconds after T. Distinct `MessageId`s were 668 in both the L2 and the L1 audit logs; L1 had 6 more rows, all redeliveries |
| Adding the L3 | L3 total and L1 row count both 8,405 |
| `verify/checks.sql` | 0 stuck batches, 0 failed inserts |
| `terraform destroy` | Waited 24 seconds for the managed subscription to go, then removed the key and binding. Nothing was left |
| `tools/chq.py`, `verify/completeness.sh` | Run from the top of the repository; `clickhousectl` used the API key from the environment |
| Hands-on part 3 (gcloud and clickhousectl) | Run as written from creation to removal. Key creation right after the service account was created failed with `NOT_FOUND` and succeeded on a retry 10 seconds later. A pipe created with `clickhousectl` 0.4.2 without `--enable-ordering` still had ordering enabled on its managed subscription. 6,000 synthetic messages, no loss, 200 redelivery duplicates in each of L0 and L1. The managed subscription was gone 22 seconds after the pipe was deleted. The writer identity of the gcloud-created sink was also the project-wide `service-<project-number>@gcp-sa-logging.iam.gserviceaccount.com` |

## Workload identity (2026-10-07)

ClickPipes workload identity (Private Preview) was tested in the test environment (GCP Tokyo) with the feature enabled for the organization, through the OpenAPI and ClickHouse Terraform provider v3.35.0; the Terraform switch was retested with v3.37.0 on 2026-10-08.

| Step | Result |
|---|---|
| Service context (`clickpipes/context`) | `gcpWorkloadIdentity.supported` and `ready` both true; the identity to grant is `ch-<id>@clickpipes-production.iam.gserviceaccount.com` |
| New pipe through the OpenAPI | Created with `SERVICE_ACCOUNT_WORKLOAD_IDENTITY` after granting the custom role. 1,200 synthetic messages, no loss in L0. The managed subscription was gone 22 seconds after the pipe was deleted |
| Switching a key-based pipe with PATCH | Only the authentication was sent, while synthetic messages flowed. Same pipe and managed subscription, Running throughout, 4,800 messages with no loss. Ingestion continued after the key's service account was deleted (1,800 messages, no loss) |
| New deployment with Terraform (`clickpipes_auth = "workload_identity"`) | 8 resources, pipe Running, no loss with synthetic messages. `terraform destroy` removed the 8 resources and left nothing |
| Switching from a key with Terraform (v3.35.0) | Provider v3.35.0's pipe update also sends the unchanged `format` and failed with `format is immutable for Pub/Sub sources and cannot be changed via PATCH`. The old binding and key were removed before the pipe update, so the pipe went Degraded and 1,000 messages did not arrive. After a PATCH it was Running again in about 20 seconds, and with those 1,000 there was no loss. Switching the pipe with a PATCH and then running `terraform state rm` and `terraform import` let the next apply succeed. The provider bug is [#745](https://github.com/ClickHouse/terraform-provider-clickhouse/issues/745), fixed in v3.37.0 |
| Switching from a key with Terraform (v3.37.0, no `create_before_destroy`) | One apply with `clickpipes_auth` changed while 10 synthetic messages per second flowed (about 46 seconds). The old key and binding went first; the pipe was updated about 20 seconds later. The pipe stayed Running until the update, then went through Provisioning for about 13 seconds back to Running |
| Switching back to the key (v3.37.0) | One apply created the service account, key and binding, switched the pipe back to the key, then removed the workload identity binding |
| Switching from a key with Terraform (v3.37.0, with `create_before_destroy`) | Order: workload identity binding, pipe update, then removal of the old key, binding and service account (about 25 seconds). Across the three switches, all 4,800 messages sent arrived in L0. 400 redelivery duplicates in L0 and L1; distinct `MessageId`s in L1 matched at 4,800. `terraform destroy` removed 8 resources and left nothing |
| Main pipe of the test environment | Switched with PATCH and stayed Running for 5 minutes. The old key and binding were deleted about 22 minutes later; ingestion continued |
| In the browser (steps 5 and 7 of [Setup in the browser](05-setup-console.md)) | Choosing "Workload identity" under "Authentication method" showed the service account to grant. After granting the custom role with "Grant access" in IAM, the connection check and the topic list passed. Running about 30 seconds after creation; the 3,800 synthetic messages sent after creation arrived in L0 and L1 with no loss |
| `clickhousectl` | 0.4.2 (2026-09-03) requires a key file and cannot create workload identity pipes. 0.5.0 (2026-10-22) added support. 0.6.1 created workload identity pipes for Pub/Sub and object storage (2026-12-07) |

## Partition granularity (2026-12-01)

To back "Choosing the partition key" in [Design](01-design.md), three tables with the same columns and indexes as L1 and a different `PARTITION BY` were compared. The tables hold a small daily volume.

| Item | Value |
|---|---|
| ClickHouse Cloud | GCP asia-northeast1, 1 replica, autoscaling, 26.8.1 |
| Tables | `tune.part_day` (`toDate(Timestamp)`), `tune.part_week` (`toMonday(Timestamp)`), `tune.part_month` (`toYYYYMM(Timestamp)`). Sort key, 400-day TTL, `ttl_only_drop_parts = 1` and the six text indexes are the same as L1 |
| Data | One day of synthetic logs (50 million rows, 6 services) with the timestamps stretched 400 times to cover 2025-09-27..2026-10-31. About 125,000 rows (about 5 MiB) per day |
| Load | 8 `INSERT ... SELECT` statements per table, each 6.25 million rows covering 50 days. `max_insert_threads = 4` |
| Queries | 3 runs each; times are the median. `use_query_condition_cache = 0` |
| Amount read and time | `read_rows`, `query_duration_ms`, `memory_usage` and `ProfileEvents['SelectedParts']` in `system.query_log` |

State about 30 minutes after the load:

| Item | Daily | Weekly | Monthly |
|---|---|---|---|
| Partitions | 370 | 53 | 13 |
| Active parts | 503 | 155 | 55 |
| Parts per partition (average, maximum) | 1.36, 3 | 2.92, 5 | 4.23, 7 |
| Part size (average) | 3.54 MiB | 11.49 MiB | 33.26 MiB |
| Rows | 46,250,000 | 46,250,000 | 47,352,128 |
| Size | 1.74 GiB | 1.74 GiB | 1.79 GiB |
| Expired rows still stored (right after the load) | 71,844 (1 day) | 71,844 (1 day) | 1,173,972 (11 days, the oldest from 2025-10-01) |
| Time per INSERT (average) | 15.0 s | 11.8 s | 11.8 s |
| INSERT memory (peak) | 3.32 GiB | 2.70 GiB | 2.69 GiB |

- Each INSERT spans 50 days, so the load is close to a backfill. The difference under continuous ingest from a pipe was not measured.
- Regular merges ran only on the monthly table: 6 merges, 18.4 million rows, 57.6 seconds in total. The part counts of the daily and weekly tables are from before any regular merge ran.
- Rows before 2025-10-27 were already past the TTL when they were inserted. Parts in which every row had expired were dropped within seconds of the INSERT (`merge_reason = 'TTLDropMerge'` in `system.part_log`, 0 rows): 40 times for daily, 12 for weekly, 6 for monthly.
- What the daily and weekly tables kept are rows of the cutoff day (2025-10-27). That day is a Monday, the first day of a weekly partition. How many days the weekly table keeps when the cutoff falls in the middle of a week was not tested.
- The October 2025 partition of the monthly table kept 2 inserted parts (1,030,336 and 696,792 rows), each holding both expired and unexpired rows. They are expected to be dropped when their last rows expire, on 2026-12-04 and 2026-12-05 (not tested).

Query results, in the order daily, weekly, monthly:

| Query | Range | Selected parts | Time (ms) | Rows read |
|---|---|---|---|---|
| ERROR count per day | 1 day | 1, 1, 1 | 19, 11, 10 | 125,000, 131,793, 131,793 |
| | 30 days | 45, 14, 6 | 83, 76, 68 | 3,750,000, 3,758,719, 3,752,120 |
| | 365 days | 495, 154, 53 | 843, 719, 808 | 45,625,000, 45,625,472, 45,625,000 |
| Latest 200 rows of one service | 1 day | 1, 1, 1 | 11, 10, 9 | 20,624, 26,018, 26,018 |
| | 30 days | 45, 14, 6 | 49, 23, 17 | 925,880, 326,992, 123,785 |
| | 365 days | 495, 154, 53 | 614, 235, 62 | 16,078,576, 5,657,425, 1,370,459 |
| Count of `hasAllTokens(lower(Body), 'timeout')` | 1 day | 1, 1, 1 | 18, 16, 11 | 125,000, 131,793, 131,793 |
| | 30 days | 45, 14, 6 | 76, 59, 65 | 3,276,307, 3,590,182, 3,553,890 |
| | 365 days | 495, 154, 53 | 861, 596, 654 | 41,817,337, 43,934,037, 44,459,387 |
| `InsertId` match (no time filter) | All | 503, 155, 55 | 1,263, 1,417, 1,259 | 46,250,000, 46,250,000, 47,352,128 |

- For the aggregation, the full-text search and the `InsertId` match, rows read and time hardly changed with the granularity.
- The latest-200 query reads from every selected part. Over 365 days it read 32,482, 36,737 and 25,858 rows per selected part. Memory was 88.6 MiB, 40.8 MiB and 21.1 MiB over 30 days, and 1.26 GiB, 453.5 MiB and 134.8 MiB over 365 days. This is the query the ClickStack search screen sends ("2. Sort the latest N rows by the sort key" in [tuning in operation](11-advanced-tuning.md)).
- At 125,000 rows per day, a 5-minute bucket of the sort key holds about 434 rows, less than one granule. Tables with a larger daily volume were not measured.
- Synthetic logs have shorter strings than production logs, so the times come out shorter than in production. Compare the amounts read and the ratios between granularities.

`MATERIALIZE INDEX ... IN PARTITION` on the newest partition. A mutation runs per part, so the times and memory are per part.

| Table | Partition | Rows and parts | Bloom filter (`InsertId`) | Text index (`lower(Body)`) |
|---|---|---|---|---|
| Daily | `2026-10-31` | 125,000 rows, 1 part | 433 ms, 81.81 MiB | 2,304 ms, 81.56 MiB |
| Weekly | `2026-10-26` | 750,000 rows, 3 parts | 1,041 to 2,682 ms, 112.47 to 216.61 MiB | 2,983 to 4,999 ms, 112.40 to 216.49 MiB |
| Monthly | `202610` | 3,875,000 rows, 6 parts | 6,708 to 10,177 ms, 219.76 to 258.24 MiB | 3,649 to 5,123 ms, 220.70 to 305.12 MiB |

The 6 parts of the monthly partition ran at the same time.

Parts per partition in the main L1 of the test environment (daily partitions, real logs), counted from `system.parts` on 2026-12-01:

| Partitions | Count | Parts (minimum, average, maximum) | Size per day (average) |
|---|---|---|---|
| 0 to 1 day old | 2 | 8, 10.5, 13 | 212 MiB |
| 2 to 7 days old | 6 | 4, 6.3, 9 | 231 MiB |
| 8 to 30 days old | 23 | 2, 3.7, 6 | 265 MiB |
| 31 to 68 days old, 100 MiB to 1 GiB per day | 30 | 2, 3.2, 5 | 242 MiB |
| 31 days or older, 1 GiB or more per day | 8 | 3, 3.5, 4 | 10.6 GiB |

- 44 partitions older than 30 days with less than 1 MiB per day are left out of the table.
- There are no partitions older than 68 days at about 250 MiB per day yet.
- The per-minute aggregate table has 113 partitions and 177 parts, 7.27 MiB in total. Partitions 2 days old or older have 1 or 2 parts.

The SQL and the script used are in `verify/partitioning/`. The source synthetic logs (`tune.logs`) are created with `verify/query_patterns/10_gen_logs.sql`.

## Moving a subset of logs between routes (2026-12-07)

The "Moving a subset of logs to a Cloud Storage route, and back" procedure in [Operations](07-operations.md) and `sql/runbooks/11_move_subset_to_gcs_route.sql` were tried on a test project and service (GCP Tokyo).
The subset was the firewall logs (110 to 250 entries per minute), with T at 13:30:00 and T2 at 13:55:00.
For comparison, logs that stayed on the Pub/Sub route (62 entries per minute) went through the same Pub/Sub sink.
The destination was a database separate from the main pipeline, and the pipes used workload identity.
All times are UTC.

| Time | Action |
|---|---|
| 12:06:35 | Cloud Storage sink created with filter F |
| 12:53:50 | Exclusion (F and `timestamp` from 13:30:00) added to the Pub/Sub sink, 36 minutes before T |
| 13:07:45 to 13:07:47 | The two files for the 12:00 hour were written to the bucket |
| 13:10:01 | Object storage ClickPipe created (unordered mode, no initial load, 1 replica, 0.125 vCPU, 0.5 GB) |
| 13:30:00 | T |
| 13:32:36 to 13:32:39 | The condition `timestamp` before 13:55:00 added to the Cloud Storage sink filter and to the exclusion, 22 minutes before T2 |
| 13:55:00 | T2 |
| 14:07:01 to 14:09:45 | The two files for the 13:00 hour were written, and loaded 13 and 31 seconds later |
| 15:11:00 to 15:11:02 | Cloud Storage sink deleted, then the exclusion removed |

| Item | Result |
|---|---|
| Comparison with Cloud Logging (13:00:00 to 14:02:00, by `insertId`) | 10,856 entries in Cloud Logging; 10,856 rows and 10,856 distinct `InsertId` values in L1. 0 rows only in L1, 0 minutes with a different count, 0 duplicates |
| Rows by route | The 5,922 rows before T all through Pub/Sub, the 3,822 rows from T up to T2 all through Cloud Storage, the 1,112 rows from T2 all through Pub/Sub |
| Rows on the wrong side of a boundary | 0 through Pub/Sub from T up to T2, 0 through Cloud Storage before T, 0 through Cloud Storage from T2 |
| Files for the hour that contains T (the two 13:00 files) | 9,744 entries, equal to the 9,744 Cloud Logging entries from 13:00:00 to 13:54:59. The MV passed the 3,822 from T into L0 |
| When files were written | 12:00 hour at 13:07:45 and 13:07:47; 13:00 hour at 14:07:01 and 14:09:45 |
| Time until rows arrive | About 10 minutes to 1 hour 10 minutes after the entry's timestamp |
| Per-minute rollup | Over the 70 minutes from 13:00 to 14:10 (all logs), 16,718 rows in L1 and a rollup total of 16,718. 0 minutes with a different count |
| Logs that stayed on Pub/Sub | Kept arriving at 62 rows per minute |
| Around the clean-up (14:50:00 to 15:24:00, by `insertId`) | 6,374 entries in Cloud Logging; 6,374 rows in L1, all through Pub/Sub. 0 rows only in L1, 0 minutes with a different count, 0 duplicates. The logs that stayed on Pub/Sub kept arriving at 62 rows per minute |
| Between the two comparisons (14:02:00 to 14:50:00, by `insertId`) | 7,770 entries in Cloud Logging; 7,772 rows and 7,770 distinct `InsertId` values in L1. Two entries at 14:21 arrived twice through Pub/Sub, each with two different `MessageId` values, 49 minutes after the last sink change (13:32) |
| Late entries and append files | The entries with a `timestamp` from T up to T2 stayed at 3,822, the last received at 13:55:05. By 15:25 neither a file for the 14:00 hour nor an append file (`An`) had been written |

How long a new sink or a filter change takes to apply was measured by comparing the entries around each change with Cloud Logging by `insertId`.
Rows 2 and 3 used a separate Pub/Sub sink and subscription created for the check.
In every case, the entries that were not delivered fell in the first minutes after the change.

| Change | Not delivered per minute (not delivered/total) | Last entry not delivered |
|---|---|---|
| Cloud Storage sink created (12:06:35) | 12:07 207/208, 12:08 187/210, 12:09 162/211, 12:10 89/202, 12:11 24/174, 12:12 3/183. 0 from 12:13 | About 5 min 32 s after creation |
| Pub/Sub sink filter changed (12:47:35, to pass `timestamp` from 12:49:00 up to 13:04:00) | 12:49 158/186, 12:50 126/185, 12:51 65/175, 12:52 9/148, 12:53 2/151. 0 from 12:54 to 13:03 | About 5 min 41 s after the change |
| Filter of the same sink changed (13:09:55, to pass `timestamp` from 13:11:00) | 13:11 210/217, 13:12 169/224, 13:13 108/245, 13:14 35/231, 13:15 12/223, 13:16 1/234. 0 from 13:17 to 14:09 | About 6 min 45 s after the change |

- For row 2, the Cloud Monitoring metric `logging.googleapis.com/exports/log_entry_count` equalled the delivered count (2,298).
- In the route change itself, the sinks were changed 36 minutes before T and 22 minutes before T2, so the boundaries were not affected.

About the pipe and `clickhousectl`:

- The first file of a new Cloud Storage sink was written about an hour after the sink was created (7 minutes into the next hour).
- Creating a continuous pipe on an empty bucket failed with `BAD_REQUEST: No objects found in the bucket.`
- The pipe created without the initial load loaded the two 12:00 files (8,513 rows) about a minute after it was created (13:11:13). Their notifications had been in the notification subscription since before the pipe was created (13:07). All entries were before T, and the MV passed 0 rows into L0.
- The object storage pipe wrote to a copy of the destination table and its MVs, then moved partitions into the destination. A later change to an MV did not take effect until the pipe was stopped and resumed.
- With `clickhousectl` 0.6.1, `--managed-table false` failed with `BAD_REQUEST: Table definition is required for ClickPipes managed tables`. With neither `--managed-table` nor `--table-definition-file`, and only `--column` (plus `--field-mapping` for object storage), it created a Pub/Sub pipe, a one-off object storage pipe and a continuous object storage pipe into existing tables. All used workload identity.

## Building the Cloud Storage route (Terraform, 2026-12-10)

A configuration with `gcs_route_filter` was applied to a new database on a service in the Tokyo region.
The sink filter matched firewall logs and `stderr` logs, and `gcs_route_filter` matched the firewall logs.
Authentication used a service account key.

| Time (UTC) | What was done, what happened |
|---|---|
| 07:03:19 to 07:04:14 | First apply. 20 resources created |
| 08:08:30 | Cloud Logging wrote the first files (the 07:00 hour) |
| 08:09 | Second apply with `gcs_pipe_enabled = true`. The pipe was created and Running |
| 08:10:32 | The pipe loaded the two files of the 07:00 hour (9,363 rows) |

- The entry counts from 07:10 to 08:00 matched between Cloud Logging and L1.
  The firewall logs had 8,718 entries, all through Cloud Storage.
  The `stderr` logs had 13,241 entries, all through Pub/Sub.
  No `InsertId` appeared twice.
- The exclusion on the Pub/Sub sink was created together with the sink.
  No firewall log arrived through Pub/Sub.
- The notifications for the files of the 07:00 hour were in the notification subscription before the pipe existed.
  The pipe, created without an initial load, loaded them about one minute after it was created.
- The files of the 08:00 hour were loaded at 09:07 and 09:10.
  The counts for that hour also matched Cloud Logging (11,712 firewall log entries and 23,157 `stderr` log entries).
- With `scaling.replicas` on an object storage pipe, the sizing call after creation failed with `UNPROCESSABLE_CONTENT: replicas count is not supported for this source type` (provider 3.37).
  The pipe itself was created but did not enter the Terraform state.
  Without `scaling`, the pipe is created with 0.125 vCPU and 0.5 GiB.
- Without `settings`, the API returned the default (`object_storage_concurrency = 2`), so every plan showed a change.
  Applying that change failed with `BAD_REQUEST`.
  Writing the default in `settings` removed the change.
- An object storage pipe with Workload Identity was not tried from Terraform.

## Not tested

- Replicas needed at tens of MB/s
- Real logs from sources other than GKE (such as Cloud Run request logs); synthetic logs were used instead
- Weekly and monthly partitions on tables with a large daily volume (tens of GiB or more)
- How merges settle in weekly and monthly partitions under continuous ingest
- Loading the files a Cloud Storage sink appends later (the `An` files), and how long to wait before removing the Cloud Storage route. No such file appeared in testing
- Key-file authentication for the object storage ClickPipe
- More than one subset moved, each with its own boundary times
- Continuous ingest of the files Cloud Logging writes in the default (lexicographical) mode
