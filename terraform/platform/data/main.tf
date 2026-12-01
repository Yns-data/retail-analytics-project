locals {
  common = {
    project_id = var.project_id
    region     = var.region
  }
}

module "iam" {
  source     = "../../modules/iam"
  project_id = local.common.project_id
}

module "artifact_registry" {
  source     = "../../modules/artifact-registry"
  project_id = local.common.project_id
  region     = local.common.region
  repo_name  = var.repo_name
}

module "bigquery" {
  source     = "../../modules/bigquery"
  project_id = local.common.project_id
  region     = local.common.region
}


module "cloud_build" {
  source = "../../modules/cloudbuild-trigger"

  project_id          = local.common.project_id
  region              = local.common.region
  service_account_email  = module.iam.service_account_email
  service_account_name = module.iam.service_account_name
}

module "composer" {
  source                = "../../modules/composer"
  project_id            = local.common.project_id
  region                = local.common.region
  service_account_email = module.iam.service_account_email
  dags_path             = "${path.root}/../../../composer/dags"
  depends_on = [module.iam]
}

module "google_storage_buckets" {
  source = "../../modules/google-cloud-storage"
  region              = local.common.region
  project_id          = local.common.project_id

}