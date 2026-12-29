#!/usr/bin/env bash
# Tests for scripts/prod_secrets.sh (PROD_SECRETS parsing) and
# infra/12-secret-manager.sh (create secrets, grant the prod SA access) (#32).
# Dependency-free: bash, coreutils, jq. Stubs gcloud on PATH. No `set -e`.
#
# Usage: bash scripts/tests/test_secret_manager.sh
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PASS_COUNT=0; FAIL_COUNT=0
pass() { echo "    ok   - $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail() { echo "    FAIL - $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
assert_contains() { [[ "$1" == *"$2"* ]] && pass "$3" || fail "$3 (missing '$2')"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] && pass "$3" || fail "$3 (unexpected '$2')"; }
assert_eq() { [[ "$1" == "$2" ]] && pass "$3" || fail "$3 (got '$1', want '$2')"; }

echo "scenario 1: prod_secrets_flag adds :latest and keeps pinned versions"
# shellcheck source=../prod_secrets.sh
source "$REPO_ROOT/scripts/prod_secrets.sh"
assert_eq "$(prod_secrets_flag 'API_KEY=api-key,DB_PASS=db-pass:3')" "API_KEY=api-key:latest,DB_PASS=db-pass:3" "flag value"
assert_eq "$(prod_secrets_flag ' API_KEY = api-key , ')" "API_KEY=api-key:latest" "spaces and a trailing comma are tolerated"
assert_eq "$(prod_secrets_flag ' , ')" "" "a list with no entries gives an empty value"
for bad in 'API_KEY' 'api_key=x' 'API_KEY=bad/name' 'API_KEY=x:v2' 'A=x,A=y'; do
  out=$(prod_secrets_flag "$bad" 2>&1); rc=$?
  assert_eq "$rc" "2" "rejects '$bad'"
done
assert_contains "$(prod_secrets_flag 'API_KEY' 2>&1)" "ENV_VAR=secret-name" "error shows the expected format"

# Sandbox: $SANDBOX/infra/{12-secret-manager.sh,.env}, $SANDBOX/scripts/prod_secrets.sh,
# a gcloud stub on PATH. State the stub reads:
#   secrets/<name>          exists → secret exists; holds its IAM policy JSON
#   versions/<name>         "<version><TAB><state>" lines, newest first. States in lower case,
#                           as gcloud prints them with --format=value()
make_sandbox() {
  SANDBOX=$(mktemp -d)
  mkdir -p "$SANDBOX/bin" "$SANDBOX/infra" "$SANDBOX/scripts" "$SANDBOX/secrets" "$SANDBOX/versions"
  cp "$REPO_ROOT/infra/12-secret-manager.sh" "$SANDBOX/infra/"
  cp "$REPO_ROOT/scripts/prod_secrets.sh" "$SANDBOX/scripts/"
  printf 'PROJECT_ID=test-proj\nPROD_SA_ID=dbt-prod\n' > "$SANDBOX/infra/.env"
  : > "$SANDBOX/calls.log"
  cat > "$SANDBOX/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
echo "gcloud $*" >> "$STUB_DIR/calls.log"
case "$1 $2" in
  "services enable") exit 0 ;;
  "secrets describe") [[ -f "$STUB_DIR/secrets/$3" ]] && exit 0; exit 1 ;;
  "secrets create") echo '{}' > "$STUB_DIR/secrets/$3"; exit 0 ;;
  "secrets get-iam-policy") cat "$STUB_DIR/secrets/$3"; exit 0 ;;
  "secrets add-iam-policy-binding") exit 0 ;;
  "secrets versions") [[ "${STUB_VERSIONS_FAIL:-0}" == 1 ]] && { echo "PERMISSION_DENIED: secretmanager.versions.list" >&2; exit 1; }
    [[ "$3" == list && -f "$STUB_DIR/versions/$4" ]] && cat "$STUB_DIR/versions/$4"; exit 0 ;;
esac
echo "unexpected gcloud call: $*" >&2; exit 3
STUB
  chmod +x "$SANDBOX/bin/gcloud"
}

run_case() {  # $1 = PROD_SECRETS value, $2 = extra env; sets RUN_OUT, RUN_RC, CALLS
  RUN_OUT=$(env -i PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" STUB_DIR="$SANDBOX" \
    PROD_SECRETS="$1" ${2:-} bash "$SANDBOX/infra/12-secret-manager.sh" 2>&1)
  RUN_RC=$?
  CALLS=$(cat "$SANDBOX/calls.log")
}

SA_MEMBER="serviceAccount:dbt-prod@test-proj.iam.gserviceaccount.com"

echo "scenario 2: empty PROD_SECRETS does nothing"
make_sandbox; run_case ''
assert_eq "$RUN_RC" "0" "exits 0"
assert_eq "$CALLS" "" "no gcloud calls"

echo "scenario 3: fresh project creates each secret and grants the prod SA on it"
make_sandbox; run_case 'API_KEY=api-key,DB_PASS=db-pass:3'
assert_eq "$RUN_RC" "0" "exits 0"
assert_contains "$CALLS" "services enable secretmanager.googleapis.com" "enables the API"
assert_contains "$CALLS" "secrets create api-key --replication-policy=automatic --project test-proj" "creates api-key"
assert_contains "$CALLS" "secrets create db-pass --replication-policy=automatic --project test-proj" "creates db-pass (version stripped)"
assert_eq "$(grep -c "add-iam-policy-binding .* --member=$SA_MEMBER --role=roles/secretmanager.secretAccessor" <<<"$CALLS")" "2" "grants accessor on each secret"
assert_not_contains "$CALLS" "projects add-iam-policy-binding" "no project-wide grant"
assert_contains "$RUN_OUT" "gcloud secrets versions add api-key --data-file=-" "says how to add a value"
assert_contains "$RUN_OUT" "the job can't run until it has one" "warns that deploying without a value stops the job"
assert_contains "$RUN_OUT" "read -rs VALUE" "reads the value without echo or shell history"
assert_not_contains "$CALLS" "versions add" "never adds a value itself"

echo "scenario 4: re-run with secrets, grants and values in place changes nothing"
make_sandbox
for s in api-key db-pass; do
  printf '{"bindings":[{"role":"roles/secretmanager.secretAccessor","members":["%s"]}]}\n' "$SA_MEMBER" > "$SANDBOX/secrets/$s"
  printf '3\tenabled\n2\tdisabled\n' > "$SANDBOX/versions/$s"
done
run_case 'API_KEY=api-key,DB_PASS=db-pass:3'
assert_eq "$RUN_RC" "0" "exits 0"
assert_not_contains "$CALLS" "secrets create" "creates none"
assert_not_contains "$CALLS" "add-iam-policy-binding" "grants none"
assert_not_contains "$RUN_OUT" "[warn]" "no warning"
assert_contains "$RUN_OUT" "Secrets ready" "says the secrets are ready"

echo "scenario 4b: warns when the version the job would use can't be read"
make_sandbox; printf '2\tenabled\n1\tenabled\n' > "$SANDBOX/versions/db-pass"
run_case 'DB_PASS=db-pass:3'
assert_eq "$RUN_RC" "0" "exits 0"
assert_contains "$RUN_OUT" "version 3 of db-pass, which doesn't exist" "pinned version is missing"
assert_not_contains "$RUN_OUT" "Secrets ready" "doesn't say ready"
make_sandbox; printf '2\tdisabled\n1\tenabled\n' > "$SANDBOX/versions/db-pass"
run_case 'DB_PASS=db-pass'
assert_contains "$RUN_OUT" "version latest of db-pass, which is disabled" "latest is the newest version, even when disabled"
assert_not_contains "$RUN_OUT" "Secrets ready" "doesn't say ready"
run_case 'DB_PASS=db-pass:1'
assert_not_contains "$RUN_OUT" "[warn]" "pinning the enabled version is fine"
run_case 'A=db-pass:1,B=db-pass:2'
assert_contains "$RUN_OUT" "B uses version 2 of db-pass, which is disabled" "checks each entry when two share a secret"

echo "scenario 4c: a list with only commas does nothing"
make_sandbox; run_case ' , '
assert_eq "$RUN_RC" "0" "exits 0"
assert_eq "$CALLS" "" "no gcloud calls"

echo "scenario 5: a bad entry stops before any change"
make_sandbox; run_case 'API_KEY=api-key,oops'
assert_eq "$RUN_RC" "2" "exits 2"
assert_eq "$CALLS" "" "no gcloud calls"

echo "scenario 5b: a failing versions list is an error, not \"no value yet\""
make_sandbox; run_case 'API_KEY=api-key' 'STUB_VERSIONS_FAIL=1'
assert_eq "$RUN_RC" "1" "exits 1"
assert_not_contains "$RUN_OUT" "has no value yet" "doesn't claim the secret is empty"
assert_contains "$RUN_OUT" "PERMISSION_DENIED" "shows gcloud's error"

echo "scenario 5f: with a separate PROD_PROJECT_ID, secrets live there and the SA keeps its PROJECT_ID home"
make_sandbox; printf 'PROD_PROJECT_ID=prod-proj\n' >> "$SANDBOX/infra/.env"
run_case 'API_KEY=api-key'
assert_eq "$RUN_RC" "0" "exits 0"
assert_eq "$(grep -c -v -- '--project prod-proj' <<<"$CALLS")" "0" "every call targets prod-proj"
assert_contains "$CALLS" "--member=$SA_MEMBER" "grants the prod SA from PROJECT_ID"
assert_contains "$RUN_OUT" "--data-file=- --project prod-proj" "the add-a-value command names prod-proj"

# 30-deploy sandbox: gcloud stub reports the image tag as present, so nothing is
# built; PATH holds only the stub and linked tools, so no host docker or gcloud runs.
make_deploy_sandbox() {  # $1 = PROD_SECRETS value
  SANDBOX=$(mktemp -d)
  mkdir -p "$SANDBOX/bin" "$SANDBOX/infra" "$SANDBOX/scripts"
  cp "$REPO_ROOT/infra/30-deploy-cloud-run-job.sh" "$SANDBOX/infra/"
  cp "$REPO_ROOT/scripts/prod_secrets.sh" "$SANDBOX/scripts/"
  cat > "$SANDBOX/infra/.env" <<ENV
PROJECT_ID=test-proj
REGION=us-central1
AR_REPO=dbt
IMAGE_NAME=dbt
IMAGE_TAG=v1
PROD_SA_ID=dbt-prod
PROD_DATASET=analytics
BQ_LOCATION=US
PROD_SECRETS=$1
ENV
  : > "$SANDBOX/calls.log"
  cat > "$SANDBOX/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
echo "gcloud $*" >> "$STUB_DIR/calls.log"
case "$*" in "artifacts docker tags list"*) echo v1 ;; esac
exit 0
STUB
  chmod +x "$SANDBOX/bin/gcloud"
  local tool path
  for tool in bash env cat dirname mktemp rm grep sed tr; do
    path=$(command -v "$tool" 2>/dev/null) || continue
    ln -s "$path" "$SANDBOX/bin/$tool"
  done
}
run_deploy() {
  RUN_OUT=$(env -i PATH="$SANDBOX/bin" STUB_DIR="$SANDBOX" HOME="$SANDBOX" \
    bash "$SANDBOX/infra/30-deploy-cloud-run-job.sh" 2>&1)
  RUN_RC=$?
  CALLS=$(cat "$SANDBOX/calls.log")
}

echo "scenario 5c: 30-deploy mounts PROD_SECRETS with --set-secrets"
make_deploy_sandbox 'API_KEY=api-key'; run_deploy
assert_eq "$RUN_RC" "0" "exits 0"
assert_contains "$(grep 'run jobs deploy' <<<"$CALLS")" "--set-secrets=API_KEY=api-key:latest" "passes --set-secrets"

echo "scenario 5d: 30-deploy without PROD_SECRETS passes no --set-secrets"
make_deploy_sandbox ''; run_deploy
assert_eq "$RUN_RC" "0" "exits 0"
assert_contains "$CALLS" "run jobs deploy" "deploys"
assert_not_contains "$CALLS" "--set-secrets" "no --set-secrets"

echo "scenario 5g: 30-deploy with a bad PROD_SECRETS entry never touches the job"
make_deploy_sandbox 'API_KEY'; run_deploy
assert_eq "$RUN_RC" "2" "exits 2"
assert_eq "$CALLS" "" "stops before creating or building anything"

echo "scenario 5h: 30-deploy with only commas passes no --set-secrets"
make_deploy_sandbox ','; run_deploy
assert_eq "$RUN_RC" "0" "exits 0"
assert_not_contains "$CALLS" "--set-secrets" "no --set-secrets"

# check-operator-iam sandbox: the operator holds every role on test-proj except
# secretmanager.admin; policy-troubleshoot denies everything it is asked about.
run_iam_check() {  # $1 = extra .env lines, $2 = project where the operator has secretmanager.admin
  SANDBOX=$(mktemp -d); mkdir -p "$SANDBOX/bin" "$SANDBOX/infra"
  cp "$REPO_ROOT/infra/check-operator-iam.sh" "$SANDBOX/infra/"
  printf 'PROJECT_ID=test-proj\nPROJECT_NUMBER=1\nREGION=us-central1\n%b' "$1" > "$SANDBOX/infra/.env"
  : > "$SANDBOX/calls.log"
  cat > "$SANDBOX/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
echo "gcloud $*" >> "$STUB_DIR/calls.log"
case "$*" in
  "auth list"*) echo op@example.com ;;
  "services list"*) echo policytroubleshooter.googleapis.com ;;
  "projects get-iam-policy"*)
    roles=""
    [[ "$3" == test-proj ]] && roles="iam.serviceAccountIamAdmin iam.serviceAccountUser serviceusage.serviceUsageAdmin iam.serviceAccountAdmin iam.workloadIdentityPoolAdmin artifactregistry.admin storage.admin bigquery.admin run.admin cloudscheduler.admin"
    [[ "$3" == "$SM_ADMIN_ON" ]] && roles="$roles secretmanager.admin"
    [[ "$3" == "$OWNER_ON" ]] && roles="$roles owner"
    jq -n --arg r "$roles" '{bindings: [$r | split(" ")[] | select(. != "") | {role: ("roles/" + .), members: ["user:op@example.com"]}]}' ;;
  "policy-troubleshoot iam"*) echo '{"access":"NOT_GRANTED"}' ;;
esac
STUB
  printf '#!/bin/sh\n' > "$SANDBOX/bin/sleep"
  chmod +x "$SANDBOX/bin/gcloud" "$SANDBOX/bin/sleep"
  RUN_OUT=$(env -i PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" STUB_DIR="$SANDBOX" \
    SM_ADMIN_ON="${2:-}" OWNER_ON="${3:-}" bash "$SANDBOX/infra/check-operator-iam.sh" 2>&1)
  RUN_RC=$?
}

echo "scenario 5e: check-operator-iam.sh asks for secretmanager.admin only with PROD_SECRETS, where the secrets live"
run_iam_check ''
assert_eq "$RUN_RC" "0" "passes without the role when PROD_SECRETS is empty"
assert_not_contains "$RUN_OUT" "secretmanager" "doesn't mention Secret Manager"
run_iam_check 'PROD_SECRETS=API_KEY=api-key\n'
assert_eq "$RUN_RC" "1" "fails without the role when PROD_SECRETS is set"
assert_contains "$RUN_OUT" "[MISSING] secretmanager.secrets.create" "names the missing permission"
run_iam_check 'PROD_SECRETS=API_KEY=api-key\n' test-proj
assert_eq "$RUN_RC" "0" "passes with the role"
SPLIT='PROD_SECRETS=API_KEY=api-key\nPROD_PROJECT_ID=prod-proj\n'
run_iam_check "$SPLIT" test-proj
assert_eq "$RUN_RC" "1" "the role on PROJECT_ID isn't enough with a separate PROD_PROJECT_ID"
run_iam_check "$SPLIT" prod-proj
assert_eq "$RUN_RC" "0" "the role on PROD_PROJECT_ID is"
run_iam_check "$SPLIT" '' test-proj
assert_eq "$RUN_RC" "1" "neither is Owner on PROJECT_ID"
run_iam_check "$SPLIT" '' prod-proj
assert_eq "$RUN_RC" "0" "Owner on PROD_PROJECT_ID is"

echo "scenario 6: the script parses under /bin/bash (3.2 on macOS)"
/bin/bash -n "$REPO_ROOT/infra/12-secret-manager.sh" && /bin/bash -n "$REPO_ROOT/scripts/prod_secrets.sh" \
  && pass "bash -n clean" || fail "bash -n failed"

echo "results: passed: $PASS_COUNT, failed: $FAIL_COUNT"
[[ $FAIL_COUNT -eq 0 ]]
