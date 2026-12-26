#!/usr/bin/env bash
# Behaviour test for scripts/create-environment.sh's fail-fast preflight.
#
# Runs the real script (and the real import-preexisting-resources.sh and
# lib/read-xcconfig-value.sh it reaches) against PATH-mocked cloud CLIs —
# gcloud, firebase, terraform, node, make — in a hermetic environment: `env -i`
# plus a self-contained PATH that holds only the mocks and symlinks to the few
# system tools the scripts need. There is no /usr/bin or /bin on that PATH, so a
# CLI preinstalled on a runner can never stand in for a mock. Every mock appends
# its argv to a call log.
#
# Each refusal must fire before the first cloud call (empty call log, tfvars
# absent or byte-identical) — or, for the checks that need a cloud read or link
# first (the project lookup, an existing project's state and parent, billing
# enabled), before the first mutation after it. Positive controls prove valid
# inputs still run end to end, so no refusal passes for an unrelated reason.
# Every run gets a private TMPDIR that must be empty when the run ends. The scripts run
# from a copy, so that a case can put files next to them and a developer's own ignored
# files cannot change a result.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; pass=$((pass + 1)); }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
REPO="$SANDBOX/repo"
SCRIPT="$REPO/scripts/create-environment.sh"
mkdir -p "$BIN" "$REPO/functions"
cp -R "$REPO_ROOT/scripts" "$REPO/" || fail "could not copy the scripts"
CALLS="$SANDBOX/calls"      # one line per mocked CLI invocation
CREATED="$SANDBOX/created"  # project ids the gcloud mock has "created"
CFG="$SANDBOX/sbx.xcconfig"
TFVARS="$SANDBOX/env/sbx.tfvars"
OUT="$SANDBOX/out"
TMPROOT="$SANDBOX/tmp"      # the script's TMPDIR; must be empty after every run
mkdir -p "$TMPROOT"
TOKEN="11111111-2222-4333-8444-555555555555"

# System tools the scripts run, linked one by one so PATH stays self-contained.
for tool in bash awk cat dirname grep mkdir mktemp rm sed tr; do
  real="$(command -v "$tool")"
  [[ "$real" == /* ]] || fail "test host lacks $tool"
  ln -s "$real" "$BIN/$tool"
done

# gcloud answers the calls the bootstrap makes. A project exists once created,
# or from the start with MOCK_PROJECT_EXISTS=1 (state from MOCK_LIFECYCLE, parent
# from MOCK_PARENT_TYPE / MOCK_PARENT_ID). A missing project gets the answer
# gcloud 592 really gives: the same permission error as a project this account
# cannot see. MOCK_DESCRIBE_ERROR makes every project lookup fail another way.
# MOCK_BILLING_ENABLED overrides the billingEnabled read-back (set it empty for
# an empty read). Any unexpected call fails loudly.
cat > "$BIN/gcloud" <<'SH'
#!/usr/bin/env bash
echo "gcloud $*" >> "$CALLS"
args="$*"
case "$args" in
  "projects describe "*)
    denied="ERROR: (gcloud.projects.describe) [ci@example.com] does not have permission to access projects instance"
    case "${MOCK_DESCRIBE_ERROR:-}" in
      "") ;;
      expired)
        echo "ERROR: (gcloud.projects.describe) There was a problem refreshing your current auth tokens: Reauthentication failed. cannot prompt during non-interactive execution." >&2
        exit 1 ;;
      unauthenticated)
        echo "ERROR: (gcloud.projects.describe) UNAUTHENTICATED: Request had invalid authentication credentials. Expected OAuth 2 access token, login cookie or other valid authentication credential." >&2
        exit 1 ;;
      disabled)  # a permission error for this project, with another cause
        echo "$denied [$3] (or it may not exist): Cloud Resource Manager API has not been used in project 123456 before or it is disabled." >&2
        exit 1 ;;
      other-instance)  # the "not visible" answer, but for another project
        echo "$denied [other-proj] (or it may not exist): The caller does not have permission." >&2
        exit 1 ;;
      *) echo "gcloud mock: unknown MOCK_DESCRIBE_ERROR: $MOCK_DESCRIBE_ERROR" >&2; exit 1 ;;
    esac
    if [[ -z "${MOCK_PROJECT_EXISTS:-}" ]] && ! grep -qxF "$3" "$CREATED"; then
      echo "$denied [$3] (or it may not exist): The caller does not have permission. This command is authenticated as ci@example.com which is the active account specified by the [core/account] property" >&2
      exit 1
    fi
    case "$args" in
      *"value(lifecycleState)"*) echo "${MOCK_LIFECYCLE-ACTIVE}" ;;
      *"value(parent.type)"*) echo "${MOCK_PARENT_TYPE:-folder}" ;;
      *"value(parent.id)"*) echo "${MOCK_PARENT_ID:-1234}" ;;
      *"value(projectNumber)"*) echo "123456" ;;
    esac
    ;;
  "projects create "*) echo "$3" >> "$CREATED" ;;
  "billing projects link "*) ;;
  "billing projects describe "*) echo "${MOCK_BILLING_ENABLED-True}" ;;
  "storage buckets describe "*)
    # $4 is gs://<bucket>. A bucket in MOCK_EXISTING_BUCKETS exists. Any other
    # gets the 404 gcloud 592 really gives for a missing bucket, unless
    # MOCK_BUCKET_ERROR makes the lookup fail another way: for the bucket
    # MOCK_BUCKET_ERROR_FOR names, or for every bucket when that is empty.
    bkt="${4#gs://}"
    case " ${MOCK_EXISTING_BUCKETS:-} " in *" ${bkt} "*) exit 0 ;; esac
    if [[ -n "${MOCK_BUCKET_ERROR:-}" && ( -z "${MOCK_BUCKET_ERROR_FOR:-}" || "${MOCK_BUCKET_ERROR_FOR}" == "${bkt}" ) ]]; then
      case "${MOCK_BUCKET_ERROR}" in
        forbidden)  # a bucket that exists but this account cannot read
          echo "ERROR: (gcloud.storage.buckets.describe) [ci@example.com] does not have permission to access b instance [${bkt}] (or it may not exist): ci@example.com does not have storage.buckets.get access to the Google Cloud Storage bucket. Permission 'storage.buckets.get' denied on resource '//storage.googleapis.com/projects/_/buckets/${bkt}' (or it may not exist). This command is authenticated as ci@example.com which is the active account specified by the [core/account] property." >&2 ;;
        unauthenticated)
          echo "ERROR: (gcloud.storage.buckets.describe) HTTPError 401: Invalid Credentials. This command is authenticated with an access token from the CLOUDSDK_AUTH_ACCESS_TOKEN environment variable" >&2 ;;
        expired)
          echo "ERROR: (gcloud.storage.buckets.describe) There was a problem refreshing your current auth tokens: Reauthentication failed. cannot prompt during non-interactive execution." >&2 ;;
        other-bucket)  # the missing-bucket answer, but for another bucket
          echo "ERROR: (gcloud.storage.buckets.describe) gs://other-bucket not found: 404." >&2 ;;
        *) echo "gcloud mock: unknown MOCK_BUCKET_ERROR: ${MOCK_BUCKET_ERROR}" >&2 ;;
      esac
      exit 1
    fi
    echo "ERROR: (gcloud.storage.buckets.describe) gs://${bkt} not found: 404." >&2
    exit 1 ;;
  "storage buckets create "* | "storage buckets update "*) ;;
  "firestore databases describe "*) exit 1 ;;
  *) echo "gcloud mock: unexpected call: $args" >&2; exit 1 ;;
esac
SH

# firebase lists no projects, unless MOCK_FIREBASE_PROJECT names one to list
# first, followed by MOCK_FIREBASE_FILLER more (enough of them outgrow any pipe
# buffer). MOCK_FIREBASE_LIST_ERROR makes projects:list fail with that message.
cat > "$BIN/firebase" <<'SH'
#!/usr/bin/env bash
echo "firebase $*" >> "$CALLS"
case "$1" in
  projects:list)
    if [[ -n "${MOCK_FIREBASE_LIST_ERROR:-}" ]]; then echo "$MOCK_FIREBASE_LIST_ERROR" >&2; exit 1; fi
    if [[ -z "${MOCK_FIREBASE_PROJECT:-}" ]]; then echo '{"status":"success","result":[]}'; exit 0; fi
    printf '{\n  "status": "success",\n  "result": [\n    {\n      "projectId": "%s",\n      "projectNumber": "123456"\n    }' "$MOCK_FIREBASE_PROJECT"
    i=0
    while (( i < ${MOCK_FIREBASE_FILLER:-0} )); do
      printf ',\n    {\n      "projectId": "filler-project-%d",\n      "projectNumber": "%d"\n    }' "$i" "$i"
      i=$((i + 1))
    done
    printf '\n  ]\n}\n'
    ;;
  apps:list) echo '{"status":"success","result":[]}' ;;
  projects:addfirebase) ;;
  *) echo "firebase mock: unexpected call: $*" >&2; exit 1 ;;
esac
SH

# terraform: the preflight's `fmt` check passes unless MOCK_TF_FMT_RC says
# otherwise, printing MOCK_TF_FMT_OUTPUT; every other call, `state list`
# included (an empty state), prints nothing.
cat > "$BIN/terraform" <<'SH'
#!/usr/bin/env bash
echo "terraform $*" >> "$CALLS"
if [[ "${2:-}" == "fmt" ]]; then
  if [[ -n "${MOCK_TF_FMT_OUTPUT:-}" ]]; then printf '%s\n' "$MOCK_TF_FMT_OUTPUT"; fi
  exit "${MOCK_TF_FMT_RC:-0}"
fi
SH

# node is reached only by the import script's app discovery and finds no app;
# make records the target.
for tool in node make; do
  cat > "$BIN/$tool" <<SH
#!/usr/bin/env bash
echo "$tool \$*" >> "\$CALLS"
SH
done
chmod +x "$BIN/gcloud" "$BIN/firebase" "$BIN/terraform" "$BIN/node" "$BIN/make"

# Fresh state for a case: the committed xcconfig with the given tier value
# ("absent" omits the key) and no tfvars file.
reset() {
  {
    printf '%s\n' "CATVOX_ENVIRONMENT = sbx" "CATVOX_PROJECT_ID = proj" "CATVOX_TF_STATE_BUCKET = catvox-tf-state-proj" \
      "CATVOX_FUNCTION_REGION = us-central1"
    if [[ "$1" != "absent" ]]; then echo "CATVOX_ENVIRONMENT_PROTECTED = $1"; fi
  } > "$CFG"
  rm -rf "$(dirname "$TFVARS")"
}

# An existing tfvars file with the given content, plus a pristine copy to
# compare against.
write_tfvars_raw() {
  mkdir -p "$(dirname "$TFVARS")"
  printf '%s\n' "$1" > "$TFVARS"
  cp "$TFVARS" "$TFVARS.before"
}

# An existing tfvars file written the way the script writes it, in terraform
# fmt's layout: write_tfvars <alert_email> <token|null>.
write_tfvars() {
  local token_value="null"
  if [[ "$2" != "null" ]]; then token_value="\"$2\""; fi
  write_tfvars_raw "$(printf 'app_check_debug_token = %s\nalert_email           = "%s"' "$token_value" "$1")"
}

# Run with a valid baseline — mutable environment, folder parent, billing, alert
# email — overridden by trailing KEY=value arguments (an empty value unsets the
# variable as far as the script is concerned). Output lands in $OUT.
run() {
  local rc=0
  : > "$CALLS"
  : > "$CREATED"
  env -i PATH="$BIN" TMPDIR="$TMPROOT" CALLS="$CALLS" CREATED="$CREATED" \
    CATVOX_ENVIRONMENT=sbx CATVOX_PROJECT_ID=proj PROJECT_DISPLAY_NAME="CatVox Sandbox" \
    CATVOX_FUNCTION_REGION=us-central1 CATVOX_FIRESTORE_LOCATION=nam5 \
    CATVOX_TF_STATE_BUCKET=catvox-tf-state-proj CATVOX_TF_STATE_PREFIX=catvox/state \
    CATVOX_TF_VARS_FILE="$TFVARS" CATVOX_ENV_CONFIG="$CFG" \
    CATVOX_IOS_BUNDLE_ID=com.example.sbx CATVOX_FIREBASE_IOS_APP_DISPLAY_NAME="CatVox Sandbox iOS" \
    CATVOX_FIREBASE_IOS_APP_DELETION_POLICY=DELETE CATVOX_FIREBASE_APPLE_TEAM_ID=TEAM123456 \
    CATVOX_MANAGE_GCF_SOURCES_BUCKET_IAM=true \
    RUN_TERRAFORM_APPLY=0 RUN_POSTHOG_TERRAFORM_APPLY=0 RUN_FUNCTIONS_DEPLOY=0 CREATE_PROJECT=1 \
    FOLDER_ID=1234 BILLING_ACCOUNT_ID=0X0X0X-0X0X0X-0X0X0X ALERT_EMAIL=alerts@example.com \
    "$@" bash "$SCRIPT" >"$OUT" 2>&1 || rc=$?
  # The project lookup's temporary file must not outlive the run, whatever its outcome.
  [[ -z "$(ls -A "$TMPROOT")" ]] || fail "temporary files left behind: $(ls -A "$TMPROOT")"
  return "$rc"
}

# A mocked CLI ran with this fragment in its argv / never did. Only grep's
# "no match" (exit 1) counts as never: a grep error fails the assertion.
called() { grep -qF -- "$1" "$CALLS"; }
not_called() {
  grep -qF -- "$1" "$CALLS"
  [[ $? -eq 1 ]]
}

# A refused run: it printed the expected message, no mocked CLI ran at all, and
# the tfvars file is as before (absent, or byte-identical to $TFVARS.before).
assert_refused_before_cloud() {  # case-id message-fragment
  grep -qF -- "$2" "$OUT" || fail "$1: expected '$2' in output: $(cat "$OUT")"
  [[ ! -s "$CALLS" ]] || fail "$1: refused only after cloud calls: $(cat "$CALLS")"
  if [[ -f "$TFVARS.before" ]]; then
    cmp -s "$TFVARS.before" "$TFVARS" || fail "$1: tfvars changed"
  else
    [[ ! -e "$TFVARS" ]] || fail "$1: tfvars was written"
  fi
}

# A refused run that needed a cloud read or link first: nothing was created,
# enabled, or written after it.
assert_no_mutation_after() {  # case-id
  local rc
  grep -qE '^gcloud (projects create|storage buckets (create|update))|^firebase projects:addfirebase|^make ' "$CALLS"
  rc=$?
  [[ $rc -eq 1 ]] || fail "$1: mutated before refusing (grep rc $rc): $(cat "$CALLS")"
  [[ ! -e "$TFVARS" ]] || fail "$1: tfvars was written"
}

# 1. Positive control: mutable environment, folder parent, new project, debug token.
reset false
run APP_CHECK_DEBUG_TOKEN="$TOKEN" || fail "C1 valid run should succeed: $(cat "$OUT")"
grep -qF "GCP project proj was not found (or this account cannot see it); creating it, as CREATE_PROJECT=1 asks." "$OUT" || fail "C1 gcloud's not-found answer with CREATE_PROJECT=1 should create the project: $(cat "$OUT")"
called "gcloud projects create proj --name=CatVox Sandbox --folder=1234" || fail "C1 project not created under the folder: $(cat "$CALLS")"
not_called "--organization" || fail "C1 must not pass --organization"
called "gcloud billing projects link proj --billing-account=0X0X0X-0X0X0X-0X0X0X" || fail "C1 billing not linked"
called "gcloud storage buckets create gs://catvox-tf-state-proj" || fail "C1 state bucket not created"
called "make terraform-plan" || fail "C1 did not reach terraform plan"
grep -qE '^alert_email[[:space:]]*=[[:space:]]*"alerts@example.com"$' "$TFVARS" || fail "C1 alert_email not written: $(cat "$TFVARS")"
grep -qE "^app_check_debug_token[[:space:]]*=[[:space:]]*\"${TOKEN}\"$" "$TFVARS" || fail "C1 debug token not written for a mutable env"
ok "valid run: project created under FOLDER_ID, billing linked, tfvars written with the mutable env's token"

# 2. Positive control: organization parent.
reset false
run FOLDER_ID= ORGANIZATION_ID=5678 || fail "C2 valid run should succeed: $(cat "$OUT")"
called "gcloud projects create proj --name=CatVox Sandbox --organization=5678" || fail "C2 project not created under the organization: $(cat "$CALLS")"
not_called "--folder" || fail "C2 must not pass --folder"
ok "valid run with ORGANIZATION_ID creates the project under the organization"

# 3. Both parents set -> refuse (ORGANIZATION_ID used to win silently).
reset false
if run ORGANIZATION_ID=5678; then fail "C3 expected refusal with both parents set"; fi
assert_refused_before_cloud C3 "Set exactly one of FOLDER_ID or ORGANIZATION_ID, not both."
ok "refuses FOLDER_ID and ORGANIZATION_ID together, before any cloud call"

# 4. Neither parent set -> refuse.
reset false
if run FOLDER_ID=; then fail "C4 expected refusal with no parent"; fi
assert_refused_before_cloud C4 "Set exactly one of FOLDER_ID or ORGANIZATION_ID: the parent"
ok "refuses a run with no parent, before any cloud call"

# 5. Non-numeric parent ID -> refuse.
reset false
if run FOLDER_ID=folders/1234; then fail "C5 expected refusal for a non-numeric FOLDER_ID"; fi
assert_refused_before_cloud C5 "FOLDER_ID must be a numeric folder ID (got: folders/1234)."
if run FOLDER_ID= ORGANIZATION_ID=" "; then fail "C5 expected refusal for a blank ORGANIZATION_ID"; fi
assert_refused_before_cloud C5 "ORGANIZATION_ID must be a numeric organization ID"
ok "refuses a non-numeric or blank parent ID, before any cloud call"

# 6. Existing project under another parent -> refuse before any mutation: same ID
# but another parent type, then same type but another ID.
reset false
if run MOCK_PROJECT_EXISTS=1 MOCK_PARENT_TYPE=organization MOCK_PARENT_ID=1234; then
  fail "C6 expected refusal when the existing project's parent type differs"
fi
grep -qF "already exists under organization 1234, not the requested folder 1234" "$OUT" || fail "C6 type message: $(cat "$OUT")"
assert_no_mutation_after C6
not_called "billing projects link" || fail "C6 must not link billing"
if run MOCK_PROJECT_EXISTS=1 MOCK_PARENT_ID=9999; then
  fail "C6 expected refusal when the existing project's parent ID differs"
fi
grep -qF "already exists under folder 9999, not the requested folder 1234" "$OUT" || fail "C6 id message: $(cat "$OUT")"
assert_no_mutation_after C6
not_called "billing projects link" || fail "C6 must not link billing"
ok "refuses an existing project under another parent (type or ID), before any mutation"

# 7. Positive control: existing project under the requested parent.
reset false
for create in 1 0; do
  run MOCK_PROJECT_EXISTS=1 CREATE_PROJECT="$create" || fail "C7 existing project under the requested folder should proceed (CREATE_PROJECT=$create): $(cat "$OUT")"
  not_called "gcloud projects create" || fail "C7 must not re-create an existing project (CREATE_PROJECT=$create)"
  called "gcloud billing projects link" || fail "C7 should go on to link billing (CREATE_PROJECT=$create)"
done
ok "existing project under the requested folder proceeds without being re-created, whatever CREATE_PROJECT says"

# 8. BILLING_ACCOUNT_ID missing -> refuse.
reset false
if run BILLING_ACCOUNT_ID=; then fail "C8 expected refusal without BILLING_ACCOUNT_ID"; fi
assert_refused_before_cloud C8 "BILLING_ACCOUNT_ID is required."
ok "refuses a run without BILLING_ACCOUNT_ID, before any cloud call"

# 9. Billing not enabled after linking (False, or an empty read) -> refuse
# before Firebase or any bucket. The project already exists, so the link is the
# only cloud write before the refusal.
reset false
for billing in False ""; do
  if run MOCK_PROJECT_EXISTS=1 MOCK_BILLING_ENABLED="$billing"; then fail "C9 expected refusal when billingEnabled is '$billing'"; fi
  grep -qF "Billing is not enabled on proj after linking" "$OUT" || fail "C9 message: $(cat "$OUT")"
  called "gcloud billing projects link proj" || fail "C9 should have linked billing first"
  assert_no_mutation_after C9
  not_called "firebase projects:addfirebase" || fail "C9 must stop before Firebase"
done
ok "refuses when billing is not enabled after linking, before Firebase or any bucket"

# 10. Protected environment + APP_CHECK_DEBUG_TOKEN -> refuse.
reset true
if run APP_CHECK_DEBUG_TOKEN="$TOKEN"; then fail "C10 expected refusal of a debug token for a protected env"; fi
assert_refused_before_cloud C10 "Refusing APP_CHECK_DEBUG_TOKEN: 'sbx' is a protected environment"
ok "refuses APP_CHECK_DEBUG_TOKEN for a protected environment, before any cloud call"

# 11. Positive control: protected environment without a token.
reset true
run || fail "C11 protected env without a token should proceed: $(cat "$OUT")"
grep -qE '^app_check_debug_token[[:space:]]*=[[:space:]]*null$' "$TFVARS" || fail "C11 token should be null: $(cat "$TFVARS")"
ok "protected environment without a debug token proceeds (tfvars token = null)"

# 12. A tier that is not certain -> refuse, with or without a debug token:
# Terraform would refuse too, but only after the project and buckets exist.
assert_tier_refused() {  # $1 = expected reason; trailing KEY=val overrides
  local reason="$1"; shift
  if run "$@"; then fail "C12 expected refusal: $reason"; fi
  assert_refused_before_cloud C12 "its security tier is not certain."
  assert_refused_before_cloud C12 "$reason"
  if run "$@" APP_CHECK_DEBUG_TOKEN="$TOKEN"; then fail "C12 expected refusal with a token: $reason"; fi
  assert_refused_before_cloud C12 "$reason"
}
reset absent; assert_tier_refused "security tier not declared"
reset FALSE;  assert_tier_refused "found: [FALSE]"
reset false;  echo "CATVOX_ENVIRONMENT_PROTECTED = true" >> "$CFG";  assert_tier_refused "found: [false] [true]"
reset true;   echo "CATVOX_ENVIRONMENT_PROTECTED = false" >> "$CFG"; assert_tier_refused "found: [true] [false]"
reset false;  echo "CATVOX_ENVIRONMENT_PROTECTED =" >> "$CFG";       assert_tier_refused "found: [false] []"
reset true;   assert_tier_refused "is 'false' in the shell" CATVOX_ENVIRONMENT_PROTECTED=false
rm -f "$CFG"; assert_tier_refused "does not exist"
ok "refuses an environment whose tier is not certain, before any cloud call"

# 13. A mutable environment's name with a new protected project's ID -> refuse.
# It used to register the mutable environment's token on the protected project.
reset false
assert_tier_refused "CATVOX_PROJECT_ID is 'proj-protected' for this run, but 'proj'" CATVOX_PROJECT_ID=proj-protected
assert_tier_refused "CATVOX_TF_STATE_BUCKET is 'other' for this run" CATVOX_TF_STATE_BUCKET=other
assert_tier_refused "CATVOX_ENVIRONMENT is 'other' for this run" CATVOX_ENVIRONMENT=other
reset false; sed -i.bak '/^CATVOX_PROJECT_ID/d' "$CFG"; assert_tier_refused "CATVOX_PROJECT_ID is not set in"
reset false; sed -i.bak 's/^CATVOX_PROJECT_ID = .*/CATVOX_PROJECT_ID = <project-id>/' "$CFG"; assert_tier_refused "CATVOX_PROJECT_ID is not set in"
reset false; echo "CATVOX_PROJECT_ID = proj-protected" >> "$CFG"; assert_tier_refused "CATVOX_PROJECT_ID must be assigned exactly once"
ok "refuses a project, state bucket, or name that is not the one in the xcconfig"

# 13b. The same for the region. The Functions deploy, the last step, would refuse it
# only after the buckets and Terraform resources were created there. That deploy is
# usually a later run, so a run without it must refuse too.
assert_region_refused() {  # $1 = expected reason; trailing KEY=val overrides
  local reason="$1" deploy; shift
  for deploy in 0 1; do
    if run RUN_FUNCTIONS_DEPLOY="$deploy" "$@"; then fail "C13b expected refusal (deploy=$deploy): $reason"; fi
    assert_refused_before_cloud C13b "$reason"
  done
}
reset false; assert_region_refused "CATVOX_FUNCTION_REGION is 'europe-west1' for this run, but 'us-central1'" CATVOX_FUNCTION_REGION=europe-west1
reset false; sed -i.bak '/^CATVOX_FUNCTION_REGION/d' "$CFG"; assert_region_refused "CATVOX_FUNCTION_REGION is not set in"
reset false; echo "CATVOX_FUNCTION_REGION = europe-west1" >> "$CFG"; assert_region_refused "CATVOX_FUNCTION_REGION must be assigned exactly once"
reset false
run RUN_FUNCTIONS_DEPLOY=1 || fail "C13b the xcconfig's region should proceed: $(cat "$OUT")"
called "make functions-deploy CATVOX_ENVIRONMENT=sbx CATVOX_PROJECT_ID=proj" || fail "C13b should deploy: $(cat "$CALLS")"
ok "refuses a region that is not the one in the xcconfig, before any cloud call"

# 13c. A dotenv file that the deploy would refuse -> refuse before anything is created,
# but only on a run that deploys.
for file in .env .env.proj; do
  reset false
  echo 'CATVOX_PROJECT_ID=proj-protected' > "$REPO/functions/$file"
  if run RUN_FUNCTIONS_DEPLOY=1; then fail "C13c expected refusal of functions/$file"; fi
  assert_refused_before_cloud C13c "error: functions/$file exists"
  run RUN_FUNCTIONS_DEPLOY=0 || fail "C13c functions/$file should not stop a run that does not deploy: $(cat "$OUT")"
  not_called "make functions-deploy" || fail "C13c must not deploy: $(cat "$CALLS")"
  rm -f "$REPO/functions/$file"
done
# The Firebase CLI does not read another project's file.
reset false
touch "$REPO/functions/.env.proj-protected"
run RUN_FUNCTIONS_DEPLOY=1 || fail "C13c another project's file should proceed: $(cat "$OUT")"
called "make functions-deploy" || fail "C13c should deploy: $(cat "$CALLS")"
rm -f "$REPO/functions/.env.proj-protected"
ok "refuses a dotenv file that the Functions deploy would load, before any cloud call"

# 14. Protected environment whose existing tfvars already holds a token (none
# supplied) -> refuse: the Makefile would apply that file.
reset true
write_tfvars alerts@example.com "$TOKEN"
if run; then fail "C14 expected refusal of an existing tfvars token for a protected env"; fi
assert_refused_before_cloud C14 "Refusing the app_check_debug_token in ${TFVARS}: 'sbx' is a protected environment"
ok "refuses a debug token already in the tfvars file of a protected environment"

# 15. Existing tfvars + a different ALERT_EMAIL -> refuse (used to be silently ignored).
reset false
write_tfvars old-alerts@example.com null
if run; then fail "C15 expected refusal when ALERT_EMAIL differs from the tfvars file"; fi
assert_refused_before_cloud C15 "Refusing: ALERT_EMAIL does not match alert_email in the existing ${TFVARS}."
ok "refuses an ALERT_EMAIL that differs from the existing tfvars, leaving the file untouched"

# 16. Existing tfvars + a different APP_CHECK_DEBUG_TOKEN -> refuse.
reset false
write_tfvars alerts@example.com null
if run APP_CHECK_DEBUG_TOKEN="$TOKEN"; then fail "C16 expected refusal when the token differs from the tfvars file"; fi
assert_refused_before_cloud C16 "Refusing: APP_CHECK_DEBUG_TOKEN does not match app_check_debug_token"
ok "refuses an APP_CHECK_DEBUG_TOKEN that differs from the existing tfvars, leaving the file untouched"

# 17. Positive control: existing tfvars matching the supplied values is kept.
reset false
write_tfvars alerts@example.com "$TOKEN"
run APP_CHECK_DEBUG_TOKEN="$TOKEN" || fail "C17 matching values should proceed: $(cat "$OUT")"
cmp -s "$TFVARS.before" "$TFVARS" || fail "C17 tfvars changed"
grep -qF "Keeping existing ${TFVARS}" "$OUT" || fail "C17 should keep the existing tfvars"
ok "existing tfvars that matches the supplied values is kept as-is"

# 18. Positive control: existing tfvars with nothing supplied is kept.
reset false
write_tfvars old-alerts@example.com null
run ALERT_EMAIL= || fail "C18 nothing supplied should proceed: $(cat "$OUT")"
cmp -s "$TFVARS.before" "$TFVARS" || fail "C18 tfvars changed"
ok "existing tfvars is kept when no ALERT_EMAIL or token is supplied"

# 19. No tfvars + no ALERT_EMAIL -> refuse before any cloud call (this used to
# fail only after the project, billing, and buckets had been created).
reset false
if run ALERT_EMAIL=; then fail "C19 expected refusal without ALERT_EMAIL"; fi
assert_refused_before_cloud C19 "ALERT_EMAIL is required."
ok "refuses a missing ALERT_EMAIL before any cloud call"

# 20. Regression: a block-commented `null` above an active token must not hide
# that token. A protected environment used to pass preflight here, and the
# Makefile would then apply the live token. Refused before any cloud call.
reset true
write_tfvars_raw "/*
app_check_debug_token = null
*/
app_check_debug_token = \"${TOKEN}\"
alert_email = \"alerts@example.com\""
if run; then fail "C20 expected refusal of a block comment shadowing an active token"; fi
assert_refused_before_cloud C20 "is not in the plain form this script can read safely"
grep -qF "line 1: not a one-line key = value assignment" "$OUT" || fail "C20 should name the offending line: $(cat "$OUT")"
ok "a block comment hiding an active debug token is refused, not read as null"

# 21. Every other form outside the plain one is refused too: a one-line block
# comment, a repeated key, an unknown key, text after a value, an unquoted value,
# and a multi-line (heredoc) value.
reset false
for bad in \
  "/* app_check_debug_token = null */
app_check_debug_token = null
alert_email = \"alerts@example.com\"" \
  "alert_email = \"old@example.com\"
alert_email = \"alerts@example.com\"" \
  "alert_email = \"alerts@example.com\"
project_id = \"proj\"" \
  "alert_email = \"alerts@example.com\" extra" \
  "alert_email = alerts@example.com" \
  "alert_email = <<EOT
alerts@example.com
EOT"; do
  write_tfvars_raw "$bad"
  if run; then fail "C21 expected refusal for tfvars content: $bad"; fi
  assert_refused_before_cloud C21 "is not in the plain form this script can read safely"
done
ok "block comments, repeated or unknown keys, trailing text, and unquoted or multi-line values are refused"

# 22. Positive control: whole-line comments (one of them a commented-out token)
# and trailing comments are read as comments, on a protected environment.
reset true
write_tfvars_raw "# Private values for sbx.
// app_check_debug_token = \"${TOKEN}\"
app_check_debug_token = null  # none on a protected tier
alert_email = \"alerts@example.com\" // on-call"
run || fail "C22 comments should be accepted: $(cat "$OUT")"
cmp -s "$TFVARS.before" "$TFVARS" || fail "C22 tfvars changed"
ok "whole-line and trailing comments are read as comments, not as assignments"

# 23. A project lookup that fails for any reason other than gcloud's "not found
# or not visible" answer for this project stops the run before any mutation,
# even with CREATE_PROJECT=1 (the baseline), and quotes gcloud's error: expired
# credentials, invalid credentials, a permission error for this project with
# another cause, and the "not visible" answer for some other project. Each used
# to read as a missing project.
reset false
for err in expired unauthenticated disabled other-instance; do
  if run MOCK_DESCRIBE_ERROR="$err"; then fail "C23 expected refusal when the project lookup fails ($err)"; fi
  grep -qF "Could not look up GCP project proj (gcloud exited 1); stopping before any change:" "$OUT" || fail "C23 ($err) message: $(cat "$OUT")"
  grep -qF "ERROR: (gcloud.projects.describe)" "$OUT" || fail "C23 ($err) should quote gcloud's error: $(cat "$OUT")"
  assert_no_mutation_after C23
  not_called "billing projects link" || fail "C23 ($err) must not link billing"
done
ok "a project lookup that fails for another reason stops the run before any mutation, quoting gcloud's error"

# 24. An existing project that is not ACTIVE (pending deletion, or an empty state
# read) is refused before any mutation instead of being provisioned.
reset false
for state in DELETE_REQUESTED ""; do
  if run MOCK_PROJECT_EXISTS=1 MOCK_LIFECYCLE="$state"; then fail "C24 expected refusal when the project state is '$state'"; fi
  grep -qF "GCP project proj exists, but its state is ${state:-empty}, not ACTIVE." "$OUT" || fail "C24 message: $(cat "$OUT")"
  assert_no_mutation_after C24
  not_called "billing projects link" || fail "C24 must not link billing"
done
ok "an existing project that is not ACTIVE is refused before any mutation"

# 25. gcloud's "not found, or not visible" answer is inconclusive, so without
# CREATE_PROJECT=1 the run stops before any change, quoting gcloud's answer and
# naming the flag, instead of creating a project the operator did not ask for.
reset false
if run CREATE_PROJECT=0; then fail "C25 expected refusal to create a project without CREATE_PROJECT=1"; fi
grep -qF "GCP project proj was not found, or the active gcloud account cannot see it; stopping before any change." "$OUT" || fail "C25 message: $(cat "$OUT")"
grep -qF "does not have permission to access projects instance [proj] (or it may not exist)" "$OUT" || fail "C25 should quote gcloud's answer: $(cat "$OUT")"
grep -qF "re-run with CREATE_PROJECT=1 to create it under folder 1234." "$OUT" || fail "C25 should name the flag: $(cat "$OUT")"
assert_no_mutation_after C25
not_called "billing projects link" || fail "C25 must not link billing"
ok "a project gcloud cannot see is not created without CREATE_PROJECT=1, and the run stops before any mutation"

# 26. CREATE_PROJECT is required and must be 0 or 1, like the RUN_* flags:
# refused before any cloud call.
reset false
if run CREATE_PROJECT=; then fail "C26 expected refusal without CREATE_PROJECT"; fi
assert_refused_before_cloud C26 "CREATE_PROJECT is required."
if run CREATE_PROJECT=yes; then fail "C26 expected refusal for CREATE_PROJECT=yes"; fi
assert_refused_before_cloud C26 "CREATE_PROJECT must be 0 or 1."
ok "a missing or invalid CREATE_PROJECT is refused before any cloud call"

# 27. Regression: the generated tfvars is exactly in terraform fmt's layout,
# with a debug token and with null. The plan step's `terraform fmt -check
# -recursive` reads this git-ignored file too, and the old 13-space padding
# after app_check_debug_token stopped every new environment's first run there.
# The real terraform checks the file when it is on PATH. A re-run reads the
# file back and keeps it.
printf 'app_check_debug_token = "%s"\nalert_email           = "alerts@example.com"\n' "$TOKEN" > "$SANDBOX/expected-token.tfvars"
printf 'app_check_debug_token = null\nalert_email           = "alerts@example.com"\n' > "$SANDBOX/expected-null.tfvars"
for variant in token null; do
  token_arg=()
  if [[ "$variant" == "token" ]]; then token_arg=(APP_CHECK_DEBUG_TOKEN="$TOKEN"); fi
  reset false
  run ${token_arg[@]+"${token_arg[@]}"} || fail "C27 ($variant) run should succeed: $(cat "$OUT")"
  cmp -s "$SANDBOX/expected-$variant.tfvars" "$TFVARS" || fail "C27 ($variant) tfvars is not in terraform fmt's layout: $(cat "$TFVARS")"
  if command -v terraform >/dev/null 2>&1; then
    CHECKPOINT_DISABLE=1 terraform fmt -check -no-color "$TFVARS" >/dev/null 2>&1 \
      || fail "C27 ($variant) terraform fmt -check rejects the generated tfvars: $(cat "$TFVARS")"
  fi
  cp "$TFVARS" "$TFVARS.before"
  run ${token_arg[@]+"${token_arg[@]}"} || fail "C27 ($variant) re-run should succeed: $(cat "$OUT")"
  grep -qF "Keeping existing ${TFVARS}" "$OUT" || fail "C27 ($variant) re-run should keep the generated tfvars: $(cat "$OUT")"
  cmp -s "$TFVARS.before" "$TFVARS" || fail "C27 ($variant) re-run changed the tfvars"
done
if command -v terraform >/dev/null 2>&1; then
  ok "generated tfvars is in terraform fmt's layout (exact text, and terraform fmt -check) and reads back on a re-run"
else
  ok "generated tfvars is in terraform fmt's layout (exact text; terraform not on PATH, so its fmt -check was skipped) and reads back on a re-run"
fi

# 28. A file the plan step's fmt check would reject (here a hand-edited tfvars
# of another environment) is refused before any cloud call, named, with the
# fix. Only the local terraform fmt check ran, and nothing was written.
reset false
if run MOCK_TF_FMT_RC=3 MOCK_TF_FMT_OUTPUT="env/prod.tfvars"; then fail "C28 expected refusal when terraform fmt -check lists a file"; fi
grep -qF "Refusing: make terraform-plan would stop at its terraform fmt -check -recursive step." "$OUT" || fail "C28 message: $(cat "$OUT")"
grep -qxF "  env/prod.tfvars" "$OUT" || fail "C28 should name the file: $(cat "$OUT")"
grep -qF "terraform -chdir=terraform/core fmt <file>" "$OUT" || fail "C28 should give the fix: $(cat "$OUT")"
[[ "$(cat "$CALLS")" == "terraform -chdir=terraform/core fmt -check -recursive -no-color" ]] || fail "C28 only the fmt check may run: $(cat "$CALLS")"
[[ ! -e "$TFVARS" ]] || fail "C28 tfvars was written"
ok "a file terraform fmt -check rejects is named, with the fix, before any cloud call"

# 29. terraform fmt failing outright (a syntax error) is refused the same way,
# with terraform's error shown.
reset false
if run MOCK_TF_FMT_RC=2 MOCK_TF_FMT_OUTPUT="Error: Unterminated template string"; then fail "C29 expected refusal when terraform fmt fails"; fi
grep -qF "Refusing: terraform fmt -check -recursive in terraform/core failed (exit 2)" "$OUT" || fail "C29 message: $(cat "$OUT")"
grep -qxF "  Error: Unterminated template string" "$OUT" || fail "C29 should show terraform's error: $(cat "$OUT")"
[[ "$(cat "$CALLS")" == "terraform -chdir=terraform/core fmt -check -recursive -no-color" ]] || fail "C29 only the fmt check may run: $(cat "$CALLS")"
[[ ! -e "$TFVARS" ]] || fail "C29 tfvars was written"
ok "a terraform fmt error is refused before any cloud call, with the error shown"

# 30. Regression: firebase lists this project first, then ~1.4 MB more. Piped
# into `grep -q`, the listing could be cut at the match, firebase died of
# SIGPIPE, and pipefail read "not enabled". Control: a list that has only a
# longer ID starting with this one (proj-2) still adds Firebase.
reset false
run MOCK_PROJECT_EXISTS=1 MOCK_FIREBASE_PROJECT=proj MOCK_FIREBASE_FILLER=20000 || fail "C30 run should succeed: $(cat "$OUT")"
grep -qF "Firebase is already enabled for proj." "$OUT" || fail "C30 should find the project in the listing: $(cat "$OUT")"
not_called "firebase projects:addfirebase" || fail "C30 must not add Firebase to a project that has it"
reset false
run MOCK_PROJECT_EXISTS=1 MOCK_FIREBASE_PROJECT=proj-2 MOCK_FIREBASE_FILLER=3 || fail "C30 control run should succeed: $(cat "$OUT")"
called "firebase projects:addfirebase proj --non-interactive" || fail "C30 should add Firebase when only proj-2 is listed: $(cat "$CALLS")"
ok "a project listed first in a large Firebase listing is found; a longer ID is not mistaken for it"

# 31. A failed Firebase project listing stops the run before Firebase is added
# or any bucket is created, showing firebase's error. It used to read as "not
# enabled".
reset false
if run MOCK_PROJECT_EXISTS=1 MOCK_FIREBASE_LIST_ERROR="Error: Failed to authenticate, have you run firebase login?"; then
  fail "C31 expected refusal when firebase projects:list fails"
fi
grep -qF "Could not list Firebase projects" "$OUT" || fail "C31 message: $(cat "$OUT")"
grep -qF "Error: Failed to authenticate, have you run firebase login?" "$OUT" || fail "C31 should show firebase's error: $(cat "$OUT")"
assert_no_mutation_after C31
ok "a failed Firebase project listing stops the run before any mutation"

# 32. A bucket lookup that fails for any reason other than gcloud's 404 for that
# bucket stops the run before the bucket is created, quoting gcloud's error: a
# bucket this account cannot read, invalid or expired credentials, and the 404
# for another bucket. Each used to read as a missing bucket. The project and its
# Firebase already exist, so linking billing is the only change before it.
reset false
for err in forbidden unauthenticated expired other-bucket; do
  if run MOCK_PROJECT_EXISTS=1 MOCK_FIREBASE_PROJECT=proj MOCK_BUCKET_ERROR="$err"; then
    fail "C32 expected refusal when the state bucket lookup fails ($err)"
  fi
  grep -qF "Could not look up bucket gs://catvox-tf-state-proj (gcloud exited 1); stopping before creating it:" "$OUT" || fail "C32 ($err) message: $(cat "$OUT")"
  grep -qF "ERROR: (gcloud.storage.buckets.describe)" "$OUT" || fail "C32 ($err) should quote gcloud's error: $(cat "$OUT")"
  assert_no_mutation_after C32
done
# The Functions source bucket's lookup is checked the same way, after the state
# bucket (here already there).
if run MOCK_PROJECT_EXISTS=1 MOCK_FIREBASE_PROJECT=proj MOCK_EXISTING_BUCKETS=catvox-tf-state-proj \
     MOCK_BUCKET_ERROR=forbidden MOCK_BUCKET_ERROR_FOR=gcf-v2-sources-123456-us-central1; then
  fail "C32 expected refusal when the Functions source bucket lookup fails"
fi
grep -qF "Could not look up bucket gs://gcf-v2-sources-123456-us-central1 (gcloud exited 1); stopping before creating it:" "$OUT" || fail "C32 (sources bucket) message: $(cat "$OUT")"
assert_no_mutation_after C32
ok "a bucket lookup that fails for another reason stops the run before that bucket is created, quoting gcloud's error"

# 33. Positive control: buckets that already exist are kept, not created again.
reset false
run MOCK_PROJECT_EXISTS=1 MOCK_EXISTING_BUCKETS="catvox-tf-state-proj gcf-v2-sources-123456-us-central1" || fail "C33 run should succeed: $(cat "$OUT")"
grep -qF "Terraform state bucket catvox-tf-state-proj already exists." "$OUT" || fail "C33 state bucket message: $(cat "$OUT")"
grep -qF "Cloud Functions source bucket gcf-v2-sources-123456-us-central1 already exists." "$OUT" || fail "C33 sources bucket message: $(cat "$OUT")"
not_called "gcloud storage buckets create" || fail "C33 must not create an existing bucket: $(cat "$CALLS")"
not_called "gcloud storage buckets update" || fail "C33 must not update an existing bucket: $(cat "$CALLS")"
ok "buckets that already exist are kept, not created again"

echo "PASS ($pass cases)"
