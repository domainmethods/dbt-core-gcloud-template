#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
source ./.env

require_env(){
  local v
  for v in "$@"; do
    if [[ -z "${!v:-}" ]]; then
      echo "Missing env: $v"
      exit 1
    fi
  done
  return 0
}

info(){ echo "[info] $*"; }

require_env PROJECT_ID REGION AR_REPO IMAGE_NAME IMAGE_TAG PROD_SA_ID PROD_DATASET BQ_LOCATION

# Secret Manager secrets as env vars (#32); infra/12-secret-manager.sh sets them up.
# Parsed first, so a bad entry stops the script before it creates or builds anything.
SECRET_ARGS=()
if [[ -n "${PROD_SECRETS:-}" ]]; then
  source ../scripts/prod_secrets.sh
  SECRET_MAP=$(prod_secrets_flag "$PROD_SECRETS")
  [[ -z "$SECRET_MAP" ]] || SECRET_ARGS=(--set-secrets="$SECRET_MAP")
fi

PROD_PROJECT_ID="${PROD_PROJECT_ID:-$PROJECT_ID}"
PROD_SA_EMAIL="${PROD_SA_ID}@${PROJECT_ID}.iam.gserviceaccount.com"
IMAGE_PATH="${REGION}-docker.pkg.dev/${PROD_PROJECT_ID}/${AR_REPO}/${IMAGE_NAME}"
IMAGE_URI="${IMAGE_PATH}:${IMAGE_TAG}"

# Resolve artifacts/docs buckets and docs generation toggle
ARTIFACTS_BUCKET="${DBT_ARTIFACTS_BUCKET:-${DBT_DOCS_BUCKET:-}}"
GENERATE_DOCS_FLAG="${GENERATE_DOCS:-true}"
RUN_FRESHNESS_FLAG="${RUN_FRESHNESS:-true}"

# Ensure required CLIs are present
command -v gcloud >/dev/null || { echo "gcloud not found"; exit 1; }
# Cloud Build when docker is missing or its daemon isn't running (the usual macOS
# case without Docker Desktop), instead of failing in `docker build` (#28).
HAVE_DOCKER=1
NO_DOCKER_REASON=""
if ! command -v docker >/dev/null 2>&1; then
  HAVE_DOCKER=0
  NO_DOCKER_REASON="docker not found"
elif ! docker info >/dev/null 2>&1; then
  HAVE_DOCKER=0
  NO_DOCKER_REASON="docker is installed but its daemon isn't running"
fi

ensure_ar_repo(){
  if gcloud artifacts repositories describe "$AR_REPO" --location "$REGION" --project "$PROD_PROJECT_ID" >/dev/null 2>&1; then
    info "Artifact Registry repo exists: ${AR_REPO} (${REGION})"
  else
    info "Creating Artifact Registry repo: ${AR_REPO} (${REGION})"
    gcloud artifacts repositories create "$AR_REPO" \
      --repository-format=docker \
      --location="$REGION" \
      --description="dbt containers" \
      --project "$PROD_PROJECT_ID"
  fi
}

image_tag_exists(){
  # Returns 0 if the specific tag exists, 1 otherwise
  local tag_exists
  tag_exists=$(gcloud artifacts docker tags list "$IMAGE_PATH" \
    --filter="TAG=${IMAGE_TAG}" \
    --format="value(TAG)" \
    --project "$PROD_PROJECT_ID" 2>/dev/null || true)
  [[ -n "$tag_exists" ]]
}

ensure_image(){
  if image_tag_exists; then
    info "Image tag exists: ${IMAGE_URI}"
    return 0
  fi
  info "Image tag not found; building and pushing: ${IMAGE_URI}"
  if [[ "$HAVE_DOCKER" -eq 1 ]]; then
    # Ensure Docker is authenticated for Artifact Registry
    gcloud auth configure-docker "${REGION}-docker.pkg.dev" -q >/dev/null
    # Build from repo root
    pushd "$(dirname "$PWD")" >/dev/null
    docker build -t "$IMAGE_URI" .
    docker push "$IMAGE_URI"
    popd >/dev/null
  else
    info "${NO_DOCKER_REASON}; using Cloud Build to build and push"
    # Ensure Cloud Build API is enabled
    gcloud services enable cloudbuild.googleapis.com --project "$PROD_PROJECT_ID" >/dev/null
    # Submit build from repo root
    pushd "$(dirname "$PWD")" >/dev/null
    if ! CLOUDSDK_GCLOUDIGNORE_ENABLED=true gcloud builds submit \
      --region="$REGION" --tag "$IMAGE_URI" --project "$PROD_PROJECT_ID" .; then
      echo "[error] Cloud Build failed to build and push image: ${IMAGE_URI}" >&2
      echo "        Check build logs: gcloud builds log --region=${REGION} --project=${PROD_PROJECT_ID}" >&2
      popd >/dev/null
      exit 1
    fi
    popd >/dev/null
  fi
}

ensure_ar_repo
ensure_image

env_kvs=(
  "DBT_TARGET=prod"
  # guard_dev_environment() only lets --target prod through when CI=true.
  "CI=true"
  "DBT_GCP_PROJECT_PROD=${PROD_PROJECT_ID}"
  "DBT_BQ_DATASET_PROD=${PROD_DATASET}"
  "DBT_BQ_LOCATION=${BQ_LOCATION}"
  "GENERATE_DOCS=${GENERATE_DOCS_FLAG}"
  "RUN_FRESHNESS=${RUN_FRESHNESS_FLAG}"
  "DBT_PROFILES_DIR=/app/profiles"
)
if [[ -n "${ARTIFACTS_BUCKET}" ]]; then
  env_kvs+=("DBT_ARTIFACTS_BUCKET=${ARTIFACTS_BUCKET}")
fi
if [[ -n "${DBT_DOCS_BUCKET:-}" ]]; then
  env_kvs+=("DBT_DOCS_BUCKET=${DBT_DOCS_BUCKET}")
fi
if [[ -n "${FRESHNESS_SELECT:-}" ]]; then
  env_kvs+=("FRESHNESS_SELECT=${FRESHNESS_SELECT}")
fi
if [[ -n "${DBT_MAX_BYTES_BILLED:-}" ]]; then
  env_kvs+=("DBT_MAX_BYTES_BILLED=${DBT_MAX_BYTES_BILLED}")
fi
if [[ -n "${DBT_BQ_PRIORITY:-}" ]]; then
  env_kvs+=("DBT_BQ_PRIORITY=${DBT_BQ_PRIORITY}")
fi
if [[ -n "${DBT_JOB_EXECUTION_TIMEOUT_SEC:-}" ]]; then
  env_kvs+=("DBT_JOB_EXECUTION_TIMEOUT_SEC=${DBT_JOB_EXECUTION_TIMEOUT_SEC}")
fi
ENV_VARS="$(IFS=,; echo "${env_kvs[*]}")"

info "Deploying Cloud Run Job 'dbt-prod-run' with image: ${IMAGE_URI}"
gcloud run jobs deploy dbt-prod-run \
  --image="${IMAGE_URI}" \
  --region="${REGION}" \
  --service-account="${PROD_SA_EMAIL}" \
  --tasks=1 \
  --parallelism=1 \
  --max-retries=1 \
  --task-timeout=3600s \
  --memory=2Gi \
  --cpu=1 \
  --set-env-vars="${ENV_VARS}" \
  ${SECRET_ARGS[@]+"${SECRET_ARGS[@]}"} \
  --project "${PROD_PROJECT_ID}"

info "Cloud Run Job deployed."

info "Tip: verify SA/envs with:  gcloud run jobs describe dbt-prod-run --region ${REGION} --project ${PROD_PROJECT_ID}"
