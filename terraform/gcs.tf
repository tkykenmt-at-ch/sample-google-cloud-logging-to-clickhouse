# Optional second route (gcs_route_filter): the logs that match the filter go to a Cloud Storage bucket
# in hourly files and an object storage ClickPipe loads them, instead of going through Pub/Sub.
# These logs avoid the Pub/Sub publish and delivery charges and arrive about 10 to 70 minutes late.
# The Pub/Sub sink excludes the same filter, so each log takes exactly one route.
# Design and measurements: docs/en/01-design.md, docs/en/07-operations.md.
locals {
  gcs_route         = var.gcs_route_filter != null
  gcs_landing_table = "gcl_gcs_landing_v1"
}

resource "google_storage_bucket" "logs" {
  count = local.gcs_route ? 1 : 0

  name                        = var.gcs_bucket_name
  location                    = var.gcs_bucket_location
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = var.gcs_bucket_force_destroy

  # The files are only a hand-over to ClickHouse: L0 is the replay buffer.
  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      age = var.gcs_object_retention_days
    }
  }
}

# Notifications drive the pipe in unordered mode. The default mode expects new files in lexical order,
# which Cloud Logging does not follow: it writes one folder per log name, and late entries go to append
# files named after an earlier hour.
# https://clickhouse.com/docs/integrations/clickpipes/object-storage/google-cloud-storage/unordered-mode
resource "google_pubsub_topic" "gcs_notifications" {
  count = local.gcs_route ? 1 : 0

  name = var.gcs_notification_topic_name
}

resource "google_pubsub_subscription" "gcs_notifications" {
  count = local.gcs_route ? 1 : 0

  name                 = var.gcs_notification_topic_name
  topic                = google_pubsub_topic.gcs_notifications[0].id
  ack_deadline_seconds = 60

  # Never expire: the default removes a subscription after 31 days without a consumer.
  expiration_policy {
    ttl = ""
  }
}

data "google_storage_project_service_account" "gcs" {
  count = local.gcs_route ? 1 : 0
}

resource "google_pubsub_topic_iam_member" "gcs_notifications_publisher" {
  count = local.gcs_route ? 1 : 0

  topic  = google_pubsub_topic.gcs_notifications[0].name
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:${data.google_storage_project_service_account.gcs[0].email_address}"
}

resource "google_storage_notification" "logs" {
  count = local.gcs_route ? 1 : 0

  bucket         = google_storage_bucket.logs[0].name
  topic          = google_pubsub_topic.gcs_notifications[0].id
  payload_format = "JSON_API_V1"
  event_types    = ["OBJECT_FINALIZE"]

  # The subscription must exist before the first file, or its notification is lost.
  depends_on = [
    google_pubsub_topic_iam_member.gcs_notifications_publisher,
    google_pubsub_subscription.gcs_notifications,
  ]
}

resource "google_logging_project_sink" "to_gcs" {
  count = local.gcs_route ? 1 : 0

  name                   = "${var.sink_name}-gcs"
  destination            = "storage.googleapis.com/${google_storage_bucket.logs[0].name}"
  filter                 = "(${local.sink_filter}) AND (${var.gcs_route_filter})"
  unique_writer_identity = true
  description            = "Route logs to Cloud Storage for ClickHouse Cloud (ClickPipes)"

  dynamic "exclusions" {
    for_each = var.sink_exclusions
    content {
      name   = exclusions.value.name
      filter = exclusions.value.filter
    }
  }

  depends_on = [google_storage_notification.logs]
}

resource "google_storage_bucket_iam_member" "sink_writer" {
  count = local.gcs_route ? 1 : 0

  bucket = google_storage_bucket.logs[0].name
  role   = "roles/storage.objectCreator"
  member = google_logging_project_sink.to_gcs[0].writer_identity
}

# What the object storage pipe needs in unordered mode:
# https://clickhouse.com/docs/integrations/clickpipes/object-storage/google-cloud-storage/overview
resource "google_storage_bucket_iam_member" "clickpipes_reader" {
  count = local.gcs_route ? 1 : 0

  bucket = google_storage_bucket.logs[0].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${local.clickpipes_principal}"
}

resource "google_pubsub_subscription_iam_member" "clickpipes_notifications" {
  for_each = local.gcs_route ? toset(["roles/pubsub.subscriber", "roles/pubsub.viewer"]) : toset([])

  subscription = google_pubsub_subscription.gcs_notifications[0].name
  role         = each.value
  member       = "serviceAccount:${local.clickpipes_principal}"
}

# A continuous pipe cannot be created on an empty bucket ("No objects found in the bucket."), and Cloud
# Logging writes the first file about an hour after the sink is created. So the pipe is a second step:
# apply once, wait for the first file, set gcs_pipe_enabled = true and apply again.
# The files written in between are loaded as well: their notifications wait in the subscription, and
# the pipe reads those even though it skips the initial load.
resource "clickhouse_clickpipe" "gcs" {
  count = local.gcs_route && var.gcs_pipe_enabled ? 1 : 0

  name       = var.gcs_pipe_name
  service_id = var.clickhouse_service_id

  source = {
    object_storage = {
      type        = "gcs"
      url         = "https://storage.googleapis.com/${google_storage_bucket.logs[0].name}/**/*.json"
      format      = "CSV"
      delimiter   = "\u0001" # never occurs in a log line, so the whole line becomes the first column
      compression = "none"

      authentication      = local.workload_identity ? "SERVICE_ACCOUNT_WORKLOAD_IDENTITY" : "SERVICE_ACCOUNT"
      service_account_key = local.sa_key_b64

      is_continuous     = true
      queue_url         = google_pubsub_subscription.gcs_notifications[0].id
      skip_initial_load = true
    }
  }

  destination = {
    database      = local.database
    table         = local.gcs_landing_table
    managed_table = false
    columns = [
      { name = "_raw_message", type = "String" },
      { name = "_source_path", type = "String" },
    ]
  }

  field_mappings = [
    { source_field = "c1", destination_field = "_raw_message" },
    { source_field = "_path", destination_field = "_source_path" },
  ]

  # No scaling block: object storage pipes reject a replica count (HTTP 422) and start at the
  # smallest size, 0.125 vCPU and 0.5 GiB.
  # The API reports this setting with its default, so leaving it out shows up as a change on every plan.
  settings = {
    object_storage_concurrency = 2
  }

  depends_on = [
    terraform_data.schema,
    google_storage_bucket_iam_member.clickpipes_reader,
    google_pubsub_subscription_iam_member.clickpipes_notifications,
    google_storage_bucket_iam_member.sink_writer,
  ]
}
