# Setup

English | [日本語](../ja/04-setup.md)

Terraform creates the Google Cloud resources, the ClickHouse tables and MVs, the ClickPipe, and the ClickStack source and dashboard.
With Terraform, run only the "Steps" section of this page.
Without Terraform, build the same configuration in the consoles with [Setup in the browser](05-setup-console.md) (run one or the other, not both).
To build the same pieces one at a time with gcloud and clickhousectl and see what each does, follow part 3 of the [Hands-on](06-hands-on.md).
The reasoning is in [Design](01-design.md).

## Before you start

- **Try it in a test project first.** From the moment `terraform apply` runs, the sink sends every log of the project to the topic.
- **Pub/Sub is billed.** In the test environment, the volume sent to Pub/Sub was about 5 times the Cloud Logging billable volume ([Findings](09-findings.md), "Bytes that drive Pub/Sub cost"). Most of the difference was audit logs routed to `_Required`, which Cloud Logging does not bill (for billable logs alone it was about 1.2 times). High-volume noise can be excluded at the sink with `sink_exclusions`.
- **The service account key is stored in the Terraform state.** Keep the state in an encrypted remote backend with restricted access (`terraform/terraform.tf` has an example). Where the service supports workload identity (Beta), `clickpipes_auth = "workload_identity"` reads without a key ("Switching from a key to workload identity" in [Operations](07-operations.md)).
- **The ClickPipes permissions cover the whole project.** The official least-privilege role ([Pub/Sub IAM permissions](https://clickhouse.com/docs/integrations/clickpipes/pubsub/auth)) allows creating, consuming and deleting subscriptions anywhere in the project. If that is too broad, put the topic in a project dedicated to log export.
- **Storage in the existing `_Default` bucket does not change.** Stopping it is not part of the setup; see "Switching production logs" in [Operations](07-operations.md).

## What gets created

| Where | Resource | Role | Defined in |
|---|---|---|---|
| Google Cloud | Pub/Sub topic | Sink destination. No message retention | `terraform/gcp.tf` |
| Google Cloud | Log Router sink | Sends every log of the project (default) to the topic | `terraform/gcp.tf` |
| Google Cloud | Topic IAM | Grants publish to the sink's writer identity | `terraform/gcp.tf` |
| Google Cloud | Custom role, service account, key | Lets ClickPipes read the topic and create its managed subscription | `terraform/gcp.tf` |
| ClickHouse Cloud | Tables and MVs in database `gcl` | L0, L1, MV1, L3 (per-minute counts), noise counts | `sql/10` to `sql/50` |
| ClickHouse Cloud | ClickPipe | Ingests the topic into L0 | `terraform/clickhouse.tf` |
| ClickStack | Log source and dashboard | Search and visualize L1 (optional) | `terraform/clickstack.tf` |

Terraform creates the tables and MVs by running the files in `sql/` through `tools/chq.py`.
The ClickHouse Terraform provider has no resource for DDL.
Every statement is `CREATE ... IF NOT EXISTS`, so re-running leaves existing tables unchanged.
For the same reason, changing a TTL or similar value after creation does not reach existing tables (see "Changing settings after creation").

The same Terraform configuration can also create a route that ingests some of the logs through Cloud Storage.
Step 5 lists the resources it adds.

## Prerequisites

- A ClickHouse Cloud service (26.6 or later). Restrict the topic's message storage to the same region with `topic_storage_regions` (step 2).
- A ClickHouse Cloud API key with write access, and the organization ID.
- Permissions in the Google Cloud project to create topics, sinks, service accounts, custom roles, and IAM bindings.
- The Pub/Sub, Cloud Logging and IAM APIs enabled in the project (step 1).
- Terraform 1.9 or later, `gcloud`, `python3`, and `clickhousectl` on your machine.
- The first `tools/chq.py` run makes `clickhousectl` create a Query API endpoint and key on the service (it prints `Provisioning Query API endpoint + key`).
- If an organization policy (`iam.disableServiceAccountKeyCreation`) blocks service account key creation, a key file created through your approved process (`service_account_key_file`).

## Steps

### 1. Authenticate

```bash
# Credentials for the Terraform google provider (Application Default Credentials)
gcloud auth application-default login

# Enable the APIs in use (no-op if already enabled)
gcloud services enable pubsub.googleapis.com logging.googleapis.com iam.googleapis.com --project <project>

# The Terraform ClickHouse provider reads all three; clickhousectl (called by tools/chq.py) reads the API key pair
export CLICKHOUSE_ORG_ID=<organization id>
export CLICKHOUSE_CLOUD_API_KEY=<key id>
export CLICKHOUSE_CLOUD_API_SECRET=<key secret>
clickhousectl cloud service get <service id>   # seeing the service means the key works
```

If the current directory has `.clickhouse/credentials.json` (saved by `clickhousectl cloud auth login`), `clickhousectl` uses it before the environment variables.
Run `tools/chq.py` from the top of the repository and keep credentials for other organizations out of it.

### 2. Set the variables

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
```

Open `terraform.tfvars`, replace `gcp_project_id` and `clickhouse_service_id`, and uncomment `topic_storage_regions` with the service's region.
Everything else works with the defaults.
The main variables are below.
All variables and defaults are in `terraform/variables.tf`, and invalid values are rejected at `terraform plan`.

| Variable | Default | How to choose |
|---|---|---|
| `gcp_project_id` | ― | ID of the project whose logs you export |
| `clickhouse_service_id` | ― | ID of the destination service |
| `sink_filter` | Every log of the project | Leave as is; narrow by log kind on the ClickHouse side |
| `sink_exclusions` | None | To drop high-volume noise you never search in ClickHouse at the sink |
| `topic_storage_regions` | Unrestricted | Set it to the region of the ClickHouse Cloud service (e.g. `["asia-northeast1"]`); crossing regions adds delivery egress charges |
| `topic_kms_key_name` | None (Google-managed key) | To encrypt the topic with a customer-managed key (CMEK) |
| `clickpipes_auth` | `service_account_key` | `workload_identity` reads as the service account ClickPipes manages and creates no key (Beta; the service must report it as supported, [GCP workload identity](https://clickhouse.com/docs/integrations/clickpipes/security/gcp-workload-identity)) |
| `landing_ttl_days` | 7 | Ingest delay + switch and backfill + verification and rollback, plus a margin |
| `logs_ttl_days` | 400 | Log retention requirement |
| `pipe_seek_type` | `latest` | Start position of a new managed subscription. Leave as is: the topic keeps no messages |
| `pipe_replicas` etc. | 1 replica, smallest size (an estimated 7 MB/s) | A trial value. In production, use the size and number from "Estimating size" in [planning](02-planning.md) |
| `clickstack_connection_id` | None | To create the ClickStack source and dashboard (step 4) |
| `gcs_route_filter` etc. | None | To ingest high-volume logs that need not arrive within seconds through Cloud Storage (step 5) |

### 3. Check the plan, then apply

```bash
terraform init
terraform plan
```

Check the resources to be created and the sink `filter` in the plan output.
Without ClickStack, 10 resources are created (including `terraform_data.subscription_cleanup`, which waits during destroy; 9 with `service_account_key_file`, 8 with `clickpipes_auth = "workload_identity"`).
With the Cloud Storage route (step 5), the first apply creates 10 more and the second apply 1 more.

```bash
terraform apply
```

Apply does the following. The pipe is created last; the first two do not depend on each other and can run in either order:

1. Create the topic, sink, IAM, and service account.
2. Run `sql/10` to `sql/50` to create the tables and MVs (skipped with `apply_schema = false`). With `gcs_route_filter`, `sql/60` runs as well.
3. Create the ClickPipe with the existing L0 as its destination.

### 4. Create the ClickStack source (optional)

Find the ID of the connection to this service under Team Settings > Connections in ClickStack.
Add `clickstack_connection_id` to `terraform.tfvars` and apply again; this creates the L1 log source and the example dashboard "Cloud Logging overview".

```bash
terraform apply
```

### 5. Add the Cloud Storage route (optional)

High-volume logs that need not arrive within seconds avoid the Pub/Sub publish and delivery charges when they go through Cloud Storage ("Cloud Storage route" in [Design](01-design.md)).
With `gcs_route_filter`, the logs that match the filter go through Cloud Storage and the other logs go through Pub/Sub.
Cloud Logging writes to Cloud Storage in hourly files, so logs on this route arrive about 10 minutes to 1 hour 10 minutes late.

```mermaid
flowchart LR
  LR["Log Router"]
  S1["Pub/Sub sink<br/>excludes the logs that match the filter"]
  S2["Cloud Storage sink<br/>only the logs that match the filter"]
  TP["Pub/Sub topic"]
  B["Bucket<br/>hourly files"]
  CP1["ClickPipe<br/>Pub/Sub"]
  CP2["ClickPipe<br/>object storage"]
  GL["gcl_gcs_landing_v1"]
  L0["gcl_landing_v1<br/>L0"]
  LR --> S1 --> TP --> CP1 --> L0
  LR --> S2 --> B --> CP2 --> GL --> L0
```

Add these three lines to `terraform.tfvars`:

```hcl
gcs_route_filter    = "logName=\"projects/<project>/logs/requests\""   # the logs that go through Cloud Storage
gcs_bucket_name     = "<bucket>"                                       # globally unique
gcs_bucket_location = "asia-northeast1"                                # the region of the ClickHouse Cloud service
```

They add the following resources:

| Where | Resource | Role | Defined in |
|---|---|---|---|
| Google Cloud | Bucket | Destination of the Cloud Storage sink. Files are deleted after 7 days (`gcs_object_retention_days`) | `terraform/gcs.tf` |
| Google Cloud | Notification Pub/Sub topic and subscription, bucket notification | Tell the pipe about new files ([unordered mode](https://clickhouse.com/docs/integrations/clickpipes/object-storage/google-cloud-storage/unordered-mode)) | `terraform/gcs.tf` |
| Google Cloud | Cloud Storage sink | Writes the logs that match the filter to the bucket | `terraform/gcs.tf` |
| Google Cloud | Exclusion on the Pub/Sub sink (`via-cloud-storage`) | Keeps the same logs out of the topic | `terraform/gcp.tf` |
| Google Cloud | IAM on the bucket, topic and subscription | Sink writes, notification publishing, ClickPipes reads | `terraform/gcs.tf` |
| ClickHouse Cloud | Table `gcl_gcs_landing_v1` and its MV | Pass the lines of the files to L0 | `sql/60` |
| ClickHouse Cloud | Object storage ClickPipe | Loads the files of the bucket (created by the second apply) | `terraform/gcs.tf` |

Apply twice.
A continuous pipe cannot be created on an empty bucket, and Cloud Logging writes the first file about an hour after the sink is created.

```bash
# First apply: the bucket, notifications, sink, table and MV
gcloud services enable storage.googleapis.com --project <project>
terraform apply

# Wait for the first file (around 7 to 10 minutes into the next hour)
gcloud storage ls "gs://$(terraform output -raw gcs_bucket)/"
```

Once the first file is there, add this line to `terraform.tfvars` and apply again:

```hcl
gcs_pipe_enabled = true
```

```bash
terraform apply
terraform output gcs_clickpipe_state   # Running
```

The files written while you waited are loaded as well.
Their notifications are still in the subscription, and the pipe reads from them once it exists.
Notifications expire after 7 days, so run the second apply before that.

The `MessageId` in L1 tells the routes apart: it is empty on rows from Cloud Storage.

```sql
SELECT LogName, countIf(MessageId != '') AS via_pubsub, countIf(MessageId = '') AS via_gcs
FROM gcl.gcl_logs_v1
WHERE Timestamp > now() - INTERVAL 3 HOUR
GROUP BY LogName
ORDER BY LogName;
```

Notes:

- **Set it when you create the deployment.**
  Adding logs that already arrive through Pub/Sub to `gcs_route_filter` later can put the logs around the change on both routes or on neither, because a sink that is created or changed takes a few minutes to apply to every log.
  To move them without a gap or a duplicate, follow "Moving a subset of logs to a Cloud Storage route, and back" in [Operations](07-operations.md).
- `sink_exclusions` apply to both sinks.
- The object storage ClickPipe authenticates the same way as the Pub/Sub ClickPipe (`clickpipes_auth`).
- The object storage ClickPipe has a fixed size, the smallest one (0.125 vCPU, 0.5 GiB).
- Put the bucket in the same region as the ClickHouse Cloud service.
  In another region, reading the files incurs data transfer charges.
  Writing and reading the files also incurs Cloud Storage operation charges ([Cloud Storage pricing](https://cloud.google.com/storage/pricing)).
- `terraform destroy` cannot delete a bucket that still holds files.
  To delete it together with its files, set `gcs_bucket_force_destroy = true`, apply, and then destroy.

### 6. Check that it works

```bash
terraform output clickpipe_state   # Running

# Latency, stuck batches, duplicates, late arrivals, parser health, etc. (tools/chq.py reads CH_SERVICE_ID)
cd ..
export CH_SERVICE_ID=<service id>
python3 tools/chq.py verify/checks.sql
```

If logs from the sink are arriving in L0 and L1, ingestion is working.
This completes the setup.
The periodic checks are in "Daily checks" in [Operations](07-operations.md).

## Changing settings after creation

| What | How |
|---|---|
| Sink filter and exclusions, pipe size, ClickStack source | Change `terraform.tfvars` and run `terraform apply` |
| TTL of L0, L1 and the aggregate tables | `ALTER TABLE ... MODIFY TTL` ("Changing retention" in [Operations](07-operations.md)). Keep `terraform.tfvars` in line for a rebuild |
| L1 columns or parsing | The procedures in [Operations](07-operations.md) (`MODIFY QUERY` on the MV) |

## Removing the resources

```bash
cd terraform
terraform destroy
cd ..
export CH_SERVICE_ID=<service id>
python3 tools/chq.py -q "DROP DATABASE IF EXISTS gcl SYNC"
```

- `terraform destroy` removes only what Terraform created.
- Delete the pipe before the database. In the other order, the pipe's inserts keep failing until it is deleted.
- When the ClickPipe is deleted, ClickPipes deletes its managed subscription asynchronously. `terraform destroy` waits for that (`tools/wait_subscriptions_gone.py`, up to 5 minutes) before removing the key and the role binding. Without the wait, the managed subscription was left behind, attached to the deleted topic (`_deleted-topic_`). If it is still there after 5 minutes, destroy warns and continues; run the printed `gcloud pubsub subscriptions delete` command to remove it.
- The database `gcl` created by `sql/` is not managed by Terraform; remove it with `DROP DATABASE`.
- A deleted custom role stays soft-deleted and can be restored within 7 days. Its ID cannot be reused until it is permanently deleted ([Deleting a custom role](https://cloud.google.com/iam/docs/creating-custom-roles#deleting-custom-role)). To try again right away, change `clickpipes_role_id`.

### Removing only a pipe

- A stopped pipe keeps its managed subscription, which keeps accumulating messages. Delete pipes you no longer use.
- Deleting a pipe leaves the destination table and the error table. Drop them separately if not needed.
