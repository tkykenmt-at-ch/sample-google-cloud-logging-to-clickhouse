# Plan-only tests with mock providers: no credentials, no cloud resources, and no local-exec
# (provisioners do not run at plan). Run from terraform/: terraform init -backend=false && terraform test

mock_provider "google" {}
mock_provider "clickhouse" {
  mock_data "clickhouse_clickpipes_service_context" {
    defaults = {
      gcp_workload_identity = {
        supported = true
        ready     = true
        principal = "ch-test@clickpipes-production.iam.gserviceaccount.com"
      }
    }
  }
}

variables {
  gcp_project_id        = "my-project"
  clickhouse_service_id = "00000000-0000-0000-0000-000000000000"
}

run "defaults" {
  command = plan

  assert {
    condition     = google_logging_project_sink.to_pubsub.filter == "logName:\"projects/my-project/logs/\""
    error_message = "By default the sink must export every log of the project."
  }

  assert {
    condition     = length(google_service_account_key.clickpipes) == 1
    error_message = "Without service_account_key_file, Terraform creates exactly one key."
  }

  assert {
    condition     = length(terraform_data.schema) == 1
    error_message = "The schema step runs by default."
  }

  assert {
    condition     = length(clickhouse_clickstack_source.logs) == 0 && length(clickhouse_clickstack_dashboard.overview) == 0
    error_message = "No ClickStack objects without clickstack_connection_id."
  }

  assert {
    condition     = clickhouse_clickpipe.gcl.destination.database == "gcl" && clickhouse_clickpipe.gcl.destination.table == "gcl_landing_v1"
    error_message = "The pipe must write to the L0 table created by sql/10."
  }

  assert {
    condition     = clickhouse_clickpipe.gcl.source.pubsub.seek_type == "latest" && clickhouse_clickpipe.gcl.source.pubsub.seek_timestamp == null
    error_message = "The pipe starts at latest by default."
  }
}

run "no_gcs_route_by_default" {
  command = plan

  assert {
    condition     = length(google_storage_bucket.logs) == 0 && length(google_logging_project_sink.to_gcs) == 0 && length(clickhouse_clickpipe.gcs) == 0
    error_message = "No Cloud Storage route without gcs_route_filter."
  }

  assert {
    condition     = length(google_logging_project_sink.to_pubsub.exclusions) == 0
    error_message = "The Pub/Sub sink has no exclusion by default."
  }
}

run "gcs_route_first_apply" {
  command = plan

  variables {
    gcs_route_filter    = "logName=\"projects/my-project/logs/requests\""
    gcs_bucket_name     = "my-project-gcl"
    gcs_bucket_location = "asia-northeast1"
    sink_exclusions     = [{ name = "noise", filter = "severity=DEBUG" }]
  }

  assert {
    condition     = google_logging_project_sink.to_gcs[0].filter == "(logName:\"projects/my-project/logs/\") AND (logName=\"projects/my-project/logs/requests\")"
    error_message = "The Cloud Storage sink takes the route filter within the sink filter."
  }

  assert {
    condition     = [for e in google_logging_project_sink.to_pubsub.exclusions : e.name] == ["noise", "via-cloud-storage"] && google_logging_project_sink.to_pubsub.exclusions[1].filter == "logName=\"projects/my-project/logs/requests\""
    error_message = "The Pub/Sub sink must exclude the logs of the Cloud Storage route."
  }

  assert {
    condition     = [for e in google_logging_project_sink.to_gcs[0].exclusions : e.name] == ["noise"]
    error_message = "The Cloud Storage sink keeps the noise exclusions."
  }

  assert {
    condition     = one(google_storage_bucket.logs[0].lifecycle_rule[0].condition).age == 7 && google_storage_bucket.logs[0].force_destroy == false
    error_message = "The bucket deletes files after 7 days and is not force-destroyed by default."
  }

  assert {
    condition     = length(clickhouse_clickpipe.gcs) == 0
    error_message = "The object storage pipe waits for gcs_pipe_enabled."
  }

  assert {
    condition     = length(google_pubsub_subscription_iam_member.clickpipes_notifications) == 2
    error_message = "ClickPipes needs subscriber and viewer on the notification subscription."
  }
}

run "gcs_route_with_pipe" {
  command = plan

  variables {
    gcs_route_filter    = "logName=\"projects/my-project/logs/requests\""
    gcs_bucket_name     = "my-project-gcl"
    gcs_bucket_location = "asia-northeast1"
    gcs_pipe_enabled    = true
  }

  assert {
    condition     = clickhouse_clickpipe.gcs[0].destination.table == "gcl_gcs_landing_v1" && clickhouse_clickpipe.gcs[0].destination.managed_table == false
    error_message = "The object storage pipe writes to the landing table created by sql/60."
  }

  assert {
    condition     = clickhouse_clickpipe.gcs[0].source.object_storage.is_continuous && clickhouse_clickpipe.gcs[0].source.object_storage.skip_initial_load && clickhouse_clickpipe.gcs[0].source.object_storage.url == "https://storage.googleapis.com/my-project-gcl/**/*.json"
    error_message = "The object storage pipe is continuous, driven by notifications, without the initial load."
  }

  assert {
    condition     = clickhouse_clickpipe.gcs[0].source.object_storage.authentication == "SERVICE_ACCOUNT"
    error_message = "The object storage pipe uses the same authentication as the Pub/Sub pipe."
  }
}

run "rejects_gcs_route_without_bucket" {
  command = plan

  variables {
    gcs_route_filter = "logName=\"projects/my-project/logs/requests\""
  }

  expect_failures = [var.gcs_route_filter]
}

run "rejects_gcs_pipe_without_route" {
  command = plan

  variables {
    gcs_pipe_enabled = true
  }

  expect_failures = [var.gcs_pipe_enabled]
}

run "toggles" {
  command = plan

  variables {
    apply_schema             = false
    clickstack_connection_id = "c"
    create_dashboard         = false
    service_account_key_file = "tests/fixtures/key.json"
    sink_filter              = "resource.type=\"k8s_container\""
  }

  assert {
    condition     = length(terraform_data.schema) == 0
    error_message = "apply_schema = false skips the schema step."
  }

  assert {
    condition     = length(clickhouse_clickstack_source.logs) == 1 && length(clickhouse_clickstack_dashboard.overview) == 0
    error_message = "A connection ID creates the source; create_dashboard = false skips the dashboard."
  }

  assert {
    condition     = length(google_service_account_key.clickpipes) == 0
    error_message = "An existing key file means no key is created."
  }

  assert {
    condition     = google_logging_project_sink.to_pubsub.filter == "resource.type=\"k8s_container\""
    error_message = "sink_filter replaces the default filter."
  }
}

run "seek_timestamp" {
  command = plan

  variables {
    pipe_seek_type      = "timestamp"
    pipe_seek_timestamp = "2026-10-05T00:00:00Z"
  }

  assert {
    condition     = clickhouse_clickpipe.gcl.source.pubsub.seek_timestamp == "2026-10-05T00:00:00Z"
    error_message = "seek_timestamp is passed to the pipe."
  }
}

run "rejects_unknown_seek_type" {
  command = plan

  variables {
    pipe_seek_type = "oldest"
  }

  expect_failures = [var.pipe_seek_type]
}

run "rejects_timestamp_without_time" {
  command = plan

  variables {
    pipe_seek_type = "timestamp"
  }

  expect_failures = [var.pipe_seek_timestamp]
}

run "rejects_unsafe_definer" {
  command = plan

  variables {
    mv_definer = "x; rm -rf ~"
  }

  expect_failures = [var.mv_definer]
}

run "rejects_out_of_range_sizing" {
  command = plan

  variables {
    pipe_replica_cpu_millicores = 4000
    pipe_replica_memory_gb      = 0.1
  }

  expect_failures = [var.pipe_replica_cpu_millicores, var.pipe_replica_memory_gb]
}

run "rejects_project_number" {
  command = plan

  variables {
    gcp_project_id = "123456789012"
  }

  expect_failures = [var.gcp_project_id]
}

run "rejects_domain_scoped_project" {
  command = plan

  variables {
    gcp_project_id = "example.com:my-project"
  }

  expect_failures = [var.gcp_project_id]
}

run "rejects_non_rfc3339_seek_timestamp" {
  command = plan

  variables {
    pipe_seek_type      = "timestamp"
    pipe_seek_timestamp = "2026-10-05 00:00:00"
  }

  expect_failures = [var.pipe_seek_timestamp]
}

run "workload_identity" {
  command = plan

  variables {
    clickpipes_auth = "workload_identity"
  }

  assert {
    condition     = length(google_service_account.clickpipes) == 0 && length(google_service_account_key.clickpipes) == 0 && length(google_project_iam_member.clickpipes) == 0
    error_message = "Workload identity creates no service account, key or key binding."
  }

  assert {
    condition     = google_project_iam_member.clickpipes_workload_identity[0].member == "serviceAccount:ch-test@clickpipes-production.iam.gserviceaccount.com"
    error_message = "The custom role is granted to the ClickPipes-managed principal."
  }

  assert {
    condition     = clickhouse_clickpipe.gcl.source.pubsub.authentication == "SERVICE_ACCOUNT_WORKLOAD_IDENTITY" && clickhouse_clickpipe.gcl.source.pubsub.service_account_key == null
    error_message = "The pipe uses workload identity and no key."
  }

  assert {
    condition     = output.clickpipes_service_account == "ch-test@clickpipes-production.iam.gserviceaccount.com"
    error_message = "The output shows the principal to authorize."
  }
}

run "rejects_key_file_with_workload_identity" {
  command = plan

  variables {
    clickpipes_auth          = "workload_identity"
    service_account_key_file = "tests/fixtures/key.json"
  }

  expect_failures = [var.service_account_key_file]
}
