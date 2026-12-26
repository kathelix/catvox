#!/usr/bin/env bash
# Behaviour test for scripts/write-environment-config.sh.
#
# Runs the real script, with the real Makefile and checks, against PATH-mocked
# `terraform`, `plutil`, and `gcloud` in a hermetic environment: `env -i` (so a
# parent `make` cannot leak CATVOX_* values) plus a self-contained PATH that holds
# only the mocks and symlinks to the few system tools the script needs. There is no
# /usr/bin or /bin on that PATH, so a CLI preinstalled on a runner can never stand
# in for a mock. It runs in a copy of the repository, because the recorded backends
# belong to the checkout, and writes into a sandbox xcconfig. Asserts: identity
# values land verbatim (slashes/colons preserved, no trailing-`%`/whitespace),
# idempotent re-runs, host-only stripping, append of an absent key, and that every
# refusal leaves the xcconfig byte-identical: anything that belongs to another
# environment or to the project this one moved away from (the xcconfig, project,
# region, recorded backend, state, or plist), an xcconfig without
# CATVOX_TF_STATE_BUCKET, an unreadable state output, a function that is not
# deployed (unless ALLOW_MISSING_HOSTS=1), and any other failed host lookup, such
# as an unknown region. The gcloud mock gives the answers gcloud 592 really prints.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; pass=$((pass + 1)); }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
BIN="$SANDBOX/bin"
SCRIPT_TMP="$SANDBOX/tmp"  # the script's TMPDIR; must be empty after every run
REPO="$SANDBOX/repo"
SCRIPT="$REPO/scripts/write-environment-config.sh"
CALLS="$SANDBOX/calls"     # every call of a mocked CLI in the last run
mkdir -p "$BIN" "$SCRIPT_TMP" "$REPO/terraform/core" "$REPO/terraform/posthog"
cp -R "$REPO_ROOT/Makefile" "$REPO_ROOT/scripts" "$REPO/"

# System tools the script, make, and the scripts under scripts/lib run, linked one
# by one so PATH stays self-contained.
for tool in bash awk cat cmp dirname grep make mkdir mktemp mv node rm tr; do
  real="$(command -v "$tool")"
  [[ "$real" == /* ]] || fail "test host lacks $tool"
  ln -s "$real" "$BIN/$tool"
done

# ── Mocked CLIs ─────────────────────────────────────────────────────────────
# terraform: echo a canned value for the output name following `-raw`, keyed by
# root (the basename of -chdir: core or posthog). Trailing whitespace is
# intentional — clean_token must strip it (the `%`/newline trap). MOCK_STATE_BUCKET
# and MOCK_POSTHOG_ENV are what a state copied from another environment says about
# itself; MOCK_NO_STATE_OUTPUT an unreadable state output. MOCK_BLANK lists outputs
# that are blank; "all" is a state with no outputs at all, for which the real one
# prints nothing and exits 0 (Terraform 1.17.3). MOCK_SWITCHED=<file> is
# an `init` for another environment during the run, right after the first read; the
# file holds the record that it leaves.
cat > "$BIN/terraform" <<'SH'
#!/usr/bin/env bash
echo "terraform $*" >> "$CALLS"
if [[ -n "${MOCK_SWITCHED:-}" ]]; then cat "$MOCK_SWITCHED" > "${1#-chdir=}/.terraform/terraform.tfstate"; fi
root=""; name=""; prev=""
for a in "$@"; do
  case "$a" in -chdir=*) root="${a##*/}" ;; esac
  [[ "$prev" == "-raw" ]] && name="$a"
  prev="$a"
done
case " ${MOCK_BLANK:-} " in
  *" all "*) exit 0 ;;
  *" ${name} "*) printf ' '; exit 0 ;;
esac
case "$root:$name" in
  core:terraform_state_bucket_name)
    [[ -n "${MOCK_NO_STATE_OUTPUT:-}" ]] && exit 1
    printf '%s\n' "${MOCK_STATE_BUCKET:-catvox-tf-state-proj}" ;;
  core:ci_service_account_email)    printf 'catvox-ci-sa@proj.iam.gserviceaccount.com  ' ;;
  core:github_actions_wif_provider) printf 'projects/123/locations/global/workloadIdentityPools/github-actions-pool/providers/github-actions-provider\n' ;;
  core:firebase_ios_app_id)         printf '1:123:ios:abc964748' ;;
  posthog:environment_name)
    [[ -n "${MOCK_NO_STATE_OUTPUT:-}" ]] && exit 1
    printf '%s\n' "${MOCK_POSTHOG_ENV:-sbx}" ;;
  posthog:project_id)               printf '402530\n' ;;
  posthog:project_api_token)        printf 'phc_testtoken123\n' ;;
  *) exit 1 ;;
esac
SH

# plutil: echo the value of KEY for `-extract KEY raw <plist>`. MOCK_PLIST_APP_ID
# is a plist for another Firebase app, or for none when it is blank.
cat > "$BIN/plutil" <<'SH'
#!/usr/bin/env bash
case "$2" in
  API_KEY)       printf 'AIzaSyTESTKEY1234567890\n' ;;
  GOOGLE_APP_ID) printf '%s\n' "${MOCK_PLIST_APP_ID-1:123:ios:abc964748}" ;;
  *) exit 1 ;;
esac
SH

# gcloud: echo the Cloud Run URI for `functions describe <name>`, or fail with
# the answer gcloud 592 really prints. MOCK_NODEPLOY lists functions that are
# not deployed ("all" = every function): a 404 naming the function. MOCK_DENIED
# fails every lookup with the 403 for a project this account cannot use, and
# MOCK_BAD_REGION with the 403 for an unknown region, which also says "not
# found". MOCK_OTHER_PROJECT_404 answers with a 404 naming another project.
# MOCK_NO_URI succeeds with no URI. Only the 404 naming this function, in this
# project and region, means "not deployed".
cat > "$BIN/gcloud" <<'SH'
#!/usr/bin/env bash
echo "gcloud $*" >> "$CALLS"
name=""; project=""; region=""; next=""
for a in "$@"; do
  case "$next" in name) name="$a" ;; project) project="$a" ;; region) region="$a" ;; esac
  next=""
  case "$a" in describe) next=name ;; --project) next=project ;; --region) next=region ;; esac
done
fail_with() { echo "ERROR: (gcloud.functions.describe) ResponseError: status=[$1], code=[], message=[$2]" >&2; exit 1; }
[[ -n "${MOCK_DENIED:-}" ]] && fail_with 403 "Permission denied on resource project ${project}."
[[ -n "${MOCK_BAD_REGION:-}" ]] && fail_with 403 "Location ${region} is not found or access is unauthorized."
[[ -n "${MOCK_OTHER_PROJECT_404:-}" ]] && fail_with 404 "Resource 'projects/other-proj/locations/${region}/functions/${name}' was not found"
case " ${MOCK_NODEPLOY:-} " in
  *" all "* | *" ${name} "*)
    fail_with 404 "Resource 'projects/${project}/locations/${region}/functions/${name}' was not found" ;;
esac
[[ -n "${MOCK_NO_URI:-}" ]] && exit 0
case "$name" in
  getSignedUploadURL) printf 'https://getsigneduploadurl-abc-uc.a.run.app\n' ;;
  analyseVideo)       printf 'https://analysevideo-abc-uc.a.run.app/\n' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$BIN/terraform" "$BIN/plutil" "$BIN/gcloud"

# Record the backend that root $1 was last initialized with, as `terraform init`
# does: bucket $2 and, unless $3 says otherwise, the root's own prefix.
backend_record() { printf '{"backend":{"type":"gcs","config":{"bucket":"%s","prefix":"%s"}}}\n' "$1" "$2"; }
initialize() {
  local prefix=catvox/state
  if [[ "$1" == posthog ]]; then prefix=posthog/state; fi
  mkdir -p "$REPO/terraform/$1/.terraform"
  backend_record "$2" "${3:-$prefix}" > "$REPO/terraform/$1/.terraform/terraform.tfstate"
}

# Build a fresh sandbox xcconfig (with placeholders) and plist for a case, with both
# Terraform roots initialized for it.
fixture() {
  CFG="$SANDBOX/$1.xcconfig"
  PLIST="$SANDBOX/$1.plist"
  cat > "$CFG" <<'EOF'
CATVOX_PROJECT_ID = proj
CATVOX_ENVIRONMENT = sbx
CATVOX_ENVIRONMENT_PROTECTED = false
CATVOX_FUNCTION_REGION = us-central1
CATVOX_TF_STATE_BUCKET = catvox-tf-state-proj
CATVOX_GCP_CI_SERVICE_ACCOUNT = replace-with-ci-sa
CATVOX_GCP_WIF_PROVIDER = replace-with-wif-provider
CATVOX_FIREBASE_APP_ID = replace-with-app-id
CATVOX_FIREBASE_API_KEY = replace-with-api-key
CATVOX_SIGNED_UPLOAD_URL_HOST = replace-with-upload-host
CATVOX_ANALYSE_VIDEO_HOST = replace-with-analyse-host
CATVOX_POSTHOG_PROJECT_ID = replace-with-posthog-project-id
CATVOX_POSTHOG_PROJECT_TOKEN = replace-with-posthog-project-token
EOF
  : > "$PLIST"  # presence is enough; plutil is mocked
  cp "$CFG" "$CFG.before"
  initialize core catvox-tf-state-proj
  initialize posthog catvox-tf-state-proj
}

run() {  # phase extra_env...
  local phase="$1"; shift
  : > "$CALLS"
  env -i PATH="$BIN" TMPDIR="$SCRIPT_TMP" CALLS="$CALLS" \
    CATVOX_ENVIRONMENT=sbx CATVOX_ENV_CONFIG="$CFG" \
    CATVOX_PROJECT_ID=proj CATVOX_FUNCTION_REGION=us-central1 \
    CATVOX_FIREBASE_PLIST_OUTPUT="$PLIST" WRITE_CONFIG_PHASE="$phase" \
    "$@" bash "$SCRIPT"
}
# The same through make, the way the docs run it, with make arguments.
run_make() {  # phase make_arguments...
  local phase="$1"; shift
  : > "$CALLS"
  env -i PATH="$BIN" TMPDIR="$SCRIPT_TMP" CALLS="$CALLS" \
    make -C "$REPO" environment-write-config "PHASE=$phase" CATVOX_ENVIRONMENT=sbx \
    "CATVOX_ENV_CONFIG=$CFG" "CATVOX_FIREBASE_PLIST_OUTPUT=$PLIST" "$@"
}
val() { grep -E "^[[:space:]]*$1[[:space:]]*=" "$CFG" | head -1 | sed -E 's/^[^=]*=[[:space:]]*//'; }

# A refused run printed the expected message (in $SANDBOX/err) and left the
# xcconfig byte-identical to the fixture, with no temp file left behind.
assert_refused_untouched() {  # case-id message-fragment
  grep -qF -- "$2" "$SANDBOX/err" || fail "$1: expected '$2' in: $(cat "$SANDBOX/err")"
  cmp -s "$CFG.before" "$CFG" || fail "$1: xcconfig changed on a refused run"
  [[ -z "$(ls -A "$SCRIPT_TMP")" ]] || fail "$1: temp files left behind: $(ls -A "$SCRIPT_TMP")"
}
# The same, before any CLI ran: not even a read of the wrong state or project.
assert_refused_unread() {  # case-id message-fragment
  assert_refused_untouched "$1" "$2"
  [[ ! -s "$CALLS" ]] || fail "$1: ran before refusing: $(cat "$CALLS")"
}
# The bucket and prefix are right, so an apply would act on whatever the misplaced
# state tracks, and overwrite the name that gave it away. Never advise one.
assert_advises_state_check() {  # case-id root
  local part
  for part in "do not apply" "terraform -chdir=terraform/$2 state list" "restore or reconcile the right state"; do
    grep -qF -- "$part" "$SANDBOX/err" || fail "$1: expected '$part' in: $(cat "$SANDBOX/err")"
  done
  if grep -q "Apply terraform/" "$SANDBOX/err"; then fail "$1 advises an apply: $(cat "$SANDBOX/err")"; fi
}

# 1. Identity phase writes all four values, clean (no trailing %/space), slashes/colons intact.
fixture id
run identity >/dev/null 2>&1 || fail "S1 identity run errored"
[[ "$(val CATVOX_GCP_CI_SERVICE_ACCOUNT)" == "catvox-ci-sa@proj.iam.gserviceaccount.com" ]] || fail "S1 ci-sa: [$(val CATVOX_GCP_CI_SERVICE_ACCOUNT)]"
[[ "$(val CATVOX_GCP_WIF_PROVIDER)" == "projects/123/locations/global/workloadIdentityPools/github-actions-pool/providers/github-actions-provider" ]] || fail "S1 wif: [$(val CATVOX_GCP_WIF_PROVIDER)]"
[[ "$(val CATVOX_FIREBASE_APP_ID)" == "1:123:ios:abc964748" ]] || fail "S1 app-id: [$(val CATVOX_FIREBASE_APP_ID)]"
[[ "$(val CATVOX_FIREBASE_API_KEY)" == "AIzaSyTESTKEY1234567890" ]] || fail "S1 api-key: [$(val CATVOX_FIREBASE_API_KEY)]"
ok "identity writes clean values (slashes/colons preserved, no %/whitespace)"

# 2. Idempotent: a second identity run produces an identical file.
cp "$CFG" "$SANDBOX/id.before"
run identity >/dev/null 2>&1 || fail "S2 second run errored"
diff -q "$SANDBOX/id.before" "$CFG" >/dev/null || fail "S2 re-run changed the file"
ok "identity re-run is a no-op (clean diff)"

# 3. Hosts phase strips scheme + path to hostname only.
fixture hosts
run hosts >/dev/null 2>&1 || fail "S3 hosts run errored"
[[ "$(val CATVOX_SIGNED_UPLOAD_URL_HOST)" == "getsigneduploadurl-abc-uc.a.run.app" ]] || fail "S3 upload host: [$(val CATVOX_SIGNED_UPLOAD_URL_HOST)]"
[[ "$(val CATVOX_ANALYSE_VIDEO_HOST)" == "analysevideo-abc-uc.a.run.app" ]] || fail "S3 analyse host: [$(val CATVOX_ANALYSE_VIDEO_HOST)]"
[[ -z "$(ls -A "$SCRIPT_TMP")" ]] || fail "S3 temp files left behind"
ok "hosts phase stores hostname only (scheme + path stripped)"

# 4. Hosts strict by default: one function not deployed -> fail, and the
# deployed one's host is not written either (both resolve before any write).
fixture nodeploy
if run hosts MOCK_NODEPLOY=analyseVideo >/dev/null 2>"$SANDBOX/err"; then
  fail "S4 expected failure when a function is not deployed"
fi
assert_refused_untouched S4 "analyseVideo is not deployed in proj (us-central1), so CATVOX_ANALYSE_VIDEO_HOST cannot be filled."
grep -qF "ALLOW_MISSING_HOSTS=1" "$SANDBOX/err" || fail "S4 should name the ALLOW_MISSING_HOSTS escape hatch"
ok "hosts phase fails when a function is not deployed, writing neither host"

# 5. ALLOW_MISSING_HOSTS=1: a not-deployed function is skipped with a warning,
# the deployed one is still written, exit 0.
fixture allowmissing
run hosts MOCK_NODEPLOY=analyseVideo ALLOW_MISSING_HOSTS=1 >/dev/null 2>"$SANDBOX/err5" || fail "S5 should succeed with ALLOW_MISSING_HOSTS=1"
[[ "$(val CATVOX_SIGNED_UPLOAD_URL_HOST)" == "getsigneduploadurl-abc-uc.a.run.app" ]] || fail "S5 deployed host should be written"
[[ "$(val CATVOX_ANALYSE_VIDEO_HOST)" == "replace-with-analyse-host" ]] || fail "S5 skipped host should be untouched"
grep -qF "skipped:   CATVOX_ANALYSE_VIDEO_HOST (analyseVideo not deployed yet" "$SANDBOX/err5" || fail "S5 expected a skip warning"
[[ -z "$(ls -A "$SCRIPT_TMP")" ]] || fail "S5 temp files left behind"
ok "ALLOW_MISSING_HOSTS=1 skips a not-deployed function and writes the rest"

# 6. A lookup that fails for any other reason (here a permission error) is never
# treated as not-deployed, even with ALLOW_MISSING_HOSTS=1.
fixture denied
if run hosts MOCK_DENIED=1 ALLOW_MISSING_HOSTS=1 >/dev/null 2>"$SANDBOX/err"; then
  fail "S6 expected failure on a permission error"
fi
assert_refused_untouched S6 "Permission denied on resource project proj."
grep -qF "No backend host values were written" "$SANDBOX/err" || fail "S6 should report that nothing was written"
ok "a permission error fails the hosts phase even with ALLOW_MISSING_HOSTS=1"

# 7. A function that exists but reports no service URI is a failed deploy, not
# a missing one: fail even with ALLOW_MISSING_HOSTS=1.
fixture nouri
if run hosts MOCK_NO_URI=1 ALLOW_MISSING_HOSTS=1 >/dev/null 2>"$SANDBOX/err"; then
  fail "S7 expected failure when describe returns no URI"
fi
assert_refused_untouched S7 "getSignedUploadURL exists but reports no service URI"
ok "a function with no service URI fails the hosts phase even with ALLOW_MISSING_HOSTS=1"

# 8. ALLOW_MISSING_HOSTS accepts only 0 or 1.
fixture badflag
if run hosts ALLOW_MISSING_HOSTS=true >/dev/null 2>"$SANDBOX/err"; then
  fail "S8 expected failure for ALLOW_MISSING_HOSTS=true"
fi
assert_refused_untouched S8 "ALLOW_MISSING_HOSTS must be 0 or 1 (got: true)"
ok "ALLOW_MISSING_HOSTS rejects values other than 0 or 1"

# 9. Absent key is appended (then idempotent on re-run).
fixture append
grep -v '^CATVOX_FIREBASE_API_KEY' "$SANDBOX/append.xcconfig" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
run identity >/dev/null 2>&1 || fail "S9 run errored"
[[ "$(val CATVOX_FIREBASE_API_KEY)" == "AIzaSyTESTKEY1234567890" ]] || fail "S9 absent key not appended"
cp "$CFG" "$SANDBOX/append.before"
run identity >/dev/null 2>&1 || fail "S9 second run errored"
diff -q "$SANDBOX/append.before" "$CFG" >/dev/null || fail "S9 re-run after append changed the file"
ok "absent key is appended, then idempotent"

# 10. Missing xcconfig fails fast.
CFG="$SANDBOX/does-not-exist.xcconfig"
if run identity >/dev/null 2>"$SANDBOX/err"; then
  fail "S10 expected failure on missing xcconfig"
fi
grep -qF "environment config not found: $CFG" "$SANDBOX/err" || fail "S10 message: $(cat "$SANDBOX/err")"
ok "missing xcconfig fails fast"

# 11. PostHog phase writes project id + public ingestion token from terraform/posthog outputs.
fixture posthog
run posthog >/dev/null 2>&1 || fail "S11 posthog run errored"
[[ "$(val CATVOX_POSTHOG_PROJECT_ID)" == "402530" ]] || fail "S11 project id: [$(val CATVOX_POSTHOG_PROJECT_ID)]"
[[ "$(val CATVOX_POSTHOG_PROJECT_TOKEN)" == "phc_testtoken123" ]] || fail "S11 project token: [$(val CATVOX_POSTHOG_PROJECT_TOKEN)]"
ok "posthog phase writes project id and public project token"

# 12. This environment's bucket holds a state that names another one's (copied or
# migrated there) -> refuse, until the right state is back.
fixture foreigncore
if run identity MOCK_STATE_BUCKET=catvox-tf-state-other >/dev/null 2>"$SANDBOX/err"; then
  fail "S12 expected refusal when terraform/core belongs to another environment"
fi
assert_refused_untouched S12 "the terraform/core state names state bucket 'catvox-tf-state-other', but sbx uses 'catvox-tf-state-proj'"
assert_advises_state_check S12 core
run identity >/dev/null 2>"$SANDBOX/err" || fail "S12 still refused with the right state: $(cat "$SANDBOX/err")"
[[ "$(val CATVOX_FIREBASE_APP_ID)" == "1:123:ios:abc964748" ]] || fail "S12 app id: [$(val CATVOX_FIREBASE_APP_ID)]"
# With the other bucket exported (as during a project move, before the xcconfig
# is updated), the refusal names both.
fixture foreignexport
initialize core catvox-tf-state-other
if run identity MOCK_STATE_BUCKET=catvox-tf-state-other CATVOX_TF_STATE_BUCKET=catvox-tf-state-other >/dev/null 2>"$SANDBOX/err"; then
  fail "S12 expected refusal with a conflicting CATVOX_TF_STATE_BUCKET export"
fi
assert_refused_unread S12 "CATVOX_TF_STATE_BUCKET is 'catvox-tf-state-other' for this run, but 'catvox-tf-state-proj' in ${CFG}"
ok "identity refuses a terraform/core state that names another environment's bucket"

# 13. The xcconfig names no state bucket -> refuse (nothing to check against).
fixture nobucketkey
grep -v '^CATVOX_TF_STATE_BUCKET' "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
cp "$CFG" "$CFG.before"
if run identity >/dev/null 2>"$SANDBOX/err"; then
  fail "S13 expected refusal when the xcconfig has no CATVOX_TF_STATE_BUCKET"
fi
assert_refused_unread S13 "CATVOX_TF_STATE_BUCKET is not set in ${CFG}"
ok "identity refuses when the xcconfig names no state bucket"

# 14. The output that names the environment cannot be read, or is blank (nothing
# applied yet, or a state without the output, which can be anyone's) -> refuse, and
# say to look at what the state tracks before any apply: resources are imported before
# the first one. A blank name used to read as another environment's, so a first-time
# operator was told to restore a state.
for phase in identity posthog; do
  if [[ "$phase" == identity ]]; then root=core; name=terraform_state_bucket_name; else root=posthog; name=environment_name; fi
  for state in MOCK_NO_STATE_OUTPUT=1 MOCK_BLANK=all "MOCK_BLANK=$name"; do
    fixture "nostateoutput-$phase"
    if run "$phase" "$state" >/dev/null 2>"$SANDBOX/err"; then
      fail "S14 $phase, $state: expected refusal when the state does not name its environment"
    fi
    assert_refused_untouched "S14 $phase, $state" "Could not confirm terraform/${root} is initialised for sbx."
    [[ "$(<"$SANDBOX/err")" == *"Do not apply yet"*"terraform -chdir=terraform/${root} state list"*"Stop if one is not"*"If all are, apply terraform/${root}."*"apply terraform/${root} if it was never applied for sbx"* ]] ||
      fail "S14 $phase, $state: the check must come before any apply: $(cat "$SANDBOX/err")"
    if grep -q "misplaced" "$SANDBOX/err"; then fail "S14 $phase, $state: calls the state misplaced: $(cat "$SANDBOX/err")"; fi
  done
done
# The state names this environment, but a value to write is blank -> never written.
for blank in identity:ci_service_account_email posthog:project_api_token; do
  fixture blankvalue
  if run "${blank%%:*}" "MOCK_BLANK=${blank#*:}" >/dev/null 2>"$SANDBOX/err"; then fail "S14 expected refusal of a blank ${blank#*:}"; fi
  assert_refused_untouched S14 "Terraform output '${blank#*:}'"
done
ok "a state without its own name, or with a blank value, is refused with the right advice"

# 15. This environment's PostHog state names another one -> refuse, until the right
# state is back.
fixture foreignposthog
if run posthog MOCK_POSTHOG_ENV=other >/dev/null 2>"$SANDBOX/err"; then
  fail "S15 expected refusal when terraform/posthog belongs to another environment"
fi
assert_refused_untouched S15 "the terraform/posthog state names the 'other' environment, not sbx."
assert_advises_state_check S15 posthog
run posthog >/dev/null 2>"$SANDBOX/err" || fail "S15 still refused with the right state: $(cat "$SANDBOX/err")"
[[ "$(val CATVOX_POSTHOG_PROJECT_ID)" == "402530" ]] || fail "S15 project id: [$(val CATVOX_POSTHOG_PROJECT_ID)]"
ok "posthog refuses a terraform/posthog state that names another environment"

# 16. PHASE=all checks every backend before writing anything: a PostHog backend
# mismatch leaves even the identity keys untouched.
fixture allforeign
if run all MOCK_POSTHOG_ENV=other >/dev/null 2>"$SANDBOX/err"; then
  fail "S16 expected refusal for PHASE=all with a foreign PostHog backend"
fi
assert_refused_untouched S16 "the terraform/posthog state names the 'other' environment"
ok "PHASE=all checks every backend before writing any value"

# 17. Regression: an unknown region gets a 403 that also says "not found"
# ("Location <region> is not found or access is unauthorized."). It used to read
# as "not deployed": the run blamed the deploy, and with ALLOW_MISSING_HOSTS=1
# it skipped both hosts and exited 0. It now fails, quoting gcloud.
fixture badregion
sed -i.bak 's/^CATVOX_FUNCTION_REGION = .*/CATVOX_FUNCTION_REGION = us-nowhere1/' "$CFG"
cp "$CFG" "$CFG.before"
if run hosts CATVOX_FUNCTION_REGION=us-nowhere1 MOCK_BAD_REGION=1 ALLOW_MISSING_HOSTS=1 >/dev/null 2>"$SANDBOX/err"; then
  fail "S17 expected failure on an unknown region"
fi
assert_refused_untouched S17 "Location us-nowhere1 is not found or access is unauthorized."
grep -qF "could not read getSignedUploadURL (gcloud functions describe exited 1)" "$SANDBOX/err" || fail "S17 should report a failed lookup: $(cat "$SANDBOX/err")"
grep -qF "skipped:" "$SANDBOX/err" && fail "S17 must not skip a host: $(cat "$SANDBOX/err")"
ok "an unknown region's 403 fails the hosts phase even with ALLOW_MISSING_HOSTS=1"

# 18. Only a 404 naming this function in this project and region means "not
# deployed": a 404 naming another project fails the lookup.
fixture otherproject
if run hosts MOCK_OTHER_PROJECT_404=1 ALLOW_MISSING_HOSTS=1 >/dev/null 2>"$SANDBOX/err"; then
  fail "S18 expected failure on a 404 for another project"
fi
assert_refused_untouched S18 "Resource 'projects/other-proj/locations/us-central1/functions/getSignedUploadURL' was not found"
grep -qF "skipped:" "$SANDBOX/err" && fail "S18 must not skip a host: $(cat "$SANDBOX/err")"
ok "a 404 naming another project fails the hosts phase even with ALLOW_MISSING_HOSTS=1"

# 19. The backend changes hands after the check at the start (PHASE=all then
# looks up the hosts, which takes a while). Every value read belongs to the other
# environment, so nothing may be written.
for phase in identity posthog; do
  fixture "switched-$phase"
  if [[ "$phase" == identity ]]; then prefix=catvox/state; else prefix=posthog/state; fi
  backend_record catvox-tf-state-other "$prefix" > "$SANDBOX/switched"
  if run "$phase" MOCK_SWITCHED="$SANDBOX/switched" >/dev/null 2>"$SANDBOX/err"; then
    fail "S19 $phase expected refusal when the backend changes during the run"
  fi
  assert_refused_untouched "S19 $phase" "Terraform is initialized against state bucket 'catvox-tf-state-other'"
  [[ "$(wc -l < "$CALLS")" -gt 1 ]] || fail "S19 $phase stopped at the first check, so this proves nothing"
done
ok "values read after the backend changed hands are never written"

# 20. The environment keeps its name and moves to a new project, as a rebuild does.
# The xcconfig names the new bucket, but the roots are still initialized for the old
# one, whose PostHog state gives the right environment name. That used to write the
# old PostHog project back. The old state must not even be read.
fixture moved
sed -i.bak -e 's/^CATVOX_PROJECT_ID = .*/CATVOX_PROJECT_ID = proj-2/' \
  -e 's/^CATVOX_TF_STATE_BUCKET = .*/CATVOX_TF_STATE_BUCKET = catvox-tf-state-proj-2/' "$CFG"
cp "$CFG" "$CFG.before"
for phase in identity posthog all; do
  if run "$phase" CATVOX_PROJECT_ID=proj-2 >/dev/null 2>"$SANDBOX/err"; then
    fail "S20 $phase expected refusal of the old project's state"
  fi
  assert_refused_unread "S20 $phase" "Terraform is initialized against state bucket 'catvox-tf-state-proj',"
  if run_make "$phase" >/dev/null 2>"$SANDBOX/err"; then
    fail "S20 $phase expected refusal of the old project's state through make"
  fi
  assert_refused_unread "S20 $phase, make" "Terraform is initialized against state bucket 'catvox-tf-state-proj',"
done
# One root moved is not enough for a run that reads both.
initialize core catvox-tf-state-proj-2
if run all CATVOX_PROJECT_ID=proj-2 MOCK_STATE_BUCKET=catvox-tf-state-proj-2 >/dev/null 2>"$SANDBOX/err"; then
  fail "S20 expected refusal while terraform/posthog is still on the old bucket"
fi
assert_refused_untouched S20 "Run 'make posthog-terraform-init CATVOX_ENVIRONMENT=sbx'"
# The init that the message asks for is all it takes.
initialize posthog catvox-tf-state-proj-2
run_make posthog >/dev/null 2>"$SANDBOX/err" || fail "S20 still refused after the right init: $(cat "$SANDBOX/err")"
[[ "$(val CATVOX_POSTHOG_PROJECT_ID)" == "402530" ]] || fail "S20 project id: [$(val CATVOX_POSTHOG_PROJECT_ID)]"
[[ "$(val CATVOX_POSTHOG_PROJECT_TOKEN)" == "phc_testtoken123" ]] || fail "S20 token: [$(val CATVOX_POSTHOG_PROJECT_TOKEN)]"
run all CATVOX_PROJECT_ID=proj-2 MOCK_STATE_BUCKET=catvox-tf-state-proj-2 >/dev/null 2>"$SANDBOX/err" \
  || fail "S20 PHASE=all still refused after both inits: $(cat "$SANDBOX/err")"
[[ "$(val CATVOX_FIREBASE_APP_ID)" == "1:123:ios:abc964748" ]] || fail "S20 app id: [$(val CATVOX_FIREBASE_APP_ID)]"
ok "a renewed environment never gets its old project's Terraform values back"

# 21. The bucket is right, but the root is initialized for the other root's state in
# it, as one shared TF_DATA_DIR does -> refuse.
for phase in identity posthog; do
  fixture "otherroot-$phase"
  if [[ "$phase" == identity ]]; then initialize core catvox-tf-state-proj posthog/state; prefix=posthog/state
  else initialize posthog catvox-tf-state-proj catvox/state; prefix=catvox/state; fi
  if run "$phase" >/dev/null 2>"$SANDBOX/err"; then fail "S21 $phase expected refusal of the other root's state"; fi
  assert_refused_unread "S21 $phase" "prefix '${prefix}'"
done
ok "a root initialized for the other root's state is refused"

# 22. CATVOX_ENV_CONFIG names another environment's file -> refuse in every phase.
# It used to get this environment's PostHog values and hosts.
for phase in identity hosts posthog all; do
  fixture "otherfile-$phase"
  sed -i.bak 's/^CATVOX_ENVIRONMENT = .*/CATVOX_ENVIRONMENT = other/' "$CFG"
  cp "$CFG" "$CFG.before"
  if run "$phase" >/dev/null 2>"$SANDBOX/err"; then fail "S22 $phase expected refusal of another environment's file"; fi
  assert_refused_unread "S22 $phase" "CATVOX_ENVIRONMENT is 'sbx' for this run, but 'other' in ${CFG}"
done
ok "another environment's xcconfig is never written"

# 23. The hosts are looked up in the project and region of this run, and both can
# come from the shell or the make command line -> refuse any but the xcconfig's.
for phase in hosts all; do
  fixture "otherplace-$phase"
  if run "$phase" CATVOX_PROJECT_ID=other-proj >/dev/null 2>"$SANDBOX/err"; then fail "S23 $phase expected refusal of another project"; fi
  assert_refused_unread "S23 $phase" "CATVOX_PROJECT_ID is 'other-proj' for this run, but 'proj' in ${CFG}"
  if run_make "$phase" CATVOX_PROJECT_ID=other-proj >/dev/null 2>"$SANDBOX/err"; then fail "S23 $phase expected refusal of another project through make"; fi
  assert_refused_unread "S23 $phase, make" "CATVOX_PROJECT_ID is 'other-proj' for this run, but 'proj' in ${CFG}"
  if run "$phase" CATVOX_FUNCTION_REGION=europe-west1 >/dev/null 2>"$SANDBOX/err"; then fail "S23 $phase expected refusal of another region"; fi
  assert_refused_untouched "S23 $phase" "CATVOX_FUNCTION_REGION is 'europe-west1' for this run, but 'us-central1' in ${CFG}"
  if grep -q '^gcloud' "$CALLS"; then fail "S23 $phase looked the hosts up in another region"; fi
  # Assigned twice, Make reads the first region and the smoke validator the last.
  echo "CATVOX_FUNCTION_REGION = us-west1" >> "$CFG"; cp "$CFG" "$CFG.before"
  for region in us-central1 us-west1; do
    if run "$phase" "CATVOX_FUNCTION_REGION=$region" >/dev/null 2>"$SANDBOX/err"; then fail "S23 $phase expected refusal of two regions, with $region"; fi
    assert_refused_untouched "S23 $phase" "CATVOX_FUNCTION_REGION must be assigned exactly once in ${CFG}, found: [us-central1] [us-west1]"
    if grep -q '^gcloud' "$CALLS"; then fail "S23 $phase looked the hosts up in $region, one of two"; fi
  done
done
fixture ownplace
run_make hosts >/dev/null 2>"$SANDBOX/err" || fail "S23 own project refused through make: $(cat "$SANDBOX/err")"
[[ "$(val CATVOX_ANALYSE_VIDEO_HOST)" == "analysevideo-abc-uc.a.run.app" ]] || fail "S23 analyse host: [$(val CATVOX_ANALYSE_VIDEO_HOST)]"
sed -i.bak '/^CATVOX_FUNCTION_REGION/d' "$CFG"; cp "$CFG" "$CFG.before"
if run hosts CATVOX_FUNCTION_REGION= >/dev/null 2>"$SANDBOX/err"; then fail "S23 expected refusal without a region"; fi
assert_refused_unread S23 "CATVOX_FUNCTION_REGION is not set in ${CFG}"
ok "hosts come only from the project and region the xcconfig names"

# 24. The committed plist is still the old project's, or not a plist at all. Its API
# key used to land next to the new app ID.
for app_id in 1:999:ios:old ""; do
  fixture oldplist
  if run identity MOCK_PLIST_APP_ID="$app_id" >/dev/null 2>"$SANDBOX/err"; then fail "S24 expected refusal of a plist for app '${app_id}'"; fi
  assert_refused_untouched S24 "is for Firebase app '${app_id}', but sbx's is '1:123:ios:abc964748'"
  grep -qF "make terraform-output-firebase-plist CATVOX_ENVIRONMENT=sbx" "$SANDBOX/err" || fail "S24 should name the export"
done
ok "the API key is taken only from the plist of the app in the state"

# 25. A direct run without a project ID proves nothing about the file -> refuse.
fixture noproject
if run hosts CATVOX_PROJECT_ID= >/dev/null 2>"$SANDBOX/err"; then fail "S25 expected refusal without CATVOX_PROJECT_ID"; fi
assert_refused_unread S25 "CATVOX_PROJECT_ID is required"
ok "a run without a project ID is refused"

# 26. The xcconfig assigns a key twice, or under a condition -> refuse before anything
# is written. Only the first line used to be updated, and make reads the first while
# the smoke validator reads the last. The keys come from the script itself, so a new
# one that is not checked fails here.
keys="$(grep -oE 'set_xcconfig_value CATVOX_[A-Z_]+' "$SCRIPT" | sort -u)"
[[ "$(wc -l <<<"$keys")" -ge 8 ]] || fail "S26 found too few keys in the script: ${keys}"
while read -r _ key; do
  case "$key" in *_HOST) phase=hosts ;; *_POSTHOG_*) phase=posthog ;; *) phase=identity ;; esac
  for line in "$key = old-value" "${key}[config=Release] = old-value" $'\f'"$key = old-value"; do
    fixture duplicate
    echo "$line" >> "$CFG"; cp "$CFG" "$CFG.before"
    for p in "$phase" all; do
      if run "$p" >/dev/null 2>"$SANDBOX/err"; then fail "S26 $p expected refusal of a second line: $line"; fi
      assert_refused_untouched "S26 $p" "${key} must be assigned once at most, on a plain 'KEY = value' line, in ${CFG}"
    done
  done
done <<<"$keys"
# One line, but conditional: the plain line added next to it would be a second one.
fixture conditional
sed -i.bak 's/^CATVOX_ANALYSE_VIDEO_HOST = /CATVOX_ANALYSE_VIDEO_HOST[config=Release] = /' "$CFG"; cp "$CFG" "$CFG.before"
if run hosts >/dev/null 2>"$SANDBOX/err"; then fail "S26 expected refusal of a conditional key"; fi
assert_refused_untouched S26 "CATVOX_ANALYSE_VIDEO_HOST must be assigned once at most, on a plain"
# One line, but behind a vertical tab, which Xcode skips and make does not: the same.
fixture verticaltab
sed -i.bak $'s/^CATVOX_ANALYSE_VIDEO_HOST = /\v&/' "$CFG"; cp "$CFG" "$CFG.before"
if run hosts >/dev/null 2>"$SANDBOX/err"; then fail "S26 expected refusal of a key behind a vertical tab"; fi
assert_refused_untouched S26 "CATVOX_ANALYSE_VIDEO_HOST must be assigned once at most, on a plain"
# Xcode starts a new line at a carriage return, U+2028, and U+2029; make and this script
# do not. So a second host used to get through, also behind another value or a comment.
for break in $'\r' $'\342\200\250' $'\342\200\251'; do
  for before in "" "OTHER = 1" "// note"; do
    for p in hosts all; do
      fixture xcodebreak
      echo "${before}${break}CATVOX_ANALYSE_VIDEO_HOST = old.example" >> "$CFG"; cp "$CFG" "$CFG.before"
      if run "$p" >/dev/null 2>"$SANDBOX/err"; then fail "S26 $p expected refusal of a line break after '$before'"; fi
      assert_refused_unread "S26 $p" "${CFG} has a line break that only Xcode sees in line 14 "
    done
  done
done
# Windows line ends are fine: every reader drops a carriage return at the end of a line.
fixture crlf
awk '{ printf "%s\r\n", $0 }' "$CFG.before" > "$CFG"
run all >/dev/null 2>"$SANDBOX/err" || fail "S26 refused Windows line ends: $(cat "$SANDBOX/err")"
[[ "$(val CATVOX_ANALYSE_VIDEO_HOST)" == "analysevideo-abc-uc.a.run.app" ]] || fail "S26 CRLF analyse host: [$(val CATVOX_ANALYSE_VIDEO_HOST)]"
[[ "$(grep -c . "$CFG")" == "$(grep -c . "$CFG.before")" ]] || fail "S26 CRLF: a key was added instead of updated: $(cat "$CFG")"
# Another phase's key is not this run's concern, and a comment or a reference in
# another key's value is no assignment.
fixture otherduplicate
printf '%s\n' "CATVOX_POSTHOG_PROJECT_ID = old-value" "// CATVOX_ANALYSE_VIDEO_HOST = old-value" \
  "OTHER = \$(CATVOX_ANALYSE_VIDEO_HOST)" "CATVOX_ANALYSE_VIDEO_HOST_NOTE = x" >> "$CFG"
run hosts >/dev/null 2>"$SANDBOX/err" || fail "S26 refused a duplicate that hosts does not write: $(cat "$SANDBOX/err")"
[[ "$(val CATVOX_ANALYSE_VIDEO_HOST)" == "analysevideo-abc-uc.a.run.app" ]] || fail "S26 analyse host: [$(val CATVOX_ANALYSE_VIDEO_HOST)]"
ok "a key that make and Xcode would read differently is refused before anything is written"

echo "PASS ($pass cases)"
