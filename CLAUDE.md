## Projet
- Pipeline data retail GCP (projet `glossy-metric-481911-c7`, `europe-west9`) : Python 3.11, FastAPI, dbt-bigquery, Terraform, Cloud Build, Cloud Run, Composer.
- Flux : `data-source-api/` (API FastAPI de données simulées, Cloud Run service) → `data-extraction/` (job : API → GCS `data/*.json`) → `data-population/` (job : GCS → BQ `retail_brut.sales`, puis blobs → `data-processed/`) → `data-transformation/dbt/` (staging → intermidiate → marts).
- `composer/dags/` : DAG Airflow enchaînant les 3 jobs dbt Cloud Run. `ci-cd/` : Cloud Build (docker build/push + `terraform apply -target`).
- `terraform/modules/` : modules ; `terraform/platform/` : stacks appliquées.

## Commandes
- Aucun Makefile/pyproject/package.json. Build : `docker build -t <img> <dossier_service>`.
- Dev API : `cd data-source-api && pip install . && uvicorn main:app --reload --port 8000` (`python main.py` ne lance rien).
  - Secret Manager lu à l'import → ADC + env `PROJECT_ID`, `SECRET_NAME`, `VERSION`, `DATA_API_KEY_NAME`.
- Jobs : `cd data-extraction|data-population && pip install -r requirements.txt && python main.py` (env via `.env`).
- uvloop (API, extraction) non installable sous Windows → Docker/WSL.
- dbt : depuis `data-transformation/dbt` (profiles.yml local, auth oauth = ADC) ; env `PROJECT_ID`, `DATASET=retail_brut`, `BQ_TABLE_NAME=sales`, `LOCATION=europe-west9`.
  - Couche : `dbt run --select staging|intermidiate|marts` (= args des jobs Cloud Run).
  - Un modèle : `dbt build --select <modele>` (run + tests) ; tests seuls : `dbt test --select <modele>`.
- Tests : uniquement tests dbt des `models/*/schema.yml`. Pas de pytest ; `data-population/test.py` = script manuel.
- Lint/format : aucun outil configuré.
- Deploy manuel : `cd terraform/platform/<stack> && terraform init && terraform apply` (+ `-target`/`-var` repris de `ci-cd/*.yaml`).
- Composer + upload des DAG `test_pipeline_dbt*.py` : `module.composer` de la stack `platform/data`.

## À ignorer (générés, gitignorés)
- `.git/`, `**/__pycache__/`, `**/.terraform/`, `**/.terraform.lock.hcl`, `**/logs/`
- `data-transformation/dbt/{target,dbt_internal_packages}/`, `data-transformation/dbt/.user.yml`
- venvs : `data-transformation/env-dbt/`, `data-transformation/dbt/{env-dbt,dbt-env}/`, `data-population/env-population/`

## Règles d'économie de tokens
- Chercher avant de lire : grep/glob pour localiser, puis lire seulement les lignes utiles (offset/limit), jamais un gros fichier en entier sans raison.
- Ne pas relire un fichier déjà lu dans la session, sauf s'il a changé.
- Modifier par edits ciblés, ne jamais réécrire un fichier entier pour un petit changement.
- Lancer uniquement les tests concernés (`dbt test --select <modele>`), pas toute la suite, sauf si demandé.
- Limiter la sortie des commandes verbeuses (`| tail -n 50`, `dbt --quiet`, `terraform plan -no-color`).
- Pas d'exploration large du dépôt sans nécessité : si la tâche est floue, poser une question courte plutôt que tout parcourir.
- Réponses courtes : pas de récapitulatif des étapes, pas de reformulation de la demande, pas de code déjà visible dans le diff. Résultat + 1 ligne d'explication.
- Pas de commentaires ni de docs ajoutés au code sauf demande.

## Conventions / pièges
- Orthographe figée : `intermidiate` (dossier dbt, clé `dbt_project.yml`, `--select`), `intermidate` (job Cloud Run, module TF, DAG), `schedular` → renommer partout ou pas du tout.
- dbt : datasets BQ = `retail_` + `+schema` → `retail_staging`, `retail_intermediate`, `retail_analytics`.
- Terraform : 3 stacks, state GCS `tf-states-retail-analytics`, ordre `platform/data` → `applications/data-source-api` → `applications/data-jobs` (remote_state) ; `terraform/*.tf` racine sans ressources.
- data-jobs : `region`, `region_schedular`, `repo_name` sans défaut, tags image = `"default"` → jamais d'apply sans `-target` ni `-var`.
- Push `main` touchant `data-*/**` ou `ci-cd/**` = build + déploiement prod auto ; `terraform/` et `composer/` : aucun trigger.
