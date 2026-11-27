variable "project_id" {
  type = string
}

variable "region" {
  type = string
}

variable "service_account_email" {
  type = string
}

variable "environment_name" {
  type    = string
  default = "retail-analytics-composer"
}

variable "image_version" {
  type    = string
  default = "composer-3-airflow-2.10.5"
}

variable "environment_size" {
  type    = string
  default = "ENVIRONMENT_SIZE_SMALL"
}

variable "dags_path" {
  type = string
}

variable "dags_pattern" {
  type    = string
  default = "test_pipeline_dbt*.py"
}
