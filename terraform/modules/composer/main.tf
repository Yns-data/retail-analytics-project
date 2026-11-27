data "google_project" "project" {
  project_id = var.project_id
}

resource "google_project_service" "composer" {
  project = var.project_id
  service = "composer.googleapis.com"

  disable_on_destroy = false
}

resource "google_project_iam_member" "composer_service_agent" {
  project = var.project_id
  role    = "roles/composer.ServiceAgentV2Ext"
  member  = "serviceAccount:service-${data.google_project.project.number}@cloudcomposer-accounts.iam.gserviceaccount.com"

  depends_on = [google_project_service.composer]
}

resource "google_composer_environment" "airflow" {
  project = var.project_id
  name    = var.environment_name
  region  = var.region

  config {
    software_config {
      image_version = var.image_version

      env_variables = {
        RETAIL_PROJECT_ID = var.project_id
        RETAIL_REGION     = var.region
      }
    }

    environment_size = var.environment_size

    node_config {
      service_account = var.service_account_email
    }
  }

  depends_on = [google_project_iam_member.composer_service_agent]
}

locals {
  dag_bucket = split("/", google_composer_environment.airflow.config[0].dag_gcs_prefix)[2]
}

resource "google_storage_bucket_object" "dags" {
  for_each = fileset(var.dags_path, var.dags_pattern)

  bucket = local.dag_bucket
  name   = "dags/${each.value}"
  source = "${var.dags_path}/${each.value}"
}
