#!/usr/bin/env bash
# Tests for infra/90-monitoring.sh: policy create / update / skip-if-unchanged,
# preserving console-set policy fields, notification channel handling, the
# log-metric filters / policy JSON it generates, and the optional BigQuery
# bytes-billed alert.
# Dependency-free: bash 3.2+, coreutils, jq. Stubs gcloud on PATH. No `set -e`.
#
# Usage: bash scripts/tests/test_monitoring.sh
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SCRIPT="$REPO_ROOT/infra/90-monitoring.sh"
PASS_COUNT=0; FAIL_COUNT=0
pass() { echo "    ok   - $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail() { echo "    FAIL - $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
assert_contains() { [[ "$1" == *"$2"* ]] && pass "$3" || fail "$3 (missing '$2')"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] && pass "$3" || fail "$3 (unexpected '$2')"; }
assert_eq() { [[ "$1" == "$2" ]] && pass "$3" || fail "$3 (got '$1', want '$2')"; }

# Sandbox layout: $SANDBOX/infra/{90-monitoring.sh,.env}, a gcloud stub on PATH, and
# state the stub reads and writes:
#   live/<id>.json  each existing alert policy, as `policies describe` returns it.
#                   create/update store what they are sent the way the API does:
#                   conditions get names, records are added, a zero thresholdValue
#                   is omitted (proto3 JSON), and update replaces the whole policy.
#   metrics/<name>  JSON for each existing log metric
# The stub appends every call to calls.log and saves each policy file it is given
# to policy_files/<n>-<create|update>.json.
make_sandbox() {
  SANDBOX=$(mktemp -d)
  mkdir -p "$SANDBOX/bin" "$SANDBOX/infra" "$SANDBOX/metrics" "$SANDBOX/policy_files" "$SANDBOX/live"
  cp "$SCRIPT" "$SANDBOX/infra/90-monitoring.sh"
  cat > "$SANDBOX/infra/.env" <<'ENV'
PROJECT_ID=test-proj
REGION=us-central1
PROD_SA_ID=dbt-prod
ENV
  : > "$SANDBOX/calls.log"
  cat > "$SANDBOX/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
echo "gcloud $*" >> "$STUB_DIR/calls.log"
args=("$@")
arg_val() { local k="$1" a; for a in "${args[@]}"; do [[ "$a" == "$k="* ]] && { echo "${a#*=}"; return; }; done; }
save_policy() {
  local n; n=$(ls "$STUB_DIR/policy_files" | wc -l | tr -d ' ')
  cp "$(arg_val --policy-from-file)" "$STUB_DIR/policy_files/$(printf '%02d' "$n")-$1.json"
}
store_live() {  # $1 = resource name; stores the sent policy as the API would return it
  local chans; chans=$(arg_val --set-notification-channels)
  jq --arg n "$1" --arg ch "$chans" '
    .name = $n
    | .conditions = [(.conditions // [])[] | .name = ($n + "/conditions/1")
        | (if .conditionThreshold.thresholdValue == 0 then del(.conditionThreshold.thresholdValue) else . end)]
    | .creationRecord = {"mutateTime": "2026-01-01T00:00:00Z"}
    | .mutationRecord = {"mutateTime": "2026-01-02T00:00:00Z"}
    | (if $ch != "" then .notificationChannels = ($ch | split(",")) else . end)' \
    "$(arg_val --policy-from-file)" > "$STUB_DIR/live/${1##*/}.json"
}
case "$1 $2 $3" in
  "beta monitoring policies")
    case "$4" in
      --help) exit 0 ;;
      list)
        want=$(arg_val --filter); want=${want#displayName=\"}; want=${want%\"}
        for f in "$STUB_DIR"/live/*.json; do
          [[ -f "$f" ]] || continue
          [[ "$(jq -r .displayName "$f")" == "$want" ]] && jq -r .name "$f"
        done; exit 0 ;;
      describe) cat "$STUB_DIR/live/${5##*/}.json"; exit 0 ;;
      create)
        save_policy create
        n=$(ls "$STUB_DIR/live" | wc -l | tr -d ' ')
        store_live "projects/test-proj/alertPolicies/5$n"; exit 0 ;;
      update) save_policy update; store_live "$5"; exit 0 ;;
    esac ;;
  "logging metrics describe")
    [[ -f "$STUB_DIR/metrics/$4" ]] && { cat "$STUB_DIR/metrics/$4"; exit 0; }; exit 1 ;;
  "logging metrics create"|"logging metrics update") exit 0 ;;
esac
echo "unexpected gcloud call: $*" >&2; exit 3
STUB
  chmod +x "$SANDBOX/bin/gcloud"
}

run_case() {  # $1 = extra env assignments; sets RUN_OUT, RUN_RC, CALLS (this run only)
  : > "$SANDBOX/calls.log"
  RUN_OUT=$(env -i PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" STUB_DIR="$SANDBOX" \
    $1 bash "$SANDBOX/infra/90-monitoring.sh" 2>&1)
  RUN_RC=$?
  CALLS=$(cat "$SANDBOX/calls.log")
}

policy_file() {  # $1 = displayName -> path of the last policy file sent with that name
  local f
  for f in $(ls -r "$SANDBOX"/policy_files/*.json 2>/dev/null); do
    [[ "$(jq -r .displayName "$f")" == "$1" ]] && { echo "$f"; return; }
  done
}

live_file() {  # $1 = displayName -> path of the live policy with that name
  local f
  for f in "$SANDBOX"/live/*.json; do
    [[ "$(jq -r .displayName "$f")" == "$1" ]] && { echo "$f"; return; }
  done
}

metric_filter() {  # $1 = log metric name -> the --log-filter it was created with
  grep "logging metrics create $1 " <<<"$CALLS" | sed 's/.*--log-filter=//; s/ --project test-proj$//'
}

POLICIES=("Cloud Run Job Errors (dbt-prod-run)" "Cloud Scheduler Job Errors (dbt-prod-nightly)" \
  "BigQuery Job Errors (Production)" "Cloud Run Job Failures (dbt-prod-run)" \
  "Cloud Run Job Missing Run (dbt-prod-run)")

# Old-style live policies (no conditions to match the script's), optionally with
# channels ($1, a JSON array).
seed_existing_policies() {
  local i=1 p
  for p in "${POLICIES[@]}"; do
    jq -n --arg n "projects/test-proj/alertPolicies/10$i" --arg d "$p" --argjson ch "${1:-[]}" \
      '{name: $n, displayName: $d, combiner: "OR", enabled: true, conditions: [], notificationChannels: $ch}' \
      > "$SANDBOX/live/10$i.json"
    i=$((i + 1))
  done
}

echo "scenario 1: fresh project creates every metric and policy"
make_sandbox
run_case ''
assert_eq "$RUN_RC" "0" "script exits 0"
assert_contains "$RUN_OUT" "Monitoring alerts ensured." "script runs to the end"
assert_eq "$(grep -c 'logging metrics create' <<<"$CALLS")" "5" "creates 5 log metrics"
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "5" "creates 5 policies"
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "0" "updates none"
all_valid=1
for f in "$SANDBOX"/policy_files/*.json; do jq -e . "$f" >/dev/null 2>&1 || { all_valid=0; echo "      invalid JSON: $f"; }; done
assert_eq "$all_valid" "1" "every policy file is valid JSON"

echo "scenario 2: log metric filters (#58, #59)"
f=$(metric_filter cloud_run_job_errors)
assert_contains "$f" 'NOT logName=~"cloudaudit"' "job errors exclude audit logs"
f=$(metric_filter cloud_scheduler_job_errors)
assert_not_contains "$f" "cloudaudit" "scheduler errors keep audit logs (403s on invoke)"
f=$(metric_filter bigquery_job_errors)
assert_contains "$f" "-protoPayload.status.code=14" "BigQuery errors exclude code 14 (UNAVAILABLE)"
assert_contains "$f" "-protoPayload.status.code=6" "BigQuery errors exclude code 6 (ALREADY_EXISTS)"
assert_contains "$f" '-protoPayload.status.message:"Google Sheets service overloaded"' "BigQuery errors exclude Sheets overload by message"
assert_not_contains "$f" "status.code=3" "BigQuery errors still count code 3 (real SQL errors)"
assert_contains "$(metric_filter cloud_run_job_failures)" "exited with status" "task-level failure metric kept for dashboards"

echo "scenario 3: job failure policy counts failed executions, not task attempts (#58)"
pf=$(policy_file "Cloud Run Job Failures (dbt-prod-run)")
cond=$(jq -c '.conditions[0].conditionThreshold' "$pf")
assert_contains "$cond" 'run.googleapis.com/job/completed_execution_count' "uses built-in execution metric"
assert_contains "$cond" 'metric.labels.result=\"failed\"' "counts result=failed"
assert_contains "$cond" 'resource.labels.job_name=\"dbt-prod-run\"' "scoped to the job"
assert_contains "$cond" 'resource.labels.location=\"us-central1\"' "scoped to the region"
assert_eq "$(jq -r '.conditions[0].conditionThreshold.aggregations[0] | [.perSeriesAligner,.crossSeriesReducer,.groupByFields[0]] | join(" ")' "$pf")" \
  "ALIGN_DELTA REDUCE_SUM resource.label.job_name" "ALIGN_DELTA + REDUCE_SUM by job_name"
assert_not_contains "$cond" "logging.googleapis.com/user/cloud_run_job_failures" "no longer alerts on the log-text metric"

echo "scenario 4: runbooks"
pf=$(policy_file "BigQuery Job Errors (Production)")
assert_contains "$(jq -r '.documentation.content' "$pf")" "INFORMATION_SCHEMA.JOBS_BY_PROJECT" "BigQuery runbook says how to spot a retried transient"
assert_eq "$(jq -r '.documentation.mimeType' "$pf")" "text/markdown" "runbook is markdown"
pf=$(policy_file "Cloud Run Job Failures (dbt-prod-run)")
assert_contains "$(jq -r '.documentation.content' "$pf")" "after all task retries" "failure runbook explains execution-level semantics"
pf=$(policy_file "Cloud Run Job Errors (dbt-prod-run)")
assert_eq "$(jq 'has("documentation")' "$pf")" "false" "policies without a runbook carry no documentation key"

echo "scenario 5: re-run updates existing policies in place (#54)"
make_sandbox; seed_existing_policies
run_case ''
assert_eq "$RUN_RC" "0" "script exits 0"
assert_contains "$RUN_OUT" "Monitoring alerts ensured." "script runs to the end"
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "0" "creates none"
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "5" "updates all 5"
assert_contains "$CALLS" "policies update projects/test-proj/alertPolicies/103 --policy-from-file=" "updates by resource name"
assert_not_contains "$RUN_OUT" "Policy exists" "no silent no-op"
assert_contains "$(jq -c '.conditions[0].conditionThreshold.filter' "$(policy_file "Cloud Run Job Failures (dbt-prod-run)")")" \
  "completed_execution_count" "existing failure policy is switched to the execution metric"

echo "scenario 6: re-run without NOTIFICATION_CHANNELS keeps the live policy's channels"
make_sandbox; seed_existing_policies '["projects/test-proj/notificationChannels/77"]'
run_case ''
assert_eq "$(jq -c '.notificationChannels' "$(policy_file "BigQuery Job Errors (Production)")")" \
  '["projects/test-proj/notificationChannels/77"]' "update file carries the existing channel"
assert_not_contains "$CALLS" "set-notification-channels" "does not pass channel flags"

echo "scenario 7: re-run with NOTIFICATION_CHANNELS sets them"
make_sandbox; seed_existing_policies '["projects/test-proj/notificationChannels/77"]'
run_case 'NOTIFICATION_CHANNELS=projects/test-proj/notificationChannels/9'
assert_eq "$(jq -c '.notificationChannels' "$(policy_file "BigQuery Job Errors (Production)")")" \
  '["projects/test-proj/notificationChannels/9"]' "update file carries the configured channels"
assert_eq "$(jq -c '.notificationChannels' "$(live_file "BigQuery Job Errors (Production)")")" \
  '["projects/test-proj/notificationChannels/9"]' "live policy ends up with the configured channels"

echo "scenario 8: duplicate display names warn and update one"
make_sandbox; seed_existing_policies
jq '.name = "projects/test-proj/alertPolicies/999"' "$SANDBOX/live/103.json" > "$SANDBOX/live/999.json"
run_case ''
assert_contains "$RUN_OUT" '2 policies named "BigQuery Job Errors (Production)"' "warns about the duplicate"
assert_contains "$RUN_OUT" "projects/test-proj/alertPolicies/999" "lists the duplicate's name"
assert_eq "$(grep -c 'policies update projects/test-proj/alertPolicies/103 ' <<<"$CALLS")" "1" "updates the first match"
assert_not_contains "$CALLS" "policies update projects/test-proj/alertPolicies/999" "leaves the duplicate alone"

echo "scenario 9: existing log metric with an old filter is updated"
make_sandbox; seed_existing_policies
echo '{"filter":"resource.type=\"cloud_run_job\" severity>=ERROR","description":"old"}' > "$SANDBOX/metrics/cloud_run_job_errors"
run_case ''
assert_contains "$CALLS" "logging metrics update cloud_run_job_errors" "updates the drifted metric"

echo "scenario 10: update keeps fields set in the console (enabled, severity, labels, strategy, docs)"
make_sandbox; seed_existing_policies
for id in 101 103; do
  jq '.enabled = false | .severity = "WARNING" | .userLabels = {"team": "data"}
      | .alertStrategy = {"autoClose": "1800s"} | .documentation = {"mimeType": "text/markdown", "content": "console doc"}
      | .creationRecord = {"mutateTime": "2025-01-01T00:00:00Z"} | .mutationRecord = {"mutateTime": "2025-01-02T00:00:00Z"}' \
    "$SANDBOX/live/$id.json" > "$SANDBOX/live/$id.tmp" && mv "$SANDBOX/live/$id.tmp" "$SANDBOX/live/$id.json"
done
run_case ''
pf=$(policy_file "Cloud Run Job Errors (dbt-prod-run)")
assert_eq "$(jq -c '.enabled' "$pf")" "false" "a policy disabled in the console stays disabled"
assert_eq "$(jq -r '.severity' "$pf")" "WARNING" "keeps severity"
assert_eq "$(jq -c '.userLabels' "$pf")" '{"team":"data"}' "keeps userLabels"
assert_eq "$(jq -c '.alertStrategy' "$pf")" '{"autoClose":"1800s"}' "keeps alertStrategy"
assert_eq "$(jq -r '.documentation.content' "$pf")" "console doc" "keeps console docs when the script sets none"
assert_eq "$(jq 'has("creationRecord") or has("mutationRecord")' "$pf")" "false" "drops output-only records"
assert_contains "$(jq -c '.conditions[0].conditionThreshold.filter' "$pf")" "cloud_run_job_errors" "still applies the script's condition"
pf=$(policy_file "BigQuery Job Errors (Production)")
assert_eq "$(jq -c '.enabled' "$pf")" "false" "disabled policy with a runbook stays disabled"
assert_contains "$(jq -r '.documentation.content' "$pf")" "INFORMATION_SCHEMA.JOBS_BY_PROJECT" "the script's runbook replaces console docs"

echo "scenario 11: re-run with nothing changed makes no create or update calls"
make_sandbox
run_case ''
run_case ''
assert_eq "$RUN_RC" "0" "second run exits 0"
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "0" "creates none"
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "0" "updates none"
assert_eq "$(grep -c 'Policy unchanged' <<<"$RUN_OUT")" "5" "reports each policy unchanged"
run_case 'NOTIFICATION_CHANNELS=projects/test-proj/notificationChannels/9'
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "5" "adding channels updates every policy"
run_case 'NOTIFICATION_CHANNELS=projects/test-proj/notificationChannels/9'
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "0" "same channels again: no update"
run_case ''
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "0" "channels unset keeps live ones: no update"

echo "scenario 12: re-run after a condition drifted updates only that policy"
lf=$(live_file "Cloud Run Job Failures (dbt-prod-run)")
jq '.conditions[0].conditionThreshold.duration = "600s"' "$lf" > "$lf.tmp" && mv "$lf.tmp" "$lf"
run_case ''
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "1" "updates one policy"
assert_contains "$RUN_OUT" "Updating policy: Cloud Run Job Failures (dbt-prod-run)" "updates the drifted one"
assert_eq "$(jq -r '.conditions[0].conditionThreshold.duration' "$lf")" "0s" "drift is reverted"

echo "scenario 13: missing-run alert fires when no run summary arrives (#61)"
make_sandbox
run_case ''
f=$(metric_filter cloud_run_job_dbt_summary_heartbeat)
assert_contains "$f" 'jsonPayload.dbt_summary.total>0' "heartbeat counts only summaries with results"
assert_contains "$f" 'resource.labels.job_name="dbt-prod-run"' "heartbeat scoped to the job"
assert_contains "$f" 'resource.labels.location="us-central1"' "heartbeat scoped to the region"
pf=$(policy_file "Cloud Run Job Missing Run (dbt-prod-run)")
ct=$(jq -c '.conditions[0].conditionThreshold' "$pf")
assert_contains "$ct" 'logging.googleapis.com/user/cloud_run_job_dbt_summary_heartbeat' "policy reads the heartbeat metric"
assert_eq "$(jq -r '[.comparison, .thresholdValue, .duration, .evaluationMissingData] | join(" ")' <<<"$ct")" \
  "COMPARISON_LT 1 88200s EVALUATION_MISSING_DATA_ACTIVE" "fewer than 1 heartbeat for 24h30m, missing data breaches"
assert_eq "$(jq -r '.aggregations[0] | [.alignmentPeriod, .perSeriesAligner, .crossSeriesReducer] | join(" ")' <<<"$ct")" \
  "3600s ALIGN_SUM REDUCE_SUM" "1h ALIGN_SUM, summed across series"
assert_eq "$(jq 'has("conditionAbsent")' <<<"$(jq -c '.conditions[0]' "$pf")")" "false" "no conditionAbsent (capped at 23.5h)"
doc=$(jq -r '.documentation.content' "$pf")
assert_contains "$doc" "dbt-prod-run" "runbook names the job"
assert_contains "$doc" "dbt-prod-nightly" "runbook names the scheduler job"
assert_contains "$doc" "us-central1" "runbook names the region"
assert_contains "$doc" "auto-closes" "runbook warns about the incident after a create or update"
run_case ''
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "0" "re-run with no changes sends no update (an update opens an incident)"
assert_contains "$RUN_OUT" "Policy unchanged: Cloud Run Job Missing Run (dbt-prod-run)" "re-run reports the missing-run policy unchanged"

echo "scenario 14: MISSING_RUN_DURATION is configurable and capped at 88200s (#61)"
make_sandbox
run_case 'MISSING_RUN_DURATION=7200s'
assert_eq "$(jq -r '.conditions[0].conditionThreshold.duration' "$(policy_file "Cloud Run Job Missing Run (dbt-prod-run)")")" "7200s" "custom duration used"
make_sandbox
run_case 'MISSING_RUN_DURATION=93600s'
assert_eq "$RUN_RC" "2" "over the API cap exits 2"
assert_contains "$RUN_OUT" "88200s" "error names the cap"
assert_not_contains "$CALLS" "create" "fails before changing anything"
for d in 26h 0s 600s 3599s 3630s 1.5h 90000s; do
  make_sandbox
  run_case "MISSING_RUN_DURATION=$d"
  assert_eq "$RUN_RC" "2" "MISSING_RUN_DURATION=$d is rejected"
  assert_not_contains "$CALLS" "policies create" "MISSING_RUN_DURATION=$d fails before creating policies"
done
for d in 3600s 88200s; do
  make_sandbox
  run_case "MISSING_RUN_DURATION=$d"
  assert_eq "$RUN_RC" "0" "MISSING_RUN_DURATION=$d is accepted"
done

echo "scenario 15: MISSING_RUN_ALERT=false opts out (jobs that skip days)"
make_sandbox
run_case 'MISSING_RUN_ALERT=false'
assert_eq "$RUN_RC" "0" "script exits 0"
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "4" "creates the other 4 policies"
assert_eq "$(policy_file "Cloud Run Job Missing Run (dbt-prod-run)")" "" "no missing-run policy is sent"
assert_contains "$RUN_OUT" "Missing-run alert disabled" "says it is skipped"
make_sandbox
run_case ''
run_case 'MISSING_RUN_ALERT=false'
assert_contains "$RUN_OUT" "[warn] Missing-run alert disabled, but policy" "warns that an existing missing-run policy is still active"
assert_not_contains "$CALLS" "policies update" "leaves the existing policy untouched"
assert_not_contains "$CALLS" "policies delete" "does not delete it"
make_sandbox
run_case 'MISSING_RUN_ALERT=no'
assert_eq "$RUN_RC" "2" "a value other than true/false exits 2"

echo "scenario 16: BigQuery bytes-billed alert is skipped when unset or 0"
make_sandbox
run_case ''
assert_contains "$RUN_OUT" "Skipping BigQuery bytes-billed alert" "unset: says it is skipped"
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "5" "unset: creates only the 5 standard policies"
make_sandbox
run_case 'BQ_BYTES_SCANNED_ALERT_GB=0'
assert_eq "$RUN_RC" "0" "0: script exits 0"
assert_contains "$RUN_OUT" "Skipping BigQuery bytes-billed alert" "0: says it is skipped"
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "5" "0: creates only the 5 standard policies"

echo "scenario 17: a positive BQ_BYTES_SCANNED_ALERT_GB creates the bytes-billed policy"
make_sandbox
run_case 'BQ_BYTES_SCANNED_ALERT_GB=25'
assert_eq "$RUN_RC" "0" "script exits 0"
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "6" "creates 6 policies"
pf=$(policy_file "BigQuery Bytes Billed (>25 GB/hr)")
ct=$(jq -c '.conditions[0].conditionThreshold' "$pf")
assert_eq "$(jq -r '.filter' <<<"$ct")" \
  'metric.type="bigquery.googleapis.com/query/scanned_bytes_billed" resource.type="global"' "reads the built-in bytes-billed metric"
assert_eq "$(jq -r '.aggregations[0] | [.alignmentPeriod, .perSeriesAligner, .crossSeriesReducer] | join(" ")' <<<"$ct")" \
  "3600s ALIGN_SUM REDUCE_SUM" "1h ALIGN_SUM, summed across series"
assert_eq "$(jq -r '[.comparison, .thresholdValue, .duration] | join(" ")' <<<"$ct")" \
  "COMPARISON_GT 25000000000 0s" "fires above 25 GB billed in the hour"
assert_contains "$(jq -r '.documentation.content' "$pf")" "INFORMATION_SCHEMA.JOBS_BY_PROJECT" "runbook says where to find the query"

echo "scenario 18: bytes-billed policy follows the update rules (#54)"
run_case 'BQ_BYTES_SCANNED_ALERT_GB=25'
assert_eq "$(grep -c 'policies create' <<<"$CALLS")" "0" "re-run creates none"
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "0" "re-run with nothing changed sends no update"
assert_contains "$RUN_OUT" "Policy unchanged: BigQuery Bytes Billed (>25 GB/hr)" "re-run reports it unchanged"
lf=$(live_file "BigQuery Bytes Billed (>25 GB/hr)")
jq '.enabled = false | .conditions[0].conditionThreshold.duration = "600s"' "$lf" > "$lf.tmp" && mv "$lf.tmp" "$lf"
run_case 'BQ_BYTES_SCANNED_ALERT_GB=25'
assert_eq "$(grep -c 'policies update' <<<"$CALLS")" "1" "a drifted condition is updated"
assert_eq "$(jq -r '.conditions[0].conditionThreshold.duration' "$lf")" "0s" "drift is reverted"
assert_eq "$(jq -c '.enabled' "$lf")" "false" "a bytes-billed policy disabled in the console stays disabled"
run_case ''
assert_not_contains "$CALLS" "policies delete" "unsetting it later does not delete the policy"

echo "scenario 19: an invalid BQ_BYTES_SCANNED_ALERT_GB fails"
for v in 25gb -5 1.5 007; do
  make_sandbox
  run_case "BQ_BYTES_SCANNED_ALERT_GB=$v"
  assert_eq "$RUN_RC" "1" "BQ_BYTES_SCANNED_ALERT_GB=$v exits 1"
  assert_contains "$RUN_OUT" "must be a positive integer" "BQ_BYTES_SCANNED_ALERT_GB=$v names the rule"
  assert_eq "$(policy_file "BigQuery Bytes Billed (>$v GB/hr)")" "" "BQ_BYTES_SCANNED_ALERT_GB=$v sends no bytes-billed policy"
done

echo "results: passed: $PASS_COUNT, failed: $FAIL_COUNT"
[[ $FAIL_COUNT -eq 0 ]]
