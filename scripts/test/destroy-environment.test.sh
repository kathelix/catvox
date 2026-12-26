#!/usr/bin/env bash
# Behaviour test for scripts/destroy-environment.sh.
#
# Runs the real script against PATH-mocked `gcloud`, `gh`, and `make` (hermetic
# env via `env -i`). The gcloud mock is stateful: it records bucket deletions so
# the script's delete-then-verify-absence step behaves like the real API. Asserts
# the safety gate, the load-bearing order (state bucket deleted only AFTER
# terraform destroy), and — per the PR #118 review — that genuine failures abort
# loudly instead of being masked as a clean teardown. The gcloud mock's storage
# answers are the ones gcloud 592 really prints.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/destroy-environment.sh"

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; pass=$((pass + 1)); }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/bin"
DLOG="$SANDBOX/log"
DELETED="$SANDBOX/deleted"

cat > "$SANDBOX/bin/gcloud" <<'SH'
#!/usr/bin/env bash
gsurl=""
for a in "$@"; do case "$a" in gs://*) gsurl="$a";; esac; done
bkt="${gsurl#gs://}"; bkt="${bkt%%/*}"
args="$*"
# MOCK_WARNING is a line to print before an error, and MOCK_MORE_LINES names a
# file of lines to print after one.
warning() { [[ -z "${MOCK_WARNING:-}" ]] || echo "$MOCK_WARNING" >&2; }
more() { [[ -z "${MOCK_MORE_LINES:-}" ]] || cat "$MOCK_MORE_LINES" >&2; }
case "$args" in
  "projects describe proj --format=value(projectNumber)")
    # MOCK_PROJECT_ERROR: the lookup fails with this text
    [[ -n "${MOCK_PROJECT_ERROR:-}" ]] && { echo "ERROR: (gcloud.projects.describe) $MOCK_PROJECT_ERROR" >&2; exit 1; }
    printf '%s\n' "${MOCK_PROJECT_NUMBER-123456}";;
  *"projects describe"*)  # another project or field would give another bucket name
    echo "gcloud mock: unexpected call: $args" >&2; exit 1;;
  *"storage ls"*)  # PostHog state existence probe (3-way, like real gcloud)
    [[ -n "${MOCK_POSTHOG_STATE:-}" ]] && { echo "${gsurl%/**}/default.tfstate"; exit 0; }
    warning
    [[ -n "${MOCK_NO_STATE_BUCKET:-}" ]] && { echo "ERROR: (gcloud.storage.ls) gs://$bkt not found: 404." >&2; more; exit 1; }
    [[ -n "${MOCK_POSTHOG_LS_FAIL:-}" ]] && { echo "ERROR: (gcloud.storage.ls) [ci@example.com] does not have permission to access b instance [$bkt] (or it may not exist): ci@example.com does not have storage.objects.list access to the Google Cloud Storage bucket. Permission 'storage.objects.list' denied on resource '//storage.googleapis.com/projects/_/buckets/$bkt' (or it may not exist). This command is authenticated as ci@example.com which is the active account specified by the [core/account] property." >&2; more; exit 1; }
    echo "ERROR: (gcloud.storage.ls) One or more URLs matched no objects." >&2; more; exit 1;;
  *"storage buckets describe"*)
    # MOCK_DESCRIBE_ERROR: the 403 for a bucket this account cannot read, for
    # the bucket MOCK_DESCRIBE_ERROR_FOR names (every bucket when empty).
    # MOCK_DESCRIBE_404_OTHER: the missing-bucket 404, but naming another bucket.
    # MOCK_NO_BUCKETS: every bucket but the state bucket is missing.
    if [[ -n "${MOCK_DESCRIBE_ERROR:-}" && ( -z "${MOCK_DESCRIBE_ERROR_FOR:-}" || "${MOCK_DESCRIBE_ERROR_FOR}" == "$bkt" ) ]]; then
      echo "ERROR: (gcloud.storage.buckets.describe) [ci@example.com] does not have permission to access b instance [$bkt] (or it may not exist): ci@example.com does not have storage.buckets.get access to the Google Cloud Storage bucket. Permission 'storage.buckets.get' denied on resource '//storage.googleapis.com/projects/_/buckets/$bkt' (or it may not exist). This command is authenticated as ci@example.com which is the active account specified by the [core/account] property." >&2
      exit 1
    fi
    [[ -n "${MOCK_DESCRIBE_404_OTHER:-}" ]] && { echo "ERROR: (gcloud.storage.buckets.describe) gs://other-bucket not found: 404." >&2; exit 1; }
    [[ -n "${MOCK_NO_BUCKETS:-}" && "$bkt" != catvox-tf-state-proj ]] && { echo "ERROR: (gcloud.storage.buckets.describe) gs://$bkt not found: 404." >&2; exit 1; }
    [[ -f "$DELETED" ]] && grep -qxF "$bkt" "$DELETED" && { echo "ERROR: (gcloud.storage.buckets.describe) gs://$bkt not found: 404." >&2; exit 1; }
    exit 0;;
  *"storage buckets delete"*)
    echo "delbucket:${gsurl}" >> "$DLOG"
    [[ -z "${MOCK_BUCKET_DELETE_FAILS:-}" ]] && echo "$bkt" >> "$DELETED"   # records only on "success"
    exit 0;;
  *"storage rm"*)
    av=""; case "$args" in *--all-versions*) av=" --all-versions";; esac
    echo "rm:${gsurl}${av}" >> "$DLOG"; exit 0;;
  *) exit 0;;
esac
SH

cat > "$SANDBOX/bin/make" <<'SH'
#!/usr/bin/env bash
echo "make:$1" >> "$DLOG"
[[ "$1" == "posthog-terraform-destroy" && -n "${MOCK_POSTHOG_FAIL:-}" ]] && exit 1
exit 0
SH

cat > "$SANDBOX/bin/gh" <<'SH'
#!/usr/bin/env bash
# As in gh 2.106.1, a failed request prints the response body to stdout, without a
# newline, and "gh: <message> (HTTP <status>)" to stderr.
request_failed() {  # $1 = message, $2 = status
  [[ -z "${MOCK_WARNING:-}" ]] || echo "$MOCK_WARNING" >&2
  printf '{"message":"%s","documentation_url":"https://docs.github.com/rest","status":"%s"}' "$1" "$2"
  echo "gh: $1 (HTTP $2)" >&2
  [[ -z "${MOCK_MORE_LINES:-}" ]] || cat "$MOCK_MORE_LINES" >&2
  exit 1
}
# Only kathelix/catvox exists. For any other repository both calls get the 404 that
# a missing environment gets. MOCK_LIST_ERROR: the listing fails with this text.
case "$*" in
  "api repos/kathelix/catvox/environments")
    [[ -n "${MOCK_LIST_ERROR:-}" ]] && { echo "$MOCK_LIST_ERROR" >&2; exit 1; }
    printf '{"total_count":0,"environments":[]}'; exit 0;;
  "api --method DELETE repos/kathelix/catvox/environments/sbx") ;;
  "api repos/"*"/environments" | "api --method DELETE repos/"*"/environments/sbx") request_failed "Not Found" 404;;
  *) echo "gh mock: unexpected call: $*" >&2; exit 1;;
esac
# The switches below are for the DELETE.
# MOCK_GH_ERROR: no response at all, only this text on stderr (nothing if empty).
if [[ -n "${MOCK_GH_ERROR+set}" ]]; then
  [[ -z "$MOCK_GH_ERROR" ]] || printf '%s\n' "$MOCK_GH_ERROR" >&2
  exit 1
fi
[[ -n "${MOCK_GH_403:-}" ]] && request_failed Forbidden 403
[[ -n "${MOCK_GH_404:-}" ]] && request_failed "Not Found" 404
echo "gh-delenv" >> "$DLOG"
exit 0
SH
chmod +x "$SANDBOX/bin/gcloud" "$SANDBOX/bin/make" "$SANDBOX/bin/gh"

PATH_HERMETIC="$SANDBOX/bin:/usr/bin:/bin"

# A PATH variant WITHOUT gh, to exercise the required-tool check. It must be
# self-contained (NO /usr/bin or /bin): CI runners ship a real `gh` on the system
# PATH, so leaving those in would defeat the "gh absent" case (it passed locally
# only because Homebrew's gh isn't under /usr/bin). Symlink just the coreutils the
# script reaches before the gh check.
mkdir -p "$SANDBOX/nogh"
cp "$SANDBOX/bin/gcloud" "$SANDBOX/bin/make" "$SANDBOX/nogh/"
for t in bash dirname grep; do ln -s "$(command -v "$t")" "$SANDBOX/nogh/$t"; done
PATH_NOGH="$SANDBOX/nogh"

# The xcconfig the script reads: tier_config takes one tier assignment per argument,
# and region_config one region assignment per argument, for a mutable environment.
CFG="$SANDBOX/sbx.xcconfig"
base_config() {
  printf '%s\n' "CATVOX_ENVIRONMENT = sbx" "CATVOX_PROJECT_ID = proj" "CATVOX_TF_STATE_BUCKET = catvox-tf-state-proj" > "$CFG"
}
tier_config() {
  local value
  base_config
  echo "CATVOX_FUNCTION_REGION = us-central1" >> "$CFG"
  for value in "$@"; do echo "CATVOX_ENVIRONMENT_PROTECTED = $value" >> "$CFG"; done
}
region_config() {
  local value
  base_config
  echo "CATVOX_ENVIRONMENT_PROTECTED = false" >> "$CFG"
  for value in "$@"; do echo "CATVOX_FUNCTION_REGION = $value" >> "$CFG"; done
}
tier_config false

run() {  # trailing KEY=val overrides
  : > "$DLOG"; : > "$DELETED"
  env -i PATH="$PATH_HERMETIC" DLOG="$DLOG" DELETED="$DELETED" \
    CATVOX_ENVIRONMENT=sbx CATVOX_PROJECT_ID=proj CATVOX_FUNCTION_REGION=us-central1 \
    CATVOX_TF_STATE_BUCKET=catvox-tf-state-proj CATVOX_ENV_CONFIG="$CFG" \
    "$@" bash "$SCRIPT"
}
line_of() { grep -nF "$1" "$DLOG" | head -1 | cut -d: -f1; }

# 1. No CONFIRM -> refuse before any destructive call.
if run >"$SANDBOX/o1" 2>&1; then fail "S1 expected refusal without CONFIRM"; fi
grep -q "make:terraform-destroy" "$DLOG" && fail "S1 must not destroy without CONFIRM"
ok "refuses without CONFIRM=destroy (nothing destroyed)"

# 2. Protected + CONFIRM but no ALLOW_PROTECTED_DESTROY -> refuse.
tier_config true
if run CONFIRM=destroy >"$SANDBOX/o2" 2>&1; then fail "S2 expected refusal"; fi
grep -q "make:terraform-destroy" "$DLOG" && fail "S2 must not destroy a protected env without ack"
grep -q "PROTECTED environment" "$SANDBOX/o2" || fail "S2 should explain the protected gate"
ok "refuses protected env without ALLOW_PROTECTED_DESTROY"

# 3. Protected + CONFIRM + mismatched ack -> refuse.
if run CONFIRM=destroy ALLOW_PROTECTED_DESTROY=prod >/dev/null 2>&1; then
  fail "S3 expected refusal when ALLOW_PROTECTED_DESTROY != environment"
fi
grep -q "make:terraform-destroy" "$DLOG" && fail "S3 must not destroy with a mismatched ack"
ok "refuses protected env when ack does not match the env name"

# 4. Mutable + CONFIRM (no PostHog state) -> proceeds in order; PostHog skipped.
tier_config false
run CONFIRM=destroy >"$SANDBOX/o4" 2>&1 || fail "S4 mutable destroy should succeed: $(cat "$SANDBOX/o4")"
grep -q "make:terraform-destroy" "$DLOG" || fail "S4 should run terraform destroy"
grep -q "make:posthog-terraform-destroy" "$DLOG" && fail "S4 should skip PostHog when no state"
grep -q "gh-delenv" "$DLOG" || fail "S4 should delete the GitHub Environment"
grep -F "rm:gs://catvox-tf-state-proj/** --all-versions" "$DLOG" >/dev/null || fail "S4 versioned state bucket must be emptied with --all-versions"
raw=$(line_of "rm:gs://catvox-raw-videos-proj"); td=$(line_of "make:terraform-destroy")
gcf=$(line_of "delbucket:gs://gcf-v2-sources-123456-us-central1"); st=$(line_of "delbucket:gs://catvox-tf-state-proj"); gx=$(line_of "gh-delenv")
[ -n "$raw" ] && [ -n "$td" ] && [ "$raw" -lt "$td" ] || fail "S4 raw-videos emptied before terraform destroy (raw=$raw td=$td)"
[ -n "$st" ] && [ "$td" -lt "$st" ] || fail "S4 state bucket deleted AFTER terraform destroy (td=$td st=$st)"
[ -n "$gcf" ] && [ "$gcf" -lt "$st" ] || fail "S4 state bucket deleted after sources bucket (gcf=$gcf st=$st)"
[ -n "$gx" ] && [ "$gx" -lt "$st" ] || fail "S4 GitHub Environment deleted BEFORE the state bucket (gh=$gx st=$st)"
ok "mutable destroy: empty raw -> tf destroy -> ... -> gh env -> state bucket last; PostHog skipped"

# 5. Protected + CONFIRM + matching ack -> proceeds.
tier_config true
run CONFIRM=destroy ALLOW_PROTECTED_DESTROY=sbx >"$SANDBOX/o5" 2>&1 \
  || fail "S5 protected destroy with matching ack should succeed: $(cat "$SANDBOX/o5")"
tier_config false
grep -q "make:terraform-destroy" "$DLOG" || fail "S5 should run terraform destroy"
ok "protected env destroys with a matching ALLOW_PROTECTED_DESTROY"

# 6. Absent videos and sources buckets -> tolerated: terraform destroy still runs,
# only the state bucket is deleted, exit 0. (A missing state bucket: case 19.)
run CONFIRM=destroy MOCK_NO_BUCKETS=1 >"$SANDBOX/o6" 2>&1 || fail "S6 should tolerate absent buckets: $(cat "$SANDBOX/o6")"
grep -q "make:terraform-destroy" "$DLOG" || fail "S6 should still run terraform destroy"
grep "delbucket:" "$DLOG" | grep -vxF "delbucket:gs://catvox-tf-state-proj" && fail "S6 should not delete buckets that are absent"
grep -qxF "delbucket:gs://catvox-tf-state-proj" "$DLOG" || fail "S6 should delete the state bucket"
ok "absent buckets are skipped (idempotent re-run safe)"

# 7. [P1 fix] PostHog state present + destroy FAILS -> abort BEFORE the state bucket.
if run CONFIRM=destroy MOCK_POSTHOG_STATE=1 MOCK_POSTHOG_FAIL=1 >"$SANDBOX/o7" 2>&1; then
  fail "S7 expected abort when PostHog destroy fails with state present"
fi
grep -q "make:posthog-terraform-destroy" "$DLOG" || fail "S7 should have attempted PostHog destroy"
grep -q "delbucket:gs://catvox-tf-state-proj" "$DLOG" && fail "S7 must NOT delete the state bucket after a PostHog destroy failure"
ok "PostHog destroy failure (state present) aborts before deleting the state bucket"

# 8. PostHog state present + destroy OK -> PostHog destroyed, teardown completes.
run CONFIRM=destroy MOCK_POSTHOG_STATE=1 >"$SANDBOX/o8" 2>&1 || fail "S8 should succeed: $(cat "$SANDBOX/o8")"
grep -q "make:posthog-terraform-destroy" "$DLOG" || fail "S8 should destroy PostHog when state exists"
grep -q "delbucket:gs://catvox-tf-state-proj" "$DLOG" || fail "S8 should reach state-bucket deletion"
ok "PostHog state present + clean destroy completes the teardown"

# 9. [P2 fix] Bucket delete that does not take effect -> abort (verify-absence).
if run CONFIRM=destroy MOCK_BUCKET_DELETE_FAILS=1 >"$SANDBOX/o9" 2>&1; then
  fail "S9 expected abort when a bucket survives deletion"
fi
grep -q "still present" "$SANDBOX/o9" || fail "S9 should report the surviving bucket"
ok "a bucket that survives deletion aborts loudly (not masked)"

# 10. [P2 fix] gh DELETE 404 -> tolerated (already gone), run succeeds. The listing
# answers, so the 404 is not about a repository that does not exist (case 21).
run CONFIRM=destroy MOCK_GH_404=1 >"$SANDBOX/o10" 2>&1 || fail "S10 should tolerate a 404: $(cat "$SANDBOX/o10")"
grep -q "not present or already deleted" "$SANDBOX/o10" || fail "S10 should report the env as already gone"
grep -qxF "delbucket:gs://catvox-tf-state-proj" "$DLOG" || fail "S10 should reach state-bucket deletion"
ok "gh Environment 404 is tolerated"

# 10b. Regression: as 10, but a warning precedes both "absent" answers (the PostHog
# probe's and gh's) and ~1 MB more follows them. The old `printf "$out" | grep -q` stopped reading at
# the match, printf died of SIGPIPE, and pipefail turned the hit into a miss: the
# teardown aborted halfway, after terraform destroy, over something already gone.
awk 'BEGIN { for (i = 0; i < 20000; i++) printf "unrelated-line-%d-that-matches-none-of-the-checks\n", i }' > "$SANDBOX/more-lines"
run CONFIRM=destroy MOCK_GH_404=1 MOCK_WARNING="WARNING: optional configuration file not found" \
    MOCK_MORE_LINES="$SANDBOX/more-lines" >"$SANDBOX/o10b" 2>&1 \
  || fail "S10b should read both long answers as absent: $(grep -v '^unrelated-line' "$SANDBOX/o10b")"
grep -qF "no PostHog state under" "$SANDBOX/o10b" || fail "S10b should skip PostHog: $(grep -v '^unrelated-line' "$SANDBOX/o10b")"
grep -qF "not present or already deleted" "$SANDBOX/o10b" || fail "S10b should report the env as already gone: $(grep -v '^unrelated-line' "$SANDBOX/o10b")"
grep -qF "delbucket:gs://catvox-tf-state-proj" "$DLOG" || fail "S10b should reach state-bucket deletion"
ok "an absent answer followed by a lot of output is still read as absent (no SIGPIPE abort)"

# 11. [P2 fix] gh DELETE 403 -> abort (do not report success).
if run CONFIRM=destroy MOCK_GH_403=1 >"$SANDBOX/o11" 2>&1; then
  fail "S11 expected abort on a non-404 gh failure"
fi
grep -q "could not delete the" "$SANDBOX/o11" || fail "S11 should surface the gh error"
grep -q "delbucket:gs://catvox-tf-state-proj" "$DLOG" && fail "S11 must NOT delete the state bucket after a gh failure (re-run must stay possible)"
ok "gh Environment 403 aborts before the state bucket is deleted (re-run stays possible)"

# 12. [round-2 P2] PostHog state probe fails (transient/auth) -> abort, do NOT skip.
if run CONFIRM=destroy MOCK_POSTHOG_LS_FAIL=1 >"$SANDBOX/o12" 2>&1; then
  fail "S12 expected abort when the PostHog state probe fails"
fi
grep -q "probe failed" "$SANDBOX/o12" || fail "S12 should report a failed probe"
grep -q "delbucket:gs://catvox-tf-state-proj" "$DLOG" && fail "S12 must NOT delete the state bucket on a failed probe"
ok "indeterminate PostHog state probe aborts before deleting the state bucket"

# 13. [round-2 P2] gh not installed -> required-tool check fails fast.
if env -i PATH="$PATH_NOGH" DLOG="$DLOG" DELETED="$DELETED" \
   CATVOX_ENVIRONMENT=sbx CATVOX_PROJECT_ID=proj CATVOX_FUNCTION_REGION=us-central1 \
   CATVOX_TF_STATE_BUCKET=catvox-tf-state-proj CONFIRM=destroy \
   bash "$SCRIPT" >"$SANDBOX/o13" 2>&1; then
  fail "S13 expected failure when gh is not installed"
fi
grep -q "Missing required tool: gh" "$SANDBOX/o13" || fail "S13 should require gh"
ok "gh is required up front (no silent skip of the GitHub Environment)"

# 14. [round-3 P2] An indeterminate bucket describe (not not-found) -> abort,
# rather than treating it as "absent" and skipping cleanup / masking a delete.
if run CONFIRM=destroy MOCK_DESCRIBE_ERROR=1 >"$SANDBOX/o14" 2>&1; then
  fail "S14 expected abort on an indeterminate bucket describe"
fi
grep -q "could not determine the status" "$SANDBOX/o14" || fail "S14 should report indeterminate status"
grep -q "make:terraform-destroy" "$DLOG" && fail "S14 must abort at step 1, before terraform destroy"
ok "indeterminate bucket describe aborts (not treated as absent)"

# 15. Regression: the Functions sources bucket's name holds the project number.
# When that number contains 404, a permission error naming the bucket used to
# read as "absent" (the old match took any "404"), so the teardown skipped the
# bucket and went on to delete the GitHub Environment and the state bucket. Only
# gcloud's 404 naming the bucket means absent: it now aborts at step 4.
if run CONFIRM=destroy MOCK_PROJECT_NUMBER=123404567890 MOCK_DESCRIBE_ERROR=1 \
     MOCK_DESCRIBE_ERROR_FOR=gcf-v2-sources-123404567890-us-central1 >"$SANDBOX/o15" 2>&1; then
  fail "S15 expected abort on a permission error for a bucket whose name contains 404"
fi
grep -qF "could not determine the status of gs://gcf-v2-sources-123404567890-us-central1" "$SANDBOX/o15" || fail "S15 should report indeterminate status: $(cat "$SANDBOX/o15")"
grep -q "gh-delenv" "$DLOG" && fail "S15 must abort before deleting the GitHub Environment"
grep -q "delbucket:" "$DLOG" && fail "S15 must not delete any bucket: $(cat "$DLOG")"
ok "a permission error for a bucket whose name contains 404 aborts (not read as absent)"

# 16. Only the 404 naming this bucket means absent: a 404 naming another bucket
# aborts at step 1, before terraform destroy.
if run CONFIRM=destroy MOCK_DESCRIBE_404_OTHER=1 >"$SANDBOX/o16" 2>&1; then
  fail "S16 expected abort on a 404 for another bucket"
fi
grep -qF "could not determine the status of catvox-raw-videos-proj" "$SANDBOX/o16" || fail "S16 should report indeterminate status: $(cat "$SANDBOX/o16")"
grep -q "make:terraform-destroy" "$DLOG" && fail "S16 must abort at step 1, before terraform destroy"
ok "a 404 naming another bucket aborts (not read as absent)"

# 17. A tier that is not certain -> refuse before anything is touched. Reading it
# as mutable would skip the protected gate and empty the videos bucket.
# ALLOW_PROTECTED_DESTROY is not a way round it.
assert_tier_refused() {  # $1 = what makes it uncertain; trailing KEY=val overrides
  local what="$1"; shift
  if run "$@" CONFIRM=destroy ALLOW_PROTECTED_DESTROY=sbx >"$SANDBOX/o17" 2>&1; then
    fail "S17 expected refusal: $what"
  fi
  grep -qF "its security tier is not certain" "$SANDBOX/o17" || fail "S17 should explain ($what): $(cat "$SANDBOX/o17")"
  [[ ! -s "$DLOG" ]] || fail "S17 must refuse before any call ($what): $(cat "$DLOG")"
}
tier_config;            assert_tier_refused "undeclared"
tier_config TRUE;       assert_tier_refused "non-canonical"
tier_config false true; assert_tier_refused "false then true"
tier_config true false; assert_tier_refused "true then false"
tier_config "" true;    assert_tier_refused "blank then true"
tier_config true;       assert_tier_refused "shell says false" CATVOX_ENVIRONMENT_PROTECTED=false
rm -f "$CFG";           assert_tier_refused "no xcconfig"
ok "refuses an environment whose tier is not certain, before touching anything"

# 18. A mutable environment's name with another environment's project or state
# bucket -> refuse. The tier read is not that project's, so the protected gate
# would be skipped for whatever is destroyed.
tier_config false
assert_tier_refused "another project" CATVOX_PROJECT_ID=proj-protected
assert_tier_refused "another state bucket" CATVOX_TF_STATE_BUCKET=catvox-tf-state-proj-protected
assert_tier_refused "another environment's name" CATVOX_ENVIRONMENT=other
ok "refuses a project, state bucket, or name that is not the one in the xcconfig"

# 19. An answer that does not prove absence aborts, and leaves the state bucket
# alone. The old match took "not found" anywhere in the output, so a permission
# error next to an unrelated warning read as "already gone": the teardown went on
# to delete the state bucket, the PostHog state in it included.
tier_config false
assert_not_absent() {  # $1 = what, $2 = the abort message; trailing KEY=val overrides
  local what="$1" message="$2"; shift 2
  if run "$@" CONFIRM=destroy >"$SANDBOX/o19" 2>&1; then
    fail "S19 expected abort: $what"
  fi
  grep -qF "$message" "$SANDBOX/o19" || fail "S19 should abort with '$message' ($what): $(grep -v '^unrelated-line' "$SANDBOX/o19")"
  grep -qE '^(rm|delbucket):gs://catvox-tf-state-proj' "$DLOG" && fail "S19 must not touch the state bucket ($what)"
}
warning="WARNING: optional configuration file not found"
no_state="could not determine PostHog state"
no_delete="could not delete the 'sbx' GitHub Environment"
assert_not_absent "PostHog 403 after a warning" "$no_state" MOCK_POSTHOG_LS_FAIL=1 MOCK_WARNING="$warning"
assert_not_absent "PostHog 403 after a warning, long" "$no_state" MOCK_POSTHOG_LS_FAIL=1 MOCK_WARNING="$warning" MOCK_MORE_LINES="$SANDBOX/more-lines"
assert_not_absent "gh 403 after a warning" "$no_delete" MOCK_POSTHOG_STATE=1 MOCK_GH_403=1 MOCK_WARNING="$warning"
assert_not_absent "gh 403 after a warning, long" "$no_delete" MOCK_POSTHOG_STATE=1 MOCK_GH_403=1 MOCK_WARNING="$warning" MOCK_MORE_LINES="$SANDBOX/more-lines"
# The "absent" line together with another error from the same tool is not proof.
echo "ERROR: (gcloud.storage.ls) HTTPError 503: Service Unavailable" > "$SANDBOX/gcloud-error"
echo 'gh: This API operation needs the "repo" scope. To request it, run:  gh auth refresh -h github.com -s repo' > "$SANDBOX/gh-error"
assert_not_absent "PostHog absent, then another error" "$no_state" MOCK_MORE_LINES="$SANDBOX/gcloud-error"
assert_not_absent "gh 404, then another error" "$no_delete" MOCK_POSTHOG_STATE=1 MOCK_GH_404=1 MOCK_MORE_LINES="$SANDBOX/gh-error"
assert_not_absent "another error, then gh 404" "$no_delete" MOCK_POSTHOG_STATE=1 MOCK_GH_404=1 MOCK_WARNING="$(cat "$SANDBOX/gh-error")"
# Nor is an answer without the "absent" line: gh reports a lost connection without
# its "gh:" prefix, and can fail without a word.
assert_not_absent "gh connection error" "$no_delete" MOCK_POSTHOG_STATE=1 \
  MOCK_GH_ERROR='Delete "https://api.github.com/repos/kathelix/catvox/environments/sbx": dial tcp 127.0.0.1:443: connect: connection refused'
assert_not_absent "gh fails without output" "$no_delete" MOCK_POSTHOG_STATE=1 MOCK_GH_ERROR=
assert_not_absent "gh 404 text inside another line" "$no_delete" MOCK_POSTHOG_STATE=1 MOCK_GH_ERROR='proxy: upstream said "gh: Not Found (HTTP 404)", retry later'
# A missing state bucket is not "no PostHog state" either. (For real, step 2 stops
# first: terraform init needs the bucket.)
assert_not_absent "state bucket missing" "$no_state" MOCK_NO_STATE_BUCKET=1
ok "an answer that does not prove absence aborts before the state bucket is touched"

# 20. The sources bucket is named after the project number and the region (case 22).
# Without the number, step 4 used to skip the bucket, and the run went on to delete
# the state bucket and report success. It now stops before the first change.
assert_stops_unchanged() {  # for cases 20 to 23; $1 = what, $2 = the script's message, $3 = the tool's own error, if any; trailing KEY=val overrides
  local what="$1" message="$2" error="$3" text; shift 3
  if run "$@" CONFIRM=destroy >"$SANDBOX/o20" 2>&1; then
    fail "S20-S23 expected abort: $what"
  fi
  for text in "$message" "$error"; do
    grep -qF -- "$text" "$SANDBOX/o20" || fail "S20-S23 should say '$text' ($what): $(cat "$SANDBOX/o20")"
  done
  [[ ! -s "$DLOG" ]] || fail "S20-S23 must stop before any change ($what): $(cat "$DLOG")"
}
no_lookup="could not look up project proj"
denied="[ci@example.com] does not have permission to access projects instance [proj] (or it may not exist): The caller does not have permission. This command is authenticated as ci@example.com which is the active account specified by the [core/account] property"
expired="There was a problem refreshing your current auth tokens: Reauthentication failed. cannot prompt during non-interactive execution."
assert_stops_unchanged "project not visible" "$no_lookup" "$denied" MOCK_PROJECT_ERROR="$denied"
assert_stops_unchanged "expired credentials" "$no_lookup" "$expired" MOCK_PROJECT_ERROR="$expired"
assert_stops_unchanged "no project number" "gcloud returned no project number for proj" "" MOCK_PROJECT_NUMBER=
ok "an unknown project number stops the run before any change"

# 21. gh answers a missing repository, or one this account cannot see, exactly as
# it answers a missing environment, so a mistyped GITHUB_REPO used to read as
# "already deleted". The environments must be listable before the first change.
no_list="could not list the GitHub Environments of"
offline='Get "https://api.github.com/repos/kathelix/catvox/environments": dial tcp 127.0.0.1:443: connect: connection refused'
assert_stops_unchanged "mistyped repository" "$no_list kathelix/catvoxx" "gh: Not Found (HTTP 404)" GITHUB_REPO=kathelix/catvoxx
assert_stops_unchanged "listing cannot connect" "$no_list kathelix/catvox" "$offline" MOCK_LIST_ERROR="$offline"
ok "a repository whose environments cannot be listed stops the run before any change"

# 22. A region left in the shell overrides the xcconfig. With a wrong one, step 4
# deleted that region's sources bucket, or found none and skipped it, and the run
# went on to delete the state bucket with this environment's own bucket left behind.
# (Case 4 covers a shell region that is the xcconfig's.)
assert_region_refused() {  # $1 = what, $2 = how this run's region reads in the message; trailing KEY=val overrides
  local what="$1" used="$2"; shift 2
  assert_stops_unchanged "$what" "CATVOX_FUNCTION_REGION is '$used' for this run, but 'us-central1' in $CFG" "" "$@"
}
tier_config false
assert_region_refused "another region" europe-west1 CATVOX_FUNCTION_REGION=europe-west1
assert_region_refused "another region, bucket absent" europe-west1 CATVOX_FUNCTION_REGION=europe-west1 MOCK_NO_BUCKETS=1
assert_region_refused "region of spaces" "   " CATVOX_FUNCTION_REGION="   "
assert_region_refused "region of tabs" $'\t\t' CATVOX_FUNCTION_REGION=$'\t\t'
assert_region_refused "region empty" "" CATVOX_FUNCTION_REGION=
assert_region_refused "region unset" "" env -u CATVOX_FUNCTION_REGION
ok "a region that is not the one in the xcconfig stops the run before any change"

# 23. Without one real region in the xcconfig there is nothing to compare with, even
# when the shell holds the same text. Of two, Make takes the first and Xcode the last.
region_config
assert_stops_unchanged "no region in the file" "CATVOX_FUNCTION_REGION is not set in $CFG" ""
assert_stops_unchanged "no region anywhere" "CATVOX_FUNCTION_REGION is not set in $CFG" "" CATVOX_FUNCTION_REGION=
region_config ""
assert_stops_unchanged "blank region in the file" "CATVOX_FUNCTION_REGION is not set in $CFG" ""
region_config replace-with-region
assert_stops_unchanged "placeholder region" "CATVOX_FUNCTION_REGION is not set in $CFG" "" CATVOX_FUNCTION_REGION=replace-with-region
region_config us-central1 europe-west1
for region in us-central1 europe-west1; do
  assert_stops_unchanged "two regions, run uses $region" "CATVOX_FUNCTION_REGION must be assigned exactly once in $CFG" "" CATVOX_FUNCTION_REGION="$region"
done
tier_config false
ok "an xcconfig without exactly one real region stops the run before any change"

echo "PASS ($pass cases)"
