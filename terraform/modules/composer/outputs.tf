output "airflow_uri" {
  value = google_composer_environment.airflow.config[0].airflow_uri
}

output "dag_bucket" {
  value = local.dag_bucket
}
