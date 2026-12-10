# Design

English | [日本語](../ja/01-design.md)

This document explains the design decisions for ingesting Google Cloud Logging logs into ClickHouse Cloud with Pub/Sub and ClickPipes, and searching and visualizing them in ClickStack.
The configuration is one example; adjust it to your log types, volumes, and retention requirements.

> The behavior described here was observed on ClickHouse Cloud 26.6 with Pub/Sub ClickPipes (Private Preview).
> Private Preview features may change in behavior and pricing before general availability (GA).
> "(verified)" marks behavior observed on real services, "(docs)" marks statements from official documentation (the link is the source), and "(PoC)" marks items to confirm in your own environment.
> Test conditions and numbers are in the [findings](09-findings.md).

Decisions for your environment and size estimates are in [Planning](02-planning.md), cost estimates are in [Estimating cost](03-cost.md), deployment is in [Setup](04-setup.md), a guided run is in the [Hands-on](06-hands-on.md), and procedures are in [Operations](07-operations.md).

## Key points

- **Architecture**: a Cloud Logging sink sends every log to Pub/Sub, and ClickPipes ingests them into ClickHouse Cloud. Two layers are required: L0 keeps the messages as delivered, and L1 is the table you search.
- **Usage**: every kind of log lands in L1, so search, value extraction, and dashboards start in L1. Typed tables per log kind (L2) and aggregate tables (L3) are added only when L1 cannot meet a requirement.
- **When Cloud Logging costs go down**: sending logs to Pub/Sub does not by itself reduce Cloud Logging costs. Costs drop when you stop storing logs in the `_Default` bucket. Before that, list the features that depend on the logs in `_Default`.
- **Size**: derive the ingest rate from the billable Cloud Logging volume, and size the ClickPipes replicas and the service with the official guidelines. The ClickPipes default (one replica of the smallest size) is meant for trials and may not keep up with production volume.
- **New costs**: Pub/Sub throughput, ClickPipes, and ClickHouse Cloud. Pub/Sub charges also apply to logs that Cloud Logging does not bill, so measure while running both paths in parallel ([Estimating cost](03-cost.md)).
- **Japanese search**: with a 2-character n-gram full-text index on the body, ClickStack can search Japanese words.
- **Decisions for your environment**: target projects, retention per log kind, who can see what, and what to do with past logs ([Planning](02-planning.md)).

## Overview

```mermaid
flowchart LR
  CL["Cloud Logging<br/>every log of the project"] -->|"Log Router sink"| T["Pub/Sub topic<br/>no message retention"]
  T -->|"managed subscription"| CP["ClickPipe<br/>inserts virtual columns only"]
  subgraph CH["ClickHouse Cloud"]
    direction LR
    L0["L0 landing<br/>as received"] -->|"MV parses"| L1["L1 search<br/>envelope as columns, payload as attributes"]
  end
  CP --> L0
  L1 --> CS["ClickStack<br/>search and dashboards"]
```

```mermaid
flowchart LR
  L0["gcl_landing_v1<br/>L0, 7-day TTL"]
  MV1(["gcl_logs_v1_mv<br/>parse, drop noise"])
  L1["gcl_logs_v1<br/>L1, 400-day TTL"]
  NMV(["gcl_noise_1m_v1_mv<br/>count noise only"])
  N["gcl_noise_1m_v1<br/>noise counts per minute"]
  RMV(["gcl_logs_1m_v1_mv"])
  L3["gcl_logs_1m_v1<br/>L3, counts per minute"]
  L2MV(["L2 MV"])
  L2["L2 typed table<br/>e.g. audit_events_v1"]
  L0 --> MV1 --> L1 --> RMV --> L3
  L0 --> NMV --> N
  L0 -.-> L2MV -.-> L2
  classDef opt stroke-dasharray: 5 5
  class L2MV,L2 opt
```

Boxes are tables, rounded boxes are MVs, dashed ones are optional (built only when L1 cannot meet a requirement).
The L2 MV reads L0, not L1.

| Layer | Required | Contents | Changes during operation | SQL |
|---|---|---|---|---|
| L0 | Yes | The LogEntry as delivered. Source for rebuilding L1 and L2 | None | `sql/10_landing_v1.sql` |
| L1 | Yes | The LogEntry envelope (time, severity, log name, resource, and so on) as columns, the payload as attributes. No assumptions per log kind, so any log fits | Rare | `sql/20_logs_v1.sql`, `sql/30_logs_v1_mv.sql` |
| L2 | No | Typed table for one kind of log | Created or reworked when a requirement appears | examples in `sql/examples/` |
| L3 | No | Aggregates of L1 or L2 | Added when a requirement appears | `sql/40_rollup_1m_v1.sql` |
| Noise counts | No | Per-minute counts of logs kept out of L1 | When a noise rule is added | `sql/50_noise_rollup_v1.sql` |

## Daily use: start with L1

- **Search**: words typed in the ClickStack search box are matched with the full-text index on the body. Attributes such as `audit.principalEmail` are filtered as `key:value`.
- **Extracting values**: values can be extracted from attributes at query time for tables and charts. For example, `extract(LogAttributes['resource'], '/nodePools/([^/]+)')` gives the node pool name and `parseDateTime64BestEffortOrZero(LogAttributes['startTime'])` gives a timestamp.
- **Dashboards**: a table of GKE upgrade notifications (node pool, versions, count, failures, average duration) built from L1 alone returned the same result as the one built from a typed table. (verified)
- The main source maps Service Name to `ServiceName`, Severity to `SeverityText`, Body to `Body`, and attributes to `LogAttributes` and `ResourceAttributes` (`terraform/clickstack.tf`).
- If you build an L2, register it as a separate source.

The screens below use synthetic logs.
The Japanese words in them come from the synthetic messages.

**Searching a Japanese word**: typing 「タイムアウト」 ("timeout") lists the matching logs with a count over time.

![Searching a Japanese word in ClickStack](../images/search-ja.png)

**Event Patterns**: groups bodies by shape and sorts them by count. Useful for choosing noise rules.

![Event Patterns](../images/patterns.png)

**Dashboard**: counts, share of ERROR and above, HTTP latency, trends by service and severity, and a list of logs containing a word on one screen (`terraform/clickstack/dashboard.json.tftpl`).

![Example dashboard](../images/dashboard.png)

### Filtering by environment (project) and location (region)

When one table holds logs from several projects, filter the project by a prefix match on `LogName` and the location by the resource labels (`ResourceAttributes`).

- **Project**: filter on whether `LogName` starts with `projects/<project id>/` (`startsWith(LogName, 'projects/<project id>/')`). `logName` starts with `projects/`, `organizations/`, `folders/` or `billingAccounts/`; even if a project number was used when writing, the exported entry carries the project ID ([LogEntry](https://cloud.google.com/logging/docs/reference/v2/rest/v2/LogEntry)). For aggregated sinks, the official procedure filters projects with `logName:"projects/PROJECT_ID/logs/"` ([aggregated sinks](https://cloud.google.com/logging/docs/export/aggregated_sinks)). Including the trailing `/` keeps projects whose names share a prefix apart (`app-dev2` for `app-dev`).
- **`ProjectId` column**: set from `logName` alone; the aggregate tables (L3 and noise counts) carry it too. Logs under `projects/` get the project ID; other logs get `organizations/<organization id>`, `folders/<folder id>` or `billingAccounts/<billing account id>` (project IDs cannot contain `/`, so they stay distinct). For project logs, `ProjectId = '<project id>'` matches the same rows as the prefix match above, and the aggregate tables, which have no `LogName`, are split by this column. The resource label (`resource.labels.project_id`) is not used because some logs carry the project number there, which would split one environment into its ID and its number: in the test environment, maintenance events (`maintenance.googleapis.com/maintenance_events`, `gke_nodepool` and `gce_instance`) and Apps Script logs, about 17,000 a day. The label values stay as Cloud Logging wrote them, so where a number is needed, read `ResourceAttributes['project_id']` (only those logs carry it).
- **Region and zone**: not normalized into columns; the Cloud Logging resource labels stay as they are in `ResourceAttributes`. Cloud Logging defines the key name and granularity of the location per resource type ([Monitored resource types](https://cloud.google.com/logging/docs/api/v2/resource-list)), so normalizing it in an MV would need a fix for every new resource type. Handle it with an expression at query time instead.

In the test environment's real logs (mostly GKE and GCE, one day), the location labels were:

| Resource type (examples) | Key | Granularity |
|---|---|---|
| `k8s_container`, `k8s_node`, `k8s_cluster`, `k8s_pod`, `gke_nodepool`, `cloud_run_revision`, `cloud_run_job`, `gcs_bucket` | `location` | Region (`asia-northeast1`) or zone (`asia-northeast1-a`, e.g. containers of a zonal cluster). GCS multi-regions such as `US` |
| `gce_instance`, `gce_disk` | `zone` | Zone |
| `cloud_function` | `region` | Region (per the official list; none in the test environment's real logs) |
| `service_account`, `project`, `pubsub_topic`, `pubsub_subscription`, `audited_resource` | None | Resources that belong to no region |

**ClickStack search**: switch the search box to SQL and use prefix matches. GCE keeps its location under the `zone` key, so list it next to `location` to cover a region:

```sql
startsWith(LogName, 'projects/<project id>/')
  AND (startsWith(ResourceAttributes['location'], 'asia-northeast1') OR startsWith(ResourceAttributes['zone'], 'asia-northeast1'))
```

`LogName` and `ProjectId` are both `LowCardinality`, so the comparison runs once per distinct value. On one day of the test environment (about 2.5 million rows), `ProjectId = ...` and `startsWith(LogName, ...)` differed by a few milliseconds (neither is in the sort key, so both read the same data). (verified)

`key:value` in Lucene (the default search) is a substring match. `ResourceAttributes.location:asia-northeast1` conveniently matches the region and its zones, but `LogName:<project id>` also matches other projects whose names overlap, so use the SQL prefix match for projects.

**SQL and dashboards** can aggregate by region with this expression (zones lose their `-a` suffix). Resources without a location label give an empty string. The same expression works as a Group By in ClickStack charts and tables. (verified)

```sql
SELECT
    ProjectId,
    replaceRegexpOne(coalesce(nullIf(ResourceAttributes['location'], ''), nullIf(ResourceAttributes['zone'], ''),
                              nullIf(ResourceAttributes['region'], ''), ''), '-[a-z]$', '') AS Region,
    count() AS rows
FROM gcl.gcl_logs_v1
WHERE Timestamp > now() - INTERVAL 1 HOUR
GROUP BY ProjectId, Region
ORDER BY rows DESC;
```

If you filter or aggregate by region often, put this expression into a derived column of your L1 (appendix A1 of [Operations](07-operations.md)) or into an L2.

## When to build an L2

An L2 is optional.
Build one only when one of the signals below applies.
Otherwise, search L1 and extract values into tables and charts.

| Signal for an L2 | Try first |
|---|---|
| A screen used daily exceeds its target response time (e.g. a few seconds) on L1 | Narrow the time range. Use an L3 aggregate |
| You often filter on a column (an audit log operator, a node pool) and the L1 sort key cannot skip data for it | Consider whether the value can be expressed through a column already in the L1 sort key (such as `ServiceName`) |
| Time or number calculations are heavy or error-prone to write in every query, or are used in alert conditions | Write the expression once in a dashboard tile |
| You need separate retention, access, or deletion rules per log kind | None (an L2 separates them) |
| You need deduplicated results or only the latest state | Use `LIMIT 1 BY` at query time |

- The amount L1 reads is mostly set by the number of rows in the time range. A table extracted from L1 took 0.16 s for one day (1.1 million rows) and 0.6 s for nine days (18.94 million rows). The same table from a typed table took 13 ms. (verified)
- Do not build an L2 for one-off investigations, low-volume logs, or logs whose payload shape is not stable.
- Add an L3 when long-range trend charts must be fast or when aggregates must be kept longer than rows.

How to build L2 and L3 is in [Operations](07-operations.md).

## Design details

### Principles

| Principle | Reason |
|---|---|
| The pipe only writes raw messages to L0; parsing happens in MVs | Parsing can change without recreating the pipe. MVs can be replaced online with `MODIFY QUERY` |
| L0 is the replay buffer. Pub/Sub topic retention is not used | L0 is compressed and cheap. Topic retention charges storage on every message and duplicates L0's role |
| Every MV uses `SQL SECURITY DEFINER` | The pipe user needs only INSERT on L0 |
| MVs use only functions that do not throw | A batch that throws never reaches L1, and the pipe eventually stops |
| Boundaries use `_publish_time` (the Pub/Sub publish time) | It always precedes the INSERT, so old and new MVs split the work with no gap or overlap. A LogEntry `timestamp` can be in the past or the future |
| Tables and MVs carry version numbers; never RENAME or EXCHANGE them | Renaming silently stops MVs or keeps them writing to another table |
| Noise is dropped in an MV and only counted, by default | It can be restored from L0 and the trend stays visible. High-volume noise that also stays in Cloud Logging can be excluded at the sink instead |
| L1 fixes only the envelope as columns and takes the payload as attributes, with no assumptions per log kind | You cannot know in advance which logs arrive. The LogEntry envelope is defined by Google; only the payload is free-form |
| Search, extraction, and dashboards start in L1; typed tables are added only for requirements L1 cannot meet | Each extra table adds MVs and operational work. L1 can already produce tables and charts from attributes |

### Cloud Logging

**Sink**

- For one project, set the sink filter to `logName:"projects/<project>/logs/"` to send every log of the project. Narrow by log kind on the ClickHouse side.
- For multiple projects, create an [aggregated sink](https://cloud.google.com/logging/docs/export/aggregated_sinks) on the organization or folder. L1 can filter on `ProjectId`.
- Sinks evaluate logs independently, so adding a Pub/Sub sink does not stop the `_Default` bucket from storing logs. Routing itself is free. (docs: [routing overview](https://cloud.google.com/logging/docs/routing/overview))

**What changes when you stop storing logs in the _Default bucket**

| Feature | After storage stops (docs: [routing overview](https://cloud.google.com/logging/docs/routing/overview), [log-based alerts](https://cloud.google.com/logging/docs/alerting/log-based-alerts)) |
|---|---|
| Error Reporting | Analyzes only logs stored in log buckets, so errors in excluded logs are not reported |
| Logs Explorer and other Cloud Logging search and analytics | Excluded logs cannot be searched |
| System log-based metrics | Count only stored logs, so excluded logs are not counted |
| Log-based metrics defined on the `_Default` bucket | Logs that do not enter the bucket are not counted |
| Project-level user-defined log-based metrics | Keep counting excluded logs; alerts on them keep working |
| Log-match alerts (log-based alerting policies) | Do not operate on excluded logs |

Pricing assumptions (docs: [pricing](https://cloud.google.com/stackdriver/pricing)): ingestion into log buckets is $0.50/GiB including 30 days of storage, and retention beyond 30 days is $0.01/GiB per month.
The `_Required` bucket (Admin Activity audit logs and others) has a fixed 400-day retention at no charge, and its sink cannot be disabled or changed.

**Past logs**

Decide how to handle logs already stored in `_Default` before the switch:

- Keep them in Cloud Logging until they expire and search past data there. Retention charges continue until then.
- Copy them to Cloud Storage and load them into ClickHouse. If the copied LogEntry rows are loaded into L0 in the same shape, MV1's parsing works unchanged. (PoC)

**System of record for audit logs**

The system of record for Admin Activity audit logs stays in the Cloud Logging `_Required` bucket (400 days).
Audit logs that ClickHouse drops from L1 as noise are not lost as evidence.
Treat ClickHouse as a copy for analysis alongside other logs.

### Pub/Sub and ClickPipes

**Topic**

- Do not enable message retention by default. With retention, every published message incurs storage for the retention period ($0.27/GiB per month). (docs: [storage costs](https://cloud.google.com/pubsub/pricing#storage_costs))
- L0 holds the replay data. Retention is needed only when a pipe swap must seek back in time, and even then, creating the new pipe before the boundary time avoids seeking.
- When you must seek, enable a short retention (for example one day) before the work and remove it afterwards. You cannot seek to messages published before retention was enabled.
- Pub/Sub delivers at least once, so a message can arrive twice. Duplicates are identified by `MessageId`.

**ClickPipe**

- Format JSONEachRow, destination the existing L0. Only the virtual columns `_raw_message`, `_message_id`, `_publish_time`, and `_attributes` are mapped.
- The start position can be latest, earliest, or timestamp at creation. (verified)
- "Only destination" permissions are enough, provided the MVs use `SQL SECURITY DEFINER`. (verified)
- The managed subscription is created automatically in the topic's project as `clickpipes-<pipe id>`, with 7-day retention, a 60 s ack deadline, and ordering enabled ([docs](https://clickhouse.com/docs/integrations/clickpipes/pubsub/overview)). Its expiration is set to 31 days, so it expires after 31 days of inactivity (setting observed, expiry itself not tested; [Pub/Sub default expiration](https://cloud.google.com/pubsub/docs/subscription-properties)).
  It is deleted with the pipe and kept when the pipe is only stopped. (verified)
- Unacknowledged messages on the managed subscription incur no storage charge within one day of publishing. If ingestion stops for more than a day, the backlog starts incurring storage. (docs: [storage costs](https://cloud.google.com/pubsub/pricing#storage_costs))
- The pipe inserts about every 5 seconds. Publish to stored took about 3 s at the median and about 5 s at p99. (verified)
- Size and number of replicas come from the ingest rate in "Estimating size" in [Planning](02-planning.md). The default is one replica of the smallest size (XS). (docs; values for your volume are PoC)

**Cloud Storage route (optional)**

- High-volume logs that need not arrive within seconds can be ingested through a Cloud Storage sink and an object storage ClickPipe. Those logs incur no Pub/Sub publish or delivery charge; instead they incur Cloud Storage storage and operation charges ([pricing](https://cloud.google.com/storage/pricing)) and the compute of one more pipe. An object storage ClickPipe has no charge for the amount ingested ([ClickPipes billing](https://clickhouse.com/docs/products/cloud/reference/billing/clickpipes/clickpipes-for-streaming-and-object-storage)). (docs)
- Cloud Logging writes files to Cloud Storage once an hour, so these logs arrive later. In testing, rows arrived about 10 minutes to 1 hour 10 minutes after the entry's timestamp. (verified)
- Rows read from Cloud Storage enter L0 through a dedicated table and MV, and from L0 on they flow as rows from Pub/Sub do. To use this route from the start, create it with `gcs_route_filter` in Terraform (step 5 of [Setup](04-setup.md)). To move logs that already arrive through Pub/Sub, follow "Moving a subset of logs to a Cloud Storage route, and back" in [Operations](07-operations.md). (verified)

**Authentication and network**

- ClickPipes authenticates with a service account key file or with workload identity (Beta, [GCP workload identity](https://clickhouse.com/docs/integrations/clickpipes/security/gcp-workload-identity)). With workload identity, permissions go to the Google service account ClickPipes manages for the service and no key is created (`clickpipes_auth`). (verified) Either way, grant the official least-privilege role ([Pub/Sub IAM permissions](https://clickhouse.com/docs/integrations/clickpipes/pubsub/auth)) at the project level (`terraform/gcp.tf`); with a key, assign owners for key storage and rotation.
- The role allows listing topics and creating, consuming and deleting subscriptions anywhere in the project, because ClickPipes also creates short-lived discovery subscriptions (`clickpipes-discovery-<uuid>`) besides the managed one. To narrow it, put the topic in a project dedicated to log export.
- If Pub/Sub is inside a VPC Service Controls perimeter, check whether ClickPipes outside the perimeter can read it. (PoC)
- Place the ClickHouse Cloud service in the same region where the topic stores messages. Crossing regions adds egress charges to delivery. (docs: [pricing](https://cloud.google.com/pubsub/pricing))

### Table definitions

The DDL in `sql/` is the source of truth for columns and settings.

**L0 `gcl_landing_v1`** (`sql/10_landing_v1.sql`)

| Column | Type | Contents |
|---|---|---|
| `_message_id` | String | Pub/Sub message ID |
| `_publish_time` | DateTime64(3) | Pub/Sub publish time; the basis of boundary time T |
| `_attributes` | Map(String, String) | Message attributes |
| `_raw_message` | String | The LogEntry JSON as received |

MergeTree, partitioned by publish date, `ORDER BY _publish_time`, 7-day TTL (`landing_ttl_days`).

**L1 `gcl_logs_v1`** (`sql/20_logs_v1.sql`, parsed by `sql/30_logs_v1_mv.sql`)

| Role | Columns |
|---|---|
| Time | `Timestamp`, `ReceiveTimestamp`, `PublishTime`, `InsertedAt` |
| Severity | `SeverityText`, `SeverityNumber` |
| Source | `ServiceName`, `ResourceType`, `ProjectId`, `LogName`, `LogId` |
| Body | `Body`, `PayloadType`, `ProtoPayload` |
| Trace | `TraceId`, `SpanId`, `TraceSampled` (`SpanId` as the log wrote it; in the test environment, 1 of 14 Cloud Run request logs had a decimal value instead of 16 hex digits) |
| HTTP | `HttpMethod`, `HttpStatus`, `HttpUrl`, `HttpLatencySeconds`, `HttpUserAgent`, `HttpRemoteIp` |
| Code and operation | `SourceFile`, `SourceLine`, `SourceFunction`, `OperationId`, `OperationProducer` |
| IDs and parser state | `InsertId`, `MessageId`, `ParseOk`, `ParserVersion` |
| Attributes | `ResourceAttributes`, `LogAttributes` (Map), `ResourceAttributeItems`, `LogAttributeItems` (`key=value` ALIAS columns) |

| Setting | Value |
|---|---|
| Engine and partitions | MergeTree, by `Timestamp` date |
| Sort key | `(toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)` (the ClickStack default) |
| Text indexes | `ngrams(2)` on `lower(Body)`; `array` on `TraceId` and on attribute keys and `key=value` items |
| Retention | 400 days (`logs_ttl_days`) |
| Map serialization | `with_buckets` for merged parts only |

**Aggregate tables**

| Table | Reads | Columns | Engine |
|---|---|---|---|
| `gcl_logs_1m_v1` (L3, `sql/40_rollup_1m_v1.sql`) | L1 | `Minute`, `ProjectId`, `ServiceName`, `SeverityText`, `HttpStatus`, `Cnt` | AggregatingMergeTree |
| `gcl_noise_1m_v1` (noise counts, `sql/50_noise_rollup_v1.sql`) | L0 | `Minute`, `ProjectId`, `Rule`, `ServiceName`, `Principal`, `Cnt` | AggregatingMergeTree |

L2 examples are in `sql/examples/` (`audit_events_v1` sorted by principal, `gke_upgrade_events_v1` for GKE upgrade notifications).

### L0: landing table

- Columns are only `_message_id`, `_publish_time`, `_attributes`, and `_raw_message`. MergeTree, partitioned by publish date, with a TTL of 7 days from publishing.
- Size the retention from ingest delay + switch and backfill + reconciliation and rollback, plus margin.
- Redeliveries stay in L0 as separate rows. When rebuilding from L0, keep one row per message ID with `LIMIT 1 BY`. Rows copied by runbook 10 have an empty ID, so the key falls back to the LogEntry identity for them; the full expression is in runbooks 02, 03 and 08.
- L0 can use the Null engine, but then everything that relies on L0 stops working: detecting stuck batches, rebuilding after a parser fix, backfilling an L2, and reverting a noise rule. MergeTree is the default.

### L1: parsing and the main table

The MV parses the LogEntry envelope in one `JSONExtract(_raw_message, 'Tuple(...)')` call and reads the columns from the named tuple.
Each row is also read by `isValidJSON` (for `ParseOk`) and `JSONExtractKeys` (to find fields without a column).
Compared with one `JSONExtract*` call per field, CPU time was about 1/2.7. (verified)

**Time**

- `Timestamp` is the LogEntry `timestamp` when it lies between 30 days before and 1 day after `_publish_time`. Otherwise, and for rows without one, it is `_publish_time`, and the original value is kept as text in the `entry.timestamp` attribute.
- A log bucket stores timestamps up to 24 hours in the future and back to the bucket's retention ([routing overview](https://cloud.google.com/logging/docs/routing/overview)), but entries with older timestamps are still routed to sinks ([Cloud Logging limits](https://cloud.google.com/logging/quotas)). The window above is the same range for a bucket with the default 30-day retention. It bounds the number of date partitions one insert can touch and keeps far-future dates out of L1.
- `Timestamp` is not in arrival order. Late logs land in past-date partitions.
- `ReceiveTimestamp` (when Cloud Logging received it) and `PublishTime` (when Pub/Sub published it) are kept too.

**ServiceName**

| Log kind | ServiceName |
|---|---|
| Audit logs (protoPayload is an AuditLog) | API service name (e.g. `compute.googleapis.com`) |
| GKE container logs | namespace/container |
| Cloud Run, Cloud Functions, App Engine | service, function, or module name |
| Cloud Run jobs | `job/`job name |
| GCE instance | instance name (instance ID without the label) |
| GKE control plane | `control-plane/`component |
| Anything else (including rows above whose label is missing) | resource type/log id (e.g. `k8s_node/kubelet`); the log id alone without a resource type, the resource type alone without a log id, `unknown` with neither |

Some GCE logs have no instance-name label (`compute.googleapis.com/resource_name`; in the test environment `shielded_vm_integrity`, 4 of 1,663 GCE entries in 6 hours), so one VM appears under two `ServiceName` values, its name and its instance ID.

**Body**

The first of these that exists:

1. `textPayload`
2. jsonPayload `message`, otherwise `msg`
3. For audit logs (protoPayload is an AuditLog), "service method"
4. With httpRequest, "method status URL" (load balancer logs and similar)
5. The whole jsonPayload JSON
6. For other protoPayloads, "[type name] leading part"
7. Otherwise "[log id]"

Body and ServiceName were never empty for the log kinds tested (audit logs, GKE, Compute Engine, App Engine, load-balancer style, no payload, and others). (verified)

**Attribute naming**

| Map and key | Contents |
|---|---|
| ResourceAttributes keys | LogEntry resource.labels (project_id, cluster_name, namespace_name, ...) and resource.type |
| LogAttributes `labels.*` | LogEntry labels |
| LogAttributes keys without a prefix | Top-level jsonPayload keys. Nested values stay JSON strings |
| LogAttributes `audit.*` | Audit methodName, resourceName, principalEmail, callerIp, userAgent, statusCode (only for AuditLog protoPayloads) |
| LogAttributes `kv.*` | `key="value"` pairs in the body (klog, logfmt). `kv.latency_ms` is latency converted to milliseconds. Bodies with more than 1,000 `=` (an HTML page, say) are not split: `extractKeyValuePairs` throws above 1,000 pairs, which would block the MV batch |
| LogAttributes `entry.*` | LogEntry fields without a column (split, errorGroups, apphub, otel, metadata, and fields added later), taken as "everything else" without listing names |
| LogAttributes `http.*`, `operation.*` | httpRequest fields without a column (responseSize, referer, protocol, cacheHit, ...) and operation fields (first, last) |
| LogAttributes `proto.type` | protoPayload type (`@type`) |

- The `key="value"` split applies to every body containing `="`. Unintended keys can appear, so consider limiting it to specific ServiceNames.
- Attributes use the Map type. This follows the ClickStack recommendation; the JSON type is beta in ClickStack and suited to small, stable key sets. (docs: [Map vs JSON](https://clickhouse.com/docs/clickstack/ingesting-data/schema/map-vs-json))
- Applications that keep emitting new jsonPayload keys keep growing LogAttributes. Map serialization is `with_buckets` (stored per key) for merged parts only. Parts averaging under 32 keys per row are not split and keep the same layout as before; only parts with many keys are split, automatically, during merges. (verified)
- Forcing the split makes single-key reads faster but whole-Map reads and inserts slower and storage larger. With 2 to 12 keys on average, single-key queries were 20 to 30% faster and whole-Map queries 2.4 times slower. Do not force it until the average exceeds 32. (verified)
- Keys you filter on often can be promoted to columns.

**Severity and parse state**

- LogEntry severity goes into `SeverityText` as is (DEFAULT when empty), and `SeverityNumber` follows OpenTelemetry (OTel).
- `ParseOk` (whether it was valid JSON) and `ParserVersion` (the parser version) are always set.

**Missing values (no Nullable)**

No column is Nullable.
Missing values become the type's default.
ClickHouse advises avoiding Nullable because it keeps a separate null marker that slows queries, and the ClickStack default schema does not use Nullable either. (docs: [avoid Nullable](https://clickhouse.com/docs/best-practices/select-data-types#avoid-nullable-columns))

| LogEntry value | String column | Number column | Bool column | Attribute (Map) |
|---|---|---|---|---|
| Field absent | `''` | `0` | `false` | No key |
| `null` | `''` | `0` | `false` | Key present, value `''` |
| Different type (a number as the string `"200"`, ...) | Becomes a string | Becomes a number | `"true"` becomes `false` | Becomes a string |
| Time absent or unreadable | 1970 | ― | ― | ― |

- Columns cannot tell "missing" from 0, empty, or false. When aggregating HTTP values, for example, restrict to HTTP logs with `HttpMethod != ''`.
- `Timestamp` falls back to the publish time when the LogEntry timestamp is missing or outside the window, so it is never 1970 or far in the future.
- In attributes, `mapContains(LogAttributes, 'key')` tells whether a key exists. Audit, `entry.*`, and `http.*` attributes never store empty values.
- To use an attribute as a number, convert at query time with `toFloat64OrNull(LogAttributes['key'])` so unconvertible values become NULL.

**Handling noise**

What counts as noise depends on the environment.
During the parallel run, find it with ClickStack Event Patterns or the top counts, and handle it in one of two ways.

| Approach | Suited to | Notes |
|---|---|---|
| Drop it in an MV and keep only counts in a noise table | Rules you may change later; logs that exist only in ClickHouse after `_Default` storage stops | Restorable from L0 within its retention. Pub/Sub and ClickPipes volume does not go down |
| Drop it with an exclusion filter on the Pub/Sub sink (`sink_exclusions` in Terraform) | High-volume logs that also stay in Cloud Logging (such as `_Required`) and that you never search in ClickHouse | Pub/Sub cost goes down too. Counts are no longer visible in ClickHouse |

Example: on GKE, Kubernetes Lease updates (`io.k8s.coordination.v1.leases.update`) are logged as audit entries every few seconds for controller leader election and node heartbeats.
They were the top entries in the test environment, so they were dropped from L1 in the MV and kept only as counts. (verified)
The same condition is written in both MV1 and the noise MV, so changing only one breaks the match.
An L2 also reads L0, so it repeats the condition (`sql/examples/l2_audit_events_v1.sql`).

**Main table and full-text search**

- Column names follow the ClickStack OTel log schema (Timestamp, ServiceName, SeverityText, Body, LogAttributes, ResourceAttributes, ...).
- Partitioned by date; sort key `(toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)`, the same as the ClickStack default.
- For different retention per log kind (long for audit logs, short for application logs), split tables or use row-level TTL.
- By default one inserted block can touch at most 100 partitions; beyond that the INSERT fails ([max_partitions_per_insert_block](https://clickhouse.com/docs/reference/settings/session-settings/max-partitions)). MV1 keeps `Timestamp` within 30 days before and 1 day after the publish time, so a pipe batch stays far below that limit ("One insert spans too many partitions" in [troubleshooting](08-troubleshooting.md)).

**Choosing the partition key**

Choose the L1 partition granularity from the retention period and the daily log volume. L1 in this guide is partitioned by day (`toDate(Timestamp)`). Partitioning is a way to manage data, not a way to make queries faster (docs: [Choosing a partitioning key](https://clickhouse.com/docs/best-practices/choosing-a-partitioning-key)). The granularity changes the following:

- Merges run only inside one partition. Finer partitions leave more parts after merges have settled.
- With `ttl_only_drop_parts = 1`, expired rows go away one part at a time, once every row in the part has expired (docs: [ClickStack TTL](https://clickhouse.com/docs/use-cases/observability/clickstack/ttl)). Coarser partitions keep expired rows longer.
- Rebuilding past days (`REPLACE PARTITION`) and filling existing rows (mutations with `IN PARTITION`) work one partition at a time.

| | Daily | Weekly | Monthly |
|---|---|---|---|
| `PARTITION BY` | `toDate(Timestamp)` | `toMonday(Timestamp)` | `toYYYYMM(Timestamp)` |
| Partitions at 400 days of retention | About 400 | About 58 | About 14 |
| How long expired rows can stay | Up to about 1 day | Up to about 1 week | Up to about 1 month |
| Unit of a rebuild and of `IN PARTITION` | 1 day | 1 week | 1 month |

The time expired rows can stay is for a part that holds rows from the whole span of its partition.

Three tables holding the same rows under the three partition keys were compared (ClickHouse Cloud 26.8.1). They are small: about 125,000 rows (about 5 MiB) a day for 400 days. Conditions and figures are in "Partition granularity" in the [findings](09-findings.md). (verified)

- Active parts about 30 minutes after the load: 503 daily, 155 weekly, 55 monthly. Merges cannot bring the number of parts below the number of partitions (370, 53, 13).
- Aggregations over a time range, full-text search and an ID lookup without a time filter read about the same number of rows in about the same time.
- The query that takes the latest 200 rows in sort-key order (the shape the ClickStack search screen issues) read more as more parts were selected. Over 365 days: about 0.61 s daily (16.08 million rows), about 0.24 s weekly (5.66 million rows), about 0.06 s monthly (1.37 million rows). Over 1 day there was no difference.
- Expired rows still stored right after the load: about 70,000 rows of the cutoff day for daily, and about 1.17 million rows across 11 days for monthly.
- `MATERIALIZE INDEX` on the newest partition rewrote 1 part daily (125,000 rows) and 6 parts monthly (3.875 million rows).

The official guideline is daily partitions for retention in days or weeks and monthly partitions for retention in months or years (docs: [Manage data with TTL](https://clickhouse.com/docs/guides/developer/ttl)). 400 days falls on the monthly side of that guideline; this guide stays daily for these reasons:

- Daily partitions for 400 days are about 400 partitions, inside the official guideline (fewer than 100 to 1,000 distinct values of the partitioning key) (docs: [Choosing a partitioning key](https://clickhouse.com/docs/best-practices/choosing-a-partitioning-key)).
- In the main L1 of the test environment, partitions of days of about 250 MiB held 2 to 6 parts at 8 to 30 days old (3.7 on average) and 2 to 5 parts at 31 to 68 days old (3.2 on average). (verified) At that ratio, 400 days is about 1,300 to 1,500 parts, below `max_parts_in_total` (10,000) (estimate). Partitions older than 68 days were not observed at this volume.
- Appendix A2 of [Operations](07-operations.md) rebuilds one day from L0 (kept 7 days) and swaps it in with `REPLACE PARTITION`. With weekly or monthly partitions, the whole span of the partition has to be in L0 still, so L0 would have to be kept longer than the partition span.
- Existing rows can be filled one day at a time ("7. Fill existing rows one partition at a time" in [tuning in operation](11-advanced-tuning.md)).
- Expired rows are gone in about a day.

Consider another granularity in these cases:

| Situation | Partition by | Why |
|---|---|---|
| Retention of 3 years or more, so daily partitions exceed 1,000 | Week or month | Beyond the official guideline (1,095 partitions in 3 years) |
| Small daily volume, often searched over long ranges | Week or month | Merges do not cross partitions, so daily partitions leave a small part for every day (3.5 MiB on average in the test). The latest-N query reads more as more parts are selected |
| Large daily volume (tens of GiB or more) | Stay daily | The unit of a rebuild and of a mutation grows (30 GiB a day is about 900 GiB a month). A merged part has a size limit (150 GiB by default, docs: [max_bytes_to_merge_at_max_space_in_pool](https://clickhouse.com/docs/reference/settings/merge-tree-settings/max-bytes#max_bytes_to_merge_at_max_space_in_pool)), so coarser partitions cannot bring the number of parts below the partition size divided by 150 GiB. Weekly and monthly partitions were not tested at this volume |
| Expired rows must not remain | Stay daily | If you go coarser, shorten the TTL by the span of a partition |

Before the PoC, assume a daily on-disk volume and estimate the granularity from it.

1. Work out the daily on-disk volume: the daily volume divided by an assumed compression ratio, as in step 3 of "A rough estimate before the PoC" in [Estimating cost](03-cost.md).
2. Divide 150 GiB by that volume. The result is the number of days after which one partition reaches the size limit of a merged part (150 GiB by default). A partition that spans more days than this does not lower the number of parts.
3. Estimate the number of parts. The lower bound per partition is the partition size divided by 150 GiB, rounded up. More parts than that remain in practice (2 to 6 in a partition of about 250 MiB a day in the main L1 of the test environment). How many more remain at a large volume was not tested, so allow several times the lower bound. Multiply by the number of partitions within the retention and check that the result is well below `max_parts_in_total` (10,000).

| Daily on-disk volume | Days until a partition reaches 150 GiB | Reading |
|---|---|---|
| 1.5 GiB | About 100 | Even a monthly partition stays below the limit |
| 15 GiB | About 10 | A weekly partition stays below the limit; a monthly one exceeds it |
| 150 GiB | 1 | A daily partition reaches the limit. Going coarser does not lower the number of parts |

(estimate)

This number of days is where going coarser stops lowering the number of parts. It is not a recommendation to go that coarse: the unit of a rebuild and of a mutation, and the L0 retention, are decided separately as in the table above.

The compression ratio depends on the log mix, so an estimate that is off by a factor of two moves this number of days by the same factor. Near a boundary, choose daily. With a retention under 1,000 days, daily partitions cause little trouble whichever way the volume turns out. If the volume is larger than estimated, coarser partitions only make the unit of a rebuild larger. If it is smaller, daily partitions stay at a few parts for each day (about 1,300 to 1,500 parts in 400 days in the estimate above). Once production volume flows in the PoC, measure the daily on-disk volume and the number of parts (check 15 in `verify/checks.sql`), and if the granularity has to change, switch tables before production.

- Do not go finer than a day. Hourly partitions are 9,600 partitions in 400 days, close to `max_parts_in_total` (10,000) even at one part per partition.
- The aggregate tables are small, so monthly partitions fit them (the "Aggregate table partitions" row in [Planning](02-planning.md)).
- `PARTITION BY` cannot be changed afterwards; changing it means switching to a new table (appendix A3 of [Operations](07-operations.md)). Check 15 in `verify/checks.sql` and the SQL template of appendix A2 (`sql/runbooks/02_rebuild_partition.sql`) assume daily partitions, so rewrite them as well.

**Japanese search**

ClickStack turns the words in the search box into `hasAllTokens(lower(Body), lower('word'))` and uses the text index on `lower(Body)`.
Some search paths emit `hasToken` instead.
The 2-character n-gram index was used for both forms on ClickHouse Cloud 26.6, but only for `hasAllTokens` on clickhouse local 26.7. (verified)
Check with EXPLAIN on your version (check 7 in `verify/checks.sql`).

With a word tokenizer (`splitByNonAlpha`), a Japanese sentence becomes a single token.
Searching a Japanese word then returns zero rows without an error.
A 2-character n-gram tokenizer (`ngrams(2)`) finds them.

Example on about 1.1 million synthetic rows (verified):

| lower(Body) tokenizer | Rows for 「タイムアウト」 | Rows for "timeout" | Index size |
|---|---|---|---|
| Words (splitByNonAlpha) | 0 | 70,311 | 3.3 MiB |
| 2-character n-grams (ngrams(2)) | 92,517 | 70,311 | 15.1 MiB |
| Reference: counted with LIKE | 92,517 | 70,311 | ― |

- Where logs contain Japanese, index `lower(Body)` with `ngrams(2)`. On the synthetic logs, English words returned the same counts as with the word index. The index is about 4.5 times the size of the word index.
- An expression can have only one text index, so both tokenizers cannot be used at once.
- One-character words cannot be searched; use SQL LIKE for those.
- A row matches when it contains every 2-character piece, so other orderings match too: a body containing ムアウトタイム also matches タイムアウト. Use LIKE when an exact count matters. (verified)
- The same holds for English words and numbers: `error` also matches a body containing "narrow corner of the room", and `404` matches "request took 140ms at 2026-04-04". Short words and numeric IDs can return more rows than the word index would. (verified, clickhouse local 26.7)
- Without the index (for example with `use_skip_indexes = 0`), Japanese words did not match and returned 0 rows (clickhouse local 26.7). (verified)
- As in the ClickStack default schema, attributes are indexed on the key list (`mapKeys`) and on `key=value` items (ALIAS columns such as `LogAttributeItems`). With these columns, ClickStack turns attribute filters into `has(LogAttributeItems, 'key=value')` and the index applies. (verified)

### L3: aggregate tables

- Per-minute counts (by project, ServiceName, severity, and HTTP status) are built from L1 by an MV. Partition operations on L1 (REPLACE/MOVE PARTITION) do not update them, so rebuild the same day.
- Per-minute counts of logs dropped by noise rules (by project, rule, service, and operator) are built directly from L0.

### L2: typed tables

An L2 is optional.
The examples are in `sql/examples/`:

- `sql/examples/l2_audit_events_v1.sql`: audit logs sorted by operator. It answers the signal "you filter on the operator often and the L1 sort key cannot skip data". Used in the hands-on.
- `sql/examples/l2_gke_upgrades_v1.sql`: GKE upgrade notifications as node pool, state, versions, and start and end time columns.

### Duplicates

- Duplicates are Pub/Sub redeliveries (same `MessageId`) and the same log exported twice (same `LogName`, `InsertId` and `Timestamp`).
- L1 keeps duplicates; only aggregates that must be exact deduplicate by `MessageId` in the query. ClickStack count charts include duplicates.
- Duplicates are rare in normal operation and increase after a pipe pause or failure. Check them with check 3 in `verify/checks.sql`.

### Privacy, access, production, monitoring

**Privacy and access**

- L1 contains personally identifiable values: the operator's email address (`audit.principalEmail`) and caller IP (`audit.callerIp`) in audit logs, and whatever applications write in bodies and jsonPayload.
- Decide who can see what per team or purpose. ClickHouse row policies can split visible rows by `ProjectId` or namespace.
- To hide values, drop or hash them in the MV at ingestion.
- Set query timeouts or quotas for ClickStack users to limit search load.
- Set retention (TTL) in line with your rules for personal data.

**Production**

- Run the service with two or more replicas and disable idle scaling to zero (ingestion never stops).
- Size ClickPipes replicas from measured volume and latency.
- Ingestion and ClickStack search can run on separate compute so they do not interfere; large backfills should also run on compute separate from search. (PoC)
- Backups of long-retention logs can cost as much as storage or more, so set frequency and generations from requirements. Consider excluding what can be reproduced from L0 and the Cloud Logging `_Required` bucket.

**Monitoring**

| What | How | Tells you |
|---|---|---|
| Gap between the sink's export count and ingested rows | Compare Cloud Monitoring `logging.googleapis.com/exports/log_entry_count` (per sink) with L0 rows per publish hour | Loss somewhere on the path. In testing the hourly difference stayed under 0.1% (hour-boundary skew) |
| Rows in L0 but not in L1 | Check 2 in `verify/checks.sql` | Batches stuck by an MV failure |
| Failed inserts | `system.query_log` (check 6) | MV failures, permissions, the partition limit, and so on |
| Ingest latency | p99 from `_publish_time` to stored (check 1) | Not enough pipe capacity |
| Sink export errors | Cloud Monitoring `logging.googleapis.com/exports/error_count` | Sink permission or topic problems |

In testing, an MV failure left alone stopped the pipe after about 60 minutes.
Alert on the L0 to L1 gap and on failed inserts.
