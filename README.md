<a id="english"></a>

# Retail Analytics – GCP Data Platform

**English** · [Français](#francais)

This project builds an end-to-end e-commerce data platform on Google Cloud. It has three goals:

1. **Deploy a simulated data API**: a FastAPI service generates metrics similar to those of an e-commerce site (visitors, page views, store city, revenue per product category).
2. **Deploy the whole data platform with Terraform**: GCS data lake, BigQuery data warehouse organised as a medallion architecture, Cloud Run, Cloud Scheduler, Cloud Composer (Airflow), Artifact Registry, IAM and Cloud Build CI/CD.
3. **Orchestrate the ELT jobs**: extraction (API → data lake), loading (data lake → raw BigQuery table), then transformation with dbt (staging → intermediate → marts) up to the KPIs.

- **GCP project**: `glossy-metric-481911-c7`, region `europe-west9` (Cloud Scheduler in `europe-west3`)
- **Stack**: Python 3.11, FastAPI, dbt-bigquery, Terraform, Cloud Build, Cloud Run, Cloud Scheduler, Cloud Composer 3 (Airflow 2.10)

---

## Contents

1. [Overall architecture](#1-overall-architecture)
2. [The simulated data API](#2-the-simulated-data-api)
3. [Terraform infrastructure](#3-terraform-infrastructure)
4. [ELT job orchestration](#4-elt-job-orchestration)
5. [Medallion architecture and dbt](#5-medallion-architecture-and-dbt)
6. [CI/CD](#6-cicd)
7. [Repository layout](#7-repository-layout)
8. [Running locally](#8-running-locally)

---

## 1. Overall architecture

```mermaid
flowchart LR
    subgraph Source
        API["data-source-api<br/>FastAPI · Cloud Run service"]
        SM[(Secret Manager<br/>API key)]
    end

    subgraph Extraction & Loading
        SCH[Cloud Scheduler<br/>cron]
        EXT["extraction-from-data-source-api<br/>Cloud Run job"]
        POP["population-sales-brut<br/>Cloud Run job"]
    end

    subgraph GCS data lake
        RAWF[("data/*.json")]
        DONE[("data-processed/*.json")]
    end

    subgraph BigQuery data warehouse
        BRONZE[("Bronze<br/>retail_brut.sales")]
        SILVER[("Silver<br/>retail_staging<br/>retail_intermediate")]
        GOLD[("Gold<br/>retail_analytics")]
    end

    subgraph Transformation
        AF["Composer / Airflow<br/>DAG dbt_cloud_run_pipeline"]
        STG["dbt-staging-job"]
        INT["dbt-intermidate-job"]
        MRT["dbt-marts-job"]
    end

    SCH --> EXT
    SCH --> POP
    SM -.-> API
    SM -.-> EXT
    EXT -->|GET + API key header| API
    EXT --> RAWF
    RAWF --> POP --> BRONZE
    POP -->|moves loaded files| DONE
    AF --> STG --> INT --> MRT
    BRONZE --> STG --> SILVER
    INT --> SILVER
    MRT --> GOLD
```

| Step | Component | Input → Output |
|---|---|---|
| 1. Source | `data-source-api/` (Cloud Run service) | Generates deterministic e-commerce metrics for a given date |
| 2. Extraction | `data-extraction/` (Cloud Run job, Cloud Scheduler) | API → `gs://retail-analytics-data-lake-<project>/data/<timestamp>.json` |
| 3. Loading | `data-population/` (Cloud Run job, Cloud Scheduler) | `data/*.json` → `retail_brut.sales` (append), files moved to `data-processed/` |
| 4. Staging | dbt `models/staging` → `retail_staging` | Array flattening, timestamp parsing, calendar breakdown |
| 5. Intermediate | dbt `models/intermidiate` → `retail_intermediate` | Aggregates by hour, day of week and month |
| 6. Marts | dbt `models/marts` → `retail_analytics` | Percentage KPIs by hour, day and month |

---

## 2. The simulated data API

Code: [data-source-api/](data-source-api/). The API is a FastAPI application deployed as a Cloud Run service (1 to 10 instances, 1 vCPU, 512 Mi). Values are produced by the `MetricsGenerator` class ([src/sensor.py](data-source-api/src/sensor.py)).

### Authentication

Every route requires an HTTP header whose name is set by the `DATA_API_KEY_NAME` variable. Its value must match the secret read from Secret Manager at startup (`projects/<PROJECT_ID>/secrets/<SECRET_NAME>/versions/<VERSION>`). A missing or wrong key returns `403 Could not validate credentials`.

### Common parameters

All routes accept:

| Parameter | Type | Description |
|---|---|---|
| `date` | string | One date in `YYYY-MM-DD-HH-MM-SS` format (e.g. `2026-03-01-14-05-00`) |
| `dates` | list of strings | Several dates, by repeating the parameter: `?dates=...&dates=...` |

At least one date is required. Responses are always **lists aligned with `dates`**: the i-th element of each list belongs to the i-th date.

Errors (`400`): no date given, invalid date format, or unknown category.

### Routes and generated data format

| Route | Returned key | Type | Generation rule |
|---|---|---|---|
| `GET /cities` | `cities` | list of strings | Store city, picked at random with the timestamp as seed among: Paris, Marseille, Lyon, Toulouse, Nice, Nantes, Strasbourg, Montpellier, Bordeaux, Lille |
| `GET /visitors` | `visitors` | list of integers | Visitors between 50 and 500, computed from the last 3 digits of the Unix timestamp |
| `GET /pages_viewed` | `pages_viewed` | list of integers | Page views between 1 and 19, from an MD5 hash of the date to the minute |
| `GET /articles/{category}` | `{category}_articles` | list of floats | Category revenue (2 decimals) |

Available categories for `/articles/{category}`: `food`, `wear`, `electronics`, `books`, `sports`, `toys`, `home`, `garden`, `beauty`, `automotive`.

**Revenue per category**: for a given minute, a total revenue between 1 and 1,000 is derived from an MD5 hash of the date. Each category then gets a weight (hash of `date-category` modulo 100), and the total is split in proportion to these weights. The sum of the 10 categories therefore equals the minute's total revenue (up to rounding).

Generation is **deterministic**: the same date always returns the same values, which makes replays and tests reproducible.

Example:

```http
GET /articles/food?date=2026-03-01-14-05-00
<DATA_API_KEY_NAME>: <key>
```

(values below are for illustration only)

```json
{ "food_articles": [87.42], "dates": ["2026-03-01-14-05-00"] }
```

### Document produced by the extraction

The extraction job calls the 4 routes (and the 10 categories) for the same date, then merges the responses into a single JSON object. This document is stored in the data lake and loaded into BigQuery:

```json
{
  "cities": ["Lyon"],
  "dates": ["2026-03-01-14-05-00"],
  "pages_viewed": [12],
  "visitors": [318],
  "food_articles": [87.42],
  "wear_articles": [64.1],
  "electronics_articles": [120.55],
  "books_articles": [33.8],
  "sports_articles": [71.02],
  "toys_articles": [15.4],
  "home_articles": [98.77],
  "garden_articles": [42.0],
  "beauty_articles": [55.13],
  "automotive_articles": [9.6]
}
```

---

## 3. Terraform infrastructure

The whole platform is described in [terraform/](terraform/): reusable **modules** in `terraform/modules/` and three **stacks** applied from `terraform/platform/`. Each stack keeps its own state in the GCS bucket `tf-states-retail-analytics` and reads the outputs of the previous stacks through `terraform_remote_state`.

```mermaid
flowchart TB
    D["platform/data<br/>state: platforms/data"]
    A["applications/data-source-api<br/>state: platforms/runtime"]
    J["applications/data-jobs<br/>state: platforms/runtime/jobs"]
    D --> A --> J
    D --> J
```

### Modules

| Module | Role |
|---|---|
| `iam` | Service account `platform-full-access-data` used by all services (Storage, BigQuery, Secret Manager, Run, Scheduler, Composer, Logging, Artifact Registry…) |
| `artifact-registry` | Docker repository `data-api` holding the images of the API, the jobs and the dbt project |
| `google-cloud-storage` | **Data lake** `retail-analytics-data-lake-<project>` and bucket `dbt-bucket-<project>` |
| `bigquery` | Dataset `retail_brut` and raw table `sales` (bronze layer) |
| `cloud-run/cloud-run-service` | Cloud Run service for the API |
| `cloud-run/cloud-run-jobs` | Generic Cloud Run jobs (image, command, args, env) + optional Cloud Scheduler trigger |
| `composer` | Cloud Composer environment `retail-analytics-composer` (Composer 3, Airflow 2.10.5, SMALL size) and upload of the `test_pipeline_dbt*.py` DAGs to its bucket |
| `cloudbuild-trigger` | Cloud Build triggers on the `main` branch |

### Data lake

The `retail-analytics-data-lake-<project>` bucket has a lifecycle designed to keep costs down:

| Object age | Storage class |
|---|---|
| 0 to 30 days | STANDARD |
| 30 days | NEARLINE |
| 90 days | COLDLINE |
| 365 days | ARCHIVE |
| 730 days | deleted |

It holds two prefixes: `data/` (files waiting to be loaded) and `data-processed/` (files already loaded into BigQuery).

### Stacks

| Stack | Resources |
|---|---|
| `platform/data` | IAM, Artifact Registry, BigQuery (`retail_brut.sales`), GCS buckets, Composer, Cloud Build triggers, Cloud Scheduler API activation |
| `applications/data-source-api` | Cloud Run service for the API |
| `applications/data-jobs` | Extraction, loading and dbt jobs (staging, intermidiate, marts); the extraction and loading jobs have an active Cloud Scheduler |

Apply order: `platform/data` → `applications/data-source-api` → `applications/data-jobs`.

```bash
cd terraform/platform/data && terraform init && terraform apply
```

> In `applications/data-jobs`, several variables have no default (`region`, `region_schedular`, `repo_name`) and the image tags default to `"default"`. Never apply this stack without `-target` and `-var`: take them from the `ci-cd/*.yaml` files.

---

## 4. ELT job orchestration

```mermaid
sequenceDiagram
    participant S as Cloud Scheduler
    participant E as Extraction job
    participant A as API
    participant G as GCS data lake
    participant P as Population job
    participant B as BigQuery
    participant F as Airflow (Composer)
    participant D as dbt jobs

    S->>E: cron
    loop 4 times, every 5 s
        E->>A: GET /cities, /visitors, /pages_viewed, /articles/*
        E->>G: data/<timestamp>.json
    end
    S->>P: cron
    P->>G: list data/*
    P->>B: load NDJSON → retail_brut.sales (WRITE_APPEND)
    P->>G: copy to data-processed/ then delete
    F->>D: dbt-staging-job → dbt-intermidate-job → dbt-marts-job
```

### Extraction: `extraction-from-data-source-api`

Code: [data-extraction/main.py](data-extraction/main.py).

- Triggered by Cloud Scheduler (cron set by `scheduler_cron_for_extraction_job`, every minute by default, UTC).
- Each run performs 4 extractions 5 seconds apart. Each extraction takes the current time, calls every API route with the key read from Secret Manager, merges the responses and writes a `data/<YYYY-MM-DD-HH-MM-SS>.json` file.
- An error on one route is logged without stopping the others.

### Loading: `population-sales-brut`

Code: [data-population/main.py](data-population/main.py).

- Triggered by Cloud Scheduler (cron set by `scheduler_cron_for_population_job`, every minute by default, UTC).
- Lists the files under `data/` (10,000 max) and splits them into batches of 1,000.
- Each batch is loaded into `retail_brut.sales` by a BigQuery load job (`NEWLINE_DELIMITED_JSON`, `WRITE_APPEND`, `ignore_unknown_values`).
- On success, each file gets the metadata `status=SUCCESS` and `succeed_at`, then is moved to `data-processed/`. This move ensures a file is loaded only once.
- On failure, files stay in `data/` with `status=FAILED`, the error message and `failed_at`, so they can be replayed.

### Transformation: dbt jobs and Airflow DAG

The three dbt layers run as three Cloud Run jobs that share the same image (`dbt-project`) and differ only by their arguments (`dbt run --select staging|intermidiate|marts`).

The Airflow DAG `dbt_cloud_run_pipeline` ([composer/dags/test_pipeline_dbt.py](composer/dags/test_pipeline_dbt.py)) chains them with `CloudRunExecuteJobOperator`:

```
dbt_staging >> dbt_intermidate >> dbt_marts
```

- Manual trigger (`schedule=None`), 1 retry, e-mail on failure.
- The [test_pipeline_dbt_log.py](composer/dags/test_pipeline_dbt_log.py) variant adds a task after each job that fetches the Cloud Run logs from Cloud Logging and prints them in the Airflow UI.
- The DAGs are uploaded to the Composer bucket by the `composer` Terraform module.

---

## 5. Medallion architecture and dbt

The dbt project lives in [data-transformation/dbt/](data-transformation/dbt/). BigQuery datasets are named `retail_` + the `+schema` set in `dbt_project.yml`.

| Medallion layer | BigQuery dataset | Built by | Content |
|---|---|---|---|
| **Bronze** (raw) | `retail_brut` | population job | Exact copy of the JSON files, array columns |
| **Silver** (cleaned) | `retail_staging` | dbt `staging` | One row per extraction, scalar values, typed timestamp, calendar fields |
| **Silver** (aggregated) | `retail_intermediate` | dbt `intermidiate` | Sums by hour, day of week and month |
| **Gold** (KPIs) | `retail_analytics` | dbt `marts` | Percentage KPI tables, ready for BI |

### Lineage

```mermaid
flowchart LR
    SRC[(retail_brut.sales)] --> S1[sales_staging]
    S1 --> S2[sales_staging_date_decompose]
    S2 --> AH[sum_aggregate_..._by_hour] --> BH[base_data_hour] --> MH[percentage_query_by_hour]
    S2 --> AD[sum_aggregate_..._by_day] --> BD[base_data_day] --> MD[percentage_query_by_day]
    S2 --> AM[sum_aggregate_..._by_month] --> BM[base_data_month] --> MM[percentage_query_by_month]
```

### Bronze: raw table `retail_brut.sales`

The schema is defined in [terraform/modules/bigquery/main.tf](terraform/modules/bigquery/main.tf). Since the API returns lists, every column is `REPEATED` (an array), holding a single element per row in practice.

| Column | BigQuery type | Description |
|---|---|---|
| `dates` | ARRAY&lt;STRING&gt; | Extraction date, `YYYY-MM-DD-HH-MM-SS` format |
| `visitors` | ARRAY&lt;INT64&gt; | Number of visitors (50 to 500) |
| `pages_viewed` | ARRAY&lt;INT64&gt; | Number of page views (1 to 19) |
| `cities` | ARRAY&lt;STRING&gt; | Store city |
| `food_articles` | ARRAY&lt;FLOAT64&gt; | Food category revenue |
| `wear_articles` | ARRAY&lt;FLOAT64&gt; | Clothing category revenue |
| `electronics_articles` | ARRAY&lt;FLOAT64&gt; | Electronics category revenue |
| `books_articles` | ARRAY&lt;FLOAT64&gt; | Books category revenue |
| `sports_articles` | ARRAY&lt;FLOAT64&gt; | Sports category revenue |
| `toys_articles` | ARRAY&lt;FLOAT64&gt; | Toys category revenue |
| `home_articles` | ARRAY&lt;FLOAT64&gt; | Home category revenue |
| `garden_articles` | ARRAY&lt;FLOAT64&gt; | Garden category revenue |
| `beauty_articles` | ARRAY&lt;FLOAT64&gt; | Beauty category revenue |
| `automotive_articles` | ARRAY&lt;FLOAT64&gt; | Automotive category revenue |

It is declared as the dbt source `raw_data` in [models/staging/schema.yml](data-transformation/dbt/models/staging/schema.yml).

### Silver: staging (`retail_staging`)

**`sales_staging`** (incremental, `merge` on `dates`, partitioned by day on `time_stamp`)

- The [`select_first_elem_for_arrays`](data-transformation/dbt/macros/select_first_elem_for_arrays.sql) macro reads the source schema and turns every `ARRAY` column into a scalar with `col[SAFE_OFFSET(0)]`. Non-array columns are kept as is. The macro therefore adapts automatically if a category is added to the table.
- Adds `time_stamp` = `SAFE.PARSE_TIMESTAMP('%Y-%m-%d-%H-%M-%S', dates)`.
- In incremental mode, only rows whose `time_stamp` is above the current maximum are processed; the `merge` on `dates` prevents duplicates.

**`sales_staging_date_decompose`** (incremental, `merge` on `dates`, partitioned by day)

Adds calendar fields extracted from `time_stamp` to `sales_staging`:

| Column | Expression | Example |
|---|---|---|
| `year` | `EXTRACT(YEAR ...)` | 2026 |
| `month` | `FORMAT_TIMESTAMP('%B', ...)` | March |
| `day` | `FORMAT_TIMESTAMP('%A', ...)` | Sunday |
| `hour` | `EXTRACT(HOUR ...)` | 14 |
| `minutes` | `EXTRACT(MINUTE ...)` | 5 |

### Silver: intermediate (`retail_intermediate`)

For each of the three grains (`hour`, `day` = day of week, `month` = month name), two views:

1. **`sum_aggregate_transformed_table_shops_by_<grain>`**: `GROUP BY <grain>` on `sales_staging_date_decompose` with `sum_visitors`, `sum_pages_viewed` and `sum_<category>_articles` for each category.
2. **`base_data_<grain>`**: takes the aggregate and adds `total_sum`, the sum of the `sum_<category>_articles` columns (total revenue for the period).

### Gold: marts (`retail_analytics`)

The `percentage_query_by_hour`, `percentage_query_by_day` and `percentage_query_by_month` tables (materialised as `table`) read `base_data_<grain>` and compute the KPIs.

### KPIs

All percentages are computed with `ROUND(SAFE_DIVIDE(x * 100, total_sum), 2)` as `NUMERIC`. `SAFE_DIVIDE` returns `NULL` instead of an error when `total_sum` is 0.

| KPI | Formula | Meaning |
|---|---|---|
| `sum_visitors`, `sum_pages_viewed` | sum over the period | Traffic by hour, day of week or month |
| `sum_<category>_articles` | sum over the period | Revenue per category |
| `total_sum` / `total_sum_rounded` | sum of category revenues (rounded to 2 decimals) | Total revenue for the period |
| `prct_<category>_articles` | `sum_<category>_articles × 100 / total_sum` | Share of each category in revenue (product mix) |
| `prct_visitors` | `sum_visitors × 100 / total_sum` | Visitors per 100 units of revenue |
| `prct_pages_viewed` | `sum_pages_viewed × 100 / total_sum` | Page views per 100 units of revenue |

These tables answer questions such as: which hour of the day brings the most revenue? which day of the week draws the most visitors? which category weighs most depending on the month?

### Data format tests

dbt tests are declared in each layer's `schema.yml` and run with `dbt test` or `dbt build`.

| Layer | Model | Columns | Tests |
|---|---|---|---|
| Bronze | source `raw_data.sales` | `dates` | `not_null` |
| Staging | `sales_staging` | `dates`, `visitors`, `pages_viewed`, `cities`, the 10 `<category>_articles`, `time_stamp` | `not_null` |
| Staging | `sales_staging_date_decompose` | `year`, `month`, `day`, `hour`, `minutes`, `time_stamp` | `not_null` |
| Intermediate | `sum_aggregate_..._by_{hour,day,month}` | grain key (`hour`, `day`, `month`) | `not_null`, `unique` |
| Intermediate | `base_data_{hour,day,month}` | grain key | `not_null`, `unique` |
| Intermediate | `base_data_{hour,day,month}` | `total_sum` | `not_null` |
| Marts | `percentage_query_by_{hour,day,month}` | grain key | `not_null`, `unique` |
| Marts | `percentage_query_by_{hour,day,month}` | `total_sum`, `total_sum_rounded` | `not_null` |

What these tests check:

- **Completeness**: no metric was lost when flattening the arrays (an empty array would yield `NULL` through `SAFE_OFFSET(0)`).
- **Date format**: a non-null `time_stamp` proves that `dates` follows `YYYY-MM-DD-HH-MM-SS`, since `SAFE.PARSE_TIMESTAMP` returns `NULL` on an invalid format.
- **Grain**: `unique` on the grain key guarantees one row per hour, day or month in the aggregates and marts.

---

## 6. CI/CD

Each push to `main` triggers the Cloud Build pipeline of the changed component:

| Changed files | Pipeline | Artifact Registry image | Terraform target |
|---|---|---|---|
| `data-source-api/**` | `ci-cd/data-source-api-deployment.yaml` | `fastapi-app` | stack `data-source-api` |
| `data-extraction/**` | `ci-cd/data-extraction-job-deployment.yaml` | `extraction-job` | `module.cloud_run_job_data_extraction` |
| `data-population/**` | `ci-cd/data-population-job-deployment.yaml` | `population-job` | `module.cloud_run_job_data_processing` |
| `data-transformation/**` | `ci-cd/dbt-jobs/dbt-pipeline-deployment.yaml` | `dbt-project` | `cloud_run_job_dbt_*` modules |

Common steps: `docker build` → push the image tagged `$SHORT_SHA` → `terraform apply -target=<module>`.

Changes to `terraform/` and `composer/` trigger no pipeline: apply Terraform by hand (`module.composer` of the `platform/data` stack for the DAGs).

---

## 7. Repository layout

```
data-source-api/       FastAPI API (simulated data source)
data-extraction/       Extraction job API → GCS
data-population/       Loading job GCS → BigQuery
data-transformation/   dbt project (staging / intermidiate / marts) + Dockerfile
composer/dags/         Airflow DAGs orchestrating dbt
ci-cd/                 Cloud Build pipelines (one per component)
terraform/modules/     Reusable modules
terraform/platform/    Applied stacks (data, data-source-api, data-jobs)
```

---

## 8. Running locally

```bash
# API (GCP credentials via ADC + PROJECT_ID, SECRET_NAME, VERSION, DATA_API_KEY_NAME)
cd data-source-api && pip install . && uvicorn main:app --reload --port 8000
# Interactive docs: http://localhost:8000/docs

# Python jobs (variables read from a .env file)
cd data-extraction && pip install -r requirements.txt && python main.py
cd data-population && pip install -r requirements.txt && python main.py

# dbt (PROJECT_ID, DATASET=retail_brut, BQ_TABLE_NAME=sales, LOCATION=europe-west9)
cd data-transformation/dbt
dbt run --select staging          # then intermidiate, marts
dbt build --select sales_staging  # run + tests for one model
dbt test --select marts           # tests for one layer
```

> `uvloop` (a dependency of the API and the extraction job) does not install on Windows: use Docker or WSL.

---
---

<a id="francais"></a>

# Retail Analytics – Data Platform GCP

[English](#english) · **Français**

Ce projet monte de bout en bout une plateforme data e-commerce sur Google Cloud. Il a trois objectifs :

1. **Déployer une API de données simulées** : une API FastAPI génère des métriques semblables à celles d'un site e-commerce (visiteurs, pages vues, ville du magasin, chiffre d'affaires par catégorie de produits).
2. **Déployer toute la data platform en Terraform** : data lake GCS, data warehouse BigQuery organisé en architecture médaillon, Cloud Run, Cloud Scheduler, Cloud Composer (Airflow), Artifact Registry, IAM et CI/CD Cloud Build.
3. **Orchestrer les jobs ELT** : extraction (API → data lake), chargement (data lake → table brute BigQuery), puis transformation avec dbt (staging → intermediate → marts) jusqu'aux KPI.

- **Projet GCP** : `glossy-metric-481911-c7`, région `europe-west9` (Cloud Scheduler en `europe-west3`)
- **Stack** : Python 3.11, FastAPI, dbt-bigquery, Terraform, Cloud Build, Cloud Run, Cloud Scheduler, Cloud Composer 3 (Airflow 2.10)

---

## Sommaire

1. [Architecture globale](#1-architecture-globale)
2. [L'API de données simulées](#2-lapi-de-données-simulées)
3. [Infrastructure Terraform](#3-infrastructure-terraform)
4. [Orchestration des jobs ELT](#4-orchestration-des-jobs-elt)
5. [Architecture médaillon et dbt](#5-architecture-médaillon-et-dbt)
6. [CI/CD](#6-cicd-1)
7. [Organisation du dépôt](#7-organisation-du-dépôt)
8. [Exécution en local](#8-exécution-en-local)

---

## 1. Architecture globale

```mermaid
flowchart LR
    subgraph Source
        API["data-source-api<br/>FastAPI · Cloud Run service"]
        SM[(Secret Manager<br/>clé API)]
    end

    subgraph Extraction & Chargement
        SCH[Cloud Scheduler<br/>cron]
        EXT["extraction-from-data-source-api<br/>Cloud Run job"]
        POP["population-sales-brut<br/>Cloud Run job"]
    end

    subgraph Data lake GCS
        RAWF[("data/*.json")]
        DONE[("data-processed/*.json")]
    end

    subgraph Data warehouse BigQuery
        BRONZE[("Bronze<br/>retail_brut.sales")]
        SILVER[("Silver<br/>retail_staging<br/>retail_intermediate")]
        GOLD[("Gold<br/>retail_analytics")]
    end

    subgraph Transformation
        AF["Composer / Airflow<br/>DAG dbt_cloud_run_pipeline"]
        STG["dbt-staging-job"]
        INT["dbt-intermidate-job"]
        MRT["dbt-marts-job"]
    end

    SCH --> EXT
    SM -.-> API
    SM -.-> EXT
    EXT -->|GET + header clé API| API
    EXT --> RAWF
    SCH --> POP
    RAWF --> POP --> BRONZE
    POP -->|déplace les fichiers chargés| DONE
    AF --> STG --> INT --> MRT
    BRONZE --> STG --> SILVER
    INT --> SILVER
    MRT --> GOLD
```

| Étape | Composant | Entrée → Sortie |
|---|---|---|
| 1. Source | `data-source-api/` (Cloud Run service) | Génère des métriques e-commerce déterministes pour une date donnée |
| 2. Extraction | `data-extraction/` (Cloud Run job, Cloud Scheduler) | API → `gs://retail-analytics-data-lake-<projet>/data/<horodatage>.json` |
| 3. Chargement | `data-population/` (Cloud Run job) | `data/*.json` → `retail_brut.sales` (append), fichiers déplacés vers `data-processed/` |
| 4. Staging | dbt `models/staging` → `retail_staging` | Aplatissement des tableaux, parsing du timestamp, décomposition calendaire |
| 5. Intermédiaire | dbt `models/intermidiate` → `retail_intermediate` | Agrégats par heure, jour de la semaine et mois |
| 6. Marts | dbt `models/marts` → `retail_analytics` | KPI en pourcentage par heure, jour et mois |

---

## 2. L'API de données simulées

Code : [data-source-api/](data-source-api/). L'API est une application FastAPI déployée en service Cloud Run (1 à 10 instances, 1 vCPU, 512 Mi). Les valeurs sont produites par la classe `MetricsGenerator` ([src/sensor.py](data-source-api/src/sensor.py)).

### Authentification

Chaque route exige un header HTTP dont le nom est donné par la variable `DATA_API_KEY_NAME`. Sa valeur doit correspondre au secret lu dans Secret Manager au démarrage (`projects/<PROJECT_ID>/secrets/<SECRET_NAME>/versions/<VERSION>`). Une clé absente ou fausse renvoie `403 Could not validate credentials`.

### Paramètres communs

Toutes les routes acceptent :

| Paramètre | Type | Description |
|---|---|---|
| `date` | string | Une date au format `YYYY-MM-DD-HH-MM-SS` (ex. `2026-03-01-14-05-00`) |
| `dates` | liste de strings | Plusieurs dates, en répétant le paramètre : `?dates=...&dates=...` |

Au moins une date est obligatoire. Les réponses sont toujours des **listes alignées sur `dates`** : le i-ème élément de chaque liste correspond à la i-ème date.

Erreurs (`400`) : aucune date fournie, format de date invalide, ou catégorie inconnue.

### Routes et format des données générées

| Route | Clé renvoyée | Type | Règle de génération |
|---|---|---|---|
| `GET /cities` | `cities` | liste de string | Ville du magasin, tirée au hasard avec le timestamp comme graine parmi : Paris, Marseille, Lyon, Toulouse, Nice, Nantes, Strasbourg, Montpellier, Bordeaux, Lille |
| `GET /visitors` | `visitors` | liste d'entiers | Nombre de visiteurs entre 50 et 500, calculé à partir des 3 derniers chiffres du timestamp Unix |
| `GET /pages_viewed` | `pages_viewed` | liste d'entiers | Pages vues entre 1 et 19, issues d'un hash MD5 de la date à la minute |
| `GET /articles/{category}` | `{category}_articles` | liste de floats | Chiffre d'affaires de la catégorie (2 décimales) |

Catégories disponibles pour `/articles/{category}` : `food`, `wear`, `electronics`, `books`, `sports`, `toys`, `home`, `garden`, `beauty`, `automotive`.

**Calcul du chiffre d'affaires par catégorie** : pour une minute donnée, un CA total entre 1 et 1 000 est dérivé d'un hash MD5 de la date. Chaque catégorie reçoit ensuite un poids (hash de `date-catégorie` modulo 100), et le CA total est réparti proportionnellement à ces poids. La somme des 10 catégories est donc égale (aux arrondis près) au CA total de la minute.

La génération est **déterministe** : la même date renvoie toujours les mêmes valeurs, ce qui rend les rejeux et les tests reproductibles.

Exemple :

```http
GET /articles/food?date=2026-03-01-14-05-00
<DATA_API_KEY_NAME>: <clé>
```

(valeurs ci-dessous données à titre d'illustration)

```json
{ "food_articles": [87.42], "dates": ["2026-03-01-14-05-00"] }
```

### Document produit par l'extraction

Le job d'extraction appelle les 4 routes (et les 10 catégories) pour la même date, puis fusionne les réponses en un seul objet JSON. C'est ce document qui est stocké dans le data lake et chargé dans BigQuery :

```json
{
  "cities": ["Lyon"],
  "dates": ["2026-03-01-14-05-00"],
  "pages_viewed": [12],
  "visitors": [318],
  "food_articles": [87.42],
  "wear_articles": [64.1],
  "electronics_articles": [120.55],
  "books_articles": [33.8],
  "sports_articles": [71.02],
  "toys_articles": [15.4],
  "home_articles": [98.77],
  "garden_articles": [42.0],
  "beauty_articles": [55.13],
  "automotive_articles": [9.6]
}
```

---

## 3. Infrastructure Terraform

Toute la plateforme est décrite dans [terraform/](terraform/) : des **modules** réutilisables dans `terraform/modules/` et trois **stacks** appliquées dans `terraform/platform/`. Chaque stack a son propre state dans le bucket GCS `tf-states-retail-analytics` et lit les sorties des stacks précédentes via `terraform_remote_state`.

```mermaid
flowchart TB
    D["platform/data<br/>state : platforms/data"]
    A["applications/data-source-api<br/>state : platforms/runtime"]
    J["applications/data-jobs<br/>state : platforms/runtime/jobs"]
    D --> A --> J
    D --> J
```

### Modules

| Module | Rôle |
|---|---|
| `iam` | Compte de service `platform-full-access-data` utilisé par tous les services (Storage, BigQuery, Secret Manager, Run, Scheduler, Composer, Logging, Artifact Registry…) |
| `artifact-registry` | Dépôt Docker `data-api` qui héberge les images de l'API, des jobs et du projet dbt |
| `google-cloud-storage` | **Data lake** `retail-analytics-data-lake-<projet>` et bucket `dbt-bucket-<projet>` |
| `bigquery` | Dataset `retail_brut` et table brute `sales` (couche bronze) |
| `cloud-run/cloud-run-service` | Service Cloud Run de l'API |
| `cloud-run/cloud-run-jobs` | Jobs Cloud Run génériques (image, commande, args, env) + déclencheur Cloud Scheduler optionnel |
| `composer` | Environnement Cloud Composer `retail-analytics-composer` (Composer 3, Airflow 2.10.5, taille SMALL) et upload des DAG `test_pipeline_dbt*.py` dans son bucket |
| `cloudbuild-trigger` | Triggers Cloud Build sur la branche `main` |

### Data lake

Le bucket `retail-analytics-data-lake-<projet>` suit un cycle de vie pensé pour limiter les coûts :

| Âge de l'objet | Classe de stockage |
|---|---|
| 0 à 30 jours | STANDARD |
| 30 jours | NEARLINE |
| 90 jours | COLDLINE |
| 365 jours | ARCHIVE |
| 730 jours | suppression |

Il contient deux préfixes : `data/` (fichiers en attente de chargement) et `data-processed/` (fichiers déjà chargés dans BigQuery).

### Stacks

| Stack | Ressources |
|---|---|
| `platform/data` | IAM, Artifact Registry, BigQuery (`retail_brut.sales`), buckets GCS, Composer, triggers Cloud Build, activation de l'API Cloud Scheduler |
| `applications/data-source-api` | Service Cloud Run de l'API |
| `applications/data-jobs` | Jobs d'extraction, de chargement et dbt (staging, intermidiate, marts) ; les jobs d'extraction et de chargement ont un Cloud Scheduler actif |

Ordre d'application : `platform/data` → `applications/data-source-api` → `applications/data-jobs`.

```bash
cd terraform/platform/data && terraform init && terraform apply
```

> Dans `applications/data-jobs`, plusieurs variables n'ont pas de valeur par défaut (`region`, `region_schedular`, `repo_name`) et les tags d'image valent `"default"`. N'appliquez jamais cette stack sans `-target` et `-var` : reprenez ceux des fichiers `ci-cd/*.yaml`.

---

## 4. Orchestration des jobs ELT

```mermaid
sequenceDiagram
    participant S as Cloud Scheduler
    participant E as Job extraction
    participant A as API
    participant G as GCS data lake
    participant P as Job population
    participant B as BigQuery
    participant F as Airflow (Composer)
    participant D as Jobs dbt

    S->>E: cron
    loop 4 fois, toutes les 5 s
        E->>A: GET /cities, /visitors, /pages_viewed, /articles/*
        E->>G: data/<horodatage>.json
    end
    S->>P: cron
    P->>G: liste data/*
    P->>B: load NDJSON → retail_brut.sales (WRITE_APPEND)
    P->>G: copie vers data-processed/ puis suppression
    F->>D: dbt-staging-job → dbt-intermidate-job → dbt-marts-job
```

### Extraction : `extraction-from-data-source-api`

Code : [data-extraction/main.py](data-extraction/main.py).

- Déclenché par Cloud Scheduler (cron défini par `scheduler_cron_for_extraction_job`, par défaut toutes les minutes, fuseau UTC).
- À chaque exécution, fait 4 extractions espacées de 5 secondes. Chaque extraction prend l'heure courante, appelle toutes les routes de l'API avec la clé lue dans Secret Manager, fusionne les réponses et écrit un fichier `data/<YYYY-MM-DD-HH-MM-SS>.json`.
- Une erreur sur une route est journalisée sans arrêter les autres.

### Chargement : `population-sales-brut`

Code : [data-population/main.py](data-population/main.py).

- Déclenché par Cloud Scheduler (cron défini par `scheduler_cron_for_population_job`, par défaut toutes les minutes, fuseau UTC).
- Liste les fichiers sous `data/` (10 000 maximum) et les découpe en lots de 1 000.
- Chaque lot est chargé dans `retail_brut.sales` par un load job BigQuery (`NEWLINE_DELIMITED_JSON`, `WRITE_APPEND`, `ignore_unknown_values`).
- En cas de succès, chaque fichier reçoit les métadonnées `status=SUCCESS` et `succeed_at`, puis est déplacé vers `data-processed/`. Ce déplacement garantit qu'un fichier n'est chargé qu'une fois.
- En cas d'échec, les fichiers restent dans `data/` avec `status=FAILED`, le message d'erreur et `failed_at`, ce qui permet de les rejouer.

### Transformation : jobs dbt et DAG Airflow

Les trois couches dbt tournent comme trois jobs Cloud Run qui partagent la même image (`dbt-project`) et diffèrent seulement par leurs arguments (`dbt run --select staging|intermidiate|marts`).

Le DAG Airflow `dbt_cloud_run_pipeline` ([composer/dags/test_pipeline_dbt.py](composer/dags/test_pipeline_dbt.py)) les enchaîne avec `CloudRunExecuteJobOperator` :

```
dbt_staging >> dbt_intermidate >> dbt_marts
```

- Déclenchement manuel (`schedule=None`), 1 retry, e-mail en cas d'échec.
- La variante [test_pipeline_dbt_log.py](composer/dags/test_pipeline_dbt_log.py) ajoute après chaque job une tâche qui récupère les logs Cloud Run dans Cloud Logging et les affiche dans l'interface Airflow.
- Les DAG sont uploadés dans le bucket Composer par le module Terraform `composer`.

---

## 5. Architecture médaillon et dbt

Le projet dbt se trouve dans [data-transformation/dbt/](data-transformation/dbt/). Les datasets BigQuery sont nommés `retail_` + `+schema` du `dbt_project.yml`.

| Couche médaillon | Dataset BigQuery | Produit par | Contenu |
|---|---|---|---|
| **Bronze** (brut) | `retail_brut` | job population | Copie fidèle des fichiers JSON, colonnes en tableaux |
| **Silver** (nettoyé) | `retail_staging` | dbt `staging` | Une ligne par extraction, valeurs scalaires, timestamp typé, champs calendaires |
| **Silver** (agrégé) | `retail_intermediate` | dbt `intermidiate` | Sommes par heure, jour de la semaine et mois |
| **Gold** (KPI) | `retail_analytics` | dbt `marts` | Tables de KPI en pourcentage, prêtes pour la BI |

### Lignage

```mermaid
flowchart LR
    SRC[(retail_brut.sales)] --> S1[sales_staging]
    S1 --> S2[sales_staging_date_decompose]
    S2 --> AH[sum_aggregate_..._by_hour] --> BH[base_data_hour] --> MH[percentage_query_by_hour]
    S2 --> AD[sum_aggregate_..._by_day] --> BD[base_data_day] --> MD[percentage_query_by_day]
    S2 --> AM[sum_aggregate_..._by_month] --> BM[base_data_month] --> MM[percentage_query_by_month]
```

### Bronze : table brute `retail_brut.sales`

Le schéma est défini dans [terraform/modules/bigquery/main.tf](terraform/modules/bigquery/main.tf). Comme l'API renvoie des listes, toutes les colonnes sont en mode `REPEATED` (tableaux), avec un seul élément par ligne en pratique.

| Colonne | Type BigQuery | Description |
|---|---|---|
| `dates` | ARRAY&lt;STRING&gt; | Date de l'extraction, format `YYYY-MM-DD-HH-MM-SS` |
| `visitors` | ARRAY&lt;INT64&gt; | Nombre de visiteurs (50 à 500) |
| `pages_viewed` | ARRAY&lt;INT64&gt; | Nombre de pages vues (1 à 19) |
| `cities` | ARRAY&lt;STRING&gt; | Ville du magasin |
| `food_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie alimentation |
| `wear_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie habillement |
| `electronics_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie électronique |
| `books_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie livres |
| `sports_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie sport |
| `toys_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie jouets |
| `home_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie maison |
| `garden_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie jardin |
| `beauty_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie beauté |
| `automotive_articles` | ARRAY&lt;FLOAT64&gt; | CA de la catégorie automobile |

Elle est déclarée comme source dbt `raw_data` dans [models/staging/schema.yml](data-transformation/dbt/models/staging/schema.yml).

### Silver : staging (`retail_staging`)

**`sales_staging`** (incrémental, `merge` sur `dates`, partitionné par jour sur `time_stamp`)

- La macro [`select_first_elem_for_arrays`](data-transformation/dbt/macros/select_first_elem_for_arrays.sql) lit le schéma de la source et transforme chaque colonne `ARRAY` en valeur scalaire avec `col[SAFE_OFFSET(0)]`. Les colonnes non tableaux sont gardées telles quelles. La macro s'adapte donc automatiquement si une catégorie est ajoutée à la table.
- Ajout de `time_stamp` = `SAFE.PARSE_TIMESTAMP('%Y-%m-%d-%H-%M-%S', dates)`.
- En mode incrémental, seules les lignes dont `time_stamp` dépasse le maximum déjà présent sont traitées ; le `merge` sur `dates` évite les doublons.

**`sales_staging_date_decompose`** (incrémental, `merge` sur `dates`, partitionné par jour)

Ajoute à `sales_staging` des champs calendaires extraits de `time_stamp` :

| Colonne | Calcul | Exemple |
|---|---|---|
| `year` | `EXTRACT(YEAR ...)` | 2026 |
| `month` | `FORMAT_TIMESTAMP('%B', ...)` | March |
| `day` | `FORMAT_TIMESTAMP('%A', ...)` | Sunday |
| `hour` | `EXTRACT(HOUR ...)` | 14 |
| `minutes` | `EXTRACT(MINUTE ...)` | 5 |

### Silver : intermédiaire (`retail_intermediate`)

Pour chacune des trois granularités (`hour`, `day` = jour de la semaine, `month` = nom du mois), deux vues :

1. **`sum_aggregate_transformed_table_shops_by_<grain>`** : `GROUP BY <grain>` sur `sales_staging_date_decompose` avec
   `sum_visitors`, `sum_pages_viewed` et `sum_<catégorie>_articles` pour chaque catégorie.
2. **`base_data_<grain>`** : reprend l'agrégat et ajoute `total_sum`, la somme des `sum_<catégorie>_articles` (CA total de la période).

### Gold : marts (`retail_analytics`)

Les tables `percentage_query_by_hour`, `percentage_query_by_day` et `percentage_query_by_month` (matérialisées en `table`) reprennent `base_data_<grain>` et calculent les KPI.

### KPI calculés

Tous les pourcentages sont calculés avec `ROUND(SAFE_DIVIDE(x * 100, total_sum), 2)` en `NUMERIC`. `SAFE_DIVIDE` renvoie `NULL` au lieu d'une erreur si `total_sum` vaut 0.

| KPI | Formule | Lecture |
|---|---|---|
| `sum_visitors`, `sum_pages_viewed` | somme sur la période | Trafic par heure, jour de la semaine ou mois |
| `sum_<catégorie>_articles` | somme sur la période | CA de chaque catégorie |
| `total_sum` / `total_sum_rounded` | somme des CA par catégorie (arrondi à 2 décimales) | CA total de la période |
| `prct_<catégorie>_articles` | `sum_<catégorie>_articles × 100 / total_sum` | Part de chaque catégorie dans le CA (mix produit) |
| `prct_visitors` | `sum_visitors × 100 / total_sum` | Visiteurs rapportés à 100 unités de CA |
| `prct_pages_viewed` | `sum_pages_viewed × 100 / total_sum` | Pages vues rapportées à 100 unités de CA |

Ces tables répondent à des questions comme : quelle heure de la journée génère le plus de CA ? quel jour de la semaine attire le plus de visiteurs ? quelle catégorie pèse le plus selon le mois ?

### Tests sur le format des données

Les tests dbt sont déclarés dans les `schema.yml` de chaque couche et se lancent avec `dbt test` ou `dbt build`.

| Couche | Modèle | Colonnes | Tests |
|---|---|---|---|
| Bronze | source `raw_data.sales` | `dates` | `not_null` |
| Staging | `sales_staging` | `dates`, `visitors`, `pages_viewed`, `cities`, les 10 `<catégorie>_articles`, `time_stamp` | `not_null` |
| Staging | `sales_staging_date_decompose` | `year`, `month`, `day`, `hour`, `minutes`, `time_stamp` | `not_null` |
| Intermediate | `sum_aggregate_..._by_{hour,day,month}` | clé de grain (`hour`, `day`, `month`) | `not_null`, `unique` |
| Intermediate | `base_data_{hour,day,month}` | clé de grain | `not_null`, `unique` |
| Intermediate | `base_data_{hour,day,month}` | `total_sum` | `not_null` |
| Marts | `percentage_query_by_{hour,day,month}` | clé de grain | `not_null`, `unique` |
| Marts | `percentage_query_by_{hour,day,month}` | `total_sum`, `total_sum_rounded` | `not_null` |

Ce que ces tests vérifient :

- **Complétude** : aucune métrique n'a été perdue en aplatissant les tableaux (un tableau vide donnerait `NULL` via `SAFE_OFFSET(0)`).
- **Format de date** : `time_stamp` non nul prouve que `dates` respecte bien `YYYY-MM-DD-HH-MM-SS`, puisque `SAFE.PARSE_TIMESTAMP` renvoie `NULL` sur un format invalide.
- **Granularité** : `unique` sur la clé de grain garantit une seule ligne par heure, jour ou mois dans les agrégats et les marts.

---

## 6. CI/CD

Chaque push sur `main` déclenche le pipeline Cloud Build du composant modifié :

| Fichiers modifiés | Pipeline | Image Artifact Registry | Cible Terraform |
|---|---|---|---|
| `data-source-api/**` | `ci-cd/data-source-api-deployment.yaml` | `fastapi-app` | stack `data-source-api` |
| `data-extraction/**` | `ci-cd/data-extraction-job-deployment.yaml` | `extraction-job` | `module.cloud_run_job_data_extraction` |
| `data-population/**` | `ci-cd/data-population-job-deployment.yaml` | `population-job` | `module.cloud_run_job_data_processing` |
| `data-transformation/**` | `ci-cd/dbt-jobs/dbt-pipeline-deployment.yaml` | `dbt-project` | modules `cloud_run_job_dbt_*` |

Étapes communes : `docker build` → push de l'image taguée `$SHORT_SHA` → `terraform apply -target=<module>`.

Les modifications de `terraform/` et `composer/` ne déclenchent aucun pipeline : appliquez Terraform à la main (`module.composer` de la stack `platform/data` pour les DAG).

---

## 7. Organisation du dépôt

```
data-source-api/       API FastAPI (source de données simulées)
data-extraction/       Job d'extraction API → GCS
data-population/       Job de chargement GCS → BigQuery
data-transformation/   Projet dbt (staging / intermidiate / marts) + Dockerfile
composer/dags/         DAG Airflow d'orchestration dbt
ci-cd/                 Pipelines Cloud Build (un par composant)
terraform/modules/     Modules réutilisables
terraform/platform/    Stacks appliquées (data, data-source-api, data-jobs)
```

---

## 8. Exécution en local

```bash
# API (identifiants GCP via ADC + PROJECT_ID, SECRET_NAME, VERSION, DATA_API_KEY_NAME)
cd data-source-api && pip install . && uvicorn main:app --reload --port 8000
# Documentation interactive : http://localhost:8000/docs

# Jobs Python (variables lues depuis un fichier .env)
cd data-extraction && pip install -r requirements.txt && python main.py
cd data-population && pip install -r requirements.txt && python main.py

# dbt (PROJECT_ID, DATASET=retail_brut, BQ_TABLE_NAME=sales, LOCATION=europe-west9)
cd data-transformation/dbt
dbt run --select staging          # puis intermidiate, marts
dbt build --select sales_staging  # run + tests d'un modèle
dbt test --select marts           # tests d'une couche
```

> `uvloop` (dépendance de l'API et du job d'extraction) ne s'installe pas sous Windows : utilisez Docker ou WSL.

