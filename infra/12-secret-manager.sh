#!/usr/bin/env bash
set -euo pipefail

# Create the Secret Manager secrets named in PROD_SECRETS and let the prod service
# account read each one (#32). Values are never passed here: add them yourself, so
# they stay out of .env and shell history. release.yml and 30-deploy-cloud-run-job.sh
# mount them into the job with --set-secrets.

cd "$(dirname "$0")"
source ./.env
source ../scripts/prod_secrets.sh

info(){ echo "[info] $*"; }
warn(){ echo "[warn] $*"; }

PROD_SECRETS=${PROD_SECRETS:-}
if [[ -z "$PROD_SECRETS" ]]; then
  info "PROD_SECRETS is empty; no secrets to set up."
  exit 0
fi

# Validate every entry before changing anything.
SECRET_MAP=$(prod_secrets_flag "$PROD_SECRETS") || exit 2
if [[ -z "$SECRET_MAP" ]]; then
  info "PROD_SECRETS has no entries; no secrets to set up."
  exit 0
fi

PROJECT_ID=${PROJECT_ID:?}
# The job runs in PROD_PROJECT_ID and looks its secrets up there; its SA lives in PROJECT_ID.
PROD_PROJECT_ID=${PROD_PROJECT_ID:-$PROJECT_ID}
PROD_SA_ID=${PROD_SA_ID:?}
PROD_SA_MEMBER="serviceAccount:${PROD_SA_ID}@${PROJECT_ID}.iam.gserviceaccount.com"

info "Ensuring API enabled: secretmanager.googleapis.com"
gcloud services enable secretmanager.googleapis.com --project "$PROD_PROJECT_ID" >/dev/null

warned=0
while IFS= read -r entry; do
  var="${entry%%=*}"
  name="${entry#*=}"; version="${name##*:}"; name="${name%%:*}"
  if gcloud secrets describe "$name" --project "$PROD_PROJECT_ID" >/dev/null 2>&1; then
    info "Secret exists: $name"
  else
    info "Creating secret: $name"
    gcloud secrets create "$name" --replication-policy=automatic --project "$PROD_PROJECT_ID" >/dev/null
  fi

  # Granted per secret, not project-wide, so the job reads only what it mounts.
  if gcloud secrets get-iam-policy "$name" --format=json --project "$PROD_PROJECT_ID" \
      | jq -e --arg m "$PROD_SA_MEMBER" '.bindings[]? | select(.role=="roles/secretmanager.secretAccessor") | .members[]? | select(.==$m)' >/dev/null 2>&1; then
    info "Prod SA already reads: $name"
  else
    info "Granting roles/secretmanager.secretAccessor on $name to ${PROD_SA_MEMBER}"
    gcloud secrets add-iam-policy-binding "$name" --member="$PROD_SA_MEMBER" \
      --role=roles/secretmanager.secretAccessor --project "$PROD_PROJECT_ID" >/dev/null
  fi

  # Check the version the job will use, not just any: `latest` is the newest version
  # even when it's disabled. Assigned outside [[ ]] so a failed list (e.g. permission
  # denied) stops the script instead of reading as "no value yet".
  if ! versions=$(gcloud secrets versions list "$name" --sort-by="~createTime" --format="value(name.basename(),state)" --project "$PROD_PROJECT_ID"); then
    echo "[error] Could not list versions of secret $name (gcloud error above)." >&2
    exit 1
  fi
  if [[ "$version" == latest ]]; then
    state=$(awk 'NR == 1 { print $2 }' <<<"$versions")
  else
    state=$(awk -v v="$version" '$1 == v { print $2 }' <<<"$versions")
  fi
  if [[ -z "$versions" ]]; then
    warned=1
    warn "Secret $name has no value yet. Add one before the next deploy: without it the deploy fails and the job can't run until it has one:"
    warn "  read -rs VALUE   # paste it; not echoed, not in shell history"
    warn "  printf '%s' \"\$VALUE\" | gcloud secrets versions add $name --data-file=- --project $PROD_PROJECT_ID; unset VALUE"
  elif [[ "$state" != [Ee][Nn][Aa][Bb][Ll][Ee][Dd] ]]; then  # gcloud prints it in lower case here
    warned=1
    if [[ -z "$state" ]]; then problem="doesn't exist"; else problem="is $state"; fi
    warn "$var uses version $version of $name, which $problem. Fix it before the next deploy: until then the deploy fails and the job can't run."
  fi
done <<<"$(tr ',' '\n' <<<"$SECRET_MAP")"

if (( warned )); then
  warn "Secrets are set up, but fix the warnings above before you deploy."
else
  info "Secrets ready. Mounted at the next release or 30-deploy-cloud-run-job.sh run."
fi
