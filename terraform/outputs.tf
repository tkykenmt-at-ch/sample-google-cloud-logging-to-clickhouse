output "clickpipe_id" {
  description = "ID of the ClickPipe (for clickhousectl cloud clickpipe get/stop/start)."
  value       = clickhouse_clickpipe.gcl.id
}

output "clickpipe_state" {
  description = "State of the ClickPipe right after apply (Running when ingestion has started)."
  value       = clickhouse_clickpipe.gcl.state
}

output "clickpipes_service_account" {
  description = "Google service account ClickPipes reads the topic as: the one in this project (key) or the ClickPipes-managed one (workload identity)."
  value       = local.clickpipes_principal
}

output "clickstack_source_id" {
  description = "ID of the ClickStack log source on L1, or null when clickstack_connection_id is not set."
  value       = one(clickhouse_clickstack_source.logs[*].id)
}

output "gcs_bucket" {
  description = "Bucket of the Cloud Storage route, or null when gcs_route_filter is not set."
  value       = one(google_storage_bucket.logs[*].name)
}

output "gcs_clickpipe_id" {
  description = "ID of the object storage ClickPipe of the Cloud Storage route, or null until gcs_pipe_enabled is true."
  value       = one(clickhouse_clickpipe.gcs[*].id)
}

output "gcs_clickpipe_state" {
  description = "State of the object storage ClickPipe right after apply, or null until gcs_pipe_enabled is true."
  value       = one(clickhouse_clickpipe.gcs[*].state)
}

output "sink_writer_identity" {
  description = "Identity the sink publishes as (granted roles/pubsub.publisher on the topic)."
  value       = google_logging_project_sink.to_pubsub.writer_identity
}

output "topic" {
  description = "Full resource name of the Pub/Sub topic the sink publishes to."
  value       = google_pubsub_topic.logs.id
}
