output "service_account_email" {
  value = module.iam.service_account_email
}

output "service_account_id" {
  value = module.iam.service_account_name
}

output "data_lake_bucket_name" {
  value = module.google_storage_buckets.datalake_bucket_name
}

output "composer_airflow_uri" {
  value = module.composer.airflow_uri
}

output "composer_dag_bucket" {
  value = module.composer.dag_bucket
}

output "dbt_bucket_name" {
  value = module.google_storage_buckets.bucket_dbt_name
}
