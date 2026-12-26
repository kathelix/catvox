#!/usr/bin/env bash
# Write the resolved non-secret values for a CatVox environment into its
# committed config/environments/<env>.xcconfig, reading them from Terraform
# outputs, the generated Firebase plist, and (post-deploy) the deployed Cloud Run
# hosts — so the operator never hand-pastes them. Replaces the manual copy steps
# in docs/CREATE_NEW_ENVIRONMENT.md. Issue #108.
#
# Environment-agnostic: the same command works for mutable (dev-like) and
# protected (prod-like) environments. Literal environment names never appear
# here — everything is keyed off CATVOX_ENVIRONMENT.
#
#   WRITE_CONFIG_PHASE   identity | hosts | posthog | all   (default: identity)
#     identity  values that exist after `terraform apply` + plist export:
#               CATVOX_GCP_CI_SERVICE_ACCOUNT, CATVOX_GCP_WIF_PROVIDER,
#               CATVOX_FIREBASE_APP_ID (Terraform outputs) and
#               CATVOX_FIREBASE_API_KEY (read from the plist — Terraform exposes
#               only the key *id*, not its value).
#     hosts     the two Cloud Run host keys, which exist only after the Functions
#               deploy: CATVOX_SIGNED_UPLOAD_URL_HOST, CATVOX_ANALYSE_VIDEO_HOST.
#     posthog   values that exist after PostHog Terraform apply:
#               CATVOX_POSTHOG_PROJECT_ID and CATVOX_POSTHOG_PROJECT_TOKEN.
#     all       identity, then hosts, then posthog.
#
#   ALLOW_MISSING_HOSTS  0 | 1   (default: 0)
#     1 lets the hosts phase skip a function that is not deployed yet (gcloud
#     answers with a 404 naming it), leaving its key unchanged. Any other lookup
#     failure still fails the run.
#
# Writes the working tree only. It never stages or commits — the operator
# reviews the diff and commits (this keeps committed config, especially a
# protected environment's xcconfig, under operator control). Idempotent:
# re-running converges the managed keys and leaves every other line untouched, so
# an unchanged re-run produces no diff.
#
# Every value written must be this environment's own, also when an environment keeps
# its name and moves to a new project. What proves it:
#   the file       CATVOX_ENVIRONMENT and CATVOX_PROJECT_ID of this run must be the
#                  ones in the xcconfig, in every phase (the tier check).
#   state outputs  the root must be initialized for this environment's state bucket
#                  and the root's own prefix (the check the make targets run), and
#                  the state itself must name this environment. Checked before the run
#                  writes anything, and again after a phase has read its values,
#                  because every read uses the backend selected at that moment.
#   the API key    the plist it comes from must be for the Firebase app in the state.
#   the hosts      they are looked up in that project, in the xcconfig's region.
# Each key it writes may have one plain line in the file, or none, and no line may hold
# a line break that only Xcode sees. Otherwise Make and Xcode would read different values.
#
# Identity reads are strict (a missing Terraform output or plist fails the run —
# the precondition is that apply + plist export already happened). Host reads are
# strict too: both hosts are resolved before either is written, and a function
# that is not deployed fails the run unless ALLOW_MISSING_HOSTS=1 (then it is
# reported and skipped — re-run PHASE=hosts after the deploy). A lookup that fails
# for any other reason (auth, permission, an unknown region, no service URI)
# always fails the run.
#
# Expects the same environment the Makefile terraform targets read, and that
# `make terraform-init` (and apply) has already run for this environment.
# CATVOX_PROJECT_ID is required, so that a direct run is checked like one from make.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"
# shellcheck source=scripts/lib/xcconfig-validate.sh
. scripts/lib/xcconfig-validate.sh

ENVIRONMENT="${CATVOX_ENVIRONMENT:?CATVOX_ENVIRONMENT is required}"
ENV_CONFIG="${CATVOX_ENV_CONFIG:-config/environments/${ENVIRONMENT}.xcconfig}"
PHASE="${WRITE_CONFIG_PHASE:-identity}"
PROJECT_ID="${CATVOX_PROJECT_ID:?CATVOX_PROJECT_ID is required}"
REGION="${CATVOX_FUNCTION_REGION:-}"
PLIST="${CATVOX_FIREBASE_PLIST_OUTPUT:-CatVox/Resources/Firebase/GoogleService-Info-${ENVIRONMENT}.plist}"
ALLOW_MISSING_HOSTS="${ALLOW_MISSING_HOSTS:-0}"

# Cloud Run function names are part of the backend contract and identical in
# every environment (TRD §6.2). Each maps to the host-only xcconfig key it fills.
FUNCTION_GETSIGNEDUPLOADURL="getSignedUploadURL"
FUNCTION_ANALYSEVIDEO="analyseVideo"

case "$PHASE" in
  identity | hosts | posthog | all) ;;
  *) echo "WRITE_CONFIG_PHASE must be 'identity', 'hosts', 'posthog', or 'all' (got: $PHASE)" >&2; exit 1 ;;
esac

case "$ALLOW_MISSING_HOSTS" in
  0 | 1) ;;
  *) echo "ALLOW_MISSING_HOSTS must be 0 or 1 (got: $ALLOW_MISSING_HOSTS)" >&2; exit 1 ;;
esac

if [[ ! -f "$ENV_CONFIG" ]]; then
  echo "ERROR: environment config not found: ${ENV_CONFIG}" >&2
  echo "Create the xcconfig skeleton first (see docs/CREATE_NEW_ENVIRONMENT.md)." >&2
  exit 1
fi

# Xcode 27.3 also starts a new line at a carriage return and at U+2028 or U+2029, even
# inside a comment. Make, the checks, and this script do not, so an assignment behind one
# is Xcode's alone. A carriage return at the end of a line (CRLF) is fine for all of them.
if ! odd_line="$(LC_ALL=C awk '{ sub(/\r$/, "") } /\r|\342\200[\250\251]/ { print NR; exit 1 }' "$ENV_CONFIG")"; then
  echo "ERROR: ${ENV_CONFIG} has a line break that only Xcode sees in line ${odd_line} (a carriage return, U+2028, or U+2029)." >&2
  echo "Nothing was written. Replace it with a normal line end, or delete it, then re-run." >&2
  exit 1
fi

# Whatever the phase, the file must be the one of the environment and project that
# the values are read from. Prints the reason itself.
scripts/lib/read-environment-tier.sh "$ENV_CONFIG" "$ENVIRONMENT" "$PROJECT_ID" >/dev/null

require_tool() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing required tool: $1" >&2; exit 1; }
}

# Collapse a single-token value to itself with all surrounding whitespace and any
# stray CR/newline removed. The xcconfig values handled here (emails, app ids,
# resource names, hostnames) contain no internal whitespace, so stripping all of
# it is safe and immune to the `terraform output -raw` trailing-`%`/newline trap.
clean_token() { printf '%s' "$1" | tr -d '[:space:]'; }

# Replace KEY's value in the xcconfig (canonical `KEY = VALUE` form), or append
# the key if it is absent. Whole-file rewrite into a temp file, then an in-place
# content overwrite that preserves the file's permissions and inode. A no-op when
# the value already matches, so re-runs leave a clean git diff. KEY and VALUE are
# passed through the environment (not awk -v) so backslashes are never reinterpreted.
set_xcconfig_value() {
  local key="$1" val="$2" tmp existed
  if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$ENV_CONFIG"; then existed=1; else existed=0; fi
  tmp="$(mktemp "${ENV_CONFIG}.XXXXXX")"
  WC_KEY="$key" WC_VAL="$val" awk '
    BEGIN { k = ENVIRON["WC_KEY"]; v = ENVIRON["WC_VAL"]; seen = 0 }
    {
      if (!seen && $0 ~ ("^[ \t]*" k "[ \t]*=")) { print k " = " v; seen = 1 }
      else { print }
    }
    END { if (!seen) print k " = " v }
  ' "$ENV_CONFIG" > "$tmp"
  if cmp -s "$tmp" "$ENV_CONFIG"; then
    rm -f "$tmp"
    echo "  unchanged: ${key}"
    return 0
  fi
  cat "$tmp" > "$ENV_CONFIG"
  rm -f "$tmp"
  if [[ "$existed" == "1" ]]; then echo "  updated:   ${key}"; else echo "  added:     ${key} (was absent)"; fi
}

# Fail if the xcconfig assigns one of the given keys twice, or on a line that Make does
# not read: set_xcconfig_value replaces the first plain line only, or adds one. Any line
# that has the key before its "=" counts, so also KEY[config=...], and a key behind a
# form feed or vertical tab, which Xcode skips.
require_single_assignments() {
  local key found failed=0
  for key in "$@"; do
    found="$(LC_ALL=C awk -v key="$key" '
      { left = $0; sub(/\/\/.*/, "", left); sub(/=.*/, "", left) }
      left ~ ("(^|[^A-Za-z0-9_])" key "([^A-Za-z0-9_]|$)") {
        lines++
        if ($0 !~ ("^[ \t]*" key "[ \t]*=")) odd = 1
        gsub(/[^ -~]/, "?"); found = found " [" $0 "]"
      }
      END { if (lines > 1 || odd) print found }' "$ENV_CONFIG")"
    if [[ -n "$found" ]]; then
      echo "ERROR: ${key} must be assigned once at most, on a plain 'KEY = value' line, in ${ENV_CONFIG}, found:${found}" >&2
      failed=1
    fi
  done
  if [[ "$failed" == "1" ]]; then
    echo "Nothing was written. Leave one plain line for each of these keys, then re-run." >&2
    exit 1
  fi
}

# What to do when a root's state lacks a name or value ($1 = root), or names another
# environment. Its bucket and prefix are this environment's own by then, so an apply
# would act on whatever a misplaced state tracks, and overwrite the name that gave it
# away. A state without a name can track resources before the first apply too, because
# they are imported before it. So the check of what it tracks comes before any apply.
advise_unnamed_state() {
  local project="project ${PROJECT_ID}"
  if [[ "$1" == posthog ]]; then project="PostHog project"; fi
  echo "Do not apply yet. First list what its state tracks: 'terraform -chdir=terraform/$1 state list'." >&2
  echo "- It lists resources (an import adds them before the first apply): check with 'state show <address>' that each one is in ${ENVIRONMENT}'s ${project}. Stop if one is not, or if you cannot tell. If all are, apply terraform/$1." >&2
  echo "- It lists nothing, or finds no state file: apply terraform/$1 if it was never applied for ${ENVIRONMENT}. If it was, its state is missing: restore it first." >&2
}
advise_foreign_state() {
  echo "Stop, and do not apply: the state bucket and prefix are ${ENVIRONMENT}'s, so an apply would act on the resources in this misplaced or outdated state." >&2
  echo "Find out whose they are ('terraform -chdir=terraform/$1 state list'), restore or reconcile the right state, then re-run." >&2
}

# Strict read of a Terraform output. `$(...)` already strips the trailing newline,
# so the value lands clean with no `%` end-of-line marker. A blank value is a failed
# read too: for a state with no outputs at all, `output -raw` prints nothing and exits
# 0 (Terraform 1.17.3).
tf_output() {
  local name="$1" val
  val="$(terraform -chdir="${REPO_ROOT}/terraform/core" output -raw "$name" 2>/dev/null)" || val=""
  val="$(clean_token "$val")"
  if [[ -z "$val" ]]; then
    echo "ERROR: could not read Terraform output '${name}', or it is blank." >&2
    advise_unnamed_state core
    return 1
  fi
  printf '%s' "$val"
}

posthog_tf_output() {
  local name="$1" val
  val="$(terraform -chdir="${REPO_ROOT}/terraform/posthog" output -raw "$name" 2>/dev/null)" || val=""
  val="$(clean_token "$val")"
  if [[ -z "$val" ]]; then
    echo "ERROR: could not read PostHog Terraform output '${name}', or it is blank." >&2
    advise_unnamed_state posthog
    return 1
  fi
  printf '%s' "$val"
}

# Fail unless the root is initialized for this environment's state bucket and the
# root's own prefix. $1 = the make target that checks it, and explains a refusal.
# An environment that keeps its name can change its bucket, so only this tells its
# old state from its new one.
require_recorded_backend() {
  if ! make --no-print-directory "$1" \
    CATVOX_ENVIRONMENT="$ENVIRONMENT" \
    CATVOX_ENV_CONFIG="$ENV_CONFIG" \
    CATVOX_PROJECT_ID="$PROJECT_ID" >&2; then
    echo "None of that Terraform root's values were written to ${ENV_CONFIG}." >&2
    exit 1
  fi
}

# Fail unless terraform/core reads this environment's state, and that state names
# this environment's bucket.
assert_core_backend() {
  local expected actual
  require_recorded_backend terraform-check-backend
  expected="$(scripts/lib/read-xcconfig-value.sh "$ENV_CONFIG" CATVOX_TF_STATE_BUCKET)"
  if ! actual="$(tf_output terraform_state_bucket_name)"; then
    echo "Could not confirm terraform/core is initialised for ${ENVIRONMENT}." >&2
    exit 1
  fi
  if [[ "$actual" != "$expected" ]]; then
    echo "ERROR: the terraform/core state names state bucket '${actual}', but ${ENVIRONMENT} uses '${expected}' (${ENV_CONFIG})." >&2
    advise_foreign_state core
    exit 1
  fi
}

# Fail unless terraform/posthog reads this environment's state, and that state
# names this environment.
assert_posthog_backend() {
  local actual
  require_recorded_backend posthog-terraform-check-backend
  if ! actual="$(posthog_tf_output environment_name)"; then
    echo "Could not confirm terraform/posthog is initialised for ${ENVIRONMENT}." >&2
    exit 1
  fi
  if [[ "$actual" != "$ENVIRONMENT" ]]; then
    echo "ERROR: the terraform/posthog state names the '${actual}' environment, not ${ENVIRONMENT}." >&2
    advise_foreign_state posthog
    exit 1
  fi
}

write_identity() {
  require_tool terraform
  require_tool plutil
  if [[ ! -f "$PLIST" ]]; then
    echo "ERROR: Firebase plist not found: ${PLIST}" >&2
    echo "Run 'make terraform-output-firebase-plist' for ${ENVIRONMENT} first." >&2
    exit 1
  fi

  local ci_sa wif_provider app_id api_key plist_app_id
  ci_sa="$(tf_output ci_service_account_email)"
  wif_provider="$(tf_output github_actions_wif_provider)"
  app_id="$(tf_output firebase_ios_app_id)"
  if ! api_key="$(plutil -extract API_KEY raw "$PLIST" 2>/dev/null)"; then
    echo "ERROR: could not read API_KEY from ${PLIST}." >&2
    exit 1
  fi
  api_key="$(clean_token "$api_key")"
  assert_core_backend
  # The committed plist can still be the one of the project this environment moved
  # away from.
  plist_app_id="$(clean_token "$(plutil -extract GOOGLE_APP_ID raw "$PLIST" 2>/dev/null || true)")"
  if [[ "$plist_app_id" != "$app_id" ]]; then
    echo "ERROR: ${PLIST} is for Firebase app '${plist_app_id}', but ${ENVIRONMENT}'s is '${app_id}', so its API_KEY is another app's." >&2
    echo "Run 'make terraform-output-firebase-plist CATVOX_ENVIRONMENT=${ENVIRONMENT}', then re-run." >&2
    exit 1
  fi

  echo "Writing identity values into ${ENV_CONFIG}:"
  set_xcconfig_value CATVOX_GCP_CI_SERVICE_ACCOUNT "$ci_sa"
  set_xcconfig_value CATVOX_GCP_WIF_PROVIDER "$wif_provider"
  set_xcconfig_value CATVOX_FIREBASE_APP_ID "$app_id"
  set_xcconfig_value CATVOX_FIREBASE_API_KEY "$api_key"
}

write_posthog() {
  require_tool terraform

  local project_id project_token
  project_id="$(posthog_tf_output project_id)"
  project_token="$(posthog_tf_output project_api_token)"
  assert_posthog_backend

  echo "Writing PostHog values into ${ENV_CONFIG}:"
  set_xcconfig_value CATVOX_POSTHOG_PROJECT_ID "$project_id"
  set_xcconfig_value CATVOX_POSTHOG_PROJECT_TOKEN "$project_token"
}

# Read a deployed Cloud Run function's host. Prints the hostname only (no
# scheme/path) and returns 0 when deployed. Returns 3 only on gcloud's answer
# for a function that is not deployed: a 404 naming this exact function,
# "Resource 'projects/<project>/locations/<region>/functions/<name>' was not
# found" (gcloud 592). Any other failure returns 1 and is never mistaken for
# "not deployed": auth, permission, transient, a function with no service URI,
# or an unknown region, whose 403 also says "not found" ("Location <region> is
# not found or access is unauthorized.").
function_host() {
  local name="$1" uri host err_file rc=0
  err_file="$(mktemp "${TMPDIR:-/tmp}/catvox-function-describe.XXXXXX")" || {
    echo "ERROR: could not create a temp file to read ${name}." >&2
    return 1
  }
  uri="$(gcloud functions describe "$name" --v2 \
        --project "$PROJECT_ID" --region "$REGION" \
        --format='value(serviceConfig.uri)' 2>"$err_file")" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    if grep -qF -- "Resource 'projects/${PROJECT_ID}/locations/${REGION}/functions/${name}' was not found" "$err_file"; then
      rm -f "$err_file"
      return 3
    fi
    echo "ERROR: could not read ${name} (gcloud functions describe exited ${rc}):" >&2
    cat "$err_file" >&2
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
  uri="$(clean_token "$uri")"
  if [[ -z "$uri" ]]; then
    echo "ERROR: ${name} exists but reports no service URI (deploy incomplete or failed?)." >&2
    return 1
  fi
  host="${uri#https://}"
  host="${host#http://}"
  host="${host%%/*}"
  printf '%s' "$host"
}

# Resolve the host for KEY from function NAME. Prints the host, or nothing when
# a not-deployed function is skipped under ALLOW_MISSING_HOSTS=1; returns
# non-zero when the run must fail.
lookup_host() {
  local name="$1" key="$2" host rc=0
  host="$(function_host "$name")" || rc=$?
  case "$rc" in
    0)
      printf '%s' "$host"
      ;;
    3)
      if [[ "$ALLOW_MISSING_HOSTS" == "1" ]]; then
        echo "  skipped:   ${key} (${name} not deployed yet; re-run PHASE=hosts after deploy)" >&2
      else
        echo "ERROR: ${name} is not deployed in ${PROJECT_ID} (${REGION}), so ${key} cannot be filled." >&2
        echo "Deploy the functions first, or pass ALLOW_MISSING_HOSTS=1 to fill only the deployed ones." >&2
        return 1
      fi
      ;;
    *)
      return 1
      ;;
  esac
}

write_hosts() {
  require_tool gcloud

  # Resolve both hosts before writing either, so a failed lookup leaves the
  # file untouched.
  local upload_host analyse_host failed=0
  upload_host="$(lookup_host "$FUNCTION_GETSIGNEDUPLOADURL" CATVOX_SIGNED_UPLOAD_URL_HOST)" || failed=1
  analyse_host="$(lookup_host "$FUNCTION_ANALYSEVIDEO" CATVOX_ANALYSE_VIDEO_HOST)" || failed=1
  if [[ "$failed" == "1" ]]; then
    echo "No backend host values were written to ${ENV_CONFIG}." >&2
    exit 1
  fi

  echo "Writing backend host values into ${ENV_CONFIG}:"
  if [[ -n "$upload_host" ]]; then
    set_xcconfig_value CATVOX_SIGNED_UPLOAD_URL_HOST "$upload_host"
  fi
  if [[ -n "$analyse_host" ]]; then
    set_xcconfig_value CATVOX_ANALYSE_VIDEO_HOST "$analyse_host"
  fi
}

# Everything this run reads from must belong to this environment, and every key it
# writes must have one line at most, checked before any phase writes a value.
if [[ "$PHASE" == "identity" || "$PHASE" == "all" ]]; then
  require_single_assignments CATVOX_GCP_CI_SERVICE_ACCOUNT CATVOX_GCP_WIF_PROVIDER \
    CATVOX_FIREBASE_APP_ID CATVOX_FIREBASE_API_KEY
fi
if [[ "$PHASE" == "hosts" || "$PHASE" == "all" ]]; then
  require_single_assignments CATVOX_SIGNED_UPLOAD_URL_HOST CATVOX_ANALYSE_VIDEO_HOST
fi
if [[ "$PHASE" == "posthog" || "$PHASE" == "all" ]]; then
  require_single_assignments CATVOX_POSTHOG_PROJECT_ID CATVOX_POSTHOG_PROJECT_TOKEN
fi
if [[ "$PHASE" == "identity" || "$PHASE" == "all" ]]; then
  require_tool terraform
  assert_core_backend
fi
if [[ "$PHASE" == "hosts" || "$PHASE" == "all" ]]; then
  # The project can still have functions in a region it moved away from.
  xcconfig_require_value "$ENV_CONFIG" CATVOX_FUNCTION_REGION "$REGION"
fi
if [[ "$PHASE" == "posthog" || "$PHASE" == "all" ]]; then
  require_tool terraform
  assert_posthog_backend
fi

if [[ "$PHASE" == "identity" || "$PHASE" == "all" ]]; then
  write_identity
fi
if [[ "$PHASE" == "hosts" || "$PHASE" == "all" ]]; then
  write_hosts
fi
if [[ "$PHASE" == "posthog" || "$PHASE" == "all" ]]; then
  write_posthog
fi

echo "Done. Review the diff and commit ${ENV_CONFIG} when it looks right."
