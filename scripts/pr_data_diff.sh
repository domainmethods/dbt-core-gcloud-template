#!/usr/bin/env bash
set -euo pipefail

# Generates simple count + EXCEPT DISTINCT diffs for changed models in a PR.
# Assumes CI already created and built into $DBT_BQ_DATASET in $DBT_GCP_PROJECT_CI.
# Requires dbt to be installed and authenticated to BigQuery.

ARTIFACT_DIR=${ARTIFACT_DIR:-diff_reports}
DIFF_LIMIT=${DIFF_LIMIT:-100}
mkdir -p "$ARTIFACT_DIR"

DEV_PROJECT=${DBT_GCP_PROJECT_CI:?set DBT_GCP_PROJECT_CI}
DEV_DATASET=${DBT_BQ_DATASET:?set DBT_BQ_DATASET}
PROD_PROJECT=${DBT_GCP_PROJECT_PROD:-}

# Docs/config-only PRs change no models — skip the diff entirely (no gsutil, no dbt).
if [[ "${HAS_MODEL_CHANGES:-true}" == "false" ]]; then
  echo "No dbt model changes detected in this PR. No models to diff."
  exit 0
fi

# Pull prod manifest if not already present (optional, CI workflow usually does this earlier)
echo "=== Data Diff State Detection ==="
echo "Checking for production manifest for model selection..."
if [[ -n "${DBT_ARTIFACTS_BUCKET:-}" && ! -f prod_state/manifest.json ]]; then
  mkdir -p prod_state
  # A lookup error (or any exit code other than 0/2) fails here too; only a
  # missing manifest (exit 2) means "diff all models" (#74).
  manifest_lookup=0
  bash "$(dirname "$0")/lookup_prod_manifest.sh" "gs://${DBT_ARTIFACTS_BUCKET}/prod/manifest.json" \
    || manifest_lookup=$?
  if [[ ${manifest_lookup} -ne 0 && ${manifest_lookup} -ne 2 ]]; then
    echo "✗ Could not check for the production manifest"
    exit 1
  fi
  if [[ ${manifest_lookup} -eq 0 ]]; then
    gsutil cp "gs://${DBT_ARTIFACTS_BUCKET}/prod/manifest.json" prod_state/manifest.json
    echo "✓ Pulled prod manifest for state selection"
  else
    echo "⚠ No production manifest found for state selection"
  fi
elif [[ -f prod_state/manifest.json ]]; then
  manifest_size=$(wc -c < prod_state/manifest.json)
  echo "✓ Production manifest already exists (${manifest_size} bytes)"
else
  echo "⚠ No DBT_ARTIFACTS_BUCKET configured for state selection"
fi

echo ""
echo "=== Model Selection ==="
if [[ -n "${DIFF_SELECT:-}" ]]; then
  echo "Using git-diff scope: ${DIFF_SELECT}"
  # DIFF_SELECT is intentionally unquoted so multiple 'name+' tokens expand as separate args.
  mapfile -t MODELS < <(dbt ls --select ${DIFF_SELECT} --resource-type model --output name --quiet 2>/dev/null || true)
elif [[ -f prod_state/manifest.json ]]; then
  echo "Using state comparison to find changed models..."
  mapfile -t MODELS < <(dbt ls --select "state:modified+" --state prod_state --resource-type model --output name --quiet 2>/dev/null || true)
else
  echo "No git scope and no production manifest; selecting all models..."
  mapfile -t MODELS < <(dbt ls --resource-type model --output name --quiet 2>/dev/null || true)
fi
echo "Selected ${#MODELS[@]} model(s)."

if (( ${#MODELS[@]} == 0 )); then
  echo "No models to diff."
  exit 0
fi

# A model missing from the prod manifest is new, even if a leftover prod table shares
# its name; the macro's INFORMATION_SCHEMA check alone would diff it against that
# table (#12). With no readable manifest, the macro's table check decides.
# Names match `dbt ls --output name`, which prints a versioned model as "<name>.v<version>".
PROD_MODEL_NAMES=""
if [[ -f prod_state/manifest.json ]]; then
  PROD_MODEL_NAMES="${ARTIFACT_DIR}/.prod_model_names"
  if ! python3 -c 'import json, sys
nodes = json.load(open(sys.argv[1])).get("nodes", {})
def ls_name(n):
    return n["name"] if n.get("version") is None else n["name"] + ".v" + str(n["version"])
print("\n".join(sorted({ls_name(n) for n in nodes.values() if n.get("resource_type") == "model"})))' \
      prod_state/manifest.json > "$PROD_MODEL_NAMES" 2>/dev/null; then
    echo "⚠ Could not read model names from prod_state/manifest.json; using the prod table check"
    PROD_MODEL_NAMES=""
  fi
fi

echo ""
echo "=== Running Data Diffs ==="
echo "Diffing ${#MODELS[@]} model(s) with limit=${DIFF_LIMIT}"

for m in "${MODELS[@]}"; do
  safe="${m//\//_}"
  out="${ARTIFACT_DIR}/${safe}.txt"
  echo "== ${m} ==" | tee "$out"
  # Produce and print results. We pass the CI dataset explicitly.
  # Capture both stdout and stderr to ensure we get SUMMARY lines
  new_model=false
  if [[ -n "$PROD_MODEL_NAMES" ]] && ! grep -Fxq "$m" "$PROD_MODEL_NAMES"; then
    echo "${m} is not in the prod manifest; diffing it as a new model"
    new_model=true
  fi
  echo "Running dbt operation for ${m}..."
  output=$(dbt run-operation dev_prod_diff_for_model \
    --args "{model_name: '${m}', dev_project: '${DEV_PROJECT}', prod_project: '${PROD_PROJECT}', dev_dataset: '${DEV_DATASET}', limit: ${DIFF_LIMIT}, new_model: ${new_model}}" \
    2>&1 || true)

  # Print output to console
  echo "$output"

  # Write output to file
  echo "$output" >> "$out"
  # Without this row, a diff stopped by CI_MAX_BYTES_BILLED would vanish from the summary.
  if [[ "$output" != *"SUMMARY|"* && "$output" == *"exceeded limit for bytes billed"* ]]; then
    echo "SUMMARY|table=${m}|dev=OVER_CAP|prod=OVER_CAP|dev_not_in_prod=OVER_CAP|prod_not_in_dev=OVER_CAP" >> "$out"
  fi
  echo >> "$out"
done

echo "Wrote diff reports to ${ARTIFACT_DIR}/"

# Build markdown summary from SUMMARY lines
SUMMARY_MD="${ARTIFACT_DIR}/summary.md"
TIMESTAMP=$(date -u +"%Y-%m-%d %H:%M:%S UTC")
echo "# dbt Data Diff Summary" > "$SUMMARY_MD"
echo >> "$SUMMARY_MD"
echo "_Generated: ${TIMESTAMP}_" >> "$SUMMARY_MD"
echo >> "$SUMMARY_MD"
echo "| Model | Dev Rows | Prod Rows | Dev-Not-In-Prod | Prod-Not-In-Dev | Status |" >> "$SUMMARY_MD"
echo "|---|---:|---:|---:|---:|---:|" >> "$SUMMARY_MD"

# Process SUMMARY lines from diff reports
if ls ${ARTIFACT_DIR}/*.txt >/dev/null 2>&1; then
  # Check if SUMMARY lines exist
  if grep -q 'SUMMARY|' ${ARTIFACT_DIR}/*.txt 2>/dev/null; then
    grep -h 'SUMMARY|' ${ARTIFACT_DIR}/*.txt | while IFS='|' read -r _ t dev prod dnp pnd; do
      model="${t#table=}"
      dev_rows="${dev#dev=}"
      prod_rows="${prod#prod=}"
      dnp_rows="${dnp#dev_not_in_prod=}"
      pnd_rows="${pnd#prod_not_in_dev=}"

      # Handle special cases
      if [[ "${prod_rows}" == "NEW_MODEL" ]]; then
        status="🆕 New Model"
        prod_rows="N/A"
        dnp_rows="N/A"
        pnd_rows="N/A"
      elif [[ "${prod_rows}" == "AUTH_ERROR" ]]; then
        status="⚠️ Auth Error"
        prod_rows="Error"
        dnp_rows="Error"
        pnd_rows="Error"
      elif [[ "${prod_rows}" == "OVER_CAP" ]]; then
        status="⚠️ Over byte cap"
        dev_rows="N/A"
        prod_rows="N/A"
        dnp_rows="N/A"
        pnd_rows="N/A"
      else
        status="📊 Updated"
      fi

      echo "| ${model} | ${dev_rows} | ${prod_rows} | ${dnp_rows} | ${pnd_rows} | ${status} |" >> "$SUMMARY_MD"
    done
    echo "Summary written to ${SUMMARY_MD}"
  else
    echo "No SUMMARY lines found in diff reports" >> "$SUMMARY_MD"
  fi
else
  echo "No diff report files found" >> "$SUMMARY_MD"
fi

# Ensure script exits successfully
exit 0
