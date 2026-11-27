# Retail Analytics – Data Platform GCP

Plateforme data de bout en bout sur Google Cloud : une API génère des données retail simulées (visiteurs, pages vues, ventes par catégorie), qui sont collectées dans un data lake, chargées dans BigQuery puis transformées avec dbt en tables analytiques. Toute l'infrastructure est décrite en Terraform et déployée par Cloud Build.

- **Projet GCP** : `glossy-metric-481911-c7`, région `europe-west9` (Cloud Scheduler en `europe-west3`)
- **Stack** : Python 3.11, FastAPI, dbt-bigquery, Terraform, Cloud Build, Cloud Run, Cloud Scheduler, Cloud Composer (Airflow)

## Architecture

```mermaid
flowchart LR
    subgraph Ingestion
        API["data-source-api<br/>FastAPI · Cloud Run service"]
        SM[(Secret Manager<br/>clé API)]
        SCH[Cloud Scheduler]
        EXT["extraction-from-data-source-api<br/>Cloud Run job"]
    end

    subgraph Stockage
        GCS[("GCS data lake<br/>data/ → data-processed/")]
        RAW[("BigQuery<br/>retail_brut.sales")]
    end

    subgraph Transformation
        POP["population-sales-brut<br/>Cloud Run job"]
        STG["dbt-staging-job"]
        INT["dbt-intermidate-job"]
        MRT["dbt-marts-job"]
        AF["Composer / Airflow<br/>DAG dbt_cloud_run_pipeline"]
    end

    subgraph Analytics
        BQS[("retail_staging")]
        BQI[("retail_intermediate")]
        BQA[("retail_analytics")]
    end

    SCH -->|cron| EXT
    SM -.->|clé API| API
    SM -.->|clé API| EXT
    EXT -->|HTTP + header API key| API
    EXT -->|JSON| GCS
    GCS --> POP -->|load NDJSON, WRITE_APPEND| RAW
    POP -->|déplace les fichiers traités| GCS
    AF --> STG --> INT --> MRT
    RAW --> STG --> BQS
    INT --> BQI
    MRT --> BQA
```

## Flux de données

| Étape | Composant | Entrée → Sortie |
|---|---|---|
| 1. Source | `data-source-api/` (FastAPI, Cloud Run service) | Endpoints `/cities`, `/visitors`, `/pages_viewed`, `/articles/{category}`, protégés par une clé API stockée dans Secret Manager |
| 2. Extraction | `data-extraction/` (Cloud Run job, déclenché par Cloud Scheduler) | API → `gs://retail-analytics-data-lake-<project>/data/<horodatage>.json` |
| 3. Chargement | `data-population/` (Cloud Run job) | `data/*.json` → BigQuery `retail_brut.sales` (append), puis fichiers déplacés vers `data-processed/` |
| 4. Staging | dbt `models/staging` → `retail_staging` | Aplatissement des colonnes ARRAY, parsing du timestamp ; `sales_staging` est incrémental (merge sur `dates`, partitionné par jour) |
| 5. Intermédiaire | dbt `models/intermidiate` → `retail_intermediate` | Agrégats par magasin à l'heure, au jour et au mois |
| 6. Marts | dbt `models/marts` → `retail_analytics` | Tables `percentage_query_by_{hour,day,month}` : parts en % des visiteurs, des pages vues et des ventes par catégorie |

Les 3 couches dbt tournent comme 3 Cloud Run jobs distincts (même image, `dbt run --select <couche>`), enchaînés par le DAG Airflow `dbt_cloud_run_pipeline` : staging → intermidiate → marts.

## Organisation du dépôt

```
data-source-api/       API FastAPI (source de données simulées)
data-extraction/       Job d'extraction API → GCS
data-population/       Job de chargement GCS → BigQuery
data-transformation/   Projet dbt (staging / intermidiate / marts) + Dockerfile
composer/dags/         DAG Airflow d'orchestration dbt
ci-cd/                 Pipelines Cloud Build (un par composant)
terraform/modules/     Modules réutilisables (IAM, GCS, BigQuery, Artifact Registry, Cloud Run, Cloud Build)
terraform/platform/    Stacks déployées (voir ci-dessous)
```

## Infrastructure (Terraform)

L'infrastructure est découpée en 3 stacks indépendantes. Chacune a son propre state dans le bucket GCS `tf-states-retail-analytics`, et chaque stack lit les sorties des précédentes via `terraform_remote_state`.

```mermaid
flowchart TB
    D["platform/data<br/>state : platforms/data<br/>IAM · Artifact Registry · BigQuery · GCS · triggers Cloud Build"]
    A["applications/data-source-api<br/>state : platforms/runtime<br/>Cloud Run service (API)"]
    J["applications/data-jobs<br/>state : platforms/runtime/jobs<br/>Cloud Run jobs + Cloud Scheduler"]
    D --> A --> J
    D --> J
```

| Stack | Ressources principales |
|---|---|
| `platform/data` | Compte de service `platform-full-access-data`, dépôt Artifact Registry `data-api`, dataset `retail_brut` + table `sales`, buckets `retail-analytics-data-lake-*` (passage en NEARLINE à 30 j, COLDLINE à 90 j, puis ARCHIVE) et `dbt-bucket-*`, triggers Cloud Build |
| `applications/data-source-api` | Service Cloud Run de l'API (1 à 10 instances, 1 vCPU, 512 Mi) |
| `applications/data-jobs` | Jobs d'extraction, de population et dbt (staging, intermidiate, marts) ; seul le job d'extraction a un déclencheur Cloud Scheduler actif |

À appliquer dans cet ordre : `platform/data` → `applications/data-source-api` → `applications/data-jobs`.

## CI/CD

Chaque push sur `main` déclenche le pipeline Cloud Build du composant modifié :

| Fichiers modifiés | Pipeline | Image Artifact Registry | Cible Terraform |
|---|---|---|---|
| `data-source-api/**` | `ci-cd/data-source-api-deployment.yaml` | `fastapi-app` | stack `data-source-api` |
| `data-extraction/**` | `ci-cd/data-extraction-job-deployment.yaml` | `extraction-job` | `module.cloud_run_job_data_extraction` |
| `data-population/**` | `ci-cd/data-population-job-deployment.yaml` | `population-job` | `module.cloud_run_job_data_processing` |
| `data-transformation/**` | `ci-cd/dbt-jobs/dbt-pipeline-deployment.yaml` | `dbt-project` | modules `cloud_run_job_dbt_*` |

Chaque pipeline suit les mêmes étapes : `docker build` → push de l'image taguée `$SHORT_SHA` → `terraform apply -target=<module>`.

Les modifications de `terraform/` et `composer/` ne déclenchent aucun pipeline : il faut appliquer Terraform à la main, et le DAG se déploie avec `composer/dags/push_file_to_gcp.py`.

## Exécution en local

```bash
# API (nécessite des identifiants GCP via ADC et les variables PROJECT_ID, SECRET_NAME, VERSION, DATA_API_KEY_NAME)
cd data-source-api && pip install . && uvicorn main:app --reload --port 8000

# Jobs Python (variables d'environnement lues depuis un fichier .env)
cd data-extraction && pip install -r requirements.txt && python main.py

# dbt (variables PROJECT_ID, DATASET=retail_brut, BQ_TABLE_NAME=sales, LOCATION=europe-west9)
cd data-transformation/dbt
dbt run --select staging        # ou intermidiate, marts
dbt test --select sales_staging
```

> `uvloop` (dépendance de l'API et du job d'extraction) ne s'installe pas sous Windows : utilisez Docker ou WSL.
