#!/usr/bin/env bash
# Behaviour test for scripts/environment-doctor.sh.
#
# Runs the real script against a PATH-mocked `gcloud` (hermetic env via `env -i`).
# The mock answers each check from MOCK_* variables. Asserts the all-good run
# passes, each FAIL condition exits non-zero with an actionable message, and the
# Artifact Registry check is WARN-only (does not fail the run). The real node
# parses the source bucket's IAM policy, and every run gets a private TMPDIR
# that must be empty when it ends.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/environment-doctor.sh"

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; pass=$((pass + 1)); }
exec 3>&2  # the test's own stderr, for failures raised while a run's output is redirected

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/bin" "$SANDBOX/tmp"
TMPROOT="$SANDBOX/tmp"

# The doctor parses the bucket IAM policy with node, a core prerequisite.
real_node="$(command -v node)"
[[ "$real_node" == /* ]] || fail "test host lacks node"
ln -s "$real_node" "$SANDBOX/bin/node"

cat > "$SANDBOX/bin/gcloud" <<'SH'
#!/usr/bin/env bash
args="$*"
# MOCK_MORE_LINES names a file of unrelated lines to print after a list answer.
more() { [[ -z "${MOCK_MORE_LINES:-}" ]] || cat "$MOCK_MORE_LINES"; }
# Order matters: more-specific patterns first. The MOCK_* defaults below use the
# ${VAR-default} (unset-only) form so a case can override one to "" to force a
# FAIL while every other check stays green.
case "$args" in
  *"billing projects describe"*) printf '%s\n' "${MOCK_BILLING:-True}";;
  *projectNumber*) printf '%s\n' "${MOCK_PROJECT_NUMBER-123456}";;
  *"services list"*) printf '%s\n' "${MOCK_APIS:-}"; more;;
  *"providers describe"*attributeMapping*) printf '%s\n' "${MOCK_WIF_MAP-assertion.environment}";;
  *"providers describe"*)
     printf '%s\n' "${MOCK_WIF_COND:-assertion.repository == 'kathelix/catvox' && assertion.environment == 'sbx'}"; more;;
  *"workload-identity-pools describe"*) printf '%s\n' "${MOCK_WIF_STATE:-ACTIVE}";;
  *"service-accounts get-iam-policy"*catvox-ci-sa*)
     printf '%s\n' "${MOCK_WIF_BINDING-principalSet://iam.googleapis.com/projects/123456/locations/global/workloadIdentityPools/github-actions-pool/attribute.environment/sbx}"; more;;
  *"service-accounts get-iam-policy"*catvox-backend-sa*)
     printf '%s\n' "${MOCK_BACKEND_SAU-serviceAccount:123456-compute@developer.gserviceaccount.com}"; more;;
  *"buckets get-iam-policy"*)
     # As in gcloud 592.0.0, this command takes no list flags: --filter is an
     # argument error (exit 2). The message is gcloud's own.
     for arg in "$@"; do
       case "$arg" in
         --filter*)
           printf '%s\n' "ERROR: (gcloud.storage.buckets.get-iam-policy) unrecognized arguments: ${arg} (did you mean '--flatten'?) " "" \
             "To search the help text of gcloud commands, run:" "  gcloud help -- SEARCH_TERMS" >&2
           exit 2;;
       esac
     done
     if [[ -n "${MOCK_SRC_IAM_ERROR:-}" ]]; then printf '%s\n' "$MOCK_SRC_IAM_ERROR" >&2; exit 1; fi
     if [[ -n "${MOCK_SRC_IAM_STDERR:-}" ]]; then printf '%s\n' "$MOCK_SRC_IAM_STDERR" >&2; fi
     # MOCK_SRC_IAM_JSON replaces the policy; the default grants the compute SA.
     if [[ -n "${MOCK_SRC_IAM_JSON+set}" ]]; then
       printf '%s\n' "$MOCK_SRC_IAM_JSON"
     else
       cat <<'JSON'
{
  "bindings": [
    {
      "members": [
        "projectEditor:proj",
        "projectOwner:proj"
      ],
      "role": "roles/storage.legacyBucketOwner"
    },
    {
      "members": [
        "projectViewer:proj"
      ],
      "role": "roles/storage.legacyBucketReader"
    },
    {
      "members": [
        "serviceAccount:123456-compute@developer.gserviceaccount.com"
      ],
      "role": "roles/storage.objectAdmin"
    }
  ],
  "etag": "CAM="
}
JSON
     fi;;
  *"get-iam-policy"*"-compute@developer"*) printf '%s\n' "${MOCK_COMPUTE_ROLES-roles/artifactregistry.writer
roles/logging.logWriter}"; more;;
  *"get-iam-policy"*) printf '%s\n' "${MOCK_ROLES:-}"; more;;
  *"artifacts repositories describe"*)
     # As on a deployed project: gcf-artifacts holds the Functions build images
     # and carries the cleanup policy (MOCK_NO_ARTIFACT removes it,
     # MOCK_ARTIFACT_POLICY replaces the policy). The Terraform-managed
     # catvox-functions exists but receives no images and has no policy. Any
     # other repository is missing (the doctor reads only the exit status).
     repo="$4"
     case "$repo" in
       gcf-artifacts)
         [[ -n "${MOCK_NO_ARTIFACT:-}" ]] && exit 1
         policy="${MOCK_ARTIFACT_POLICY-firebase-functions-cleanup}";;
       catvox-functions) policy="";;
       *) exit 1;;
     esac
     case "$args" in
       *cleanupPolicies*) [[ -n "$policy" ]] && printf '%s\n' "$policy";;
       *) printf 'projects/proj/locations/us-central1/repositories/%s\n' "$repo";;
     esac
     exit 0;;
  *"buckets describe"*gcf-v2-sources*) [[ -n "${MOCK_NO_SRCBUCKET:-}" ]] && exit 1; exit 0;;
  *"buckets describe"*) [[ -n "${MOCK_NO_BUCKET:-}" ]] && exit 1; exit 0;;
  *) exit 1;;
esac
SH
chmod +x "$SANDBOX/bin/gcloud"

PATH_HERMETIC="$SANDBOX/bin:/usr/bin:/bin"

# Full "everything present" fixtures — keep in sync with the script's arrays.
ALL_APIS="aiplatform.googleapis.com
cloudfunctions.googleapis.com
cloudbuild.googleapis.com
run.googleapis.com
eventarc.googleapis.com
pubsub.googleapis.com
firestore.googleapis.com
storage.googleapis.com
secretmanager.googleapis.com
firebase.googleapis.com
firebaseextensions.googleapis.com
firebaseappcheck.googleapis.com
iam.googleapis.com
iamcredentials.googleapis.com
sts.googleapis.com
artifactregistry.googleapis.com
cloudbilling.googleapis.com
compute.googleapis.com
monitoring.googleapis.com
clouderrorreporting.googleapis.com"
ALL_ROLES="roles/editor
roles/resourcemanager.projectIamAdmin
roles/iam.serviceAccountAdmin
roles/secretmanager.secretAccessor
roles/cloudfunctions.admin"

run() {  # trailing KEY=val overrides win over the all-good defaults
  local rc=0
  env -i PATH="$PATH_HERMETIC" TMPDIR="$TMPROOT" \
    CATVOX_ENVIRONMENT=sbx CATVOX_PROJECT_ID=proj CATVOX_FUNCTION_REGION=us-central1 \
    CATVOX_GCP_CI_SERVICE_ACCOUNT=catvox-ci-sa@proj.iam.gserviceaccount.com \
    CATVOX_GCP_WIF_PROVIDER="projects/123/locations/global/workloadIdentityPools/github-actions-pool/providers/github-actions-provider" \
    CATVOX_TF_STATE_BUCKET=catvox-tf-state-proj \
    MOCK_APIS="$ALL_APIS" MOCK_ROLES="$ALL_ROLES" \
    "$@" bash "$SCRIPT" || rc=$?
  # The doctor's temporary file for gcloud's stderr must not outlive the run.
  if [[ -n "$(ls -A "$TMPROOT")" ]]; then
    echo "FAIL: temporary files left behind: $(ls -A "$TMPROOT")" >&3
    exit 1
  fi
  return "$rc"
}

SRC_PASS="PASS: compute SA has storage.objectAdmin on gcf-v2-sources-123456-us-central1"
SRC_LACKS="compute SA lacks storage.objectAdmin on gcf-v2-sources-123456-us-central1"

# 1. All good -> exit 0, reports passed, with no warning at all. The source
# bucket grant is read from the policy JSON: the old --filter call, which
# gcloud 592 rejects, always warned here.
run >"$SANDBOX/out1" 2>&1 || fail "S1 all-good run should pass: $(cat "$SANDBOX/out1")"
grep -q "environment-doctor passed." "$SANDBOX/out1" || fail "S1 missing pass line"
grep -qF "$SRC_PASS" "$SANDBOX/out1" || fail "S1 source bucket grant should PASS: $(cat "$SANDBOX/out1")"
# The cleanup policy is read from gcf-artifacts, where the builds push and the
# deploy sets it; the old check read catvox-functions, which never has one.
grep -qF "PASS: gcf-artifacts has a cleanup policy" "$SANDBOX/out1" || fail "S1 gcf-artifacts cleanup policy should PASS: $(cat "$SANDBOX/out1")"
grep -qF "Summary for sbx: 0 problem(s), 0 warning(s)." "$SANDBOX/out1" || fail "S1 expected no warnings: $(cat "$SANDBOX/out1")"
ok "all-good environment passes"

# 2. Missing cloudfunctions.admin -> fail, names the role.
ROLES_NO_CF="roles/editor
roles/resourcemanager.projectIamAdmin
roles/iam.serviceAccountAdmin
roles/secretmanager.secretAccessor"
if run MOCK_ROLES="$ROLES_NO_CF" >"$SANDBOX/out2" 2>&1; then fail "S2 expected failure"; fi
grep -q "roles/cloudfunctions.admin" "$SANDBOX/out2" || fail "S2 should name the missing role"
ok "missing cloudfunctions.admin fails with the role named"

# 3. WIF provider scoped to only one of this environment and this repo -> fail.
for cond in "assertion.repository == 'kathelix/catvox'" "assertion.environment == 'sbx'"; do
  if run MOCK_WIF_COND="$cond" >"$SANDBOX/out3" 2>&1; then fail "S3 expected failure for $cond"; fi
  grep -q "not scoped to environment" "$SANDBOX/out3" || fail "S3 should report scoping failure for $cond"
done
ok "WIF provider not scoped to both the environment and the repo fails"

# 4. WIF pool soft-deleted -> fail with undelete hint.
if run MOCK_WIF_STATE=DELETED >"$SANDBOX/out4" 2>&1; then fail "S4 expected failure"; fi
grep -q "soft-deleted" "$SANDBOX/out4" || fail "S4 should report soft-delete"
ok "soft-deleted WIF pool fails"

# 5. A disabled API -> fail.
APIS_MISSING="$(printf '%s\n' "$ALL_APIS" | grep -v '^run.googleapis.com$')"
if run MOCK_APIS="$APIS_MISSING" >"$SANDBOX/out5" 2>&1; then fail "S5 expected failure"; fi
grep -q "disabled APIs" "$SANDBOX/out5" || fail "S5 should report disabled APIs"
ok "a disabled API fails"

# 6. gcf-artifacts absent (before the first deploy) -> WARN only, run still passes.
run MOCK_NO_ARTIFACT=1 >"$SANDBOX/out6" 2>&1 || fail "S6 artifact-absent should not fail the run"
grep -qF "WARN: gcf-artifacts not present yet — the first Functions deploy creates it" "$SANDBOX/out6" || fail "S6 expected artifact WARN: $(cat "$SANDBOX/out6")"
ok "absent artifact repo is WARN-only"

# 7. Billing not linked -> fail.
if run MOCK_BILLING=False >"$SANDBOX/out7" 2>&1; then fail "S7 expected failure"; fi
grep -q "billing is not linked" "$SANDBOX/out7" || fail "S7 should report billing"
ok "unlinked billing fails"

# 8. State bucket unreachable -> fail.
if run MOCK_NO_BUCKET=1 >"$SANDBOX/out8" 2>&1; then fail "S8 expected failure"; fi
grep -q "state bucket" "$SANDBOX/out8" || fail "S8 should report bucket"
ok "unreachable state bucket fails"

# 9. Missing WIF impersonation binding (the #101 break) -> fail (G1).
if run MOCK_WIF_BINDING= >"$SANDBOX/out9" 2>&1; then fail "S9 expected failure"; fi
grep -q "roles/iam.workloadIdentityUser" "$SANDBOX/out9" || fail "S9 should name the impersonation binding"
ok "missing WIF impersonation binding fails"

# 10. WIF provider attribute_mapping drops attribute.environment -> fail (G2).
if run MOCK_WIF_MAP= >"$SANDBOX/out10" 2>&1; then fail "S10 expected failure"; fi
grep -q "attribute_mapping" "$SANDBOX/out10" || fail "S10 should report the mapping gap"
ok "missing attribute.environment mapping fails"

# 11. Compute SA missing a Gen2-build role -> fail, names it (G3).
if run MOCK_COMPUTE_ROLES=roles/logging.logWriter >"$SANDBOX/out11" 2>&1; then fail "S11 expected failure"; fi
grep -q "roles/artifactregistry.writer" "$SANDBOX/out11" || fail "S11 should name the missing compute-SA role"
ok "compute SA missing artifactregistry.writer fails"

# 12. Compute SA cannot actAs the backend SA -> fail (G3).
if run MOCK_BACKEND_SAU= >"$SANDBOX/out12" 2>&1; then fail "S12 expected failure"; fi
grep -q "serviceAccountUser" "$SANDBOX/out12" || fail "S12 should report the actAs gap"
ok "compute SA missing actAs on backend SA fails"

# 13. gcf-v2-sources objectAdmin missing -> WARN only, run still passes (G3):
# objectAdmin held by another member while the compute SA holds another role,
# then a policy with no bindings at all.
for policy in \
  '{"bindings":[{"members":["serviceAccount:other@proj.iam.gserviceaccount.com"],"role":"roles/storage.objectAdmin"},{"members":["serviceAccount:123456-compute@developer.gserviceaccount.com"],"role":"roles/storage.objectViewer"}],"etag":"CAM="}' \
  '{"etag":"CAE="}'; do
  run MOCK_SRC_IAM_JSON="$policy" >"$SANDBOX/out13" 2>&1 || fail "S13 source-bucket IAM should be WARN-only: $(cat "$SANDBOX/out13")"
  grep -qF "WARN: $SRC_LACKS" "$SANDBOX/out13" || fail "S13 expected a missing-grant WARN for $policy: $(cat "$SANDBOX/out13")"
  grep -qF "unverified" "$SANDBOX/out13" && fail "S13 a readable policy must not be reported as unverified: $(cat "$SANDBOX/out13")"
done
ok "missing gcf-sources objectAdmin is WARN-only"

# 14. Project number unresolved -> compute-SA checks skipped (WARN), run passes.
run MOCK_PROJECT_NUMBER= >"$SANDBOX/out14" 2>&1 || fail "S14 should degrade gracefully: $(cat "$SANDBOX/out14")"
grep -q "skipped compute-SA" "$SANDBOX/out14" || fail "S14 expected compute-SA skip WARN"
ok "unresolved project number skips compute-SA checks (WARN)"

# 15. The source bucket's IAM policy cannot be read -> its own WARN, quoting
# gcloud's error, never "lacks"; the run still passes (WARN-only check). The
# 403 text is illustrative: the doctor quotes the first line, it never parses it.
denied="ERROR: (gcloud.storage.buckets.get-iam-policy) HTTPError 403: ci@example.com does not have storage.buckets.getIamPolicy access to the Google Cloud Storage bucket. Permission 'storage.buckets.getIamPolicy' denied on resource (or it may not exist)."
run MOCK_SRC_IAM_ERROR="$denied" >"$SANDBOX/out15" 2>&1 || fail "S15 a failed policy read should be WARN-only: $(cat "$SANDBOX/out15")"
grep -qF "WARN: could not read the IAM policy of gcf-v2-sources-123456-us-central1 (gcloud exited 1: ${denied})" "$SANDBOX/out15" \
  || fail "S15 expected a read-error WARN quoting gcloud: $(cat "$SANDBOX/out15")"
grep -qF "$SRC_LACKS" "$SANDBOX/out15" && fail "S15 a failed read must not be reported as a missing grant: $(cat "$SANDBOX/out15")"
ok "an unreadable source-bucket policy is reported as a read error, not a missing grant"

# 16. gcloud succeeds but its output is not an IAM policy (not JSON, empty, or
# the wrong shape) -> a parse WARN, never "lacks"; the run still passes.
for output in 'not json' '' '[]' 'null' '{"bindings":"roles/storage.objectAdmin"}'; do
  run MOCK_SRC_IAM_JSON="$output" >"$SANDBOX/out16" 2>&1 || fail "S16 an unparseable policy should be WARN-only ('$output'): $(cat "$SANDBOX/out16")"
  grep -qF "WARN: could not parse the IAM policy gcloud returned for gcf-v2-sources-123456-us-central1" "$SANDBOX/out16" \
    || fail "S16 expected a parse WARN for '$output': $(cat "$SANDBOX/out16")"
  grep -qF "$SRC_LACKS" "$SANDBOX/out16" && fail "S16 an unparseable policy must not be reported as a missing grant ('$output'): $(cat "$SANDBOX/out16")"
done
ok "an unparseable source-bucket policy is reported as such, not as a missing grant"

# 17. Positive control: a gcloud warning on stderr does not spoil the policy
# JSON on stdout (the two are captured apart).
run MOCK_SRC_IAM_STDERR="WARNING: Python 3.9 is no longer supported by the Google Cloud CLI." >"$SANDBOX/out17" 2>&1 \
  || fail "S17 run should pass: $(cat "$SANDBOX/out17")"
grep -qF "$SRC_PASS" "$SANDBOX/out17" || fail "S17 source bucket grant should PASS despite a stderr warning: $(cat "$SANDBOX/out17")"
ok "a gcloud stderr warning does not affect the policy read"

# 18. node missing -> refused up front, like a missing gcloud. The PATH holds
# only bash and the gcloud mock (no /usr/bin or /bin, where a runner may keep a
# node of its own); the doctor stops before it needs anything else.
mkdir -p "$SANDBOX/bin-no-node"
real_bash="$(command -v bash)"
[[ "$real_bash" == /* ]] || fail "test host lacks bash"
ln -s "$real_bash" "$SANDBOX/bin-no-node/bash"
ln -s "$SANDBOX/bin/gcloud" "$SANDBOX/bin-no-node/gcloud"
if run PATH="$SANDBOX/bin-no-node" >"$SANDBOX/out18" 2>&1; then fail "S18 expected failure without node: $(cat "$SANDBOX/out18")"; fi
grep -qF "Missing required tool: node" "$SANDBOX/out18" || fail "S18 should name node: $(cat "$SANDBOX/out18")"
ok "missing node is refused up front"

# 19. gcf-artifacts exists without a cleanup policy, as a brand-new project's
# first deploy leaves it -> WARN only, with the command that sets the policy.
run MOCK_ARTIFACT_POLICY= >"$SANDBOX/out19" 2>&1 || fail "S19 a missing cleanup policy should be WARN-only: $(cat "$SANDBOX/out19")"
grep -qF "WARN: gcf-artifacts has no cleanup policy — set it with: firebase functions:artifacts:setpolicy --project proj --location us-central1 --days 7 --non-interactive --force" "$SANDBOX/out19" \
  || fail "S19 expected a missing-policy WARN with the setpolicy command: $(cat "$SANDBOX/out19")"
ok "gcf-artifacts without a cleanup policy is WARN-only and names the fix"

# 20. Regression: every item is present and listed first, then ~1 MB more. The old
# `printf "$list" | grep -q` stopped reading at the match, printf died of
# SIGPIPE, and pipefail turned the hit into a miss: the doctor reported enabled
# APIs, granted roles and the WIF scoping as missing. A short list lost the same
# race now and then; more than any pipe buffer holds loses it every time.
awk 'BEGIN { for (i = 0; i < 20000; i++) printf "unrelated-line-%d-that-matches-none-of-the-checks\n", i }' > "$SANDBOX/more-lines"
run MOCK_MORE_LINES="$SANDBOX/more-lines" >"$SANDBOX/out20" 2>&1 || fail "S20 items listed first in a long answer should be found: $(cat "$SANDBOX/out20")"
grep -qF "Summary for sbx: 0 problem(s), 0 warning(s)." "$SANDBOX/out20" || fail "S20 expected no warnings: $(cat "$SANDBOX/out20")"
ok "items listed first in a long answer are found (no SIGPIPE false miss)"

echo "PASS ($pass cases)"
